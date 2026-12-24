# Standalone inference server — Option C, milestone 0.3.1

Experimental branch: `feature/standalone-inference-server`. This experimental server supports managed on-demand lifecycle and the validated Z-Image/Qwen inference protocol; native lifecycle accepted on the M1 Pro; v0.3.1 native cache recovery acceptance remains pending. The GUI and its normal CLI behavior are unchanged unless a client explicitly opts into the headless socket.

## Architecture

```
silicontrol (SILICONED_HEADLESS_SOCKET explicitly set)
    -> private Unix socket (~/.siliconed-server/control.sock)
    -> siliconed-server (foreground or user-managed launchd, no GUI lifecycle)
    -> EngineWorker -> silicore-server -> Core AI / Metal / Neural Engine
```

The server uses the existing installed model store, moved-library pointer, accepted-license records, worker protocol, memory budget/fuse, model preflight and PNG encoding. No model downloads, Python oracle, app launch, remote computing, HTTP listener, updater or license auto-acceptance. The existing engine can still verify shared files and refuse/remove corrupt files as designed. Prefer the same reviewed installed weights. Quit the GUI before the first test; do not install, move or delete models while the daemon runs. This milestone does not change the GUI or worker's model management.

## Build on Apple Silicon

Use Xcode 27 / macOS 27. Keep the existing GUI worktree and application unchanged.

From the standalone branch worktree:

```sh
cd App
swift build -c release --product siliconed-server
swift build -c release --product silicontrol
swift build -c release --product silicore-server
BIN="$(swift build -c release --show-bin-path)"
"$BIN/siliconed-server"
```

Leave the foreground terminal running. The worker is launched lazily on the first accepted render; restarting the daemon discards its session history. Ctrl-C/SIGTERM stops the worker through its input pipe and removes the private socket. A stale socket after a crash is handled on the next start; a second server cannot take over a live daemon's lock. The foreground command does not install a launchd job or enable idle timeout.

In a second terminal, in the same worktree's App directory:

```sh
BIN="$(swift build -c release --show-bin-path)"
SC="$BIN/silicontrol"
export SILICONED_HEADLESS_SOCKET="$HOME/.siliconed-server/control.sock"
"$SC" status
mkdir -p "$HOME/siliconed-server-test"
OUT="$HOME/siliconed-server-test"
"$SC" add --model z-image --steps 8 --batch 1 -- "Red dragon at the gate" 512x512 42
# Replace t1 with the job returned by add:
"$SC" wait t1 --out "$OUT"
```

Once the first render is complete, try image-to-image with the absolute path of the exported PNG:

```sh
"$SC" add --model z-image --image "/absolute/path/to/source.png" --strength 0.57 \
  --steps 8 --wait --out "$OUT" -- "A red dragon guarding the gate" 512x512 42
```

During a longer generation, use another terminal with the same environment and run `"$SC" status` and `"$SC" cancel tN`. Cancel is a request to the dedicated worker; the job stays active until its actual terminal event. A cancel racing with a finished render can legitimately collect a completed image. A second render is refused while the active job is draining.

The headless worker now has its own process name (`silicore-server`) and generated assets in `~/Library/Caches/Siliconed-server/functions`. The original `silicore-worker` is intentionally not used by this server: different binaries under the same process name can collide in Core AI’s specialization cache and report `nilError`. A new standalone worker Mach-O UUID invalidates only its own generated assets and process-specific specializations using the upstream cache helpers; the GUI cache and model weights remain untouched. The first run may compile Core AI programs. To compare GPU only, stop the server and start it with `--gpu-only`. The default is GPU + Neural Engine. You may optionally set `SILICONED_MEMORY_BUDGET_GB=22` before starting it; the app's existing range is enforced. Do not simultaneously run ComfyUI or the GUI-backed Siliconed engine for this initial benchmark.

If a client is explicitly pointed at the headless socket and it is absent, the client returns `server_not_running`; it never opens Siliconed.app. Unset `SILICONED_HEADLESS_SOCKET` to restore normal GUI behavior. Do not set `SILICONED_ROOT` to the runtime socket folder: it names the original model library's local folder, not the socket.

## Core AI compilation cache recovery (v0.3.1)

On Dec 20, 2026, both the GUI and standalone Qwen paths showed `_GenericObjCError: nilError` during denoising. Resetting their separate Core AI caches restored each path. The cause of the stale cache itself was not established.

