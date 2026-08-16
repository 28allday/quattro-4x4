#!/usr/bin/env bash
#
# Quattro 4x4 installer — AI image upscaler plugin for the Omarchy shell.
#
#   curl -fsSL https://raw.githubusercontent.com/28allday/quattro-4x4/main/install.sh | bash
#
# What it does:
#   1. Registers the shell plugin (omarchy plugin add).
#   2. Installs the dependencies, by handing off to the plugin's own
#      upscale.sh: the AUR backend realesrgan-ncnn-vulkan-bin (prebuilt
#      binary + model weights, Vulkan so it runs on AMD, NVIDIA and Intel
#      alike) plus zenity, libnotify, xdg-utils, imagemagick and jq.
#   3. Enables the plugin and places the bar icon.
#   4. Installs the Nautilus right-click entry.
#
# Everything here is optional convenience. `omarchy plugin add` on its own
# works too: the panel probes at runtime, says what is missing and offers to
# install it, so this script just saves you that round trip.
#
# Overrides:
#   QUATTRO4X4_REPO=user/repo   register the plugin from a different repo
set -euo pipefail

REPO="${QUATTRO4X4_REPO:-28allday/quattro-4x4}"
PLUGIN_ID="nosignal.quattro4x4"

# Resolve the clone dir when run from one; empty when curl-piped, since
# BASH_SOURCE is then /dev/stdin or unset. manifest.json is the marker that
# says "this really is the repo" rather than some unrelated directory.
SCRIPT_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [ -f "$SCRIPT_DIR/manifest.json" ] || SCRIPT_DIR=""
fi
BACKEND_PKG="realesrgan-ncnn-vulkan-bin"

say() { printf '%s\n' "$*"; }

# ---- 0. Omarchy quattro desktop required -----------------------------------
# The whole UI is an omarchy-shell plugin; there is nothing to install on a
# box without it.
if ! command -v omarchy-shell >/dev/null 2>&1 \
   && [ ! -x /usr/share/omarchy/bin/omarchy-shell ]; then
  say "No omarchy-shell found — Quattro 4x4 is an omarchy-shell (Omarchy 4)"
  say "plugin and cannot run here. For CLI upscaling on any box, install"
  say "$BACKEND_PKG from the AUR and use it directly."
  exit 1
fi

OMARCHY="omarchy"
command -v omarchy >/dev/null 2>&1 || OMARCHY="/usr/share/omarchy/bin/omarchy"

# ---- 1. shell plugin -------------------------------------------------------
# Registered FIRST, before dependencies, so that upscale.sh is on disk and can
# be the single place the dependency list lives — see step 2. An existing
# install (including a dev symlink) is left alone; `omarchy plugin update`
# handles updates.
if [ ! -e "$HOME/.config/omarchy/plugins/$PLUGIN_ID" ]; then
  say "Registering the shell plugin…"
  "$OMARCHY" plugin add "https://github.com/$REPO.git" --yes
fi

# ---- 2. dependencies -------------------------------------------------------
# Delegated to `upscale.sh install-deps` rather than duplicated here: the panel
# offers the very same one-click install for anyone who skipped this script and
# used `omarchy plugin add` directly, and two copies of the list would drift.
# It installs the AUR backend and any missing repo packages (zenity, libnotify,
# xdg-utils, imagemagick, jq). stdin comes from /dev/tty so the sudo and AUR
# password prompts work under curl | bash. Non-fatal: the panel shows setup
# help and an Install button if anything is still missing.
DEPS_SH=""
for cand in \
  "${SCRIPT_DIR:-}/upscale.sh" \
  "$HOME/.config/omarchy/plugins/$PLUGIN_ID/upscale.sh"; do
  [ -n "$cand" ] && [ -f "$cand" ] && { DEPS_SH="$cand"; break; }
done

