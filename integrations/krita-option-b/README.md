# Krita Option B bridge (experimental)

This is a second plugin, independent of Option A and AI Diffusion. It registers the action `siliconed_native_mask_edit` (Tools > Scripts > Siliconed B: Refine Selection (Native Mask)). No existing plugin is patched, no external Python packages, no network, no changes to Krita itself.

**Test the native CLI first** with [the backend instructions](../../docs/NATIVE-INPAINTING.md). Quit the stock Siliconed app before launching the Option B build; the two app versions share the local control socket. Do not run both simultaneously. Keep remote computing and automatic updates off.

## Installation on macOS

From the repo root, with Krita closed:

```sh
DEST="$HOME/Library/Application Support/krita/pykrita"
mkdir -p "$DEST"
cp integrations/krita-option-b/siliconed_native_mask.desktop "$DEST/"
cp -R integrations/krita-option-b/siliconed_native_mask "$DEST/"
```

If the folder differs, use Krita's Settings > Manage Resources > Open Resource Folder and its `pykrita` directory. Launch Krita, enable **Siliconed B Native Mask** under Configure Krita > Python Plugin Manager, and restart. To uninstall, disable only this plugin and remove its own desktop file and package directory.

## Use

1. Open an opaque, standard nonlinear sRGB RGBA 8-bit test canvas (512–2048 pixels per side, multiples of 16).
2. Draw a normal Krita selection (rectangle, freehand, or feathered).
3. Choose Tools > Scripts > Siliconed B: Refine Selection (Native Mask).
4. Browse to the **Option B** build's `Siliconed.app/Contents/Helpers/silicontrol`, enter the prompt and strength, then OK.
5. The plugin exports the composite and selection to temporary PNGs, invokes the local CLI asynchronously, and opens a modal wait dialog. It then writes the masked result to a new top-level paint layer. The original artwork remains underneath; unselected pixels in the new layer are transparent. The selection itself is not changed.

The engine already blends feathered boundaries. The plugin avoids applying the same alpha a second time. Selection snapshots are not persisted after the job. The temporary directory is cleaned when the call finishes. To stop a render, use Siliconed's own Stop control; this plugin deliberately has no separate cancellation protocol yet.

The plugin has not been tested inside Krita 5.2.15 or on macOS. Use a copy of an artwork for the initial test. Wide-gamut, linear, high-bit-depth and transparent source canvases are intentionally refused in this first prototype.