The server now handles that exact typed internal failure once per job, only before any image was emitted and if no cancellation was requested. It retires the old idle worker, waits for its exit/read cleanup, invalidates **only** `~/Library/Caches/Siliconed-server/compiled-for`, and uses the existing worker startup path to retire standalone generated assets and specializations. The retried request retains the original job ID, seeds, prompt, strength and decoded inputs. No retry for generic failures, memory/disk/license errors, cancellations, or partially completed batches. If the retry fails, return its error normally; do not loop. The running row exposes `recovery: "resetting" | "retrying"` and `recovery_attempts`; terminal job metadata includes the count. The active slot stays reserved, status remains responsive, stop/idle shutdown is blocked and cancel during reset prevents a retry.

Manual reset works while stopped or while an idle server is running, without starting a stopped server or changing the current session:

```sh
"$SC" server reset-cache
# Optional PATH alias, using the newly built CLI:
ln -s "$SC" "$HOME/.local/bin/siliconed-reset-cache"
siliconed-reset-cache
```

A successful response includes `cache_reset_pending: true`: marker invalidation is immediate, actual erasure/recompilation occurs at the next worker launch. Busy reset is refused; the offline path takes the daemon's exclusive lock. The paths for the app's Option A cache and model store are not targets. No global Core AI cache deletion or model download. Recompilation may take longer than usual.

Krita Bridge v0.6.2 displays recovery progress and adds an idle-only **Reset Compilation Cache…** control. It verifies `cache_recovery_protocol: 1` before sending reset. Existing lifecycle/headless protocols remain version 1, so earlier clients still render; use the new CLI and server for reset.

After building all three products, quit Option A and stop the server, then run the optional Mac-side smoke test (no Python oracle):

```sh
python3 tools/headless-cache-smoke.py "$BIN"
# Optional: check busy refusal and actual Qwen recompilation with the licensed installed model:
python3 tools/headless-cache-smoke.py "$BIN" --render
# Pure Swift tests, no model/oracle:
swift test --filter StandaloneCacheRecoveryTests
```

The smoke test checks explicit reset, isolation of the GUI marker, and the optional native render path. It does not deliberately corrupt a real Core AI cache; automatic recovery on a genuine failure still needs native verification. Keep the GUI closed during these tests.

## Managed background service (v0.3.0)

Stop any old foreground daemon before upgrading. From the built App directory:

```sh
BIN="$(swift build -c release --show-bin-path)"
SC="$BIN/silicontrol"
"$SC" help headless
"$SC" server status
"$SC" server start --idle-seconds 300
"$SC" server status
"$SC" server stop
```

Management commands always use the fixed account-local headless socket, irrespective of a shell's GUI settings. They do not launch the GUI. The launchd job is bootstrapped **only on explicit start** into the current GUI login domain (no sudo); its plist lives under `~/.siliconed-server`, not in LaunchAgents, with RunAtLoad/KeepAlive false. It does not start on login or restart itself after idle exit. The native worker remains lazy. Repeated start uses the existing session and updates the managed idle timeout rather than creating a second daemon. Foreground mode remains available, with idle timeout off; a managed start against a foreground instance reuses it without changing its timeout. The managed service uses the standard library and GPU + ANE configuration; use foreground for custom environment overrides or GPU-only tests.

- Default idle interval: 300 seconds; 0 disables; CLI accepts 10–86400 seconds. Inactivity is measured with a monotonic clock from startup or the latest accepted job, job completion or result collection, not from passive status polling. No idle shutdown during rendering, wait or draining result rows.
- Stop is cooperative, session-pinned, and refused while active or exporting. Cancel the generation explicitly if needed and wait for its terminal verdict. A stopped daemon frees its worker and process resources; exported images remain, but unexported in-memory results and job IDs do not survive stop/idle exit.
- Native start/stop/status aliases may be created as symlinks to the new silicontrol executable:

```sh
mkdir -p "$HOME/.local/bin"
for cmd in siliconed-start siliconed-stop siliconed-status; do
    ln -s "$SC" "$HOME/.local/bin/$cmd"
done
```

Ensure ~/.local/bin is on PATH. Do not overwrite existing scripts without reviewing them. These names call the same CLI's service manager without requiring SILICONED_HEADLESS_SOCKET. The existing low-level CLI commands still require the explicit socket variable.

- Krita Bridge 0.6.1 offers Start/Stop/Refresh, automatic start on Generate/Edit (default on in Option C only), and idle minutes (default 5, 0 off). No start at Krita launch, backend selection or status refresh. No auto-restart of an already submitted job after daemon loss. The bridge verifies the local lifecycle capability before sending management commands.
- The private service log is `~/.siliconed-server/server.log`. Diagnose launchd registration with `launchctl print gui/$(id -u)/com.otakukaiju.siliconed.local-server`. If relocating the worktree, first stop it using the CLI, confirm stopped, then unregister the old inactive job with `launchctl bootout gui/$(id -u)/com.otakukaiju.siliconed.local-server`. Rebuilding in the existing directory needs no re-registration. The CLI never boots out or force-kills a job automatically.
- Keep the GUI engine closed while using headless inference; stop the standalone server before switching to GPU-heavy Option A usage to avoid competing for unified memory.

