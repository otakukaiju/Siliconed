"""Independent Krita bridge for Siliconed native masking. No network or AI Diffusion hooks."""
import os
import sys
import tempfile
from pathlib import Path

from krita import Extension, Krita
from PyQt5.QtCore import QByteArray, QProcess, Qt
from PyQt5.QtGui import QImage
from PyQt5.QtWidgets import (
    QDialog, QDialogButtonBox, QDoubleSpinBox, QFileDialog, QFormLayout,
    QHBoxLayout, QLabel, QLineEdit, QMessageBox, QPushButton, QVBoxLayout,
)

GROUP = "siliconed_native_mask"


class RenderWaitDialog(QDialog):
    # Prevent Esc/close from destroying the process while the local engine is still rendering.
    def reject(self):
        pass

    def closeEvent(self, event):
        event.ignore()


class NativeMaskExtension(Extension):
    def __init__(self, parent):
        super().__init__(parent)
        self.busy = False

    def setup(self):
        pass

    def createActions(self, window):
        action = window.createAction(
            "siliconed_native_mask_edit",
            "Siliconed B: Refine Selection (Native Mask)",
            "tools/scripts",
        )
        action.triggered.connect(self.edit_selection)

    def error(self, text):
        QMessageBox.warning(None, "Siliconed B", str(text))

    def options(self, parent, app):
        dialog = QDialog(parent)
        dialog.setWindowTitle("Siliconed B — Native Mask")
        form = QFormLayout(dialog)
        path = QLineEdit(app.readSetting(GROUP, "cli", ""))
        path.setPlaceholderText("Path to the Option B silicontrol executable")
        browse = QPushButton("Browse…")
        line = QHBoxLayout()
        line.addWidget(path)
        line.addWidget(browse)

        def choose():
            chosen, _ = QFileDialog.getOpenFileName(dialog, "Select Option B silicontrol", path.text())
            if chosen:
                path.setText(chosen)

        browse.clicked.connect(choose)
        form.addRow("CLI", line)
        prompt = QLineEdit()
        prompt.setPlaceholderText("Red dragon at the gate")
        form.addRow("Prompt", prompt)
        strength = QDoubleSpinBox()
        strength.setRange(0.13, 1.0)
        strength.setSingleStep(0.05)
        strength.setDecimals(2)
        strength.setValue(0.57)
        form.addRow("Strength", strength)
        seed = QLineEdit("42")
        form.addRow("Seed", seed)
        form.addRow(QLabel("8 steps • Z-Image Turbo • white selection edits"))
        buttons = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
        buttons.accepted.connect(dialog.accept)
        buttons.rejected.connect(dialog.reject)
        form.addRow(buttons)
        prompt.setFocus()
        if dialog.exec_() != QDialog.Accepted:
            return None
        cli = os.path.realpath(os.path.expanduser(path.text().strip()))
        if not os.path.isfile(cli) or not os.access(cli, os.X_OK):
            raise ValueError("Select an executable silicontrol from the Option B app bundle.")
        if not prompt.text().strip():
            raise ValueError("Enter a prompt.")
        if not seed.text().strip().isdigit():
            raise ValueError("Seed must be an unsigned integer.")
        number = int(seed.text().strip())
        if number > 4294967295:
            raise ValueError("Seed must be at most 4294967295.")
        app.writeSetting(GROUP, "cli", cli)
        return cli, prompt.text().strip(), strength.value(), number

    def edit_selection(self):
        if self.busy:
            return
        app = Krita.instance()
        doc = app.activeDocument()
        if not doc:
            self.error("Open an image first.")
            return
        parent = app.activeWindow().qwindow() if app.activeWindow() else None
        try:
            if sys.byteorder != "little" or doc.colorModel() != "RGBA" or doc.colorDepth() != "U8":
                raise ValueError("Prototype requires an RGB/Alpha 8-bit document.")
            profile = doc.colorProfile().lower()
            if not ("srgbtrc" in profile or profile in ("srgb", "srgb built-in", "srgb iec61966-2.1")):
                raise ValueError("Prototype requires an ordinary nonlinear sRGB profile (not wide gamut or linear).")
            w, h = doc.width(), doc.height()
            if not (512 <= w <= 2048 and 512 <= h <= 2048 and w % 16 == 0 and h % 16 == 0):
                raise ValueError("Canvas must be 512–2048 per side, each side a multiple of 16.")
            if not doc.selection():
                raise ValueError("Draw a selection first.")
            opts = self.options(parent, app)
            if opts is None:
                return
            cli, prompt, strength, seed = opts
            doc.waitForDone()
            selection = doc.selection()
            if not selection:
                raise ValueError("Selection is no longer available.")
            mask = bytes(selection.pixelData(0, 0, w, h))
            if len(mask) != w * h or not any(mask):
                raise ValueError("Selection has no editable pixels on the canvas.")
            original = bytes(doc.pixelData(0, 0, w, h))
            if len(original) != w * h * 4 or original[3::4].count(255) != w * h:
                raise ValueError("Composite must be fully opaque. Add a background layer if necessary.")
            # Qt's ARGB32 on little endian is the BGRA layout of Krita's integer RGBA.
            with tempfile.TemporaryDirectory(prefix="siliconed-b-") as folder:
                base = Path(folder)
                source_path, mask_path = base / "source.png", base / "mask.png"
                output = base / "out"
                output.mkdir()
                source = QImage(original, w, h, 4 * w, QImage.Format_ARGB32).copy()
                source = source.convertToFormat(QImage.Format_RGB32)
                # Encode mask as opaque RGB (identical channel values); do not use the alpha channel.
                mask_rgba = bytearray(b"\xff" * (4 * w * h))
                for channel in range(3):
                    mask_rgba[channel::4] = mask
                mask_image = QImage(bytes(mask_rgba), w, h, 4 * w, QImage.Format_RGB32).copy()
                if not source.save(str(source_path), "PNG") or not mask_image.save(str(mask_path), "PNG"):
                    raise RuntimeError("Could not write temporary PNGs.")

                self.busy = True
                try:
                    self.run_cli(parent, cli, [
                        "add", "--model", "z-image", "--image", str(source_path),
                        "--mask", str(mask_path), "--strength", str(strength),
                        "--steps", "8", "--wait", "--out", str(output),
                        "--", prompt, "{}x{}".format(w, h), str(seed),
                    ])
                    images = [p for p in output.iterdir() if p.suffix.lower() == ".png" and p.is_file()]
                    if len(images) != 1:
                        raise RuntimeError("Expected one generated PNG, found {}.".format(len(images)))
                    generated = QImage(str(images[0])).convertToFormat(QImage.Format_ARGB32)
                    if generated.isNull() or (generated.width(), generated.height()) != (w, h):
                        raise RuntimeError("Result dimensions differ from the source.")
                    if generated.bytesPerLine() != w * 4:
                        raise RuntimeError("Unexpected PNG row layout.")
                    pointer = generated.constBits()
                    pointer.setsize(w * h * 4)
                    pixels = bytearray(pointer.asstring(w * h * 4))
                    # Siliconed has ALREADY composited soft boundaries. Using the selection as alpha
                    # again would double-feather. Put the composited pixels at full opacity wherever
                    # mask > 0, and leave all other pixels transparent.
                    coverage = bytes(255 if value else 0 for value in mask)
                    pixels[3::4] = coverage
                    # Do not modify the document if the captured projection is stale.
                    if app.activeDocument() != doc or doc.width() != w or doc.height() != h:
                        raise RuntimeError("The active document changed; result not applied.")
                    doc.waitForDone()
                    if bytes(doc.pixelData(0, 0, w, h)) != original:
                        raise RuntimeError("The document changed during inference; result not applied.")
                    node = doc.createNode("Siliconed B — Native Inpaint", "paintlayer")
                    if node is None:
                        raise RuntimeError("Could not create a paint layer.")
                    root = doc.rootNode()
                    children = root.childNodes()
                    if not root.addChildNode(node, children[-1] if children else None):
                        raise RuntimeError("Could not insert a paint layer.")
                    if not node.setPixelData(QByteArray(bytes(pixels)), 0, 0, w, h):
                        node.remove()
                        raise RuntimeError("Could not write the generated pixels.")
                    doc.setActiveNode(node)
                    doc.refreshProjection()
                finally:
                    self.busy = False
        except Exception as exc:
            self.error(exc)

    @staticmethod
    def run_cli(parent, cli, arguments):
        # A modal wait protects the captured canvas; QProcess uses argument arrays, never a shell.
        dialog = RenderWaitDialog(parent)
        dialog.setWindowTitle("Siliconed B — Rendering")
        dialog.setWindowModality(Qt.ApplicationModal)
        dialog.setWindowFlag(Qt.WindowCloseButtonHint, False)
        layout = QVBoxLayout(dialog)
        status = QLabel("Rendering in Siliconed…\nKeep the Option B app open. Only the local CLI is used.")
        layout.addWidget(status)
        process = QProcess(dialog)
        process.setProgram(cli)
        process.setArguments(arguments)
        result = {"error": None, "code": None, "status": None}

        def failed(error):
            if error == QProcess.FailedToStart:
                result["error"] = process.errorString()
                dialog.done(QDialog.Rejected)

        def finished(code, exit_status):
            result["code"] = code
            result["status"] = exit_status
            dialog.done(QDialog.Accepted)

        process.errorOccurred.connect(failed)
        process.finished.connect(finished)
        # Start only after the modal event loop begins. Disable Esc closing while the job runs.
        from PyQt5.QtCore import QTimer
        QTimer.singleShot(0, process.start)
        dialog.exec_()
        if result["error"]:
            raise RuntimeError(result["error"])
        if result["status"] != QProcess.NormalExit or result["code"] != 0:
            stderr = bytes(process.readAllStandardError()).decode("utf-8", "replace")
            stdout = bytes(process.readAllStandardOutput()).decode("utf-8", "replace")
            raise RuntimeError("Native CLI failed.\n" + (stderr or stdout)[-2000:])


Krita.instance().addExtension(NativeMaskExtension(Krita.instance()))
