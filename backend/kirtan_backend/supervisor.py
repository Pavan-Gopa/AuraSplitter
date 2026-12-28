from __future__ import annotations

import collections
import dataclasses
from dataclasses import dataclass
import json
import logging
import math
import os
import queue
import selectors
import signal
import socket
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Callable

from .presets import preset_list, resolve_post_pass_chain
from .protocol import BackendRequest, error_response, response


def calculate_deadline(job_params: dict, duration_seconds: float) -> tuple[float, float, float, int, int, int]:
    """Calculate external monotonic deadline per accepted architecture.

    T = N * [1800 + max(7200, 8 * D * Q)]
    Q = max(1, S / 2048) * max(1, O / 12)
    N = 1 + resolved postpasses
    """
    preset_id = str(job_params.get("preset", "kirtan_pro"))
    postpasses = resolve_post_pass_chain(preset_id)
    n = 1 + len(postpasses)

    o_val = int(job_params.get("mdxcOverlap", job_params.get("mdxc_overlap", 8)))
    raw_s = int(job_params.get("mdxcSegmentSize", job_params.get("mdxc_segment_size", 256)))
    override_s = bool(
        job_params.get(
            "mdxcOverrideModelSegmentSize",
            job_params.get("mdxc_override_model_segment_size", False),
        )
    )
    s_val = raw_s if override_s else max(raw_s, 4096)

    q_val = max(1.0, float(s_val) / 2048.0) * max(1.0, float(o_val) / 12.0)
    d_val = float(duration_seconds)
    total_seconds = float(n) * (1800.0 + max(7200.0, 8.0 * d_val * q_val))

    return total_seconds, d_val, q_val, n, s_val, o_val


@dataclass
class ActiveJob:
    connection_id: str
    request_id: str
    worker_generation: int
    admission_time: float
    deadline: float
    deadline_seconds: float
    client_send: Callable[[dict], None]
    serial: int = 0
    wire_id: str = ""
    method: str = "separate"
    phase: str = "executing"  # "starting", "admitted_preflight", "executing", "stopping", "terminal"
    params: dict = dataclasses.field(default_factory=dict)
    stop_cause: str | None = None
    cleanup_confirmed: bool | None = None
    terminal_disposition: dict | None = None
    terminal_committed: bool = False


OperationRecord = ActiveJob


@dataclass
class PendingRequest:
    connection_id: str
    request_id: str
    worker_generation: int
    client_send: Callable[[dict], None]
    deadline: float
    method: str
    is_separation: bool = False


class WorkerHandle:
    """Retained worker lease covering launch reservation, process custody, and cleanup."""

    def __init__(
        self,
        proc: Any | None = None,
        ipc_sock: socket.socket | None = None,
        generation: int = 0,
        parent_sock: socket.socket | None = None,
        child_sock: socket.socket | None = None,
    ):
        self.proc = proc
        self.ipc_sock = ipc_sock or parent_sock
        self.parent_sock = parent_sock or ipc_sock
        self.child_sock = child_sock
        self.generation = generation
        self.pid: int | None = getattr(proc, "pid", None) if proc is not None else None
        self.pgid: int | None = self.pid
        self.launch_reserved: bool = False
        self.launch_completed: bool = False
        self.launch_error: Exception | None = None
        self.launch_thread: threading.Thread | None = None
        self.io_thread: threading.Thread | None = None
        self.handshake_received: bool = False
        self.cleanup_phase: str = "none"  # "none", "term_grace", "kill_sent", "reap_wait", "confirmed", "unconfirmed"
        self.cleanup_confirmed: bool | None = None
        self.reaped: bool = False
        self.outbox: queue.Queue[tuple[str | None, dict]] = queue.Queue(maxsize=256)
        self._closed: bool = False
        self._write_lock = threading.Lock()

    def enqueue_command(self, token: str | None, data: dict) -> None:
        try:
            self.outbox.put_nowait((token, data))
        except queue.Full:
            # Fallback direct write if outbox is full
            self.send_json(data)

    def send_json(self, data: dict, token: str | None = None) -> None:
        if self._closed or self.ipc_sock is None:
            return
        raw = (json.dumps(data, ensure_ascii=False) + "\n").encode("utf-8")
        with self._write_lock:
            try:
                self.ipc_sock.sendall(raw)
            except OSError:
                pass

    def close(self) -> None:
        self.close_ipc()

    def close_ipc(self) -> None:
        self._closed = True
        if self.ipc_sock is not None:
            try:
                self.ipc_sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                self.ipc_sock.close()
            except OSError:
                pass
        if self.child_sock is not None:
            try:
                self.child_sock.close()
            except OSError:
                pass


@dataclass
class StopTransaction:
    lease: WorkerHandle
    first_cause: str
    operation: OperationRecord | None
    phase: str = "reserved"  # "reserved", "running", "completed"
    confirmed: bool | None = None
    error: Exception | None = None


