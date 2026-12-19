# Standalone inference server — Option C, milestone 0.2.1

Experimental branch: `feature/standalone-inference-server`. This is a first native server slice, **not** a release or a fully compatible replacement for the Krita Bridge. The GUI and its normal CLI behavior are unchanged unless a client explicitly opts into the headless socket.

## Architecture

```
silicontrol (SILICONED_HEADLESS_SOCKET explicitly set)
    -> private Unix socket (~/.siliconed-server/control.sock)
    -> siliconed-server (foreground Swift executable, no GUI lifecycle)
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

Leave the foreground terminal running. The worker is launched lazily on the first accepted render; restarting the daemon discards its session history. Ctrl-C/SIGTERM stops the worker through its input pipe and removes the private socket. A stale socket after a crash is handled on the next start; a second server cannot take over a live daemon's lock. No launchd or background installation is performed.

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
- The `status`, `add`, `wait`, `cancel` fields deliberately follow the existing CLI. Krita Bridge v0.6.0 adds an independent headless connection setting and requires this version's session-aware protocol. Keep the normal GUI CLI path unchanged; actual Krita validation remains a user-side gate.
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
