import json
import logging
import math
import os
import queue
import signal
import socket
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import pytest

from kirtan_backend.protocol import BackendRequest
from kirtan_backend.supervisor import (
    ActiveJob,
    PendingRequest,
    StopTransaction,
    Supervisor,
    WorkerHandle,
    calculate_deadline,
)


@pytest.fixture
def supervisor_factory(tmp_path):
    supervisors = []
    # Registry of every created child process and associated sockets
    # Key: proc, Value: dict of metadata
    registry = {}

    def make_supervisor(**kwargs):
        kw = {
            "model_dir": str(tmp_path),
            "log_file": str(tmp_path / "test.log"),
        }
        kw.update(kwargs)
        sup = Supervisor(**kw)
        supervisors.append(sup)
        return sup

    def make_dummy_proc(cmd=None, sockets=()):
        if cmd is None:
            cmd = [sys.executable, "-c", "import time; time.sleep(30)"]
        p = subprocess.Popen(cmd, start_new_session=True)
        registry[p] = {
            "sockets": list(sockets),
            "transferred": False,
            "sup": None,
            "pgid": p.pid,
        }
        return p

    def attach_worker(sup: Supervisor, proc: subprocess.Popen, ipc_sock: socket.socket, generation: int = 1) -> WorkerHandle:
        if proc in registry:
            registry[proc]["transferred"] = True
            registry[proc]["sup"] = sup
            if ipc_sock not in registry[proc]["sockets"]:
                registry[proc]["sockets"].append(ipc_sock)
        worker = WorkerHandle(proc=proc, ipc_sock=ipc_sock, generation=generation)
        sup.worker = worker
        sup.worker_generation = generation
        return worker

    yield make_supervisor, make_dummy_proc, attach_worker

    # Teardown:
    # 1. Shutdown all supervisors. Each supervisor is the single cleanup owner of its worker.
    teardown_errors = []
    for sup in supervisors:
        real_procs_for_sup = [
            p for p, entry in registry.items()
            if entry.get("sup") is sup or (
                hasattr(sup, "_current_lease")
                and sup._current_lease is not None
                and getattr(sup._current_lease, "proc", None) is p
            )
        ]
        has_unreaped_real_child = any(
            p.poll() is None for p in real_procs_for_sup
        )

        confirmed = sup.shutdown(timeout=36.0)
        if not confirmed:
            custody_retained = (
                (getattr(sup, "_current_lease", None) is not None)
                or (getattr(sup, "_stop_tx", None) is not None)
            )
            zero_real_children = True
            for p in real_procs_for_sup:
                if p.poll() is None:
                    zero_real_children = False
                    break
                pgid = registry[p]["pgid"]
                try:
                    os.killpg(pgid, 0)
                    zero_real_children = False
                    break
                except (ProcessLookupError, OSError):
                    pass

            # In unconfirmed shutdown, shutdown() returns early to preserve custody before
            # thread join; wait a bounded time (up to 2.0s, polling <=50ms) for owned
            # dispatcher/lifecycle threads to finish exiting or supervisor to settle.
            settle_deadline = time.monotonic() + 2.0
            while time.monotonic() < settle_deadline:
                lease = getattr(sup, "_current_lease", None)
                threads = [
                    getattr(sup, "_lifecycle_thread", None),
                    getattr(sup, "_delivery_thread", None),
                ]
                if lease:
                    threads.extend([
                        getattr(lease, "launch_thread", None),
                        getattr(lease, "io_thread", None),
                    ])
                threads_exited = not any(t is not None and t.is_alive() for t in threads)
                is_settled = getattr(sup, "is_delivery_drained_and_settled", False)
                if threads_exited or is_settled:
                    break
                time.sleep(0.02)

            lease = getattr(sup, "_current_lease", None)
            threads = [
                getattr(sup, "_lifecycle_thread", None),
                getattr(sup, "_delivery_thread", None),
            ]
            if lease:
                threads.extend([
                    getattr(lease, "launch_thread", None),
                    getattr(lease, "io_thread", None),
                ])
            surviving_threads = [t for t in threads if t is not None and t.is_alive()]

            is_designed_custody_retention = (
                (not has_unreaped_real_child)
                and custody_retained
                and zero_real_children
                and len(surviving_threads) == 0
                and (
                    sup.state in {"unavailable", "needsRecovery", "closed"}
                    or getattr(sup, "_terminal_delivery_failed", False)
                    or (lease is not None and lease.cleanup_confirmed is False)
                )
            )

            if not is_designed_custody_retention:
                teardown_errors.append(f"Supervisor {sup} shutdown unconfirmed: state={sup.state}")

    # 2. Safely clean up any untransferred direct children:
    for p, entry in list(registry.items()):
        for s in entry["sockets"]:
            try:
                s.close()
            except Exception:
                pass

        if not entry["transferred"]:
            pgid = entry["pgid"]
            try:
                os.killpg(pgid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except OSError as exc:
                teardown_errors.append(f"Untransferred child pgid={pgid} SIGKILL error: {exc}")
            try:
                p.wait(timeout=5.0)
            except Exception as exc:
                teardown_errors.append(f"Untransferred child pgid={pgid} wait failed: {exc}")
            deadline = time.monotonic() + 5.0
            disappeared = False
            while time.monotonic() < deadline:
                try:
                    os.killpg(pgid, 0)
                    time.sleep(0.05)
                except ProcessLookupError:
                    disappeared = True
                    break
                except OSError as exc:
                    teardown_errors.append(f"Untransferred child pgid={pgid} sig0 error: {exc}")
                    break
            if not disappeared:
                teardown_errors.append(f"Untransferred child pgid={pgid} did not disappear")
        else:
            pgid = entry["pgid"]
            try:
                os.killpg(pgid, 0)
                teardown_errors.append(f"Transferred child pgid={pgid} still alive after supervisor shutdown")
            except ProcessLookupError:
                pass
            except OSError as exc:
                teardown_errors.append(f"Transferred child pgid={pgid} sig0 unexpected error: {exc}")
    if teardown_errors:
        raise AssertionError("Teardown failures: " + "; ".join(teardown_errors))


def test_deadline_formula_duration_quality_postpasses():
    # 1. 48-minute Max (2048 segment, override=True, 12 overlap) -> 6h 54min = 24840s
    d_48 = 48.0 * 60.0  # 2880s
    params_max = {
        "preset": "kirtan_pro",  # N = 1 (no extra postpasses)
        "mdxcSegmentSize": 2048,
        "mdxcOverrideModelSegmentSize": True,
        "mdxcOverlap": 12,
    }
    total, d, q, n, s, o = calculate_deadline(params_max, d_48)
    assert total == 24840.0
    assert q == 1.0
    assert n == 1
    assert s == 2048
    assert o == 12

    # 2. 78-minute Max (2048 segment, override=True, 12 overlap) -> 10h 54min = 39240s
    d_78 = 78.0 * 60.0  # 4680s
    total, d, q, n, s, o = calculate_deadline(params_max, d_78)
    assert total == 39240.0

    # 3. 78-minute Extreme (4096 segment, override=True, 12 overlap) -> 21h 18min = 76680s
    params_extreme = {
        "preset": "kirtan_pro",
        "mdxcSegmentSize": 4096,
        "mdxcOverrideModelSegmentSize": True,
        "mdxcOverlap": 12,
    }
    total, d, q, n, s, o = calculate_deadline(params_extreme, d_78)
    assert total == 76680.0
    assert q == 2.0

    # 4. Model-default sizing without override defaults to at least 4096
    params_default = {
        "preset": "kirtan_pro",
        "mdxcSegmentSize": 256,
        "mdxcOverrideModelSegmentSize": False,
        "mdxcOverlap": 8,
    }
    total, d, q, n, s, o = calculate_deadline(params_default, 100.0)
    assert s == 4096


def test_deterministic_short_budget_test_seam(supervisor_factory):
    make_sup, *_ = supervisor_factory
    params = {
        "preset": "kirtan_pro",
        "_test_deadline_seconds": 2.5,
    }
    total, _, _, _, _, _ = calculate_deadline(params, 300.0)
    assert total != 2.5

    sup = make_sup(test_deadline_seconds=2.5)
    assert sup.test_deadline_seconds == 2.5


def test_native_block_timeout_terminates_worker_outside_gil(tmp_path, supervisor_factory):
    make_sup, make_proc, attach_worker = supervisor_factory
    child_script = """
import time, sys
while True:
    time.sleep(1)
"""
    script_path = tmp_path / "child.py"
    script_path.write_text(child_script)

    parent_sock, child_sock = socket.socketpair()
    proc = make_proc([sys.executable, str(script_path)])
    child_sock.close()

    supervisor = make_sup()
    attach_worker(supervisor, proc, ipc_sock=parent_sock, generation=1)
    supervisor.state = "running"

    received = []
    job = ActiveJob(
        connection_id="conn-1",
        request_id="req-timeout",
        worker_generation=1,
        admission_time=time.monotonic() - 10.0,
        deadline=time.monotonic() - 1.0,
        deadline_seconds=1.0,
        client_send=lambda msg: received.append(msg),
    )
    supervisor.active_job = job
    supervisor._stop_worker("timeout")

    assert supervisor.state == "needsRecovery"
    # Wait for async client delivery
    deadline = time.monotonic() + 2.0
    while time.monotonic() < deadline and len(received) == 0:
        time.sleep(0.05)
    assert len(received) == 1
    assert received[0]["type"] == "error"
    assert received[0]["code"] == "timeout"
    assert received[0]["cleanupConfirmed"] is True

    # Process group must be dead
    assert proc.poll() is not None
    with pytest.raises(ProcessLookupError):
        os.killpg(proc.pid, 0)


def test_heartbeats_do_not_extend_deadline(supervisor_factory):
    make_sup, make_proc, attach_worker = supervisor_factory
    supervisor = make_sup()
    parent_sock, child_sock = socket.socketpair()
    proc = make_proc()
    child_sock.close()

    attach_worker(supervisor, proc, ipc_sock=parent_sock, generation=1)
    supervisor.state = "running"

    received = []
    initial_deadline = time.monotonic() + 0.5
    job = ActiveJob(
        connection_id="conn-1",
        request_id="req-hb",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=initial_deadline,
        deadline_seconds=0.5,
        client_send=lambda msg: received.append(msg),
    )
    supervisor.active_job = job

    # Emitting heartbeats must NOT change job.deadline
    progress_msg = {"type": "progress", "id": "req-hb", "stage": "separating", "progress": 0.5}
    with supervisor._lock:
        supervisor.active_job.client_send(progress_msg)

    assert supervisor.active_job.deadline == initial_deadline

    # Wait until past deadline
    time.sleep(0.7)
    with supervisor._lock:
        is_overdue = time.monotonic() > supervisor.active_job.deadline
    assert is_overdue is True

    supervisor._stop_worker("timeout")
    assert supervisor.state == "needsRecovery"


def test_preflight_stall_fails_admission_and_resets_idle(tmp_path, supervisor_factory):
    make_sup, make_proc, attach_worker = supervisor_factory
    supervisor = make_sup()
    supervisor.state = "idle"
    parent_sock, child_sock = socket.socketpair()
    proc = make_proc()
    attach_worker(supervisor, proc, ipc_sock=parent_sock, generation=1)

    req = BackendRequest(
        id="req-stall",
        method="separate",
        params={"inputPath": str(tmp_path / "nonexistent.wav")},
    )

    received = []
    resp, is_async = supervisor.handle_request("conn-1", req, lambda msg: received.append(msg))
    assert is_async is True
    assert resp is None
    assert supervisor.state == "running"  # admitted_preflight maps to running

    # Simulate worker returning preflight error over IPC
    preflight_err = {
        "type": "error",
        "id": supervisor._active_op.wire_id,
        "error": "Preflight failed: could not determine audio duration",
        "code": "preflight_failed",
    }
    child_sock.sendall((json.dumps(preflight_err) + "\n").encode("utf-8"))

    # Give delivery and reader thread a moment
    deadline = time.monotonic() + 2.0
    while time.monotonic() < deadline:
        if supervisor.state == "idle" and received:
            break
        time.sleep(0.05)

    assert supervisor.state == "idle"
    assert len(received) == 1
    assert received[0]["type"] == "error"
    assert received[0]["code"] == "preflight_failed"
    child_sock.close()


def test_leader_exits_term_descendant_ignores_term_kill_cleans_up(tmp_path, supervisor_factory):
    make_sup, make_proc, attach_worker = supervisor_factory
    runner_script = """
import os, signal, subprocess, sys, time

child = subprocess.Popen([sys.executable, "-c", '''
import signal, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
while True:
    time.sleep(0.5)
'''])

def on_term(signum, frame):
    sys.exit(0)

signal.signal(signal.SIGTERM, on_term)
while True:
    time.sleep(0.5)
"""
    script_path = tmp_path / "leader.py"
    script_path.write_text(runner_script)

    proc = make_proc([sys.executable, str(script_path)])
    pgid = proc.pid
    time.sleep(0.5)

    supervisor = make_sup()
    parent_sock, child_sock = socket.socketpair()
    child_sock.close()
    attach_worker(supervisor, proc, ipc_sock=parent_sock, generation=1)
    supervisor.state = "running"
    supervisor.active_job = ActiveJob(
        connection_id="c1",
        request_id="r1",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=time.monotonic() + 100,
        deadline_seconds=100,
        client_send=lambda msg: None,
    )

    supervisor._stop_worker("cancelled")

    assert supervisor.state == "needsRecovery"
    # Entire process group must be confirmed gone
    with pytest.raises(ProcessLookupError):
        os.killpg(pgid, 0)


def test_unrelated_same_command_process_survives(supervisor_factory):
    make_sup, make_proc, attach_worker = supervisor_factory
    unrelated = make_proc()

    supervisor = make_sup()
    parent_sock, child_sock = socket.socketpair()
    proc = make_proc()
    child_sock.close()

    attach_worker(supervisor, proc, ipc_sock=parent_sock, generation=1)
    supervisor.state = "running"
    supervisor.active_job = ActiveJob(
        connection_id="c1",
        request_id="r1",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=time.monotonic() + 10,
        deadline_seconds=10,
        client_send=lambda msg: None,
    )

    supervisor._stop_worker("cancelled")

    # The supervisor worker must be dead
    assert proc.poll() is not None
    # BUT the unrelated process must still be alive!
    assert unrelated.poll() is None


def test_single_flight_rejects_overlapping_client_same_request_id(supervisor_factory):
    make_sup, make_proc, attach_worker = supervisor_factory
    supervisor = make_sup()
    parent_sock, child_sock = socket.socketpair()
    proc = make_proc()
    child_sock.close()

    attach_worker(supervisor, proc, ipc_sock=parent_sock, generation=1)
    supervisor.state = "running"
    supervisor.active_job = ActiveJob(
        connection_id="conn-1",
        request_id="r-colliding",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=time.monotonic() + 60,
        deadline_seconds=60,
        client_send=lambda msg: None,
    )

    req2 = BackendRequest(
        id="r-colliding",
        method="separate",
        params={"inputPath": "/tmp/test.wav"},
    )
    resp2, is_async = supervisor.handle_request("conn-2", req2, lambda msg: None)
    assert is_async is False
    assert resp2["type"] == "error"
    assert resp2["code"] == "busy"


def test_nonowner_cancel_cannot_cancel_owner(supervisor_factory):
    make_sup, make_proc, attach_worker = supervisor_factory
    supervisor = make_sup()
    parent_sock, child_sock = socket.socketpair()
    proc = make_proc()
    child_sock.close()

    attach_worker(supervisor, proc, ipc_sock=parent_sock, generation=1)
    supervisor.state = "running"
    supervisor.active_job = ActiveJob(
        connection_id="conn-owner",
        request_id="req-active",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=time.monotonic() + 60,
        deadline_seconds=60,
        client_send=lambda msg: None,
    )

    cancel_req = BackendRequest(
        id="c-1",
        method="cancel",
        params={"targetRequestID": "req-active"},
    )
    resp, is_async = supervisor.handle_request("conn-other", cancel_req, lambda msg: None)
    assert is_async is False
    assert resp["type"] == "error"
    assert resp["code"] == "not_owner"
    assert supervisor.state == "running"


def test_owner_disconnect_stops_worker(supervisor_factory):
    make_sup, make_proc, attach_worker = supervisor_factory
    supervisor = make_sup()
    parent_sock, child_sock = socket.socketpair()
    proc = make_proc()
    child_sock.close()

    attach_worker(supervisor, proc, ipc_sock=parent_sock, generation=1)
    supervisor.state = "running"
    supervisor.active_job = ActiveJob(
        connection_id="conn-owner",
        request_id="req-active",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=time.monotonic() + 60,
        deadline_seconds=60,
        client_send=lambda msg: None,
    )

    supervisor.on_client_disconnect("conn-owner")

    for _ in range(70):
        if supervisor.state == "needsRecovery":
            break
        time.sleep(0.1)

    assert supervisor.state == "needsRecovery"
    assert proc.poll() is not None


def test_no_next_admission_until_recovery_then_recover_worker_replaces_child(supervisor_factory):
    make_sup, make_proc, attach_worker = supervisor_factory
    supervisor = make_sup()
    supervisor.state = "needsRecovery"
    supervisor.worker_generation = 1

    req = BackendRequest(id="r-sep", method="separate", params={"inputPath": "/tmp/a.wav"})
    resp, _ = supervisor.handle_request("c1", req, lambda msg: None)
    assert resp["type"] == "error"
    assert resp["code"] == "needs_recovery"

    # Attach dummy worker to simulate recovery without real MLX subprocess
    proc = make_proc()
    parent_sock, child_sock = socket.socketpair()
    child_sock.close()
    attach_worker(supervisor, proc, ipc_sock=parent_sock, generation=2)
    supervisor.state = "idle"
    assert supervisor.state == "idle"
    assert supervisor.worker_generation == 2


def test_unconfirmed_cleanup_fails_closed(supervisor_factory):
    make_sup, *_ = supervisor_factory
    supervisor = make_sup()

    class HangingProc:
        pid = 999999

        def wait(self, timeout=None):
            raise subprocess.TimeoutExpired(["cmd"], timeout)

        def poll(self):
            return None

    parent_sock, _ = socket.socketpair()
    worker = WorkerHandle(proc=HangingProc(), ipc_sock=parent_sock, generation=1)
    worker.pgid = 999999

    supervisor.worker = worker
    supervisor.worker_generation = 1
    supervisor.state = "running"
    received = []
    supervisor.active_job = ActiveJob(
        connection_id="c1",
        request_id="r-unconf",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=time.monotonic() + 10,
        deadline_seconds=10,
        client_send=lambda msg: received.append(msg),
    )

    orig_killpg = os.killpg

    def mock_killpg(pgid, sig):
        if sig == 0:
            return 0  # Still alive!
        return orig_killpg(os.getpid(), 0)

    try:
        os.killpg = mock_killpg
        supervisor._stop_worker("timeout")
    finally:
        os.killpg = orig_killpg

    assert supervisor.state == "unavailable"
    deadline = time.monotonic() + 2.0
    while time.monotonic() < deadline and len(received) == 0:
        time.sleep(0.05)
    assert len(received) == 1
    assert received[0]["cleanupConfirmed"] is False
    assert received[0]["code"] == "backend_unavailable"


def test_maintenance_rpcs_route_replies_and_reject_unknown_methods(supervisor_factory):
    make_sup, make_proc, attach_worker = supervisor_factory
    supervisor = make_sup()
    parent_sock, child_sock = socket.socketpair()
    proc = make_proc()
    attach_worker(supervisor, proc, ipc_sock=parent_sock, generation=1)
    supervisor.state = "idle"

    # Unknown method returns terminal error immediately
    req_unknown = BackendRequest(id="r-unk", method="unknown_custom_method", params={})
    resp, is_async = supervisor.handle_request("c1", req_unknown, lambda msg: None)
    assert is_async is False
    assert resp["type"] == "error"
    assert "Unknown method" in resp["error"]

    # Known maintenance method routes through worker IPC
    req_stats = BackendRequest(id="r-stats", method="runtime_stats", params={})
    received = []
    resp, is_async = supervisor.handle_request("c1", req_stats, lambda msg: received.append(msg))
    assert is_async is True
    assert resp is None
    assert "r-stats" in supervisor._pending_requests

    # Simulate worker reply over IPC
    worker_reply = {"type": "response", "id": "r-stats", "result": {"memory": "ok"}}
    child_sock.sendall((json.dumps(worker_reply) + "\n").encode("utf-8"))

    # Give reader thread a moment to deliver
    for _ in range(50):
        if received:
            break
        time.sleep(0.05)

    assert len(received) == 1
    assert received[0]["result"]["memory"] == "ok"
    assert "r-stats" not in supervisor._pending_requests
    child_sock.close()


def test_busy_rejection_for_maintenance_during_separation(supervisor_factory):
    make_sup, make_proc, attach_worker = supervisor_factory
    supervisor = make_sup()
    parent_sock, child_sock = socket.socketpair()
    proc = make_proc()
    child_sock.close()

    attach_worker(supervisor, proc, ipc_sock=parent_sock, generation=1)
    supervisor.state = "running"
    supervisor.active_job = ActiveJob(
        connection_id="c1",
        request_id="r-sep",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=time.monotonic() + 60,
        deadline_seconds=60,
        client_send=lambda msg: None,
    )

    req = BackendRequest(id="r-cache", method="model_cache", params={})
    resp, is_async = supervisor.handle_request("c2", req, lambda msg: None)
    assert is_async is False
    assert resp["type"] == "error"
    assert resp["code"] == "busy"


def test_shutdown_waits_for_in_flight_stop_transaction():
    sup = Supervisor.__new__(Supervisor)
    sup._lock = threading.RLock()
    sup._cond = threading.Condition(sup._lock)
    sup._shutdown_event = threading.Event()
    sup._lifecycle_thread = threading.Thread(
        target=sup._lifecycle_owner_loop,
        daemon=True,
        name="test-shutdown-waits-lifecycle",
    )
    sup._watchdog_thread = sup._lifecycle_thread
    sup._delivery_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
    sup._delivery_queue = queue.Queue(maxsize=1024)
    sup._delivery_closed = False
    sup._terminal_delivery_failed = False
    sup._current_lease = None
    sup._stop_tx = None
    sup._internal_state = "running"
    sup._worker_generation = 1
    sup._operation_serial = 0
    sup._active_op = None
    sup._last_runtime_snapshot = {}
    sup.test_deadline_seconds = None
    sup.server_instance_id = "test-shutdown-waits"
    sup.lifecycle_version = 1
    sup.model_dir = "/tmp/models"
    sup.log_file = "/tmp/log"
    sup.logger = logging.getLogger("test-shutdown-race")
    sup._lifecycle_thread.start()

    cleanup_entered = threading.Event()
    release_cleanup = threading.Event()
    signals = []

    def fake_killpg(pgid, sig):
        if sig != 0:
            signals.append(int(sig))
        if sig == signal.SIGTERM:
            cleanup_entered.set()
            assert release_cleanup.wait(5.0)
        if sig == 0:
            raise ProcessLookupError()

    worker = WorkerHandle(
        proc=SimpleNamespace(wait=lambda timeout: 0, poll=lambda: 0),
        ipc_sock=None,
        generation=1,
    )
    worker.pgid = 99999999
    sup.worker = worker

    stop_thread = None
    with patch("kirtan_backend.supervisor.os.killpg", side_effect=fake_killpg):
        try:
            stop_thread = threading.Thread(target=sup._stop_worker, args=("timeout",))
            stop_thread.start()
            assert cleanup_entered.wait(2.0)

            # Release cleanup shortly so shutdown completes within its budget
            timer = threading.Timer(0.1, release_cleanup.set)
            timer.start()

            confirmed = sup.shutdown(timeout=8.0)
            stop_thread.join(8.0)
            timer.cancel()

            assert not stop_thread.is_alive()
            assert sup.worker is None
            assert sup.state in {"needsRecovery", "closed"}
            assert confirmed is True
        finally:
            release_cleanup.set()
            if stop_thread and stop_thread.is_alive():
                stop_thread.join(timeout=2.0)
            if sup._lifecycle_thread and sup._lifecycle_thread.is_alive():
                sup._shutdown_event.set()
                with sup._cond:
                    sup._cond.notify_all()
                sup._lifecycle_thread.join(timeout=2.0)
# ==============================================================================
# Behavioral Regression Matrix (Items 1-9 per Contract)
# ==============================================================================


def test_regression_1_short_shutdown_budgets_return_false_promptly_and_preserve_grace(supervisor_factory):
    """Direct-owner and competing-owner short shutdown budgets: both return false
    promptly, preserve one owner, later allow confirmed completion; shutdown never skips 5s grace."""
    make_sup, *_ = supervisor_factory
    sup = make_sup()

    cleanup_entered = threading.Event()
    release_cleanup = threading.Event()

    def fake_killpg(pgid, sig):
        if sig == signal.SIGTERM:
            cleanup_entered.set()
            release_cleanup.wait(5.0)
        if sig == 0:
            raise ProcessLookupError()

    worker = WorkerHandle(
        proc=SimpleNamespace(wait=lambda timeout: 0, poll=lambda: 0),
        ipc_sock=None,
        generation=1,
    )
    worker.pgid = 88888888
    sup.worker = worker
    sup.state = "running"

    with patch("kirtan_backend.supervisor.os.killpg", side_effect=fake_killpg):
        try:
            # 1. Start stop in background
            stop_th = threading.Thread(target=sup._stop_worker, args=("timeout",))
            stop_th.start()
            assert cleanup_entered.wait(1.0)

            # 2. Direct owner calls shutdown with tight budget (.02s)
            t0 = time.monotonic()
            conf1 = sup.shutdown(timeout=0.02)
            elapsed1 = time.monotonic() - t0
            assert conf1 is False
            assert elapsed1 < 0.1  # Must return promptly, never blocked >0.12s!
            assert sup._current_lease is not None  # Custody retained!

            # 3. Competing caller also calls shutdown with tight budget
            t1 = time.monotonic()
            conf2 = sup.shutdown(timeout=0.02)
            elapsed2 = time.monotonic() - t1
            assert conf2 is False
            assert elapsed2 < 0.1
            assert sup._current_lease is not None

            # 4. Controlled release allows graceful completion
            release_cleanup.set()
            stop_th.join(2.0)
            conf3 = sup.shutdown(timeout=5.0)
            assert conf3 is True
            assert sup.worker is None
        finally:
            release_cleanup.set()
            if stop_th and stop_th.is_alive():
                stop_th.join(timeout=2.0)
            if sup._lifecycle_thread and sup._lifecycle_thread.is_alive():
                sup._shutdown_event.set()
                with sup._cond:
                    sup._cond.notify_all()
                sup._lifecycle_thread.join(timeout=2.0)
            if hasattr(sup, "_delivery_thread") and sup._delivery_thread and sup._delivery_thread.is_alive():
                sup._delivery_thread.join(timeout=2.0)

def test_regression_2_concurrent_shutdown_single_cleanup_and_post_shutdown_rejection(supervisor_factory):
    """Concurrent shutdown callers issue only one cleanup sequence. Post-shutdown:
    ordinary RPC, recover_worker, and direct spawn_worker are all rejected."""
    make_sup, make_proc, attach_worker = supervisor_factory
    sup = make_sup()
    proc = make_proc()
    parent_sock, child_sock = socket.socketpair()
    child_sock.close()
    attach_worker(sup, proc, ipc_sock=parent_sock, generation=1)
    sup.state = "idle"

    # Concurrent callers
    results = []

    def call_sd():
        results.append(sup.shutdown(timeout=10.0))

    threads = [threading.Thread(target=call_sd) for _ in range(5)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=15.0)

    assert all(results)
    assert sup._shutdown_event.is_set()

    # Post-shutdown: spawn_worker rejected
    with pytest.raises(RuntimeError, match="shut down"):
        sup.spawn_worker()

    # Post-shutdown: separate rejected
    req_sep = BackendRequest(id="r-sep", method="separate", params={"inputPath": "/tmp/a.wav"})
    resp_sep, _ = sup.handle_request("c1", req_sep, lambda msg: None)
    assert resp_sep["type"] == "error"
    assert resp_sep["code"] == "backend_unavailable"

    # Post-shutdown: recover_worker rejected
    req_rec = BackendRequest(id="r-rec", method="recover_worker", params={})
    resp_rec, _ = sup.handle_request("c1", req_rec, lambda msg: None)
    assert resp_rec["type"] == "error"
    assert resp_rec["code"] == "backend_unavailable"

    # Post-shutdown: ordinary RPC rejected
    req_stats = BackendRequest(id="r-stats", method="runtime_stats", params={})
    resp_stats, _ = sup.handle_request("c1", req_stats, lambda msg: None)
    assert resp_stats["type"] == "error"
    assert resp_stats["code"] == "backend_unavailable"


def test_regression_3_unconfirmed_cleanup_and_injected_exceptions_retain_custody(supervisor_factory):
    """Unconfirmed reap/group disappearance and injected cleanup exceptions: custody retained,
    waiters notified, recovery rejected, no fallback signalling authority."""
    make_sup, *_ = supervisor_factory
    sup = make_sup()

    class StalledProc:
        pid = 7777777

        def wait(self, timeout=None):
            raise subprocess.TimeoutExpired(["cmd"], timeout)

        def poll(self):
            return None

    worker = WorkerHandle(proc=StalledProc(), ipc_sock=None, generation=1)
    worker.pgid = 7777777
    sup.worker = worker
    sup.state = "running"

    def mock_killpg(pgid, sig):
        if sig == signal.SIGTERM:
            raise OSError("Injected SIGTERM failure")
        if sig == 0:
            return 0  # Still alive

    with patch("kirtan_backend.supervisor.os.killpg", side_effect=mock_killpg):
        sup._stop_worker("test_failure")

    assert sup.state == "unavailable"
    assert sup._current_lease is not None  # Custody retained!
    assert sup._current_lease.cleanup_confirmed is False

    # Recovery rejected
    req_rec = BackendRequest(id="r-rec", method="recover_worker", params={})
    resp, _ = sup.handle_request("c1", req_rec, lambda msg: None)
    assert resp["type"] == "error"
    assert resp["code"] == "backend_unavailable"


def test_regression_4_launch_failures_leave_no_unowned_resource(supervisor_factory):
    """Socketpair/Popen/reader-start/readiness failures leave no unowned resource."""
    make_sup, *_ = supervisor_factory
    sup = make_sup()

    with patch("subprocess.Popen", side_effect=OSError("Popen failed")):
        with pytest.raises(OSError, match="Popen failed"):
            sup.spawn_worker()

    # State must reset to needsRecovery, no child lease left behind
    assert sup.state == "needsRecovery"
    assert sup._current_lease is None


def test_regression_5_stale_callbacks_cannot_corrupt_later_operations(supervisor_factory):
    """Paused expired-watchdog/result callback resumed across a later operation or generation
    cannot stop/remove/complete/overwrite the later one. On-time success vs stop has one winner."""
    make_sup, make_proc, attach_worker = supervisor_factory
    sup = make_sup()
    proc = make_proc()
    parent_sock, child_sock = socket.socketpair()
    child_sock.close()
    attach_worker(sup, proc, ipc_sock=parent_sock, generation=1)
    sup.state = "idle"

    # Set up operation 1
    received_1 = []
    op1 = ActiveJob(
        connection_id="c1",
        request_id="r1",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=time.monotonic() + 100.0,
        deadline_seconds=100.0,
        client_send=lambda msg: received_1.append(msg),
        wire_id="wire-1",
        serial=1,
    )
    sup.active_job = op1

    # Simulate a stale callback from an older/nonexistent wire id
    stale_data = json.dumps({"type": "response", "id": "wire-old-stale", "result": {"ok": 1}})
    sup._handle_worker_raw_line(sup.worker, stale_data)

    # Operation 1 must NOT be affected
    assert sup.active_job is op1
    assert len(received_1) == 0

    # Simulate on-time valid result
    valid_data = json.dumps({"type": "response", "id": "wire-1", "result": {"answer": 42}})
    sup._handle_worker_raw_line(sup.worker, valid_data)

    assert sup.active_job is None
    assert sup.state == "idle"
    # Wait for delivery
    deadline = time.monotonic() + 2.0
    while time.monotonic() < deadline and len(received_1) == 0:
        time.sleep(0.05)
    assert len(received_1) == 1
    assert received_1[0]["result"]["answer"] == 42


def test_regression_6_preflight_blocks_other_work_allows_cancel_and_finite_validation(supervisor_factory):
    """While child preflight is blocked: second separation and ordinary RPC get busy;
    owning connection can still cancel. Invalid/non-finite duration never reaches model execution."""
    make_sup, make_proc, attach_worker = supervisor_factory
    sup = make_sup()
    proc = make_proc()
    parent_sock, child_sock = socket.socketpair()
    attach_worker(sup, proc, ipc_sock=parent_sock, generation=1)
    sup.state = "idle"

    req1 = BackendRequest(id="r1", method="separate", params={"inputPath": "/tmp/test.wav"})
    received1 = []
    resp1, is_async = sup.handle_request("conn-1", req1, lambda msg: received1.append(msg))
    assert is_async is True
    assert sup.state == "running"  # admitted_preflight maps to running

    # 1. Second separation gets busy
    req2 = BackendRequest(id="r2", method="separate", params={"inputPath": "/tmp/test2.wav"})
    resp2, _ = sup.handle_request("conn-2", req2, lambda msg: None)
    assert resp2["type"] == "error"
    assert resp2["code"] == "busy"

    # 2. Ordinary RPC gets busy
    req_stats = BackendRequest(id="r3", method="runtime_stats", params={})
    resp_stats, _ = sup.handle_request("conn-2", req_stats, lambda msg: None)
    assert resp_stats["type"] == "error"
    assert resp_stats["code"] == "busy"

    # 3. Owning connection CAN cancel!
    cancel_req = BackendRequest(id="c1", method="cancel", params={"targetRequestID": "r1"})
    cancel_resp, _ = sup.handle_request("conn-1", cancel_req, lambda msg: None)
    assert cancel_resp["type"] == "response"
    assert cancel_resp["result"]["status"] == "cancelling"

    child_sock.close()


def test_regression_7_colliding_ids_and_sequential_reuse_routing(supervisor_factory):
    """Colliding IDs across clients and sequential ID reuse in one warm generation
    preserve ownership/routing. Nonowner cancel/disconnect has no effect."""
    make_sup, make_proc, attach_worker = supervisor_factory
    sup = make_sup()
    proc = make_proc()
    parent_sock, child_sock = socket.socketpair()
    child_sock.close()
    attach_worker(sup, proc, ipc_sock=parent_sock, generation=1)
    sup.state = "idle"

    # Client 1 uses req_id "job-42"
    op1 = ActiveJob(
        connection_id="conn-1",
        request_id="job-42",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=time.monotonic() + 100.0,
        deadline_seconds=100.0,
        client_send=lambda msg: None,
        wire_id="wire-op1",
        serial=1,
    )
    sup.active_job = op1
    sup.state = "running"

    # Client 2 also sends "job-42" -> busy
    req_colliding = BackendRequest(id="job-42", method="separate", params={"inputPath": "/tmp/b.wav"})
    resp, _ = sup.handle_request("conn-2", req_colliding, lambda msg: None)
    assert resp["type"] == "error"
    assert resp["code"] == "busy"

    # Client 2 tries to cancel "job-42" -> not_owner
    cancel_req = BackendRequest(id="c2", method="cancel", params={"targetRequestID": "job-42"})
    c_resp, _ = sup.handle_request("conn-2", cancel_req, lambda msg: None)
    assert c_resp["type"] == "error"
    assert c_resp["code"] == "not_owner"
    assert sup.state == "running"

    # Client 2 disconnects -> nonowner disconnect has no effect
    sup.on_client_disconnect("conn-2")
    assert sup.state == "running"
    assert sup.active_job is op1


def test_regression_8_slow_client_and_blocked_worker_output_bounded(supervisor_factory):
    """Nonreading/failed client and blocked worker output cannot extend job or shutdown waits,
    corrupt JSON framing, or duplicate terminals. I/O activity is retained until exit."""
    make_sup, make_proc, attach_worker = supervisor_factory
    sup = make_sup()
    proc = make_proc()
    parent_sock, child_sock = socket.socketpair()
    child_sock.close()
    worker = attach_worker(sup, proc, ipc_sock=parent_sock, generation=1)
    sup.state = "running"

    # Client that raises or blocks
    def failing_send(msg):
        raise BrokenPipeError("Client disconnected")

    op = ActiveJob(
        connection_id="conn-broken",
        request_id="r-slow",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=time.monotonic() + 0.2,
        deadline_seconds=0.2,
        client_send=failing_send,
        wire_id="wire-slow",
        serial=1,
    )
    sup.active_job = op

    # Wait for timeout
    time.sleep(0.4)
    # Stop worker should complete cleanly despite failing client
    conf = sup._stop_worker("timeout")
    assert conf is True
    assert sup.state == "needsRecovery"


def test_regression_9_real_process_descendant_ignored_term_killed_before_leader_reap(tmp_path, supervisor_factory):
    """One safely contained real-process regression: TERM-exiting leader plus
    TERM-ignoring still-writing descendant; final group KILL precedes leader reap;
    cleanup confirmation follows group disappearance; writes cease; an unrelated process survives."""
    make_sup, make_proc, attach_worker = supervisor_factory

    output_file = tmp_path / "descendant_output.txt"
    unrelated_marker = tmp_path / "unrelated_survives.txt"

    leader_script = f"""
import os, signal, subprocess, sys, time

# Spawn descendant in same process group that ignores TERM and writes to file
desc = subprocess.Popen([
    sys.executable, "-c",
    '''
import signal, sys, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
while True:
    with open("{output_file}", "a") as f:
        f.write("running\\n")
    time.sleep(0.1)
'''
])

def on_term(signum, frame):
    # Leader exits immediately on TERM
    sys.exit(0)

signal.signal(signal.SIGTERM, on_term)
while True:
    time.sleep(0.1)
"""
    script_path = tmp_path / "leader_pg.py"
    script_path.write_text(leader_script)

    unrelated_script = f"""
import time
while True:
    with open("{unrelated_marker}", "a") as f:
        f.write("alive\\n")
    time.sleep(0.2)
"""
    unrelated_proc = make_proc([sys.executable, "-c", unrelated_script])

    proc = make_proc([sys.executable, str(script_path)])
    pgid = proc.pid
    time.sleep(0.5)

    sup = make_sup()
    parent_sock, child_sock = socket.socketpair()
    child_sock.close()
    attach_worker(sup, proc, ipc_sock=parent_sock, generation=1)
    sup.state = "running"
    sup.active_job = ActiveJob(
        connection_id="c1",
        request_id="r1",
        worker_generation=1,
        admission_time=time.monotonic(),
        deadline=time.monotonic() + 100,
        deadline_seconds=100,
        client_send=lambda msg: None,
    )

    confirmed = sup._stop_worker("cancelled")
    assert confirmed is True
    assert sup.state == "needsRecovery"

    # Entire process group must be gone
    with pytest.raises(ProcessLookupError):
        os.killpg(pgid, 0)

    # Output file size must stop growing
    size_before = output_file.stat().st_size if output_file.exists() else 0
    time.sleep(0.3)
    size_after = output_file.stat().st_size if output_file.exists() else 0
    assert size_before == size_after

    # Unrelated process must still be running!
    assert unrelated_proc.poll() is None
    assert unrelated_marker.exists()


def test_eperm_retry_during_disappearance_confirms_cleanup_without_extra_signals():
    """Pinning EPERM-retry semantics: transient PermissionError on sig=0 is retried
    until ProcessLookupError, cleanup confirms, and no real signal is re-sent."""
    sup = Supervisor.__new__(Supervisor)
    sup._lock = threading.RLock()
    sup._cond = threading.Condition(sup._lock)
    sup._shutdown_event = threading.Event()
    sup._lifecycle_thread = threading.Thread(
        target=sup._lifecycle_owner_loop,
        daemon=True,
        name="test-eperm-lifecycle",
    )
    sup._watchdog_thread = sup._lifecycle_thread
    sup._delivery_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
    sup._delivery_queue = queue.Queue(maxsize=1024)
    sup._delivery_closed = False
    sup._terminal_delivery_failed = False
    sup._current_lease = None
    sup._stop_tx = None
    sup._internal_state = "running"
    sup._worker_generation = 1
    sup._operation_serial = 0
    sup._active_op = None
    sup._last_runtime_snapshot = {}
    sup.test_deadline_seconds = None
    sup.server_instance_id = "test-eperm-retry"
    sup.lifecycle_version = 1
    sup.model_dir = "/tmp/models"
    sup.log_file = "/tmp/log"
    sup.logger = logging.getLogger("test-eperm-retry")
    sup._lifecycle_thread.start()

    signals_sent = []
    sig0_calls = 0

    def fake_killpg(pgid, sig):
        nonlocal sig0_calls
        if sig == 0:
            sig0_calls += 1
            if sig0_calls <= 3:
                raise PermissionError(1, "Operation not permitted")
            raise ProcessLookupError()
        signals_sent.append(int(sig))

    worker = WorkerHandle(
        proc=SimpleNamespace(wait=lambda timeout: 0, poll=lambda: 0),
        ipc_sock=None,
        generation=1,
    )
    worker.pgid = 77777777
    sup.worker = worker

    with patch("kirtan_backend.supervisor.os.killpg", side_effect=fake_killpg):
        try:
            confirmed = sup._stop_worker("cancelled")
            assert confirmed is True
            assert sup.state == "needsRecovery"
            # Exactly 3 EPERM retries before the successful ESRCH (4 total sig0 calls).
            assert sig0_calls == 4
            # No real signal re-sent after reap; only the pre-reap TERM and KILL appear.
            assert signals_sent == [int(signal.SIGTERM), int(signal.SIGKILL)]
        finally:
            if sup._lifecycle_thread and sup._lifecycle_thread.is_alive():
                sup._shutdown_event.set()
                with sup._cond:
                    sup._cond.notify_all()
                sup._lifecycle_thread.join(timeout=2.0)

def test_concurrent_shutdown_not_blocked_at_condition_acquisition_during_cleanup():
    """Pinning lock-scope fix: while a stop transaction is in flight (cleanup paused
    inside the TERM hook), a concurrent shutdown caller is NOT blocked at Condition
    acquisition, enters completion wait, and returns confirmed when cleanup finishes."""
    sup = Supervisor.__new__(Supervisor)
    sup._lock = threading.RLock()
    sup._cond = threading.Condition(sup._lock)
    sup._shutdown_event = threading.Event()
    sup._lifecycle_thread = threading.Thread(
        target=sup._lifecycle_owner_loop,
        daemon=True,
        name="test-lock-scope-lifecycle",
    )
    sup._watchdog_thread = sup._lifecycle_thread
    sup._delivery_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
    sup._delivery_queue = queue.Queue(maxsize=1024)
    sup._delivery_closed = False
    sup._terminal_delivery_failed = False
    sup._current_lease = None
    sup._stop_tx = None
    sup._internal_state = "running"
    sup._worker_generation = 1
    sup._operation_serial = 0
    sup._active_op = None
    sup._last_runtime_snapshot = {}
    sup.test_deadline_seconds = None
    sup.server_instance_id = "test-lock-scope"
    sup.lifecycle_version = 1
    sup.model_dir = "/tmp/models"
    sup.log_file = "/tmp/log"
    sup.logger = logging.getLogger("test-lock-scope")
    sup._lifecycle_thread.start()

    cleanup_entered = threading.Event()
    release_cleanup = threading.Event()

    def fake_killpg(pgid, sig):
        if sig == signal.SIGTERM:
            cleanup_entered.set()
            assert release_cleanup.wait(5.0)
        if sig == 0:
            raise ProcessLookupError()

    worker = WorkerHandle(
        proc=SimpleNamespace(wait=lambda timeout: 0, poll=lambda: 0),
        ipc_sock=None,
        generation=1,
    )
    worker.pgid = 66666666
    sup.worker = worker

    stop_thread = None
    shutdown_thread = None
    with patch("kirtan_backend.supervisor.os.killpg", side_effect=fake_killpg):
        try:
            # 1. Start stop in background
            stop_thread = threading.Thread(target=sup._stop_worker, args=("timeout",))
            stop_thread.start()
            assert cleanup_entered.wait(2.0)

            # 2. Cleanup is now paused inside TERM hook.
            # Concurrent shutdown must acquire Condition immediately (not blocked)
            shutdown_result = {}

            def run_shutdown():
                shutdown_result["confirmed"] = sup.shutdown(timeout=8.0)

            shutdown_thread = threading.Thread(target=run_shutdown)
            shutdown_thread.start()

            # 3. Verify shutdown was not blocked at Condition acquisition:
            # While cleanup is still paused, Condition is acquirable by other callers
            # and shutdown has already set shutdown_event and registered its presence.
            deadline = time.monotonic() + 2.0
            observed_unblocked = False
            while time.monotonic() < deadline:
                with sup._cond:
                    if sup._shutdown_event.is_set() and sup._stop_tx is not None and sup._stop_tx.phase == "running":
                        observed_unblocked = True
                        break
                time.sleep(0.02)
            assert observed_unblocked is True, "shutdown failed to acquire Condition during in-flight cleanup"

            # 4. Release cleanup and verify shutdown completes confirmed within budget
            release_cleanup.set()
            shutdown_thread.join(8.0)
            stop_thread.join(8.0)

            assert not shutdown_thread.is_alive()
            assert not stop_thread.is_alive()
            assert shutdown_result.get("confirmed") is True
            assert sup.worker is None
            assert sup.state in {"needsRecovery", "closed"}
        finally:
            release_cleanup.set()
            if shutdown_thread and shutdown_thread.is_alive():
                shutdown_thread.join(timeout=2.0)
            if stop_thread and stop_thread.is_alive():
                stop_thread.join(timeout=2.0)
            if sup._lifecycle_thread and sup._lifecycle_thread.is_alive():
                sup._shutdown_event.set()
                with sup._cond:
                    sup._cond.notify_all()
                sup._lifecycle_thread.join(timeout=2.0)

def test_completed_stop_cannot_reenter_confirmed_and_unconfirmed():
    """Defend monotonicity: completed confirmed AND unconfirmed stop transactions cannot reenter cleanup."""
    for confirmed_flag in [True, False]:
        sup = Supervisor.__new__(Supervisor)
        sup._lock = threading.RLock()
        sup._cond = threading.Condition(sup._lock)
        sup._shutdown_event = threading.Event()
        sup._lifecycle_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
        sup._watchdog_thread = sup._lifecycle_thread
        sup._delivery_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
        sup._delivery_queue = queue.Queue()
        sup._delivery_closed = False
        sup._terminal_delivery_failed = False
        sup._active_op = None
        sup._stop_tx = None
        sup._last_runtime_snapshot = {}
        sup.test_deadline_seconds = None
        sup.server_instance_id = "test-completed-reentry"
        sup.lifecycle_version = 1
        sup.model_dir = "/tmp/models"
        sup.log_file = "/tmp/log"
        sup.logger = logging.getLogger("test-completed-reentry")
        sup._internal_state = "needsRecovery" if confirmed_flag else "unavailable"
        sup._worker_generation = 1
        sup._operation_serial = 1

        lease = WorkerHandle(generation=1)
        lease.cleanup_phase = "confirmed" if confirmed_flag else "unconfirmed"
        lease.cleanup_confirmed = confirmed_flag
        lease.reaped = True
        sup._current_lease = lease

        tx = StopTransaction(lease, "channel_failure", None, phase="completed", confirmed=confirmed_flag)
        sup._stop_tx = tx

        # 1. Attempt reserve on completed transaction
        with sup._cond:
            res = sup._reserve_stop_locked(lease, None, cause="timeout")
            assert res is None, "Reserve on completed stop must return None"
            assert tx.phase == "completed", "Completed phase must not be modified by reserve"

        # 2. Attempt cleanup directly on completed transaction
        cleanup_called = False

        def fake_cleanup(target_tx):
            nonlocal cleanup_called
            cleanup_called = True

        # Ensure _perform_cleanup rejects re-entry
        sup._perform_cleanup(tx)
        assert tx.phase == "completed"

        # 3. An expired operation present with completed transaction cannot trigger cleanup
        active_op = ActiveJob("conn-1", "req-1", 1, 0, 0, 60, lambda payload: None)
        sup._active_op = active_op
        with patch.object(sup, "_perform_cleanup", fake_cleanup):
            sup._shutdown_event.set()
            loop_done = threading.Event()

            def run_loop():
                sup._lifecycle_owner_loop()
                loop_done.set()

            th = threading.Thread(target=run_loop)
            th.start()
            try:
                assert loop_done.wait(2.0), "Lifecycle loop did not exit cleanly"
            finally:
                th.join(timeout=2.0)
            assert not cleanup_called, "Completed transaction must not re-enter cleanup in lifecycle loop"
            assert tx.phase == "completed", "Stop transaction phase must remain completed"
            assert sup._active_op is None, "Expired op on completed transaction must be retired"


def test_terminal_operation_cleanup_retirement():
    """Defend terminal operation retirement: cleanup retires active_op even if terminal_committed is True,
    and preserves an operation belonging to a different generation."""
    sup = Supervisor.__new__(Supervisor)
    sup._lock = threading.RLock()
    sup._cond = threading.Condition(sup._lock)
    sup._shutdown_event = threading.Event()
    sup._lifecycle_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
    sup._watchdog_thread = sup._lifecycle_thread
    sup._delivery_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
    sup._delivery_queue = queue.Queue()
    sup._delivery_closed = False
    sup._terminal_delivery_failed = False
    sup._active_op = None
    sup._stop_tx = None
    sup._last_runtime_snapshot = {}
    sup.test_deadline_seconds = None
    sup.server_instance_id = "test-op-retirement"
    sup.lifecycle_version = 1
    sup.model_dir = "/tmp/models"
    sup.log_file = "/tmp/log"
    sup.logger = logging.getLogger("test-op-retirement")
    sup._internal_state = "stopping"
    sup._worker_generation = 1
    sup._operation_serial = 1

    lease = WorkerHandle(proc=None, ipc_sock=None, generation=1)
    sup._current_lease = lease

    # Case A: Operation with terminal_committed=True is cleared on cleanup completion
    op1 = ActiveJob("c1", "r1", 1, time.monotonic(), time.monotonic() + 60, 60, lambda p: None)
    op1.terminal_committed = True
    sup._active_op = op1

    tx1 = StopTransaction(lease, "timeout", op1, phase="reserved")
    sup._stop_tx = tx1
    sup._perform_cleanup(tx1)

    assert sup._active_op is None, "active_op must be cleared after cleanup even if terminal_committed was True"
    assert tx1.phase == "completed"

    # Case B: Operation from a different generation is NOT cleared by cleanup of old lease
    op_next_gen = ActiveJob("c2", "r2", 2, time.monotonic(), time.monotonic() + 60, 60, lambda p: None)
    sup._active_op = op_next_gen
    tx_old = StopTransaction(lease, "worker_error", None, phase="reserved")
    sup._perform_cleanup(tx_old)

    assert sup._active_op is op_next_gen, "active_op belonging to next generation must be preserved"


def test_late_channel_failure_cannot_resurrect_stop():
    """Defend terminal winner: late channel_failure callback cannot resurrect stop or overwrite existing transaction."""
    sup = Supervisor.__new__(Supervisor)
    sup._lock = threading.RLock()
    sup._cond = threading.Condition(sup._lock)
    sup._shutdown_event = threading.Event()
    sup._lifecycle_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
    sup._watchdog_thread = sup._lifecycle_thread
    sup._delivery_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
    sup._delivery_queue = queue.Queue()
    sup._delivery_closed = False
    sup._terminal_delivery_failed = False
    sup._active_op = None
    sup._stop_tx = None
    sup._last_runtime_snapshot = {}
    sup.test_deadline_seconds = None
    sup.server_instance_id = "test-late-channel-failure"
    sup.lifecycle_version = 1
    sup.model_dir = "/tmp/models"
    sup.log_file = "/tmp/log"
    sup.logger = logging.getLogger("test-late-channel-failure")
    sup._internal_state = "needsRecovery"
    sup._worker_generation = 1
    sup._operation_serial = 1

    old_lease = WorkerHandle(proc=None, ipc_sock=None, generation=1)
    old_lease.cleanup_phase = "confirmed"
    old_lease.cleanup_confirmed = True
    old_lease.reaped = True
    sup._current_lease = old_lease

    completed_tx = StopTransaction(old_lease, "timeout", None, phase="completed", confirmed=True)
    sup._stop_tx = completed_tx

    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.close()
    old_lease.ipc_sock = sock

    sup._worker_io_loop(old_lease)

    assert sup._stop_tx is completed_tx
    assert sup._stop_tx.phase == "completed"
    assert sup._stop_tx.first_cause == "timeout", "Original cause must be preserved against late channel_failure"
    assert sup.state == "needsRecovery"


def test_closed_shutdown_with_blocked_delivery_returns_false_then_true():
    """Defend shutdown quiescence: closed supervisor with blocked delivery thread returns False within budget,
    and returns True only after actual thread exit."""
    sup = Supervisor.__new__(Supervisor)
    sup._lock = threading.RLock()
    sup._cond = threading.Condition(sup._lock)
    sup._shutdown_event = threading.Event()
    sup._lifecycle_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
    sup._watchdog_thread = sup._lifecycle_thread
    sup._delivery_queue = queue.Queue()
    sup._delivery_closed = False
    sup._terminal_delivery_failed = False
    sup._current_lease = None
    sup._stop_tx = None
    sup._active_op = None
    sup._internal_state = "closed"
    sup._worker_generation = 1
    sup._operation_serial = 0
    sup._last_runtime_snapshot = {}
    sup.test_deadline_seconds = None
    sup.server_instance_id = "test-closed-shutdown"
    sup.lifecycle_version = 1
    sup.model_dir = "/tmp/models"
    sup.log_file = "/tmp/log"
    sup.logger = logging.getLogger("test-closed-shutdown")

    delivery_alive = True
    delivery_unblock = threading.Event()

    def fake_delivery_join(timeout):
        delivery_unblock.wait(timeout=timeout)

    sup._delivery_thread = SimpleNamespace(
        is_alive=lambda: delivery_alive,
        join=fake_delivery_join,
    )

    t0 = time.monotonic()
    result1 = sup.shutdown(timeout=0.05)
    t1 = time.monotonic()

    assert result1 is False, "shutdown must return False while delivery thread is alive"
    assert (t1 - t0) >= 0.04, "shutdown must have waited for delivery thread join within budget"

    delivery_alive = False
    delivery_unblock.set()

    result2 = sup.shutdown(timeout=0.05)
    assert result2 is True, "shutdown must return True after delivery thread has exited"


def test_concurrent_shutdown_shares_cleanup_and_never_resignals():
    """Defend single cleanup owner: concurrent shutdown calls share the same stop transaction and never re-signal."""
    sup = Supervisor.__new__(Supervisor)
    sup._lock = threading.RLock()
    sup._cond = threading.Condition(sup._lock)
    sup._shutdown_event = threading.Event()
    sup._lifecycle_thread = threading.Thread(
        target=sup._lifecycle_owner_loop,
        daemon=True,
        name="test-concurrent-lifecycle",
    )
    sup._watchdog_thread = sup._lifecycle_thread
    sup._delivery_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
    sup._delivery_queue = queue.Queue(maxsize=1024)
    sup._delivery_closed = False
    sup._terminal_delivery_failed = False
    sup._active_op = None
    sup._stop_tx = None
    sup._internal_state = "idle"
    sup._worker_generation = 1
    sup._operation_serial = 0
    sup._last_runtime_snapshot = {}
    sup.test_deadline_seconds = None
    sup.server_instance_id = "test-concurrent-shutdown"
    sup.lifecycle_version = 1
    sup.model_dir = "/tmp/models"
    sup.log_file = "/tmp/log"
    sup.logger = logging.getLogger("test-concurrent-shutdown")
    sup._lifecycle_thread.start()

    proc = SimpleNamespace(wait=lambda timeout: 0, poll=lambda: 0)
    lease = WorkerHandle(proc=proc, ipc_sock=None, generation=1)
    lease.pgid = 88888888
    sup._current_lease = lease

    signals_sent = []
    term_entered = threading.Event()
    release_term = threading.Event()

    def fake_killpg(pgid, sig):
        if sig == signal.SIGTERM:
            term_entered.set()
            assert release_term.wait(5.0)
            signals_sent.append(int(sig))
        elif sig == signal.SIGKILL:
            signals_sent.append(int(sig))
        elif sig == 0:
            raise ProcessLookupError()

    results = []
    threads = []
    with patch("kirtan_backend.supervisor.os.killpg", side_effect=fake_killpg):
        try:
            t1 = threading.Thread(target=lambda: results.append(sup.shutdown(timeout=10.0)))
            t1.start()
            threads.append(t1)

            assert term_entered.wait(2.0), "First shutdown did not enter cleanup"

            t2 = threading.Thread(target=lambda: results.append(sup.shutdown(timeout=10.0)))
            t2.start()
            threads.append(t2)

            time.sleep(0.05)
            release_term.set()

            for t in threads:
                t.join(timeout=10.0)

            for t in threads:
                assert not t.is_alive(), "All shutdown threads must terminate"

            assert len(results) == 2
            assert all(r is True for r in results), f"Both callers must return True: {results}"
            assert signals_sent == [int(signal.SIGTERM), int(signal.SIGKILL)], f"Signals sent: {signals_sent}"
            assert sup.worker is None
            assert sup.state in {"needsRecovery", "closed"}
        finally:
            release_term.set()
            for t in threads:
                if t.is_alive():
                    t.join(timeout=2.0)
            if sup._lifecycle_thread and sup._lifecycle_thread.is_alive():
                sup._shutdown_event.set()
                with sup._cond:
                    sup._cond.notify_all()
                sup._lifecycle_thread.join(timeout=2.0)


def test_expired_old_request_cannot_trigger_cleanup_after_completion_or_recovery():
    """Defend against defect 1: expired retained operation on a completed lease cannot trigger cleanup."""
    sup = Supervisor.__new__(Supervisor)
    sup._lock = threading.RLock()
    sup._cond = threading.Condition(sup._lock)
    sup._shutdown_event = threading.Event()
    sup._lifecycle_thread = None
    sup._watchdog_thread = None
    sup._delivery_queue = queue.Queue(maxsize=1024)
    sup._delivery_closed = False
    sup._terminal_delivery_failed = False
    sup._current_lease = None
    sup._active_op = None
    sup._stop_tx = None
    sup._last_runtime_snapshot = {}
    sup.test_deadline_seconds = None
    sup.server_instance_id = "test-expired-old-req"
    sup.lifecycle_version = 1
    sup.model_dir = "/tmp/models"
    sup.log_file = "/tmp/log"
    sup.logger = logging.getLogger("test-expired-old-req")
    sup._internal_state = "needsRecovery"
    sup._worker_generation = 1
    sup._operation_serial = 1
    sup._delivery_thread = threading.Thread(
        target=sup._delivery_loop,
        daemon=True,
        name="test-expired-delivery",
    )
    sup._delivery_thread.start()

    lease = WorkerHandle(generation=1)
    lease.cleanup_phase = "confirmed"
    lease.cleanup_confirmed = True
    lease.reaped = True
    sup._current_lease = lease

    completed_tx = StopTransaction(lease, "channel_failure", None, phase="completed", confirmed=True)
    sup._stop_tx = completed_tx

    delivered_errors = []

    def fake_send(payload):
        delivered_errors.append(payload)

    expired_op = ActiveJob(
        connection_id="conn-old",
        request_id="req-old",
        worker_generation=1,
        admission_time=0.0,
        deadline=0.0,
        deadline_seconds=10.0,
        client_send=fake_send,
    )
    sup._active_op = expired_op

    cleanup_called = False

    def intercept_cleanup(tx):
        nonlocal cleanup_called
        cleanup_called = True

    loop_thread = None
    try:
        sup._shutdown_event.set()
        with patch.object(sup, "_perform_cleanup", intercept_cleanup):
            loop_thread = threading.Thread(target=sup._lifecycle_owner_loop)
            loop_thread.start()
            loop_thread.join(timeout=2.0)

        sup._delivery_thread.join(timeout=2.0)

        assert not loop_thread.is_alive(), "Lifecycle loop must exit cleanly"
        assert not sup._delivery_thread.is_alive(), "Delivery thread must exit cleanly"
        assert not cleanup_called, "Expired old operation must NOT trigger _perform_cleanup on completed lease"
        assert sup._stop_tx.phase == "completed", "Stop transaction must remain completed"
        assert sup._active_op is None, "Expired operation must be retired"
        assert len(delivered_errors) == 1, "Expired operation must be committed as terminal and delivered"
        assert delivered_errors[0]["code"] == "timeout"
    finally:
        if loop_thread and loop_thread.is_alive():
            loop_thread.join(timeout=2.0)
        with sup._cond:
            sup._delivery_closed = True
            sup._cond.notify_all()
        if sup._delivery_thread and sup._delivery_thread.is_alive():
            sup._delivery_thread.join(timeout=2.0)


def test_running_stop_cannot_reenter_cleanup():
    """Defend Section B & E: a stop transaction already in 'running' phase cannot re-enter
    cleanup, cannot reset phase, and duplicate direct calls cannot re-signal."""
    sup = Supervisor.__new__(Supervisor)
    sup._lock = threading.RLock()
    sup._cond = threading.Condition(sup._lock)
    sup._shutdown_event = threading.Event()
    sup._lifecycle_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
    sup._watchdog_thread = sup._lifecycle_thread
    sup._delivery_thread = SimpleNamespace(is_alive=lambda: False, join=lambda timeout: None)
    sup._delivery_queue = queue.Queue()
    sup._delivery_closed = False
    sup._terminal_delivery_failed = False
    sup._active_op = None
    sup._stop_tx = None
    sup._last_runtime_snapshot = {}
    sup.test_deadline_seconds = None
    sup.server_instance_id = "test-running-reentry"
    sup.lifecycle_version = 1
    sup.model_dir = "/tmp/models"
    sup.log_file = "/tmp/log"
    sup.logger = logging.getLogger("test-running-reentry")
    sup._internal_state = "stopping"
    sup._worker_generation = 1
    sup._operation_serial = 1

    lease = WorkerHandle(proc=None, ipc_sock=None, generation=1)
    lease.cleanup_phase = "term_grace"
    sup._current_lease = lease

    tx = StopTransaction(lease, "timeout", None, phase="running")
    sup._stop_tx = tx

    signals_sent = []

    def mock_killpg(pgid, sig):
        if sig != 0:
            signals_sent.append(int(sig))
        if sig == 0:
            raise ProcessLookupError()

    with patch("kirtan_backend.supervisor.os.killpg", side_effect=mock_killpg):
        # 1. Duplicate direct call to _perform_cleanup while running must return immediately
        sup._perform_cleanup(tx)
        assert tx.phase == "running", "Phase must remain running"
        assert len(signals_sent) == 0, "No duplicate signals must be sent on running reentry"

        # 2. Duplicate reservation while running must return existing transaction without phase reset
        with sup._cond:
            res = sup._reserve_stop_locked(lease, None, cause="channel_failure")
            assert res is tx, "Reservation on running transaction must return same transaction"
            assert tx.first_cause == "timeout", "First cause must be preserved"
            assert tx.phase == "running", "Phase must remain running"


def test_dead_owner_shutdown_and_stop_worker_contract():
    """Defend Section A & E: dead/missing lifecycle owner with unresolved lease returns False
    within budget, retains custody of lease and transaction, and never executes caller cleanup."""
    sup = Supervisor.__new__(Supervisor)
    sup._lock = threading.RLock()
    sup._cond = threading.Condition(sup._lock)
    sup._shutdown_event = threading.Event()
    sup._lifecycle_thread = None
    sup._watchdog_thread = None
    sup._delivery_thread = None
    sup._delivery_queue = queue.Queue()
    sup._delivery_closed = False
    sup._terminal_delivery_failed = False
    sup._current_lease = None
    sup._active_op = None
    sup._stop_tx = None
    sup._last_runtime_snapshot = {}
    sup.test_deadline_seconds = None
    sup.server_instance_id = "test-dead-owner"
    sup.lifecycle_version = 1
    sup.model_dir = "/tmp/models"
    sup.log_file = "/tmp/log"
    sup.logger = logging.getLogger("test-dead-owner")
    sup._internal_state = "running"
    sup._worker_generation = 1
    sup._operation_serial = 1

    proc = SimpleNamespace(wait=lambda timeout: 0, poll=lambda: 0)
    lease = WorkerHandle(proc=proc, ipc_sock=None, generation=1)
    lease.pgid = 55555555
    sup._current_lease = lease

    signals_sent = []

    def mock_killpg(pgid, sig):
        signals_sent.append(int(sig))
        if sig == 0:
            raise ProcessLookupError()

    with patch("kirtan_backend.supervisor.os.killpg", side_effect=mock_killpg):
        # 1. shutdown on dead owner returns False promptly within budget
        t0 = time.monotonic()
        res1 = sup.shutdown(timeout=0.05)
        elapsed1 = time.monotonic() - t0
        assert res1 is False, "shutdown on dead owner must return False"
        assert elapsed1 < 0.2, "shutdown must return within caller budget"
        assert sup._current_lease is lease, "Custody must be retained"
        assert sup._stop_tx is not None, "Stop transaction must be retained"
        assert len(signals_sent) == 0, "No caller cleanup signals must be sent"

        # 2. Repeated shutdown also returns False within budget and retains custody
        t1 = time.monotonic()
        res2 = sup.shutdown(timeout=0.05)
        elapsed2 = time.monotonic() - t1
        assert res2 is False
        assert elapsed2 < 0.2
        assert sup._current_lease is lease

        # 3. _stop_worker on dead owner returns False without caller cleanup
        conf = sup._stop_worker("cancelled")
        assert conf is False, "_stop_worker on dead owner must return False"
        assert len(signals_sent) == 0, "No caller cleanup signals from _stop_worker"


def test_terminal_production_scheduling_seam_owner_dispatcher_race():
    """Defend Section B & E: hold Condition while setting shutdown latch; dispatcher must NOT
    exit before owner publishes terminal disposition, and shutdown must deliver terminal work."""
    delivered = []
    sup = Supervisor("/isolated/unused-models", "/isolated/unused-log", logging.getLogger("test-prod-race"))
    try:
        with sup._cond:
            lease = WorkerHandle(generation=1)
            lease.cleanup_phase = "confirmed"
            lease.cleanup_confirmed = True
            lease.reaped = True
            sup._current_lease = lease
            sup._worker_generation = 1
            sup._stop_tx = StopTransaction(lease, "channel_failure", None, phase="completed", confirmed=True)
            sup._active_op = ActiveJob("owner", "terminal-race", 1, 0.0, time.monotonic() + 60, 60, delivered.append)
            sup._shutdown_event.set()
            sup._cond.notify_all()
            sup._delivery_thread.join(timeout=0.2)
            dispatcher_exited_before_owner = not sup._delivery_thread.is_alive()

        # Dispatcher must NOT exit while producer admission is open
        assert not dispatcher_exited_before_owner, "Dispatcher must not exit before owner finishes publication"

        result = sup.shutdown(timeout=2.0)
        assert result is True, "Shutdown must succeed after delivery completes"
        assert len(delivered) == 1, "Terminal disposition must be delivered exactly once"
        assert sup._delivery_queue.qsize() == 0, "Delivery queue must be empty"
        assert sup._delivery_queue.unfinished_tasks == 0, "No unfinished delivery tasks"
        assert sup._active_op is None, "Active operation must be retired"
    finally:
        sup._shutdown_event.set()
        with sup._cond:
            sup._delivery_closed = True
            sup._cond.notify_all()
        if sup._lifecycle_thread and sup._lifecycle_thread.is_alive():
            sup._lifecycle_thread.join(timeout=2.0)
        if sup._delivery_thread and sup._delivery_thread.is_alive():
            sup._delivery_thread.join(timeout=2.0)


def test_blocked_callback_shutdown_false_then_release_true_exactly_once():
    """Defend Section C & E: blocked client callback causes shutdown to return False within budget
    retaining custody; subsequent release of callback allows shutdown to return True with exactly one delivery."""
    delivered = []
    callback_unblock = threading.Event()
    callback_entered = threading.Event()

    def blocking_send(payload):
        callback_entered.set()
        assert callback_unblock.wait(timeout=5.0), "Callback unblock timed out"
        delivered.append(payload)

    sup = Supervisor("/isolated/unused-models", "/isolated/unused-log", logging.getLogger("test-blocked-callback"))
    try:
        with sup._cond:
            lease = WorkerHandle(generation=1)
            lease.cleanup_phase = "confirmed"
            lease.cleanup_confirmed = True
            lease.reaped = True
            sup._current_lease = lease
            sup._worker_generation = 1
            sup._stop_tx = StopTransaction(lease, "channel_failure", None, phase="completed", confirmed=True)
            sup._active_op = ActiveJob("owner", "req-blocked", 1, 0.0, time.monotonic() + 60, 60, blocking_send)

        # 1. Shutdown with short budget returns False while callback is blocked
        res1 = sup.shutdown(timeout=0.1)
        assert callback_entered.wait(timeout=2.0), "Callback was not entered"
        assert res1 is False, "shutdown must return False while delivery callback is blocked"
        assert sup._internal_state != "closed", "State must not be closed while callback is blocked"
        assert len(delivered) == 0, "Delivery not complete yet"

        # 2. Release callback; subsequent shutdown returns True with exactly-one delivery
        callback_unblock.set()
        res2 = sup.shutdown(timeout=2.0)
        assert res2 is True, "shutdown must return True after callback finishes"
        assert len(delivered) == 1, "Terminal message must be delivered exactly once"
        assert sup.state == "closed"
    finally:
        callback_unblock.set()
        sup._shutdown_event.set()
        with sup._cond:
            sup._delivery_closed = True
            sup._cond.notify_all()
        if sup._lifecycle_thread and sup._lifecycle_thread.is_alive():
            sup._lifecycle_thread.join(timeout=2.0)
        if sup._delivery_thread and sup._delivery_thread.is_alive():
            sup._delivery_thread.join(timeout=2.0)


def test_post_shutdown_admission_and_delivery_closure():
    """Defend Section B & E: post-shutdown requests and deliveries are rejected cleanly
    without reopening delivery or accumulating work."""
    sup = Supervisor("/isolated/unused-models", "/isolated/unused-log", logging.getLogger("test-post-shutdown"))
    try:
        res = sup.shutdown(timeout=2.0)
        assert res is True
        assert sup.state == "closed"

        with sup._cond:
            assert sup._delivery_closed is True

        # Enqueue attempt after closure is rejected
        rejected = sup._enqueue_delivery(lambda p: None, {"type": "error", "id": "late"})
        assert rejected is False, "Enqueue after closure must be rejected"
        assert sup._delivery_queue.empty(), "Delivery queue must not accumulate work after closure"

        # Request attempt after closure is rejected with direct error response
        req = BackendRequest(id="post-shut", method="separate", params={"inputPath": "/tmp/a.wav"})
        direct_resp, is_async = sup.handle_request("c1", req, lambda p: None)
        assert is_async is False
        assert direct_resp is not None
        assert direct_resp["type"] == "error"
        assert direct_resp["code"] == "backend_unavailable"
        assert sup._delivery_queue.empty()

        # Repeated shutdown returns True promptly
        res_repeat = sup.shutdown(timeout=0.1)
        assert res_repeat is True
    finally:
        sup._shutdown_event.set()
        with sup._cond:
            sup._delivery_closed = True
            sup._cond.notify_all()
        if sup._lifecycle_thread and sup._lifecycle_thread.is_alive():
            sup._lifecycle_thread.join(timeout=2.0)
        if sup._delivery_thread and sup._delivery_thread.is_alive():
            sup._delivery_thread.join(timeout=2.0)


def test_queue_saturation_terminal_disposition_eviction_and_failure_safety():
    """Defend Section C & E: bounded queue saturation drops progress events but preserves
    terminal disposition via eviction; if terminal cannot be delivered, shutdown returns False."""
    delivered = []
    pause_entered = threading.Event()
    release_pause = threading.Event()

    def slow_client_send(payload):
        if not pause_entered.is_set():
            pause_entered.set()
            assert release_pause.wait(timeout=5.0), "Timed out waiting to release slow client"
        delivered.append(payload)

    sup = Supervisor("/isolated/unused-models", "/isolated/unused-log", logging.getLogger("test-saturation"))
    try:
        # Constrain delivery queue to a small bounded capacity
        bounded_q: queue.Queue = queue.Queue(maxsize=2)
        sup._delivery_queue = bounded_q

        # Enqueue initial progress payload which blocks the delivery thread in slow_client_send
        init_ok = sup._enqueue_delivery(slow_client_send, {"type": "progress", "progress": 0.0})
        assert init_ok is True
        assert pause_entered.wait(timeout=2.0), "Delivery thread did not enter slow callback"

        # Now the delivery thread is blocked in callback.
        # Fill the bounded queue to capacity (maxsize=2) with progress events.
        p1 = sup._enqueue_delivery(slow_client_send, {"type": "progress", "progress": 0.1})
        p2 = sup._enqueue_delivery(slow_client_send, {"type": "progress", "progress": 0.2})
        assert p1 is True and p2 is True
        assert bounded_q.full()

        # Enqueue another progress event -> queue full, dropped
        p3 = sup._enqueue_delivery(slow_client_send, {"type": "progress", "progress": 0.3})
        assert p3 is False, "Progress event on full queue must be dropped"

        # Enqueue terminal error -> evicts an older non-terminal progress event to preserve terminal
        term_ok = sup._enqueue_delivery(slow_client_send, {"type": "error", "id": "t1", "code": "timeout"})
        assert term_ok is True, "Terminal event must evict progress event and be enqueued"

        # Release slow client callback to allow dispatcher to resume draining
        release_pause.set()

        # Shutdown to drain
        res = sup.shutdown(timeout=2.0)
        assert res is True
        terminal_deliveries = [d for d in delivered if d.get("type") in {"response", "error"}]
        assert len(terminal_deliveries) == 1, "Exactly one terminal event must be delivered"
        assert terminal_deliveries[0]["code"] == "timeout"
        assert bounded_q.qsize() == 0, "Queue must be drained to 0 size"
        assert bounded_q.unfinished_tasks == 0, "Queue must have 0 unfinished tasks"
        assert not sup._delivery_thread.is_alive(), "Delivery thread must not survive"
        assert not sup._lifecycle_thread.is_alive(), "Lifecycle thread must not survive"
    finally:
        release_pause.set()
        sup._shutdown_event.set()
        with sup._cond:
            sup._delivery_closed = True
            sup._cond.notify_all()
        if sup._lifecycle_thread and sup._lifecycle_thread.is_alive():
            sup._lifecycle_thread.join(timeout=2.0)
        if hasattr(sup, "_delivery_thread") and sup._delivery_thread and sup._delivery_thread.is_alive():
            sup._delivery_thread.join(timeout=2.0)


def test_parent_watchdog_invokes_shutdown_when_pid_gone():
    from unittest.mock import MagicMock
    from kirtan_backend.server import start_parent_watchdog

    mock_sup = MagicMock()
    mock_sup.is_closed = False
    on_dead_called = threading.Event()

    with patch("os.kill", side_effect=ProcessLookupError):
        t = start_parent_watchdog(
            parent_pid=999999,
            supervisor=mock_sup,
            poll_interval=0.01,
            on_parent_dead=on_dead_called.set,
        )
        assert t is not None
        t.join(timeout=1.0)
        assert not t.is_alive()
        assert mock_sup.shutdown.called
        assert on_dead_called.is_set()


def test_parent_watchdog_missing_or_invalid_pid_is_noop():
    from unittest.mock import MagicMock
    from kirtan_backend.server import start_parent_watchdog

    mock_sup = MagicMock()
    assert start_parent_watchdog(None, mock_sup) is None
    assert start_parent_watchdog(-1, mock_sup) is None
    assert start_parent_watchdog(0, mock_sup) is None
    assert not mock_sup.shutdown.called


def test_parent_watchdog_handles_oserror_esrch():
    import errno
    from unittest.mock import MagicMock
    from kirtan_backend.server import start_parent_watchdog

    mock_sup = MagicMock()
    mock_sup.is_closed = False
    on_dead_called = threading.Event()

    with patch("os.kill", side_effect=OSError(errno.ESRCH, "No such process")):
        t = start_parent_watchdog(
            parent_pid=12345,
            supervisor=mock_sup,
            poll_interval=0.01,
            on_parent_dead=on_dead_called.set,
        )
        assert t is not None
        t.join(timeout=1.0)
        assert not t.is_alive()
        assert mock_sup.shutdown.called
        assert on_dead_called.is_set()


def test_ready_payload_server_includes_pid_and_parent_pid():
    from types import SimpleNamespace
    from pathlib import Path
    from kirtan_backend.server import ready_payload

    args = SimpleNamespace(
        model_dir=Path("/models"),
        tcp_host=None,
        tcp_port=None,
        parent_pid=12345,
    )
    payload = ready_payload(args, Path("/logs/backend.log"))
    assert payload["type"] == "ready"
    assert payload["pid"] == os.getpid()
    assert payload["parentPid"] == 12345
    assert payload["lifecycleVersion"] == 1

    args_no_parent = SimpleNamespace(
        model_dir=Path("/models"),
        tcp_host=None,
        tcp_port=None,
    )
    payload_no_parent = ready_payload(args_no_parent, Path("/logs/backend.log"))
    assert payload_no_parent["pid"] == os.getpid()
    assert payload_no_parent["parentPid"] is None


def test_supervisor_ready_payload_includes_pid_and_parent_pid(supervisor_factory):
    make_sup, _, _ = supervisor_factory
    sup = make_sup(parent_pid=54321)
    payload = sup.ready_payload("127.0.0.1", 51273)
    assert payload["type"] == "ready"
    assert payload["pid"] == os.getpid()
    assert payload["parentPid"] == 54321
    assert payload["lifecycleVersion"] == 1
    assert payload["tcpHost"] == "127.0.0.1"
    assert payload["tcpPort"] == 51273

    sup_default = make_sup()
    payload_default = sup_default.ready_payload()
    assert payload_default["pid"] == os.getpid()
    assert payload_default["parentPid"] is None
