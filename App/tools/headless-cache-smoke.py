#!/usr/bin/env python3
"""Mac-side explicit cache reset acceptance test (no inference oracle, no induced Core AI failure)."""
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
    parser.add_argument("--render", action="store_true", help="also generate Qwen twice; requires installed licensed weights")
    args = parser.parse_args()
    cli = args.bin.expanduser().resolve() / "silicontrol"
    env = dict(os.environ, SILICONED_HEADLESS_SOCKET=str(Path.home()/".siliconed-server/control.sock"))
    gui = Path.home()/"Library/Caches/Siliconed/compiled-for"
    marker = Path.home()/"Library/Caches/Siliconed-server/compiled-for"

    def marker_bytes(path):
        return path.read_bytes() if path.is_file() else None

    def call(*argv, timeout=45):
        process = subprocess.run([str(cli), *argv], env=env, capture_output=True, text=True, timeout=timeout)
        rows = [json.loads(line) for line in process.stdout.splitlines() if line.strip()]
        assert rows, (argv, process.returncode, process.stderr)
        return process.returncode, rows

    def ok(*argv, timeout=45):
        rc, rows = call(*argv, timeout=timeout)
        assert rc == 0 and rows[-1].get("ok") is True, (argv, rows)
        return rows[-1]

    assert ok("help","headless")["cache_recovery_protocol"] == 1
    if ok("server","status")["state"] != "stopped":
        raise SystemExit("Quit GUI and stop any headless server before this test.")
    original_gui = marker_bytes(gui)
    try:
        reset = ok("server","reset-cache")
        assert reset["state"] == "stopped" and reset["cache_reset_pending"], reset
        assert not marker.exists()
        assert ok("server","status")["state"] == "stopped"
        first = ok("server","start","--idle-seconds","0")
        assert first["server_version"] == "0.3.1" and first["worker_pid"] is None, first
        session = first["session_id"]
        reset = ok("server","reset-cache")
        assert reset["session_id"] == session and reset["cache_reset_pending"], reset
        assert not marker.exists()
        print("PASS: offline reset does not start server; online reset preserves session")
        if args.render:
            with tempfile.TemporaryDirectory() as out:
                job = ok("add","--model","qwen-image-2.1","--steps","8","--","Fantasy castle","512x512","42")["job"]
                rc, rows = call("server","reset-cache")
                assert rc != 0 and rows[-1]["error"] == "busy", rows
                first_done = ok("wait",job,"--out",out,timeout=1200)
                assert first_done["jobs"][0]["recovery_attempts"] in (0,1)
                assert marker.is_file()
                for _ in range(20):
                    rc, rows = call("server","reset-cache")
                    if rc == 0:
                        assert rows[-1]["cache_reset_pending"] and rows[-1]["worker_pid"] is None
                        break
                    assert rows[-1]["error"] == "busy", rows
                    time.sleep(.2)
                else: raise AssertionError("Idle worker reset failed")
                assert not marker.exists()
                second = ok("add","--model","qwen-image-2.1","--steps","8","--wait","--out",out,"--","Fantasy castle","512x512","42",timeout=1200)
                assert second["jobs"][0]["recovery_attempts"] in (0,1)
                assert marker.is_file() and len(list(Path(out).glob("*.png"))) == 2
                print("PASS: busy reset refused; warm idle worker retired; Qwen regenerated")
        assert marker_bytes(gui) == original_gui, "Option A marker changed — ensure GUI is quit"
        print("PASS: Option A compilation identity unchanged")
    finally:
        for _ in range(20):
            rc, rows = call("server","stop")
            if rc == 0: break
            if rows[-1].get("error") != "busy": break
            time.sleep(.2)


if __name__ == "__main__":
    main()
