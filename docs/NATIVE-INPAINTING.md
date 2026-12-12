# Option B — native Z-Image inpainting (experimental)

This branch is based on Siliconed 0.35.1. It adds a local CLI-only mask path without changing the transformer, GPU/ANE routing, or model downloads. It is not a dedicated mask-conditioned model.

Build on macOS using the reviewed build script from App: `tools/app.sh --no-open`. Run the existing tests and the new `NativeInpaintMaskTests` using `swift test --filter NativeInpaintMaskTests` from App. No Python oracle verification is required.

Launch the locally built app; select This Mac, disable remote computing and update checks, and install only built-in Z-Image Turbo Compact if needed. Make sure only the intended Siliconed instance is running (the local CLI socket is shared).

Example: use a 512x512 opaque sRGB source and matching opaque grayscale PNG (white = edit, black = preserve). Grey means partial preservation. Run:

```sh
SC="$PWD/.build/Siliconed.app/Contents/Helpers/silicontrol"
"$SC" add --model z-image --image source.png --mask mask.png --strength 0.57 --steps 8 --wait --out ./native-inpaint-test "Red dragon at the gate" 512 42
```

Size and seed are positional. This prototype is local only, Z-Image only, Euler only, one prompt and one output per call, exact matching sizes, maximum 2048 per side (existing format rules still apply), opaque source. Use a pre-feathered grayscale mask for soft edges. No crop/resizing, no native GUI mask drawing, no history/reuse persistence for the mask yet; repeat via CLI with original input files. Black regions are copied from the original normalized sRGB pixels after decoding, not from the VAE round trip. Original alpha, color profile, high bit depth and document metadata are not preserved by the current RGB pipeline.

Test black, white, rectangular and feathered masks, compare white-mask and no-mask renders at the same seed, compare preserved RGB pixels, and benchmark with ANE off/on. No-mask behavior should remain unchanged. True model quality and performance are unverified until tested on Apple Silicon.

Krita integration will be a separately installed Option B plugin, with its own identifier and action. Keep Option A unchanged. Build and verify this CLI before installing the bridge. Do not run both Siliconed application versions concurrently.
