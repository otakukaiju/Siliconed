#!/usr/bin/env python3
"""Mac-side smoke test of the standalone native server. No inference dependencies."""
import argparse
import json
import os
from pathlib import Path
import stat
import struct
import subprocess
import tempfile
import time

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bin", type=Path, help="swift build -c release --show-bin-path")
    parser.add_argument("--render", action="store_true", help="also render actual installed Z-Image weights")
    parser.add_argument("--qwen", action="store_true", help="with --render, also benchmark installed Qwen Turbo text-to-image and reference editing")
    parser.add_argument("--cancel", action="store_true", help="with --render, also test targeted native cancellation")
    args = parser.parse_args()
    if (args.cancel or args.qwen) and not args.render:
        parser.error("--cancel and --qwen require --render")
    bin_dir = args.bin.expanduser().resolve()
    server = bin_dir / "siliconed-server"
    cli = bin_dir / "silicontrol"
    for executable in [server, cli, bin_dir / "silicore-server"]:
        if not executable.is_file() or not os.access(executable, os.X_OK):
            raise SystemExit(f"Build {executable.name} first.")
    socket = Path.home() / ".siliconed-server" / "control.sock"
    env = dict(os.environ, SILICONED_HEADLESS_SOCKET=str(socket))
    def call(*argv, timeout=15):
        result = subprocess.run([str(cli), *argv], env=env, capture_output=True, text=True, timeout=timeout)
        rows = [json.loads(line) for line in result.stdout.splitlines() if line.strip()]
        assert rows, (argv, result.returncode, result.stderr)
        return result.returncode, rows
    # The capability probe is local-only even before any server is running.
    rc, rows = call("help", "headless")
    assert rc == 0 and rows[-1].get("headless_protocol") == 1, rows
    # An explicit missing socket must fail without launching the GUI.
    rc, rows = call("status")
    if rc == 0:
        raise SystemExit("Stop the running standalone server before this test.")
    assert rows[-1].get("error") == "server_not_running", rows
    with tempfile.TemporaryDirectory(prefix="siliconed-headless-smoke-") as directory:
        out = Path(directory)
        with (out / "server.log").open("w+") as log:
            p = subprocess.Popen([str(server)], env=env, stdout=log, stderr=log)
            try:
                deadline = time.monotonic() + 20
                while time.monotonic() < deadline:
                    if p.poll() is not None:
                        log.seek(0)
                        raise RuntimeError(log.read())
                    rc, rows = call("status")
                    if rc == 0:
                        break
                    time.sleep(0.2)
                else:
                    raise RuntimeError("Server startup timed out.")
                status = rows[-1]
                assert status["backend"] == "siliconed-server" and status["running"] is None, status
                assert status["worker_pid"] is None and status["neural_engine"] is True, status
                session = status["session_id"]
                assert status["headless_protocol"] == 1 and session, status
                rc, rows = call("status", "--session", session)
                assert rc == 0 and rows[-1]["session_id"] == session, rows
                for command in ("status", "add", "wait", "cancel"):
                    rc, rows = call(command, "--session", "stale-session")
                    assert rc != 0 and rows[-1].get("error") == "session_mismatch", rows
                assert stat.S_ISSOCK(socket.lstat().st_mode), socket
                assert stat.S_IMODE(socket.stat().st_mode) == 0o600
                assert socket.stat().st_uid == os.getuid()
                duplicate = subprocess.run([str(server)], env=env, capture_output=True, text=True, timeout=5)
                assert duplicate.returncode != 0, "Second server unexpectedly started."
                for argv, code in [
                    (("add", "--model", "anima", "--", "test", "512x512", "42"), "unsupported_model"),
                    (("add", "--", "test", "2048x2048", "42"), "format"),
                    (("add", "--ref", "x.png", "--", "test"), "usage"),
                    (("add", "--model", "qwen-image-2.1", "--image", "x.png", "--", "test"), "usage"),
                    (("add", "--model", "qwen-image-2.1", "--steps", "7", "--", "test", "512x512", "42"), "usage"),
                    (("add", "--model", "qwen-image-2.1", "--", "test", "720x720", "42"), "format"),
                    (("add", "--model", "qwen-image-2.1", "--ref", "a", "--ref", "b", "--ref", "c", "--ref", "d", "--", "test"), "usage"),
                    (("cancel", "t999"), "unknown_job"),
                    (("wait", "t999", "--out", directory), "unknown_job"),
                ]:
                    rc, rows = call(*argv)
                    assert rc != 0 and rows[-1].get("error") == code, (argv, rows)
                assert call("status")[1][-1]["worker_pid"] is None
                print("PASS: private socket, single instance, idle status, unsupported inputs, unknown job, no worker launch")
                if args.render:
                    def collect(job, seed, size=512, model="z-image", references=0):
                        rc, rows = call("wait", job, "--out", directory, timeout=1800)
                        assert rc == 0 and rows[-1]["jobs"][0]["outcome"] == "done", rows
                        image, = [row for row in rows if row.get("type") == "image"]
                        assert image["job"] == job and image["seed"] == seed, image
                        assert image["model"] == model and image["references"] == references and image["edit"] == bool(references), image
                        path = Path(image["path"])
                        assert path.parent.resolve() == out.resolve(), path
                        with path.open("rb") as handle:
                            header = handle.read(24)
                        assert header[:8] == b"\x89PNG\r\n\x1a\n" and struct.unpack(">II", header[16:24]) == (size,size), image
                        return path
                    rc, rows = call("add", "--model", "z-image", "--steps", "8", "--", "Red dragon at the gate", "512x512", "42")
                    assert rc == 0, rows
                    first = collect(rows[-1]["job"], 42)
                    rc, rows = call("add", "--model", "z-image", "--image", str(first), "--strength", "0.57", "--", "Snowy castle gate", "512x512", "43")
                    assert rc == 0, rows
                    collect(rows[-1]["job"], 43)
                    print("PASS: actual native Z-Image text-to-image and img2img, 512x512 PNG exports")
                    # Regression: the same worker must survive a resolution change after img2img.
                    pid = call("status")[1][-1]["worker_pid"]
                    assert pid, "Expected a live standalone worker."
                    comm = subprocess.check_output(["ps", "-ww", "-p", str(pid), "-o", "comm="], text=True).strip()
                    assert Path(comm).name == "silicore-server", comm
                    rc, rows = call("add", "--model", "z-image", "--steps", "8", "--", "Detailed fantasy castle environment", "1024x1024", "42")
                    assert rc == 0, rows
                    collect(rows[-1]["job"], 42, 1024)
                    status = call("status")[1][-1]
                    assert status["worker_pid"] == pid and status["last_job"]["outcome"] == "done", status
                    log.flush()
                    log.seek(0)
                    assert "Core AI\'s first call failed" not in log.read(), "Core AI witness failed."
                    print("PASS: isolated worker identity and 512 -> 1024 resolution change")
                    if args.qwen:
                        qwen = "qwen-image-2.1"
                        rc, rows = call("add", "--model", qwen, "--steps", "8", "--", "Illustration of a red dragon guarding a castle gate", "512x512", "42")
                        assert rc == 0, rows
                        collect(rows[-1]["job"], 42, model=qwen)
                        rc, rows = call("add", "--model", qwen, "--ref", str(first), "--steps", "8", "--", "Cover the castle and surrounding land in snow", "512x512", "43")
                        assert rc == 0, rows
                        collect(rows[-1]["job"], 43, model=qwen, references=1)
                        print("PASS: Qwen Turbo text-to-image and one-reference instruction editing")
                    if args.cancel:
                        rc, rows = call("add", "--model", "z-image", "--steps", "8", "--batch", "2", "--", "Stormy castle", "512x512", "44")
                        assert rc == 0, rows
                        job = rows[-1]["job"]
                        rc, rows = call("cancel", job)
                        assert rc == 0 and (rows[-1].get("stopped") == job or job in rows[-1].get("already_finished", [])), rows
                        rc, rows = call("wait", job, "--out", directory, timeout=900)
                        terminal = rows[-1]["jobs"][0]
                        assert terminal["job"] == job and terminal["outcome"] in ("stopped", "done"), rows
                        assert call("status")[1][-1]["running"] is None
                        print("PASS: targeted cancellation or completion race, terminal:", terminal["outcome"])
            except Exception:
                log.flush()
                log.seek(0)
                print(log.read())
                raise
            finally:
                if p.poll() is None:
                    p.terminate()
                    try:
                        p.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        p.kill()
                        p.wait()
        assert not socket.exists(), "Server left its socket after shutdown."
        rc, rows = call("status")
        assert rc != 0 and rows[-1].get("error") == "server_not_running", rows
        print("PASS: clean shutdown and fail-closed CLI")

if __name__ == "__main__":
    main()