Optional Mac-side lifecycle smoke (no weights or Python inference oracle; stop the existing server first):

```sh
python3 tools/headless-lifecycle-smoke.py "$BIN"
# additionally validate a real installed Z-Image render and busy stop refusal:
python3 tools/headless-lifecycle-smoke.py "$BIN" --render
```

## Qwen Turbo (non-commercial benchmark)

Use the existing installed, previously reviewed Qwen Turbo weights and accepted license. No model download or license bypass is provided. Native Qwen editing is reference conditioning, not strength-based img2img.

```sh
"$SC" add --model qwen-image-2.1 --steps 8 --wait --out "$OUT" -- "An illustrated fantasy castle" 512x512 42
"$SC" add --model qwen-image-2.1 --ref "/absolute/path/to/source.png" --steps 8 --wait --out "$OUT" -- "Cover the village in snow" 512x512 42
```

Repeat `--ref` up to three times; the first reference is the image being edited. Specify dimensions explicitly to control output aspect ratio (default 1024 square in this milestone). The engine's existing memory checks and reference preparation still govern the render.

## Scope and acceptance

- Z-Image Turbo: text-to-image and img2img, 512–1024 per side (multiples of 16), 4–12 steps.
- Qwen-Image-2.1 Turbo: text-to-image and instruction editing via 1–3 `--ref` images, 512–1024 per side (multiples of 32), exactly the model's published 8 steps. `--image` and `--strength` are not valid for Qwen. Both models default to 1024 × 1024 when no size is specified and accept native batches of 1–8. Input files must be regular images ≤64 MiB and ≤4096 × 4096 pixels; no image-history IDs yet. The model card labels Qwen Research (non-commercial); existing accepted-license records are required, and this update does not grant commercial usage rights.
- One active job (no server-side waiting queue); the existing bridge already has a local queue.
- Status uses actual worker events and Engine.Progress. Pre-render specialization/measurement activity is exposed by the worker's `preparing` callback (`compiling`, `preparing.at`, `preparing.of`); the denoising fraction can remain zero until the first render event. `last_job` exposes the last retained terminal result (including errors), and render failures are printed in the server terminal.
- Results are stored as PNG data for the latest four completed jobs (session-only) and only exported explicitly by `wait --out` or `add --wait --out`. Existing files are never overwritten; outputs use unique filenames. Output directories must already exist. No image history survives restart.
- Job IDs are per daemon session. `status` reports `session_id` and `headless_protocol: 1`; clients may pass `--session SESSION_ID` immediately after `status`, `add`, `wait`, or `cancel` to reject stale jobs after a restart. `silicontrol help headless` reports local CLI capability without contacting the server or launching the app. No automatic reconnect/retry across daemon restarts.
- The `status`, `add`, `wait`, `cancel` fields deliberately follow the existing CLI. Krita Bridge v0.6.0 and later use the session-aware protocol; v0.6.1 uses lifecycle_protocol: 1 for managed service commands. Keep the normal GUI CLI path unchanged; actual Krita validation remains a user-side gate.
- Model/license management is performed separately in the existing app. Unsupported flags and commands fail rather than silently falling back to the GUI.
- Larger/adaptive resolutions, LoRA support, full CLI parity, queue/reconnect/cleanup hardening and native mask integration are later milestones.
- A same-account local client is trusted to read an image and export to an existing directory. The private socket requires same-user peers and is inaccessible to other users. No TCP port is opened.

Run the smoke tool below after building. It verifies the socket and no-GUI-fallback contract without weights; `--render` additionally exercises native generation and checks the exported PNG headers, dedicated worker identity and a 512-to-1024 resolution change after img2img.

```sh
python3 tools/headless-smoke.py "$BIN"
python3 tools/headless-smoke.py "$BIN" --render
# Optional native cancellation test as well:
python3 tools/headless-smoke.py "$BIN" --render --cancel
# Optional, only with already installed Qwen Turbo weights and accepted license (non-commercial test):
python3 tools/headless-smoke.py "$BIN" --render --qwen
```

With a server already running, the smoke tool refuses to start another. Start no separate server for this test; the script starts and stops its own. Actual Core AI performance and image quality are Mac-side validation gates.
