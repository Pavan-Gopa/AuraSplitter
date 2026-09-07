from __future__ import annotations

import argparse
import errno
import json
import logging
import os
import queue
import selectors
import socket
import socketserver
import sys
import threading
import time
import uuid
from collections.abc import Callable
from pathlib import Path
from .ffmpeg_tools import ensure_ffmpeg_on_path
from .protocol import BackendRequest, error_response, handle_request, response
from .supervisor import Supervisor


_send_lock = threading.Lock()
_stream_logger = logging.getLogger("kirtan_backend.stream")
QUIET_REQUEST_METHODS = {"ping", "runtime_stats", "model_cache"}


def should_log_request_method(method: str) -> bool:
    return method not in QUIET_REQUEST_METHODS


def log_stream_message(message: dict):
    message_type = message.get("type", "unknown")
    if message_type == "progress":
        _stream_logger.info(
            "progress id=%s stage=%s progress=%s message=%s",
            message.get("id", ""),
            message.get("stage", ""),
            message.get("progress", ""),
            message.get("message", ""),
        )
    elif message_type in {"ready", "error"}:
        _stream_logger.info("%s %s", message_type, message)


def send(message: dict):
    with _send_lock:
        sys.stdout.write(json.dumps(message, ensure_ascii=False) + "\n")
        sys.stdout.flush()
    log_stream_message(message)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="AuraSplitter MLX backend")
    parser.add_argument(
        "--model-dir",
        default=os.environ.get("KIRTAN_SPLITTER_MODEL_DIR", default_model_dir()),
        help="Directory for downloaded and converted model files.",
    )
    parser.add_argument(
        "--log-file",
        default=os.environ.get("KIRTAN_SPLITTER_LOG_FILE", str(project_root() / "logs" / "backend.log")),
        help="Path for persistent backend logs.",
    )
    parser.add_argument("--tcp-host", default=None, help="Serve JSON-lines protocol on this host instead of stdio.")
    parser.add_argument("--tcp-port", type=int, default=None, help="Serve JSON-lines protocol on this TCP port.")
    parser.add_argument("--debug", action="store_true", help="Enable backend debug logging.")
    parser.add_argument(
        "--worker-ipc-fd",
        type=int,
        default=None,
        help="Internal: run as isolated inference child connected to supervisor via IPC socket FD.",
    )
    parser.add_argument(
        "--parent-pid",
        type=int,
        default=None,
        help="AuraSplitter app PID to watch; backend exits when parent disappears.",
    )
    return parser


def default_model_dir() -> str:
    """User-visible model cache under the AuraSplitter brand folder."""
    return str(Path.home() / "AI_LOCAL_MODELS" / "Sound" / "AuraSplitter")


def project_root() -> Path:
    return Path(__file__).resolve().parents[2]


def configure_logging(log_file: str, debug: bool) -> Path:
    log_path = Path(log_file).expanduser()
    log_path.parent.mkdir(parents=True, exist_ok=True)
    formatter = logging.Formatter("%(asctime)s %(levelname)s %(name)s: %(message)s")
    stream_handler = logging.StreamHandler(sys.stderr)
    stream_handler.setFormatter(formatter)
    file_handler = logging.FileHandler(log_path, encoding="utf-8")
    file_handler.setFormatter(formatter)
    logging.basicConfig(
        handlers=[stream_handler, file_handler],
        level=logging.DEBUG if debug else logging.INFO,
        force=True,
    )
    return log_path


def ready_payload(args, log_path: Path) -> dict:
    payload = {
        "type": "ready",
        "backend": "mlx-audio-separator",
        "modelDir": str(args.model_dir),
        "logFile": str(log_path),
        "lifecycleVersion": 1,
        "pid": os.getpid(),
        "parentPid": getattr(args, "parent_pid", None),
    }
    if args.tcp_host and args.tcp_port:
        payload["tcpHost"] = args.tcp_host
        payload["tcpPort"] = args.tcp_port
    return payload


def _stop_server(server: ThreadedTCPServer | None):
    if server is not None:
        try:
            server.shutdown()
        except Exception:
            pass