class Supervisor:
    """Native-free detached supervisor managing inference child lifecycle."""

    KNOWN_ENGINE_METHODS = {
        "runtime_stats",
        "model_cache",
        "list_models",
        "analyze_audio",
        "delete_model_cache_item",
        "delete_model_group_source",
        "delete_model_group",
        "manual_ensemble",
        "render_estimate",
        "clear_cache",
        "set_model_dir",
    }

    def __init__(
        self,
        model_dir: str,
        log_file: str,
        logger: logging.Logger | None = None,
        test_deadline_seconds: float | None = None,
        parent_pid: int | None = None,
    ):
        self.model_dir = str(model_dir)
        self.log_file = str(log_file)
        self.logger = logger or logging.getLogger("kirtan_backend.supervisor")
        self.test_deadline_seconds = test_deadline_seconds
        self.parent_pid = parent_pid
        self.server_instance_id = str(uuid.uuid4())
        self.lifecycle_version = 1

        self._lock = threading.RLock()
        self._cond = threading.Condition(self._lock)
        self._shutdown_event = threading.Event()

        self._worker_generation = 0
        self._operation_serial = 0
        self._internal_state = "needsRecovery"
        self._current_lease: WorkerHandle | None = None
        self._active_op: OperationRecord | None = None
        self._stop_tx: StopTransaction | None = None
        self._last_runtime_snapshot: dict = {}

        self._delivery_queue: queue.Queue[tuple[Callable[[dict], None], dict]] = queue.Queue(maxsize=1024)
        self._delivery_closed: bool = False
        self._terminal_delivery_failed: bool = False
        self._delivery_thread = threading.Thread(
            target=self._delivery_loop,
            daemon=True,
            name="supervisor-delivery",
        )
        self._delivery_thread.start()

        self._lifecycle_thread = threading.Thread(
            target=self._lifecycle_owner_loop,
            daemon=True,
            name="supervisor-lifecycle",
        )
        self._watchdog_thread = self._lifecycle_thread
        self._lifecycle_thread.start()

    # Public State Properties

    @property
    def state(self) -> str:
        with self._cond:
            if self._internal_state in {"starting", "admitted_preflight", "executing"}:
                return "running"
            elif self._internal_state == "stopping":
                return "stopping"
            elif self._internal_state == "idle":
                return "idle"
            elif self._internal_state == "needsRecovery":
                return "needsRecovery"
            elif self._internal_state == "unavailable":
                return "unavailable"
            elif self._internal_state == "closed":
                return "closed"
            return self._internal_state

    @state.setter
    def state(self, val: str) -> None:
        with self._cond:
            self._internal_state = val
            self._cond.notify_all()

    @property
    def worker(self) -> WorkerHandle | None:
        with self._cond:
            if self._current_lease is not None:
                if self._current_lease.cleanup_confirmed is True:
                    return None
                return self._current_lease
            return None

    @worker.setter
    def worker(self, val: WorkerHandle | None) -> None:
        with self._cond:
            self._current_lease = val
            if val is not None:
                self._worker_generation = val.generation
                if val.ipc_sock is not None and val.io_thread is None:
                    io_th = threading.Thread(
                        target=self._worker_io_loop,
                        args=(val,),
                        daemon=True,
                        name=f"worker-io-gen{val.generation}",
                    )
                    val.io_thread = io_th
                    io_th.start()
            self._cond.notify_all()

    @property
    def worker_generation(self) -> int:
        with self._cond:
            return self._worker_generation

    @worker_generation.setter
    def worker_generation(self, val: int) -> None:
        with self._cond:
            self._worker_generation = val
            self._cond.notify_all()

    @property
    def active_job(self) -> ActiveJob | None:
        with self._cond:
            return self._active_op

    @active_job.setter
    def active_job(self, val: ActiveJob | None) -> None:
        with self._cond:
            self._active_op = val
            if val is not None and self._current_lease is None:
                self._current_lease = WorkerHandle(generation=val.worker_generation)
            self._cond.notify_all()

    @property
    def _pending_requests(self) -> dict[str, Any]:
        with self._cond:
            if self._active_op is not None:
                return {self._active_op.request_id: self._active_op}
            return {}

    @_pending_requests.setter
    def _pending_requests(self, val: dict) -> None:
        pass

    @property
    def _stopping_in_progress(self) -> bool:
        with self._cond:
            return self._stop_tx is not None and self._stop_tx.phase != "completed"

    @property
    def _shutdown(self) -> bool:
        return self._shutdown_event.is_set()

    # Delivery Loop

    def _delivery_loop(self) -> None:
        try:
            while True:
                with self._cond:
                    if getattr(self, "_delivery_closed", False) and self._delivery_queue.empty():
                        break
                try:
                    item = self._delivery_queue.get(timeout=0.05)
                except queue.Empty:
                    continue
                client_send, payload = item
                msg_type = payload.get("type") if isinstance(payload, dict) else None
                is_terminal = msg_type in {"response", "error"}
                try:
                    client_send(payload)
                except Exception as exc:
                    self.logger.debug("Failed sending message to client: %s", exc)
                    if is_terminal:
                        with self._cond:
                            self._terminal_delivery_failed = True
                finally:
                    self._delivery_queue.task_done()
        finally:
            with self._cond:
                self._maybe_transition_closed_locked()

    def _enqueue_delivery(self, client_send: Callable[[dict], None], payload: dict) -> bool:
        if not hasattr(self, "_delivery_queue") or self._delivery_queue is None:
            return False

        with self._cond:
            if getattr(self, "_delivery_closed", False):
                self.logger.warning("Delivery producer closed; dropping payload type=%s", payload.get("type"))
                return False

        msg_type = payload.get("type") if isinstance(payload, dict) else None
        is_terminal = msg_type in {"response", "error"}

        try:
            self._delivery_queue.put_nowait((client_send, payload))
            return True
        except queue.Full:
            if not is_terminal:
                self.logger.warning("Delivery queue full; dropping progress payload for client")
                return False

            # For terminal messages, try to evict an older non-terminal payload to make room
            try:
                evicted = self._delivery_queue.get_nowait()
                evicted_type = evicted[1].get("type") if isinstance(evicted[1], dict) else None
                if evicted_type in {"response", "error"}:
                    # Evicted item is also terminal; put it back and account bounded failure
                    try:
                        self._delivery_queue.put_nowait(evicted)
                    except queue.Full:
                        pass
                    self.logger.error("Delivery queue full with terminal payload; cannot evict")
                    with self._cond:
                        self._terminal_delivery_failed = True
                    return False

                self._delivery_queue.task_done()
                self.logger.warning(
                    "Delivery queue full; evicted older non-terminal payload type=%s to preserve terminal payload",
                    evicted_type,
                )
                self._delivery_queue.put_nowait((client_send, payload))
                return True
            except (queue.Empty, queue.Full):
                pass

            self.logger.error("Delivery queue saturated; unable to enqueue terminal payload for client")
            with self._cond:
                self._terminal_delivery_failed = True
            return False
        except Exception as exc:
            self.logger.debug("Failed delivering payload: %s", exc)
            if is_terminal:
                with self._cond:
                    self._terminal_delivery_failed = True
            return False

    def _settle_and_retire_active_op_locked(
        self,
        target_op: OperationRecord | None = None,
        cause: str | None = None,
        confirmed: bool | None = None,
    ) -> None:
        """Settle and retire the matching active operation exactly once.
        Fences lease/generation identity and commits truthful terminal disposition."""
        op = target_op if target_op is not None else getattr(self, "_active_op", None)
        if op is None:
            return

        lease = self._stop_tx.lease if self._stop_tx is not None else self._current_lease
        if lease is not None and op.worker_generation != lease.generation:
            # Operation belongs to a different generation; fence it and do not clear
            return

        if not op.terminal_committed:
            now = time.monotonic()
            if now >= op.deadline:
                c = "timeout"
            elif cause is not None:
                c = cause
            elif op.stop_cause is not None:
                c = op.stop_cause
            elif self._stop_tx is not None and self._stop_tx.first_cause:
                c = self._stop_tx.first_cause
            elif self._shutdown_event.is_set():
                c = "cancelled"
            else:
                c = "worker_error"

            if op.stop_cause is None:
                op.stop_cause = c

            if confirmed is not None:
                conf = confirmed
            elif self._stop_tx is not None and self._stop_tx.confirmed is not None:
                conf = self._stop_tx.confirmed
            elif lease is not None and lease.cleanup_confirmed is not None:
                conf = lease.cleanup_confirmed
            else:
                conf = True

            self._commit_op_terminal_locked(op, c, cleanup_confirmed=bool(conf))

        if self._active_op is op:
            self._active_op = None
        self._cond.notify_all()

    # Lifecycle Owner Loop
    def _is_delivery_drained_and_settled_locked(self) -> bool:
        """Predicate: accepted terminal delivery completed & drained, and all owned activity settled."""
        if not self._shutdown_event.is_set():
            return False
        if not getattr(self, "_delivery_closed", False):
            return False
        if hasattr(self, "_delivery_queue") and self._delivery_queue is not None:
            if not self._delivery_queue.empty() or self._delivery_queue.unfinished_tasks > 0:
                return False
        if getattr(self, "_terminal_delivery_failed", False):
            return False
        if getattr(self, "_active_op", None) is not None:
            return False
        cur = threading.current_thread()
        if self._lifecycle_thread and self._lifecycle_thread.is_alive() and cur is not self._lifecycle_thread:
            return False
        if self._delivery_thread and self._delivery_thread.is_alive() and cur is not self._delivery_thread:
            return False
        lease = self._current_lease
        if lease is not None:
            if lease.cleanup_confirmed is not True and not lease.reaped:
                return False
            if lease.launch_thread and lease.launch_thread.is_alive() and cur is not lease.launch_thread:
                return False
            if lease.io_thread and lease.io_thread.is_alive() and cur is not lease.io_thread:
                return False
        if self._stop_tx is not None and self._stop_tx.phase != "completed":
            return False
        return True

    @property
    def is_delivery_drained_and_settled(self) -> bool:
        """Thread-safe query whether delivery is drained and all owned activity settled."""
        with self._cond:
            return self._is_delivery_drained_and_settled_locked()

    def _maybe_transition_closed_locked(self) -> bool:
        """Atomically transition _internal_state to 'closed' only when fully drained and settled."""
        if self._internal_state in {"unavailable", "closed"}:
            return False
        if self._is_delivery_drained_and_settled_locked():
            self._internal_state = "closed"
            self._cond.notify_all()
            return True
        return False


    def _lifecycle_owner_loop(self) -> None:
        try:
            while True:
                tx_to_clean: StopTransaction | None = None

                with self._cond:
                    if self._shutdown_event.is_set():
                        if self._current_lease is not None and (
                            self._current_lease.cleanup_phase == "none"
                            and not self._current_lease.reaped
                        ):
                            if self._stop_tx is None:
                                self._reserve_stop_locked(self._current_lease, self._active_op, cause="shutdown")
                            if self._stop_tx is not None and self._stop_tx.phase == "reserved":
                                tx_to_clean = self._stop_tx
                        else:
                            if self._stop_tx is not None and self._stop_tx.phase == "reserved":
                                tx_to_clean = self._stop_tx
                            elif (
                                (self._stop_tx is None or self._stop_tx.phase == "completed")
                                and (
                                    self._current_lease is None
                                    or self._current_lease.cleanup_phase in {"confirmed", "unconfirmed"}
                                    or self._current_lease.reaped
                                )
                            ):
                                self._settle_and_retire_active_op_locked()
                                self._delivery_closed = True
                                self._maybe_transition_closed_locked()
                                self._cond.notify_all()
                                break

                    if tx_to_clean is None:
                        if self._stop_tx is not None and self._stop_tx.phase == "reserved":
                            tx_to_clean = self._stop_tx
                        elif self._active_op is not None:
                            now = time.monotonic()
                            if now >= self._active_op.deadline:
                                self.logger.warning(
                                    "Operation req=%s exceeded deadline (%.2f > %.2f); reserving timeout stop",
                                    self._active_op.request_id,
                                    now,
                                    self._active_op.deadline,
                                )
                                if self._current_lease is not None and (
                                    self._current_lease.cleanup_phase == "none"
                                    and not self._current_lease.reaped
                                ):
                                    if self._stop_tx is None:
                                        reserved = self._reserve_stop_locked(
                                            self._current_lease, self._active_op, cause="timeout"
                                        )
                                        if reserved is not None and reserved.phase == "reserved":
                                            tx_to_clean = reserved
                                else:
                                    self._settle_and_retire_active_op_locked(cause="timeout")
                            else:
                                wait_time = max(0.01, min(0.2, self._active_op.deadline - now))
                                self._cond.wait(timeout=wait_time)
                                continue
                        else:
                            if self._shutdown_event.is_set() and (
                                self._current_lease is None
                                or (self._stop_tx is not None and self._stop_tx.phase == "completed")
                                or (
                                    self._current_lease is not None
                                    and self._current_lease.cleanup_phase in {"confirmed", "unconfirmed"}
                                )
                            ):
                                self._settle_and_retire_active_op_locked()
                                self._delivery_closed = True
                                self._maybe_transition_closed_locked()
                                self._cond.notify_all()
                                break
                            self._cond.wait(timeout=0.2)
                            continue

                if tx_to_clean is not None:
                    self._perform_cleanup(tx_to_clean)
        finally:
            with self._cond:
                self._settle_and_retire_active_op_locked()
                if self._shutdown_event.is_set():
                    self._delivery_closed = True
                    self._maybe_transition_closed_locked()
                self._cond.notify_all()

    def _reserve_stop_locked(
        self,
        lease: WorkerHandle | None,
        op: OperationRecord | None,
        cause: str,
    ) -> StopTransaction | None:
        if getattr(self, "_stop_tx", None) is not None:
            if self._stop_tx.phase == "completed":
                self._settle_and_retire_active_op_locked(
                    target_op=op,
                    cause=self._stop_tx.first_cause,
                    confirmed=self._stop_tx.confirmed,
                )
                self._cond.notify_all()
                return None

            if op is not None and op.stop_cause is None:
                op.stop_cause = self._stop_tx.first_cause
            if self._stop_tx.phase == "reserved" and self._stop_tx.operation is None and op is not None:
                self._stop_tx.operation = op
            return self._stop_tx

        if lease is None:
            self._settle_and_retire_active_op_locked(
                target_op=op,
                cause=cause,
                confirmed=True,
            )
            if self._internal_state not in {"unavailable", "closed"}:
                self._internal_state = "needsRecovery"
            self._cond.notify_all()
            return None

        if lease.cleanup_phase in {"confirmed", "unconfirmed"} or lease.reaped:
            self._settle_and_retire_active_op_locked(
                target_op=op,
                cause=cause,
                confirmed=lease.cleanup_confirmed,
            )
            if lease.cleanup_confirmed is False:
                self._internal_state = "unavailable"
            elif self._internal_state not in {"unavailable", "closed"}:
                self._internal_state = "needsRecovery"
            self._cond.notify_all()
            return None

        self.logger.info("Reserving stop lease gen=%d pgid=%s cause=%s", lease.generation, lease.pgid, cause)
        if self._internal_state not in {"unavailable", "closed"}:
            self._internal_state = "stopping"
        if op is not None:
            op.phase = "stopping"
            if op.stop_cause is None:
                op.stop_cause = cause

        self._stop_tx = StopTransaction(lease=lease, first_cause=cause, operation=op, phase="reserved")
        self._cond.notify_all()
        return self._stop_tx
    def _perform_cleanup(self, stop_tx: StopTransaction) -> None:
        lease = stop_tx.lease
        cause = stop_tx.first_cause
        op = stop_tx.operation
        pgid = lease.pgid
        proc = lease.proc

        with self._cond:
            if (
                stop_tx.phase != "reserved"
                or lease.cleanup_phase != "none"
                or lease.reaped
                or stop_tx is not self._stop_tx
                or (self._current_lease is not None and lease is not self._current_lease)
            ):
                return
            stop_tx.phase = "running"
            lease.cleanup_phase = "term_grace"
        direct_child_reaped = False
        confirmed = False
        try:
            if proc is None or pgid is None:
                direct_child_reaped = True
                confirmed = True
                return

            self.logger.info("Starting cleanup for lease gen=%d pgid=%d cause=%s", lease.generation, pgid, cause)

            # 1. Send TERM to child's process group
            try:
                os.killpg(pgid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            except OSError as exc:
                self.logger.debug("killpg SIGTERM error: %s", exc)

            # 2. Absolute grace_end = TERM + 5s. Shutdown must NOT shorten it.
            term_time = time.monotonic()
            grace_end = term_time + 5.0
            while True:
                remaining = grace_end - time.monotonic()
                if remaining <= 0:
                    break
                time.sleep(min(0.05, remaining))

            with self._cond:
                lease.cleanup_phase = "kill_sent"

            # 3. Send final group KILL while leader is still unreaped
            try:
                os.killpg(pgid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except OSError as exc:
                self.logger.debug("killpg SIGKILL error: %s", exc)
            kill_time = time.monotonic()

            # 4. Close/shutdown worker IPC without losing retained I/O ownership
            try:
                lease.close_ipc()
            except Exception as exc:
                self.logger.debug("lease.close_ipc error: %s", exc)

            with self._cond:
                lease.cleanup_phase = "reap_wait"

            # 5. Reap direct child and require group disappearance until reap_end = final-signal + 30s
            reap_end = kill_time + 30.0
            direct_child_reaped = False

            while time.monotonic() < reap_end:
                rem = reap_end - time.monotonic()
                if rem <= 0:
                    break
                try:
                    if hasattr(proc, "wait"):
                        proc.wait(timeout=min(0.1, max(0.01, rem)))
                        direct_child_reaped = True
                        break
                    else:
                        direct_child_reaped = True
                        break
                except (subprocess.TimeoutExpired, TimeoutError):
                    pass
                except Exception as exc:
                    self.logger.debug("proc.wait exception: %s", exc)
                    break

            if not direct_child_reaped and hasattr(proc, "poll"):
                if proc.poll() is not None:
                    direct_child_reaped = True

            group_disappeared = False
            if direct_child_reaped:
                while time.monotonic() < reap_end:
                    try:
                        os.killpg(pgid, 0)
                    except ProcessLookupError:
                        group_disappeared = True
                        break
                    except OSError as exc:
                        self.logger.debug("killpg(pgid, 0) error: %s", exc)
                    rem = reap_end - time.monotonic()
                    if rem <= 0:
                        break
                    time.sleep(min(0.05, rem))
            confirmed = bool(direct_child_reaped and group_disappeared)
        except Exception as exc:
            self.logger.exception("Unexpected exception during worker cleanup: %s", exc)
            confirmed = False
            stop_tx.error = exc
        finally:
            with self._cond:
                stop_tx.phase = "completed"
                stop_tx.confirmed = confirmed
                lease.cleanup_phase = "confirmed" if confirmed else "unconfirmed"
                lease.cleanup_confirmed = confirmed
                lease.reaped = direct_child_reaped or (proc is None or pgid is None)

                if confirmed:
                    if self._internal_state != "closed":
                        self._internal_state = "needsRecovery"
                else:
                    self._internal_state = "unavailable"

                self._settle_and_retire_active_op_locked(
                    target_op=op,
                    cause=cause,
                    confirmed=confirmed,
                )
                self.logger.info(
                    "Cleanup completed for gen=%d confirmed=%s state=%s cause=%s",
                    lease.generation,
                    confirmed,
                    self._internal_state,
                    cause,
                )
                self._cond.notify_all()

    def _commit_op_terminal_locked(self, op: OperationRecord, cause: str, cleanup_confirmed: bool) -> None:
        if op.terminal_committed:
            return
        op.terminal_committed = True
        op.cleanup_confirmed = cleanup_confirmed

        if cause == "owner_disconnect":
            return

        if not cleanup_confirmed:
            code = "backend_unavailable"
            msg = "Backend unavailable: cleanup could not be confirmed"
        elif cause == "timeout":
            code = "timeout"
            msg = "Operation timed out"
        elif cause == "cancelled":
            code = "cancelled"
            msg = "Operation cancelled"
        elif cause == "preflight_failed":
            code = "preflight_failed"
            msg = "Preflight failed: could not determine audio duration"
        else:
            code = "backend_unavailable"
            msg = f"Backend stopped ({cause})"

        err_payload = {
            "type": "error",
            "id": op.request_id,
            "error": msg,
            "code": code,
            "workerGeneration": op.worker_generation,
            "cleanupConfirmed": cleanup_confirmed,
        }
        op.terminal_disposition = err_payload
        self._enqueue_delivery(op.client_send, err_payload)

    def _stop_worker(
        self,
        cause: str,
        target_generation: int | None = None,
        target_worker: WorkerHandle | None = None,
    ) -> bool:
        """Explicit stop request; reserves stop and waits for completion."""
        with self._cond:
            if target_generation is not None and self._current_lease is not None:
                if self._current_lease.generation != target_generation:
                    return True
            if target_worker is not None and self._current_lease is not None:
                if self._current_lease is not target_worker:
                    return True

            tx = self._reserve_stop_locked(self._current_lease, self._active_op, cause)
            if tx is None:
                if self._stop_tx is not None and self._stop_tx.phase == "completed":
                    return self._stop_tx.confirmed is True
                return True

            if tx.phase == "completed":
                return tx.confirmed is True

            lifecycle_alive = (
                self._lifecycle_thread is not None
                and self._lifecycle_thread.is_alive()
            )
            if not lifecycle_alive:
                # Dead or missing lifecycle owner: no caller cleanup fallback.
                # Cannot make cleanup progress. Return false and retain custody.
                return False

        with self._cond:
            while tx.phase != "completed":
                self._cond.wait(timeout=0.1)
            return tx.confirmed is True
    # Worker I/O Loop

    def _worker_io_loop(self, lease: WorkerHandle) -> None:
        sock = lease.ipc_sock
        if sock is None:
            return

        try:
            sock.setblocking(False)
        except OSError:
            pass

        sel = selectors.DefaultSelector()
        try:
            sel.register(sock, selectors.EVENT_READ)
        except Exception as exc:
            self.logger.debug("Failed registering socket with selector: %s", exc)
            return

        read_buf = b""
        write_buf = b""

        try:
            while not lease._closed and lease.cleanup_phase == "none":
                has_outgoing = bool(write_buf) or not lease.outbox.empty()
                desired_mask = selectors.EVENT_READ | (selectors.EVENT_WRITE if has_outgoing else 0)

                key = sel.get_key(sock)
                if key.events != desired_mask:
                    sel.modify(sock, desired_mask)

                events = sel.select(timeout=0.05)
                for key, mask in events:
                    if mask & selectors.EVENT_READ:
                        try:
                            chunk = sock.recv(65536)
                        except (BlockingIOError, InterruptedError):
                            chunk = None
                        except OSError:
                            chunk = b""

                        if chunk == b"":
                            lease._closed = True
                            break
                        elif chunk:
                            read_buf += chunk
                            while b"\n" in read_buf:
                                line, read_buf = read_buf.split(b"\n", 1)
                                text = line.decode("utf-8", errors="replace").strip()
                                if text:
                                    self._handle_worker_raw_line(lease, text)

                    if mask & selectors.EVENT_WRITE:
                        if not write_buf and not lease.outbox.empty():
                            try:
                                token, msg = lease.outbox.get_nowait()
                                if token and self._is_token_revoked(token):
                                    continue
                                write_buf = (json.dumps(msg, ensure_ascii=False) + "\n").encode("utf-8")
                            except queue.Empty:
                                pass
                        if write_buf:
                            try:
                                sent = sock.send(write_buf)
                                write_buf = write_buf[sent:]
                            except (BlockingIOError, InterruptedError):
                                pass
                            except OSError:
                                lease._closed = True
                                break
        except Exception as exc:
            self.logger.debug("Worker I/O exception gen=%d: %s", lease.generation, exc)
        finally:
            try:
                sel.close()
            except Exception:
                pass

            with self._cond:
                if (
                    self._current_lease is lease
                    and self._worker_generation == lease.generation
                    and lease.cleanup_phase == "none"
                    and not lease.reaped
                    and self._stop_tx is None
                    and not self._shutdown_event.is_set()
                    and self._internal_state not in {"unavailable", "closed"}
                ):
                    self.logger.warning("Worker IPC channel closed for generation=%d; reserving stop", lease.generation)
                    self._reserve_stop_locked(lease, self._active_op, cause="channel_failure")

    def _is_token_revoked(self, token: str) -> bool:
        with self._cond:
            if self._active_op is None:
                return True
            if str(self._active_op.serial) != token:
                return True
            return self._active_op.phase == "stopping" or self._active_op.stop_cause is not None

    def _handle_worker_raw_line(self, lease: WorkerHandle, raw: str) -> None:
        try:
            data = json.loads(raw)
        except json.JSONDecodeError:
            return

        msg_type = data.get("type")

        # Worker Handshake
        if msg_type == "ready" and data.get("status") == "ready":
            with self._cond:
                if self._current_lease is lease:
                    lease.handshake_received = True
                    if self._internal_state == "starting":
                        self._internal_state = "idle"
                    self._cond.notify_all()
            return

        if msg_type == "progress":
            if "runtime" in data and isinstance(data["runtime"], dict):
                with self._cond:
                    self._last_runtime_snapshot = data["runtime"]
            with self._cond:
                if self._active_op and self._active_op.worker_generation == lease.generation:
                    ext_id = self._active_op.request_id
                    client_send = self._active_op.client_send
                    fwd_data = dict(data)
                    fwd_data["id"] = ext_id
                    self._enqueue_delivery(client_send, fwd_data)
            return

        if msg_type in {"response", "error"}:
            msg_id = str(data.get("id", ""))
            with self._cond:
                if self._current_lease is not lease:
                    return
                if self._active_op is None:
                    return
                if self._active_op.wire_id != msg_id and self._active_op.request_id != msg_id:
                    return

                op = self._active_op
                now = time.monotonic()

                # Preflight response handling
                if op.phase == "admitted_preflight":
                    if now > op.deadline:
                        self._reserve_stop_locked(lease, op, cause="timeout")
                        return

                    if msg_type == "error":
                        self._commit_op_terminal_locked(op, "preflight_failed", cleanup_confirmed=True)
                        self._active_op = None
                        self._internal_state = "idle"
                        self._cond.notify_all()
                        return

                    # Preflight success -> parse duration
                    res = data.get("result", {})
                    dur = res.get("duration") if isinstance(res, dict) else None
                    if dur is None or not isinstance(dur, (int, float)) or not math.isfinite(dur) or dur <= 0:
                        self._commit_op_terminal_locked(op, "preflight_failed", cleanup_confirmed=True)
                        self._active_op = None
                        self._internal_state = "idle"
                        self._cond.notify_all()
                        return

                    total_seconds, d_val, q_val, n, s_val, o_val = calculate_deadline(op.params, dur)
                    if self.test_deadline_seconds is not None:
                        total_seconds = float(self.test_deadline_seconds)

                    op.deadline = op.admission_time + total_seconds
                    op.deadline_seconds = total_seconds
                    op.phase = "executing"
                    exec_wire_id = f"sep-{op.serial}-{uuid.uuid4().hex[:8]}"
                    op.wire_id = exec_wire_id
                    self._internal_state = "executing"
                    self._cond.notify_all()

                    # Progress event for budget
                    self._enqueue_delivery(
                        op.client_send,
                        {
                            "type": "progress",
                            "id": op.request_id,
                            "stage": "preflight",
                            "message": f"Execution budget: {int(total_seconds)}s",
                            "progress": 0.0,
                            "executionBudgetSeconds": total_seconds,
                        },
                    )

                    # Forward separation command to worker
                    lease.enqueue_command(
                        str(op.serial),
                        {"id": exec_wire_id, "method": "separate", "params": op.params},
                    )
                    return

                # Normal RPC or separation execution terminal handling
                if now > op.deadline:
                    self._reserve_stop_locked(lease, op, cause="timeout")
                    return

                if msg_type == "error":
                    if op.method == "separate":
                        self._reserve_stop_locked(lease, op, cause="worker_error")
                    else:
                        resp_data = dict(data)
                        resp_data["id"] = op.request_id
                        self._enqueue_delivery(op.client_send, resp_data)
                        self._active_op = None
                        self._internal_state = "idle"
                        self._cond.notify_all()
                    return

                # Successful response on time
                resp_data = dict(data)
                resp_data["id"] = op.request_id
                self._enqueue_delivery(op.client_send, resp_data)
                op.terminal_committed = True
                self._active_op = None
                self._internal_state = "idle"
                self._cond.notify_all()

    # Worker Spawning

    def spawn_worker(self) -> WorkerHandle:
        with self._cond:
            if self._shutdown_event.is_set():
                raise RuntimeError("Cannot spawn worker: supervisor has shut down")
            if self._internal_state in {"unavailable", "closed"}:
                raise RuntimeError("Cannot spawn worker: cleanup is unconfirmed or supervisor is closed")
            if self._internal_state in {"starting", "admitted_preflight", "executing", "stopping"}:
                raise RuntimeError("Cannot spawn worker: previous worker is still active or stopping")
            if self._current_lease is not None and self._current_lease.cleanup_confirmed is not True:
                raise RuntimeError("Cannot spawn worker: previous worker is still active")

            self._stop_tx = None
            self._worker_generation += 1
            gen = self._worker_generation
            lease = WorkerHandle(generation=gen)
            lease.launch_reserved = True
            self._current_lease = lease
            self._internal_state = "starting"
            self._cond.notify_all()

        parent_sock: socket.socket | None = None
        child_sock: socket.socket | None = None
        proc: subprocess.Popen | None = None

        try:
            parent_sock, child_sock = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
            child_sock.set_inheritable(True)

            with self._cond:
                lease.parent_sock = parent_sock
                lease.child_sock = child_sock
                lease.ipc_sock = parent_sock

                if self._shutdown_event.is_set() or self._stop_tx is not None:
                    parent_sock.close()
                    child_sock.close()
                    raise RuntimeError("Supervisor shut down while creating worker sockets")

            env = dict(os.environ)
            env["KIRTAN_BACKEND_ROLE"] = "worker"
            env["PYTHONUNBUFFERED"] = "1"

            cmd = [
                sys.executable,
                "-m",
                "kirtan_backend.server",
                "--worker-ipc-fd",
                str(child_sock.fileno()),
                "--model-dir",
                self.model_dir,
                "--log-file",
                self.log_file,
            ]
            self.logger.info("Spawning inference worker generation=%d", gen)
            proc = subprocess.Popen(
                cmd,
                start_new_session=True,
                pass_fds=[child_sock.fileno()],
                close_fds=True,
                env=env,
            )
            child_sock.close()
            child_sock = None

            with self._cond:
                lease.proc = proc
                lease.pid = proc.pid
                lease.pgid = proc.pid
                lease.launch_completed = True

                io_thread = threading.Thread(
                    target=self._worker_io_loop,
                    args=(lease,),
                    daemon=True,
                    name=f"worker-io-gen{gen}",
                )
                lease.io_thread = io_thread
                io_thread.start()

                if self._shutdown_event.is_set() or self._stop_tx is not None:
                    self._reserve_stop_locked(lease, self._active_op, cause="shutdown")
                    raise RuntimeError("Supervisor shut down during worker launch")

            # Wait for child handshake
            handshake_deadline = time.monotonic() + 30.0
            with self._cond:
                while not lease.handshake_received and time.monotonic() < handshake_deadline:
                    if self._shutdown_event.is_set() or self._stop_tx is not None:
                        break
                    self._cond.wait(timeout=0.1)

                if self._shutdown_event.is_set() or self._stop_tx is not None:
                    self._reserve_stop_locked(lease, self._active_op, cause="shutdown")
                    raise RuntimeError("Supervisor shut down during worker launch")

                if lease.handshake_received:
                    self._internal_state = "idle"
                    self._cond.notify_all()
            return lease
        except Exception as exc:
            if child_sock is not None:
                try:
                    child_sock.close()
                except Exception:
                    pass
            if parent_sock is not None and proc is None:
                try:
                    parent_sock.close()
                except Exception:
                    pass
            if proc is not None:
                with self._cond:
                    self._reserve_stop_locked(lease, None, cause="launch_failure")
            else:
                with self._cond:
                    lease.launch_error = exc
                    if self._current_lease is lease:
                        self._current_lease = None
                    if self._internal_state == "starting":
                        self._internal_state = "needsRecovery"
                    self._cond.notify_all()
            raise

    # Client Disconnect

    def on_client_disconnect(self, conn_id: str) -> None:
        with self._cond:
            if self._active_op is not None and self._active_op.connection_id == conn_id:
                self.logger.info("Owner disconnect detected for conn=%s req=%s", conn_id, self._active_op.request_id)
                self._reserve_stop_locked(self._current_lease, self._active_op, cause="owner_disconnect")

    # Request Dispatch

    def handle_request(
        self,
        conn_id: str,
        request: BackendRequest,
        client_send: Callable[[dict], None],
    ) -> tuple[dict | None, bool]:
        """Handle incoming request. Returns (direct_response, is_async)."""
        method = request.method

        if method == "ping":
            with self._cond:
                gen = self.worker_generation
                st = self.state
                snap = dict(self._last_runtime_snapshot)
            res = {
                "status": "ok",
                "backend": "mlx-audio-separator",
                "lifecycleVersion": self.lifecycle_version,
                "serverInstanceID": self.server_instance_id,
                "workerGeneration": gen,
                "workerState": st,
            }
            if snap:
                res["runtime"] = snap
            return response(request.id, res), False

        if method == "list_presets":
            return response(request.id, {"presets": preset_list()}), False

        if method == "cancel":
            target_id = str(request.params.get("targetRequestID") or request.params.get("id") or "")
            with self._cond:
                if self._active_op is not None:
                    if self._active_op.connection_id != conn_id:
                        return (
                            error_response(
                                request.id,
                                "Cannot cancel operation owned by another client",
                                code="not_owner",
                                worker_generation=self.worker_generation,
                                cleanup_confirmed=True,
                            ),
                            False,
                        )
                    if target_id and target_id != self._active_op.request_id:
                        return (
                            error_response(
                                request.id,
                                f"Target request ID mismatch: active={self._active_op.request_id}",
                                code="invalid_target",
                                worker_generation=self.worker_generation,
                                cleanup_confirmed=True,
                            ),
                            False,
                        )
                    target_active_id = self._active_op.request_id
                    self._reserve_stop_locked(self._current_lease, self._active_op, cause="cancelled")
                    return (
                        response(
                            request.id,
                            {"status": "cancelling", "targetRequestID": target_active_id},
                        ),
                        False,
                    )
                else:
                    return (
                        response(
                            request.id,
                            {"status": "no_job", "message": "No active job to cancel"},
                        ),
                        False,
                    )

        if method == "recover_worker":
            with self._cond:
                if self._shutdown_event.is_set():
                    return (
                        error_response(
                            request.id,
                            "Supervisor has shut down",
                            code="backend_unavailable",
                            worker_generation=self.worker_generation,
                            cleanup_confirmed=False,
                        ),
                        False,
                    )
                if self._internal_state in {"starting", "admitted_preflight", "executing", "stopping"}:
                    return (
                        error_response(
                            request.id,
                            "Backend is busy; cannot recover worker",
                            code="busy",
                            worker_generation=self.worker_generation,
                            cleanup_confirmed=False,
                        ),
                        False,
                    )
                if self._internal_state in {"unavailable", "closed"}:
                    return (
                        error_response(
                            request.id,
                            "Backend cleanup unconfirmed or supervisor closed; cannot recover worker",
                            code="backend_unavailable",
                            worker_generation=self.worker_generation,
                            cleanup_confirmed=False,
                        ),
                        False,
                    )

            worker = self.spawn_worker()
            return (
                response(
                    request.id,
                    {
                        "status": "ok",
                        "workerGeneration": worker.generation,
                        "workerState": "idle",
                    },
                ),
                False,
            )

        if method == "separate":
            admission_time = time.monotonic()
            with self._cond:
                if self._shutdown_event.is_set():
                    return (
                        error_response(
                            request.id,
                            "Supervisor has shut down",
                            code="backend_unavailable",
                            worker_generation=self.worker_generation,
                            cleanup_confirmed=False,
                        ),
                        False,
                    )
                if self._active_op is not None or self._internal_state in {
                    "starting",
                    "admitted_preflight",
                    "executing",
                    "stopping",
                } or (self._stop_tx is not None and self._stop_tx.phase != "completed"):
                    return (
                        error_response(
                            request.id,
                            "Backend is busy with another job",
                            code="busy",
                            worker_generation=self.worker_generation,
                            cleanup_confirmed=False,
                        ),
                        False,
                    )
                if self._internal_state == "needsRecovery" or (self._current_lease is not None and self._current_lease.cleanup_confirmed is True):
                    return (
                        error_response(
                            request.id,
                            "Backend requires explicit worker recovery before new jobs can be admitted",
                            code="needs_recovery",
                            worker_generation=self.worker_generation,
                            cleanup_confirmed=True,
                        ),
                        False,
                    )
                if self._internal_state in {"unavailable", "closed"} or (self._current_lease is not None and self._current_lease.cleanup_confirmed is False):
                    return (
                        error_response(
                            request.id,
                            "Backend is unavailable: cleanup unconfirmed",
                            code="backend_unavailable",
                            worker_generation=self.worker_generation,
                            cleanup_confirmed=False,
                        ),
                        False,
                    )
                if self._internal_state != "idle" or self._current_lease is None or self._current_lease.cleanup_phase != "none":
                    return (
                        error_response(
                            request.id,
                            "Backend is not ready for separation",
                            code="backend_unavailable",
                            worker_generation=self.worker_generation,
                            cleanup_confirmed=False,
                        ),
                        False,
                    )

                input_path = request.params.get("inputPath") or request.params.get("input_path")
                if not input_path:
                    return error_response(request.id, "Missing required parameter: inputPath"), False

                # Reserve preflight operation
                self._operation_serial += 1
                serial = self._operation_serial
                lease = self._current_lease
                gen = lease.generation
                preflight_wire_id = f"pf-{serial}-{uuid.uuid4().hex[:8]}"
                preflight_deadline = admission_time + 300.0

                op = ActiveJob(
                    connection_id=conn_id,
                    request_id=request.id,
                    worker_generation=gen,
                    admission_time=admission_time,
                    deadline=preflight_deadline,
                    deadline_seconds=300.0,
                    client_send=client_send,
                    serial=serial,
                    wire_id=preflight_wire_id,
                    method="separate",
                    phase="admitted_preflight",
                    params=request.params,
                )
                self._active_op = op
                self._internal_state = "admitted_preflight"
                self._cond.notify_all()

            # Enqueue private worker preflight operation outside lock
            lease.enqueue_command(
                str(serial),
                {
                    "id": preflight_wire_id,
                    "method": "_preflight",
                    "params": {"inputPath": str(input_path), "timeout": 60.0},
                },
            )
            return None, True

        if method not in self.KNOWN_ENGINE_METHODS:
            return error_response(request.id, f"Unknown method: {method}"), False

        # Maintenance methods
        admission_time = time.monotonic()
        with self._cond:
            if self._shutdown_event.is_set():
                return (
                    error_response(
                        request.id,
                        "Supervisor has shut down",
                        code="backend_unavailable",
                        worker_generation=self.worker_generation,
                        cleanup_confirmed=False,
                    ),
                    False,
                )
            if self._active_op is not None or self._internal_state in {
                "starting",
                "admitted_preflight",
                "executing",
                "stopping",
            } or (self._stop_tx is not None and self._stop_tx.phase != "completed"):
                return (
                    error_response(
                        request.id,
                        "Backend is busy with an active job",
                        code="busy",
                        worker_generation=self.worker_generation,
                        cleanup_confirmed=False,
                    ),
                    False,
                )
            if self._internal_state == "needsRecovery" or (self._current_lease is not None and self._current_lease.cleanup_confirmed is True):
                return (
                    error_response(
                        request.id,
                        "Backend requires explicit worker recovery before new requests",
                        code="needs_recovery",
                        worker_generation=self.worker_generation,
                        cleanup_confirmed=True,
                    ),
                    False,
                )
            if self._internal_state in {"unavailable", "closed"} or (self._current_lease is not None and self._current_lease.cleanup_confirmed is False):
                return (
                    error_response(
                        request.id,
                        "Backend is unavailable: cleanup unconfirmed",
                        code="backend_unavailable",
                        worker_generation=self.worker_generation,
                        cleanup_confirmed=False,
                    ),
                    False,
                )
            if self._internal_state != "idle" or self._current_lease is None or self._current_lease.cleanup_phase != "none":
                return (
                    error_response(
                        request.id,
                        "Backend worker not ready",
                        code="backend_unavailable",
                        worker_generation=self.worker_generation,
                        cleanup_confirmed=False,
                    ),
                    False,
                )

            self._operation_serial += 1
            serial = self._operation_serial
            lease = self._current_lease
            gen = lease.generation
            wire_id = f"rpc-{serial}-{uuid.uuid4().hex[:8]}"

            op = ActiveJob(
                connection_id=conn_id,
                request_id=request.id,
                worker_generation=gen,
                admission_time=admission_time,
                deadline=admission_time + 30.0,
                deadline_seconds=30.0,
                client_send=client_send,
                serial=serial,
                wire_id=wire_id,
                method=method,
                phase="executing",
                params=request.params,
            )
            self._active_op = op
            self._cond.notify_all()

        lease.enqueue_command(
            str(serial),
            {"id": wire_id, "method": method, "params": request.params},
        )
        return None, True

    # Shutdown

    def shutdown(self, timeout: float = 40.0) -> bool:
        """Caller-bounded shutdown honoring ONE monotonic caller budget."""
        caller_end = time.monotonic() + max(0.0, float(timeout))
        cur = threading.current_thread()

        def remaining() -> float:
            return max(0.0, caller_end - time.monotonic())

        # Disallow self-call from owned threads
        if cur is self._lifecycle_thread or cur is self._delivery_thread:
            return False

        if remaining() <= 0:
            return False

        if not self._cond.acquire(timeout=remaining()):
            return False

        lease: WorkerHandle | None = None
        try:
            self._shutdown_event.set()

            lease = self._current_lease
            # Disallow self-call from lease threads
            if lease is not None and (cur is lease.launch_thread or cur is lease.io_thread):
                return False

            if lease is not None:
                if lease.cleanup_phase == "none" and not lease.reaped:
                    if self._stop_tx is None or self._stop_tx.phase == "reserved":
                        self._reserve_stop_locked(lease, self._active_op, cause="shutdown")

            self._cond.notify_all()

            while True:
                rem = remaining()
                if lease is None:
                    break
                if self._stop_tx is not None and self._stop_tx.phase == "completed":
                    break
                if lease.cleanup_phase in {"confirmed", "unconfirmed"}:
                    break
                lifecycle_alive = (
                    self._lifecycle_thread is not None
                    and self._lifecycle_thread.is_alive()
                )
                if not lifecycle_alive:
                    if rem > 0:
                        self._cond.wait(timeout=min(0.05, rem))
                    if remaining() <= 0 or not (
                        (self._stop_tx is not None and self._stop_tx.phase == "completed")
                        or lease.cleanup_phase in {"confirmed", "unconfirmed"}
                    ):
                        return False
                    break
                if rem <= 0:
                    return False
                self._cond.wait(timeout=min(0.05, rem))

            if lease is not None and self._stop_tx is not None and self._stop_tx.phase == "completed":
                if self._stop_tx.confirmed is not True:
                    return False
            elif lease is not None and lease.cleanup_confirmed is False:
                return False
        finally:
            self._cond.release()

        # 1. Join launch thread if any
        if lease and lease.launch_thread:
            rem = remaining()
            if rem <= 0 and lease.launch_thread.is_alive():
                return False
            lease.launch_thread.join(timeout=rem)
            if lease.launch_thread.is_alive():
                return False

        # 2. Join I/O thread if any
        if lease and lease.io_thread:
            rem = remaining()
            if rem <= 0 and lease.io_thread.is_alive():
                return False
            lease.io_thread.join(timeout=rem)
            if lease.io_thread.is_alive():
                return False

        # 3. Join lifecycle thread (enqueues terminal messages)
        if self._lifecycle_thread:
            rem = remaining()
            if rem <= 0 and self._lifecycle_thread.is_alive():
                return False
            self._lifecycle_thread.join(timeout=rem)
            if self._lifecycle_thread.is_alive():
                return False

        # If lifecycle thread is dead or finished, commit delivery closure under lock
        with self._cond:
            self._settle_and_retire_active_op_locked()
            self._delivery_closed = True
            self._cond.notify_all()

        # 4. Join delivery thread (drains enqueued messages)
        if self._delivery_thread:
            rem = remaining()
            if rem <= 0 and self._delivery_thread.is_alive():
                return False
            self._delivery_thread.join(timeout=rem)
            if self._delivery_thread.is_alive():
                return False

        # Verify accepted terminal work was drained and completed
        if hasattr(self, "_delivery_queue") and self._delivery_queue is not None:
            if not self._delivery_queue.empty() or self._delivery_queue.unfinished_tasks > 0:
                return False
        if getattr(self, "_terminal_delivery_failed", False):
            return False

        # Budget check before final Condition acquisition
        rem = remaining()
        if rem <= 0:
            return False

        if not self._cond.acquire(timeout=rem):
            return False

        try:
            if getattr(self, "_active_op", None) is not None:
                return False

            if lease is not None and lease.launch_reserved and not lease.launch_completed and lease.launch_error is None:
                return False

            confirmed = (
                (lease is None or lease.cleanup_confirmed is True)
                and self._internal_state != "unavailable"
            )
            if not confirmed:
                return False

            self._internal_state = "closed"
            self._cond.notify_all()
        finally:
            self._cond.release()

        # Final liveness verification
        if self._lifecycle_thread and self._lifecycle_thread.is_alive():
            return False
        if self._delivery_thread and self._delivery_thread.is_alive():
            return False
        if lease and lease.launch_thread and lease.launch_thread.is_alive():
            return False
        if lease and lease.io_thread and lease.io_thread.is_alive():
            return False

        return True
    def ready_payload(self, host: str | None = None, port: int | None = None) -> dict:
        with self._cond:
            gen = self.worker_generation
            st = self.state
        payload = {
            "type": "ready",
            "backend": "mlx-audio-separator",
            "modelDir": self.model_dir,
            "logFile": self.log_file,
            "lifecycleVersion": self.lifecycle_version,
            "serverInstanceID": self.server_instance_id,
            "workerGeneration": gen,
            "workerState": st,
            "pid": os.getpid(),
            "parentPid": self.parent_pid,
        }
        if host and port:
            payload["tcpHost"] = host
            payload["tcpPort"] = port
        return payload
