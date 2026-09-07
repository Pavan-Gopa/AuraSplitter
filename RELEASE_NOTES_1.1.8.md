# AuraSplitter 1.1.8

Cancel no longer hangs after an update, and a dead backend connection is not shown as a failed track.

## Fixes

- The app will not keep using a leftover Python backend from an older version just because the port is already open. It only reuses a listener that reports this app’s process ID.
- Cancel waits at most two seconds for an acknowledgement. If Python does not answer, the split is cancelled, the stale backend is replaced, and the UI leaves Cancelling.
- Dropping the backend connection during Cancel is treated as cancelled, not `Failed … Connection reset by peer` (NWError 54).

## Tests

Regression coverage for adopt/refuse handshake, Cancel timeout without ACK, disconnect-during-cancel, processing Start/Cancel/Cancelling/Restart, and launch-script `stage` vs `run` safety. These run with the regular pytest and `swift test` suites.
