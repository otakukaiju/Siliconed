#!/usr/bin/env python3
"""Mac-side smoke test for launchd lifecycle management; no Python inference oracle."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bin", type=Path, help="swift build -c release --show-bin-path")
    parser.add_argument("--render", action="store_true", help="also test busy stop refusal and native Z-Image export")
    args = parser.parse_args()
    cli = args.bin.expanduser().resolve() / "silicontrol"
    env = dict(os.environ, SILICONED_HEADLESS_SOCKET=str(Path.home()/".siliconed-server/control.sock"))

    def call(*argv, timeout=45):
        result = subprocess.run([str(cli), *argv], env=env, capture_output=True, text=True, timeout=timeout)
        rows = [json.loads(line) for line in result.stdout.splitlines() if line.strip()]
        assert rows, (argv, result.returncode, result.stderr)
        return result.returncode, rows

    def ok(*argv, timeout=45):
        rc, rows = call(*argv, timeout=timeout)
        assert rc == 0 and rows[-1].get("ok") is True, (argv, rows)
        return rows

    assert ok("help", "headless")[-1]["lifecycle_protocol"] == 1
    state = ok("server", "status")[-1]
    if state["state"] != "stopped":
        raise SystemExit("Stop the existing server before testing.")
    try:
        first = ok("server", "start", "--idle-seconds", "10")[-1]
        assert first["managed"] and first["idle_seconds"] == 10 and first["worker_pid"] is None, first
        again = ok("server", "start", "--idle-seconds", "10")[-1]
        session = first["session_id"]
        assert again["session_id"] == session, again
        deadline = time.monotonic()+22
        while time.monotonic() < deadline:
            state = ok("server", "status")[-1]
            if state["state"] == "stopped": break
            time.sleep(.5)
        else: raise AssertionError("Status polling prevented idle shutdown")
        rc, rows = call("status")
        assert rc != 0 and rows[-1].get("error") == "server_not_running", rows
        second = ok("server", "start", "--idle-seconds", "0")[-1]
        assert second["session_id"] != session and second["idle_seconds"] == 0, second
        rc, rows = call("cancel", "--session", session, "t1")
        assert rc != 0 and rows[-1]["error"] == "session_mismatch", rows
        print("PASS: managed startup, duplicate start, idle shutdown during polling, restart session safety")
        if args.render:
            with tempfile.TemporaryDirectory() as directory:
                job = ok("add","--model","z-image","--steps","8","--","Fantasy castle","512x512","42")[-1]["job"]
                rc, rows = call("server","stop")
                assert rc != 0 and rows[-1]["error"] == "busy", rows
                rows = ok("wait",job,"--out",directory,timeout=900)
                assert len(list(Path(directory).glob("*.png"))) == 1, rows
                print("PASS: managed stop refused during render, exported PNG")
        # A result pipe may be draining for a fraction of a second; don't force a stop.
        for _ in range(20):
            rc, rows = call("server","stop")
            if rc == 0: break
            assert rows[-1]["error"] == "busy", rows
            time.sleep(.2)
        else: raise AssertionError("Server did not stop.")
        assert ok("server","status")[-1]["state"] == "stopped"
        assert ok("server","stop")[-1]["state"] == "stopped"
        print("PASS: graceful stop, idempotent stop, no automatic restart")
    finally:
        # No kill or forced stop if a render is still active.
        call("server","stop")


if __name__ == "__main__":
    main()
