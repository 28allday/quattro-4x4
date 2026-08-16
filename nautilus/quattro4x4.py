"""Nautilus right-click integration for Quattro 4x4.

Adds an "Upscale with Quattro 4x4" entry to the image context menu. Quattro
4x4 is a native omarchy-shell plugin, so the entry summons its panel with the
selected image already staged — the panel opens on the picked view with the
size preview filled in, ready for the Upscale button. No terminal involved.

Only ever one file: the panel upscales a single image at a time, so the entry
hides itself for multi-selections rather than silently acting on just one of
them. It also hides for formats the backend cannot read — realesrgan-ncnn-
vulkan takes PNG, JPEG and WebP, and nothing else.

`summon` rather than `toggle`: toggle would CLOSE the panel if it happened to
be open already, which is the opposite of what a right-click should do. summon
opens it, or re-points an open panel at the newly chosen file.

Note on resolution: the Nautilus process inherits the graphical session's
PATH, which may not include Omarchy's bin dir, so omarchy-shell is resolved
to an absolute path — PATH first, then the known install locations.

Installed to ~/.local/share/nautilus-python/extensions/ by Quattro 4x4's
install.sh on Omarchy desktops.
"""

import json
import os
import shutil

from gi import require_version

require_version("Nautilus", "4.1")

from gi.repository import GObject, Gio, Nautilus

PLUGIN_ID = "nosignal.quattro4x4"

# What realesrgan-ncnn-vulkan can actually read. Kept in step with the zenity
# filter in upscale.sh — offering a TIFF here would only produce a failed run.
SUPPORTED_TYPES = frozenset(
    (
        "image/png",
        "image/jpeg",
        "image/webp",
    )
)


def _resolve(name, fallbacks):
    """Find an executable by PATH, then by a list of absolute fallback paths."""
    found = shutil.which(name)
    if found:
        return found
    for path in fallbacks:
        if path and os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


def _shell_binary():
    home = os.path.expanduser("~")
    fallbacks = [
        "/usr/share/omarchy/bin/omarchy-shell",
        os.path.join(home, ".local", "share", "omarchy", "bin", "omarchy-shell"),
    ]
    return _resolve("omarchy-shell", fallbacks)


class Quattro4x4Action(GObject.GObject, Nautilus.MenuProvider):
    def _launch(self, path):
        shell = _shell_binary()
        if not shell:
            return
        payload = json.dumps({"path": path})
        Gio.Subprocess.new(
            [shell, "shell", "summon", PLUGIN_ID, payload],
            Gio.SubprocessFlags.NONE,
        )

    def _upscalable_path(self, files):
        """The one local image in the selection, or None."""
        if len(files) != 1:
            return None
        file = files[0]
        if file.is_directory() or file.get_mime_type() not in SUPPORTED_TYPES:
            return None
        location = file.get_location()
        if not location:
            return None
        # None for anything not on the local filesystem (trash, sftp, recent):
        # the backend takes a real path, not a URI.
        return location.get_path()

    def _on_activate(self, _menu, path):
        self._launch(path)

    def get_file_items(self, *args):
        # nautilus-python passes (window, files) on some versions and (files,)
        # on others; take the last positional either way.
        files = args[0] if len(args) == 1 else args[1]
        if not _shell_binary():
            return []
        path = self._upscalable_path(files)
        if not path:
            return []
        item = Nautilus.MenuItem(
            name="Quattro4x4Nautilus::upscale",
            label="Upscale with Quattro 4x4",
            icon="image-x-generic",
        )
        item.connect("activate", self._on_activate, path)
        return [item]
