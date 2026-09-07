"""Read-only launch-mode contract checks; never execute build_and_run.sh.

Residual manual UI coverage for CANCEL_STALE_119.J2:
- ContentView's private primary-action/Failed-file alert and Cancel help mapping.
  Swift QA exercises the real BackendClient separation error type instead.
- Command-U is present in App/AuraSplitterApp.swift; there is no existing
  source-level menu shortcut test pattern, so no live app test is introduced.
- Diagnostics, Results, Settings, and Automation Matrix button interactions.
- Actual Restart process launch/reclaim and launch-script staging are not run;
  presentation, ownership policy, and injected process-control tests cover their
  unit-testable contracts without touching the installed app/backend/audio.
"""

import re
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "build_and_run.sh"


def test_default_launch_mode_is_run_and_contains_process_termination():
    source = SCRIPT.read_text()
    assert 'MODE="${1:-run}"' in source
    run = re.search(r"(?ms)^  run\)\n(.*?)^    ;;", source)
    assert run is not None
    assert "open_app" in run.group(1)
    assert re.search(r"(?m)^\s+pkill\s", source)


def test_stage_does_not_dispatch_launch_or_include_default_process_termination():
    source = SCRIPT.read_text()
    stage = re.search(r"(?ms)^  stage\)\n(.*?)^    ;;", source)
    assert stage is not None
    stage_commands = "\n".join(
        line for line in stage.group(1).splitlines()
        if not line.lstrip().startswith("#")
    )
    assert not re.search(r"\b(open_app|start_backend|pkill|launchctl|lldb)\b", stage_commands)

    # This checks documentation-level script structure only. No shell is invoked.
    non_stage_blocks = re.findall(
        r'(?ms)^if \[\[ "\$MODE" != "stage" \]\]; then\n(.*?)^fi$', source
    )
    protected = "\n".join(non_stage_blocks)
    dangerous_commands = [
        line.strip() for line in source.splitlines()
        if re.match(r"\s*(pkill|launchctl)\s", line)
    ]
    assert dangerous_commands
    for command in dangerous_commands:
        assert command in protected, f"Stage would reach process control: {command}"