if [ -n "$DEPS_SH" ]; then
  say "Checking dependencies…"
  # Reading stdin from /dev/tty is what lets sudo prompt under `curl | bash`,
  # where stdin is the downloaded script. Guarded because /dev/tty does not
  # exist without a controlling terminal — over SSH without a tty, or in CI,
  # an unguarded redirect fails the step outright.
  # Test by actually opening it: /dev/tty passes -r on permissions alone, but
  # opening it fails with ENXIO when the process has no controlling terminal.
  if : 2>/dev/null </dev/tty; then
    deps_ok=0; bash "$DEPS_SH" install-deps </dev/tty || deps_ok=1
  else
    deps_ok=0; bash "$DEPS_SH" install-deps || deps_ok=1
  fi
  [ "$deps_ok" -eq 0 ] || \
    say "Some dependencies are still missing — the panel will offer to install them."
else
  say "Could not locate upscale.sh — open the panel and use Install everything."
fi

# ---- 3. enable the plugin --------------------------------------------------
# A previous install leaves a stale plugins[] self-reference in shell.json
# that makes `plugin enable` report ok WITHOUT placing the bar widget.
# Disabling first clears it (harmless when the plugin was never enabled);
# skip when already enabled so a re-run doesn't move a user-placed widget.
# An already-enabled plugin is left untouched: `plugin enable <id> right` on
# a placed widget MOVES it, so re-running the installer would yank an icon
# the user had repositioned back to the right section.
status="$("$OMARCHY" plugin list 2>/dev/null | awk -v id="$PLUGIN_ID" '$1==id{print $2}')"
if [ "$status" != "enabled" ]; then
  "$OMARCHY" plugin disable "$PLUGIN_ID" >/dev/null 2>&1 || true
  "$OMARCHY" plugin enable "$PLUGIN_ID" right 2>/dev/null \
    || say "Enable it from Setup › Plugins (or: omarchy plugin enable $PLUGIN_ID)"
fi

# ---- 4. Nautilus right-click -----------------------------------------------
# "Upscale with Quattro 4x4" on an image summons the panel with that file
# staged. Ships from the clone when we are running in one, otherwise from the
# plugin dir that step 1 registered, otherwise fetched — one source of
# truth, no embedded copy to drift. nautilus-python is part of the Omarchy
# base install, so nothing extra is needed for this to load.
if command -v nautilus >/dev/null 2>&1; then
  ext_dir="$HOME/.local/share/nautilus-python/extensions"
  ext_src=""
  for cand in \
    "${SCRIPT_DIR:-}/nautilus/quattro4x4.py" \
    "$HOME/.config/omarchy/plugins/$PLUGIN_ID/nautilus/quattro4x4.py"; do
    [ -n "$cand" ] && [ -f "$cand" ] && { ext_src="$cand"; break; }
  done
  mkdir -p "$ext_dir"
  if [ -n "$ext_src" ]; then
    cp "$ext_src" "$ext_dir/quattro4x4.py"
    say "Nautilus right-click installed (Upscale with Quattro 4x4)."
  else
    ext_url="https://raw.githubusercontent.com/$REPO/main/nautilus/quattro4x4.py"
    if curl -fsSL -o "$ext_dir/quattro4x4.py.tmp" "$ext_url"; then
      mv "$ext_dir/quattro4x4.py.tmp" "$ext_dir/quattro4x4.py"
      say "Nautilus right-click installed (Upscale with Quattro 4x4)."
    else
      rm -f "$ext_dir/quattro4x4.py.tmp"
      say "Could not fetch $ext_url — skipped the Nautilus right-click entry."
    fi
  fi
  # Nautilus loads extensions once at startup; without this the entry only
  # appears after the next logout.
  nautilus -q >/dev/null 2>&1 || true
fi

say ""
say "Done. The bar icon lives in the right section; toggle the panel with:"
say "  omarchy-shell shell toggle $PLUGIN_ID"
say "Right-click any PNG, JPEG or WebP in Files to upscale it directly."