def start_parent_watchdog(
    parent_pid: int | None,
    supervisor: Supervisor,
    poll_interval: float = 1.0,
    on_parent_dead: Callable[[], None] | None = None,
) -> threading.Thread | None:
    if parent_pid is None or parent_pid <= 0:
        return None

    def _watchdog_loop():
        while True:
            time.sleep(poll_interval)
            if getattr(supervisor, "is_closed", False):
                break
            try:
                os.kill(parent_pid, 0)
            except ProcessLookupError:
                is_dead = True
            except OSError as exc:
                is_dead = exc.errno == errno.ESRCH
            else:
                is_dead = False

            if is_dead:
                logging.getLogger("kirtan_backend").info(
                    "Parent PID %d gone; shutting down supervisor", parent_pid
                )
                try:
                    supervisor.shutdown()
                except Exception:
                    pass
                if on_parent_dead is not None:
                    try:
                        on_parent_dead()
                    except Exception:
                        pass
                break

    thread = threading.Thread(target=_watchdog_loop, name="parent-pid-watchdog", daemon=True)
    thread.start()
    return thread

def run_worker(ipc_fd: int, args, log_path: Path, logger: logging.Logger) -> int:
    """Isolated inference worker child. Executes MLX and native audio operations."""
    from . import apply_compat
    apply_compat()
    from .engine import MlxSeparatorEngine, probe_audio_duration

    ipc_sock = socket.fromfd(ipc_fd, socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        os.close(ipc_fd)
    except OSError:
        pass

    sock_out = ipc_sock.makefile("w", encoding="utf-8")
    send_lock = threading.Lock()

    def emit_ipc(message: dict):
        raw = json.dumps(message, ensure_ascii=False) + "\n"
        with send_lock:
            sock_out.write(raw)
            sock_out.flush()

    engine = MlxSeparatorEngine(model_dir=args.model_dir, logger=logger)

    # Emit handshake to supervisor confirming readiness
    emit_ipc({"type": "ready", "status": "ready"})

    sock_in = ipc_sock.makefile("r", encoding="utf-8", errors="replace")
    logger.info("Worker started, waiting for supervisor requests on IPC socket")
    try:
        for raw_line in sock_in:
            line = raw_line.strip()
            if not line:
                continue
            try:
                request = BackendRequest.from_json(line)
                # Intercept private preflight operation
                if request.method == "_preflight":
                    input_path = request.params.get("inputPath") or request.params.get("input_path")
                    timeout = float(request.params.get("timeout", 60.0))
                    duration = probe_audio_duration(str(input_path), timeout=timeout) if input_path else None
                    if duration is not None and duration > 0:
                        emit_ipc(response(request.id, {"duration": duration}))
                    else:
                        emit_ipc(
                            error_response(
                                request.id,
                                "Preflight failed: could not determine audio duration",
                                code="preflight_failed",
                            )
                        )
                    continue

                if should_log_request_method(request.method):
                    logger.info("Worker executing req=%s method=%s", request.id, request.method)
                result, _events = handle_request(request, engine=engine, emit_event=emit_ipc)
                emit_ipc(result)
            except json.JSONDecodeError as exc:
                emit_ipc(error_response("", f"JSONDecodeError: {exc}"))
            except Exception as exc:
                logger.exception("Worker unhandled error")
                emit_ipc(error_response("", f"{type(exc).__name__}: {exc}"))
    except Exception as exc:
        logger.debug("Worker IPC read loop terminated: %s", exc)
    finally:
        try:
            sock_in.close()
            sock_out.close()
            ipc_sock.close()
        except Exception:
            pass
    return 0


class ThreadedTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._handlers = set()
        self._handlers_lock = threading.Lock()

    def register_handler(self, handler):
        with self._handlers_lock:
            self._handlers.add(handler)

    def unregister_handler(self, handler):
        with self._handlers_lock:
            self._handlers.discard(handler)

    def close_handlers(self):
        with self._handlers_lock:
            handlers = list(self._handlers)
        for h in handlers:
            h.close_connection()


class BackendTCPHandler(socketserver.BaseRequestHandler):
    def setup(self):
        if hasattr(self.server, "register_handler"):
            self.server.register_handler(self)
        self._outbox: queue.Queue[dict] = queue.Queue(maxsize=128)
        self._closed = False
        self._conn_id = str(uuid.uuid4())

    def send_message(self, message: dict):
        if self._closed:
            return
        try:
            self._outbox.put(message, timeout=1.0)
        except queue.Full:
            logging.getLogger("kirtan_backend").warning("TCP outbox full for conn=%s; closing", self._conn_id)
            self.close_connection()

    def close_connection(self):
        self._closed = True
        try:
            self.request.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.request.close()
        except OSError:
            pass

    def handle(self):
        conn_id = self._conn_id
        logger = logging.getLogger("kirtan_backend")
        supervisor: Supervisor = getattr(self.server, "supervisor", None)

        try:
            self.request.setblocking(False)
        except OSError:
            pass

        sel = selectors.DefaultSelector()
        try:
            sel.register(self.request, selectors.EVENT_READ)
        except Exception as exc:
            logger.debug("Failed registering client socket: %s", exc)
            return

        if supervisor:
            self.send_message(supervisor.ready_payload(getattr(self.server, "host", None), getattr(self.server, "port", None)))

        read_buf = b""
        write_buf = b""

        try:
            while not self._closed:
                has_outgoing = bool(write_buf) or not self._outbox.empty()
                desired_mask = selectors.EVENT_READ | (selectors.EVENT_WRITE if has_outgoing else 0)

                key = sel.get_key(self.request)
                if key.events != desired_mask:
                    sel.modify(self.request, desired_mask)

                events = sel.select(timeout=0.05)
                for key, mask in events:
                    if mask & selectors.EVENT_READ:
                        try:
                            chunk = self.request.recv(65536)
                        except (BlockingIOError, InterruptedError):
                            chunk = None
                        except OSError:
                            chunk = b""

                        if chunk == b"":
                            self._closed = True
                            break
                        elif chunk:
                            read_buf += chunk
                            while b"\n" in read_buf:
                                line, read_buf = read_buf.split(b"\n", 1)
                                text = line.decode("utf-8", errors="replace").strip()
                                if not text:
                                    continue
                                try:
                                    request = BackendRequest.from_json(text)
                                    if should_log_request_method(request.method):
                                        logger.info("request conn=%s id=%s method=%s", conn_id, request.id, request.method)
                                    else:
                                        logger.debug("request conn=%s id=%s method=%s", conn_id, request.id, request.method)
                                    if supervisor:
                                        direct_resp, _ = supervisor.handle_request(conn_id, request, client_send=self.send_message)
                                        if direct_resp is not None:
                                            self.send_message(direct_resp)
                                except json.JSONDecodeError as exc:
                                    self.send_message(error_response("", f"JSONDecodeError: {exc}"))
                                except Exception as exc:
                                    logger.exception("Unhandled backend error for conn=%s", conn_id)
                                    self.send_message(error_response("", f"{type(exc).__name__}: {exc}"))

                    if mask & selectors.EVENT_WRITE:
                        if not write_buf and not self._outbox.empty():
                            try:
                                msg = self._outbox.get_nowait()
                                write_buf = (json.dumps(msg, ensure_ascii=False) + "\n").encode("utf-8")
                                log_stream_message(msg)
                            except queue.Empty:
                                pass
                        if write_buf:
                            try:
                                sent = self.request.send(write_buf)
                                write_buf = write_buf[sent:]
                            except (BlockingIOError, InterruptedError):
                                pass
                            except OSError:
                                self._closed = True
                                break
        finally:
            try:
                sel.close()
            except Exception:
                pass
            self.close_connection()
            if supervisor:
                supervisor.on_client_disconnect(conn_id)
            if hasattr(self.server, "unregister_handler"):
                self.server.unregister_handler(self)


def run_tcp(args, supervisor: Supervisor, log_path: Path, logger: logging.Logger) -> int:
    host = args.tcp_host or "127.0.0.1"
    server = None
    start_time = time.monotonic()
    total_budget = 40.0
    try:
        server = ThreadedTCPServer((host, args.tcp_port), BackendTCPHandler)
        server.supervisor = supervisor
        server.host = host
        server.port = args.tcp_port
        logger.info("TCP supervisor listening host=%s port=%s", host, args.tcp_port)
        start_parent_watchdog(
            getattr(args, "parent_pid", None),
            supervisor,
            on_parent_dead=lambda: _stop_server(server),
        )
        server.serve_forever()
    finally:
        elapsed = time.monotonic() - start_time
        remaining = max(0.0, total_budget - elapsed)
        if server is not None:
            try:
                server.close_handlers()
                server.shutdown()
                server.server_close()
            except Exception as exc:
                logger.debug("server close error: %s", exc)
        supervisor.shutdown(timeout=remaining)
    return 0


def run_stdio(args, supervisor: Supervisor, log_path: Path, logger: logging.Logger) -> int:
    conn_id = "stdio"
    start_time = time.monotonic()
    total_budget = 40.0
    outbox: queue.Queue[dict] = queue.Queue(maxsize=128)
    start_parent_watchdog(getattr(args, "parent_pid", None), supervisor)
    stdio_closed = threading.Event()

    def stdio_writer():
        while not stdio_closed.is_set() or not outbox.empty():
            try:
                msg = outbox.get(timeout=0.1)
            except queue.Empty:
                continue
            with _send_lock:
                sys.stdout.write(json.dumps(msg, ensure_ascii=False) + "\n")
                sys.stdout.flush()
            log_stream_message(msg)

    writer_thread = threading.Thread(target=stdio_writer, daemon=True, name="stdio-writer")
    writer_thread.start()

    def stdio_send(message: dict):
        if stdio_closed.is_set():
            return
        try:
            outbox.put(message, timeout=1.0)
        except queue.Full:
            logger.warning("Stdio outbox full; dropping or closing")
            stdio_closed.set()

    try:
        stdio_send(supervisor.ready_payload())
        for raw in sys.stdin:
            raw = raw.strip()
            if not raw:
                continue
            try:
                request = BackendRequest.from_json(raw)
                logger.info("request id=%s method=%s", request.id, request.method)
                direct_resp, _ = supervisor.handle_request(conn_id, request, client_send=stdio_send)
                if direct_resp is not None:
                    stdio_send(direct_resp)
            except json.JSONDecodeError as exc:
                stdio_send(error_response("", f"JSONDecodeError: {exc}"))
            except Exception as exc:
                logger.exception("Unhandled backend error in stdio")
                stdio_send(error_response("", f"{type(exc).__name__}: {exc}"))
    finally:
        stdio_closed.set()
        supervisor.on_client_disconnect(conn_id)
        elapsed = time.monotonic() - start_time
        remaining = max(0.0, total_budget - elapsed)
        writer_thread.join(timeout=min(1.0, remaining))
        supervisor.shutdown(timeout=remaining)
    return 0


def main(argv: list[str] | None = None) -> int:
    ensure_ffmpeg_on_path()
    args = build_parser().parse_args(argv)
    log_path = configure_logging(args.log_file, args.debug)
    logger = logging.getLogger("kirtan_backend")

    if args.worker_ipc_fd is not None:
        logger.info("Starting worker child model_dir=%s log_file=%s", args.model_dir, log_path)
        return run_worker(args.worker_ipc_fd, args, log_path, logger)

    os.environ["KIRTAN_BACKEND_ROLE"] = "supervisor"
    logger.info("Starting supervisor model_dir=%s log_file=%s", args.model_dir, log_path)
    supervisor = Supervisor(
        model_dir=args.model_dir,
        log_file=str(log_path),
        logger=logger,
        parent_pid=getattr(args, "parent_pid", None),
    )
    supervisor.spawn_worker()

    try:
        if args.tcp_port is not None:
            return run_tcp(args, supervisor, log_path, logger)
        return run_stdio(args, supervisor, log_path, logger)
    finally:
        supervisor.shutdown()

if __name__ == "__main__":
    raise SystemExit(main())
