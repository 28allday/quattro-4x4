#!/usr/bin/env bash
#
# Quattro 4x4 backend driver. Lives beside Panel.qml so it stays shellcheck-able
# and runnable by hand. The panel invokes it via Quickshell Process and parses
# the line protocol below — everything the QML needs crosses this boundary as
# single lines on stdout.
#
#   upscale.sh probe
#       One JSON object: backend path (or null), models dir, model list with
#       allowed scales, zenity availability. Never fails.
#   upscale.sh pick
#       Opens a zenity image chooser. Prints "PICK <path>" or "PICK" (cancel).
#   upscale.sh dims <input>
#       "DIMS <w> <h> <bytes>" for the panel's size preview, or bare "DIMS"
#       when it cannot be read. Never fails.
#   upscale.sh install-deps
#       Installs every missing dependency (repo packages + the AUR backend).
#       Run in a terminal — sudo and the AUR helper need a tty.
#   upscale.sh run <input> <model> <scale>
#       Streams "PROGRESS <n>" lines, then "DONE <output-path>" or
#       "ERROR <message>". Output lands beside the input as
#       <stem>_x<scale>.png and never overwrites — a taken name gets -2, -3…
#
# Overrides (dev/testing):
#   QUATTRO4X4_BACKEND=/path/to/realesrgan-ncnn-vulkan
#   QUATTRO4X4_MODELS=/path/to/models
set -euo pipefail

# The one list of everything this app shells out to, and the package that
# provides each. `probe` reports which are missing so the panel can offer an
# in-app install; `install-deps` installs them. Keeping the list here rather
# than in install.sh means a plugin installed with a bare `omarchy plugin add`
# — which never runs install.sh — can still fix itself up.
#
# zenity, libnotify and xdg-utils are the ones genuinely at risk: they are NOT
# in the Omarchy base package list. jq and imagemagick are, but a stripped box
# is cheap to check for.
#
# Format: binary:package:what breaks without it
REPO_DEPS=(
  "zenity:zenity:the Choose image file picker"
  "jq:jq:reading this probe, and the plugin's own registration"
  "identify:imagemagick:the output-size preview"
  "notify-send:libnotify:the finished notice when the panel is closed"
  "xdg-open:xdg-utils:the Open image and Open folder buttons"
)
BACKEND_PKG="realesrgan-ncnn-vulkan-bin"

# Missing entries as a JSON array. jq builds every object, so nothing here can
# corrupt the probe output. Note jq itself is on the list: if it is the thing
# missing, the whole probe emits nothing and the panel says so separately.
missing_json() {
  local dep bin rest pkg why out=()
  for dep in "${REPO_DEPS[@]}"; do
    bin="${dep%%:*}"; rest="${dep#*:}"; pkg="${rest%%:*}"; why="${rest#*:}"
    command -v "$bin" >/dev/null 2>&1 && continue
    out+=("$(jq -cn --arg bin "$bin" --arg pkg "$pkg" --arg why "$why" \
      '{bin: $bin, pkg: $pkg, why: $why}')")
  done
  [ ${#out[@]} -eq 0 ] && { echo '[]'; return 0; }
  printf '%s\n' "${out[@]}" | jq -cs '.'
}

# Install whatever is missing. Meant to be run in a terminal — pacman and the
# AUR helper both need a tty for the sudo password. Repo packages go through
# omarchy-pkg-add when it exists (it is idempotent and handles the sudo/root
# split); the backend is AUR-only, so it needs yay or paru.
cmd_install_deps() {
  local dep bin rest pkg pkgs=()
  for dep in "${REPO_DEPS[@]}"; do
    bin="${dep%%:*}"; rest="${dep#*:}"; pkg="${rest%%:*}"
    command -v "$bin" >/dev/null 2>&1 || pkgs+=("$pkg")
  done

  if [ ${#pkgs[@]} -gt 0 ]; then
    echo "Installing from the official repos: ${pkgs[*]}"
    if command -v omarchy-pkg-add >/dev/null 2>&1; then
      omarchy-pkg-add "${pkgs[@]}" || return 1
    else
      sudo pacman -S --needed --noconfirm "${pkgs[@]}" || return 1
    fi
  fi

  if ! command -v realesrgan-ncnn-vulkan >/dev/null 2>&1; then
    local helper=""
    command -v yay >/dev/null 2>&1 && helper="yay"
    [ -z "$helper" ] && command -v paru >/dev/null 2>&1 && helper="paru"
    if [ -z "$helper" ]; then
      echo "No AUR helper found. Install the upscaling backend yourself:"
      echo "  yay -S $BACKEND_PKG"
      return 1
    fi
    echo "Installing the upscaling backend from the AUR: $BACKEND_PKG"
    "$helper" -S --needed --noconfirm "$BACKEND_PKG" || return 1
  fi

  echo "Quattro 4x4 is ready. Reopen the panel."
}

find_backend() {
  if [ -n "${QUATTRO4X4_BACKEND:-}" ] && [ -x "$QUATTRO4X4_BACKEND" ]; then
    printf '%s' "$QUATTRO4X4_BACKEND"; return 0
  fi
  command -v realesrgan-ncnn-vulkan 2>/dev/null || return 1
}

# The AUR -bin package, a manual install and the upstream zip all lay models
# out differently, so probe the known homes and fall back to "any dir with
# .param files next to the binary".
find_models_dir() { # $1 = backend path
  local cand
  for cand in \
    "${QUATTRO4X4_MODELS:-}" \
    /usr/share/realesrgan-ncnn-vulkan/models \
    /usr/share/realesrgan-ncnn-vulkan \
    /opt/realesrgan/models \
    "$(dirname "$1")/models"; do
    [ -n "$cand" ] || continue
    if [ -d "$cand" ] && compgen -G "$cand/*.param" >/dev/null; then
      printf '%s' "$cand"; return 0
    fi
  done
  return 1
}

# Models the panel does not offer. realesr-animevideov3 is trained on anime
# and video frames — the wrong tool for the photographs this app is for, and
# the only reason it was ever listed was its x2/x3 weights. Hiding it costs
# nothing: it stays runnable by hand (`upscale.sh run <in>
# realesr-animevideov3 2`), the probe just stops advertising it.
HIDDEN_MODELS=(realesr-animevideov3)

is_hidden() { # $1 = model name
  local m
  for m in "${HIDDEN_MODELS[@]}"; do
    [ "$1" = "$m" ] && return 0
  done
  return 1
}

# Derive the model list from the .param files actually present. Files named
# <model>-x<N>.param are one model with per-scale weights (the binary picks
# the file from -n <model> -s <N>); anything else is fixed-scale, with the
# scale read from its trailing x<N> (default 4).
models_json() { # $1 = models dir
  local dir="$1" f base name scale
  declare -A scales
  for f in "$dir"/*.param; do
    base="$(basename "$f" .param)"
    if [[ "$base" =~ ^(.+)-x([0-9])$ ]]; then
      name="${BASH_REMATCH[1]}"; scale="${BASH_REMATCH[2]}"
    elif [[ "$base" =~ x([0-9]) ]]; then
      name="$base"; scale="${BASH_REMATCH[1]}"
    else
      name="$base"; scale=4
    fi
    is_hidden "$name" && continue
    scales["$name"]+="$scale "
  done
  # jq builds every object so a quote or backslash in a (custom) model
  # filename can't corrupt the JSON and take the whole probe down with it.
  for name in "${!scales[@]}"; do
    jq -cn --arg name "$name" --arg s "${scales[$name]}" \
      '{name: $name, scales: ($s | split(" ") | map(select(length > 0) | tonumber) | unique)}'
  # Sorted so the panel's model buttons keep a stable order and the default
  # selection is reproducible: bash associative-array iteration order is
  # unspecified, and modelIndex is positional.
  done | jq -cs 'sort_by(.name)'
}

cmd_probe() {
  local backend="" models_dir="" models='[]' zen=false
  if backend="$(find_backend)"; then
    models_dir="$(find_models_dir "$backend" || true)"
    [ -n "$models_dir" ] && models="$(models_json "$models_dir")"
  fi
  command -v zenity >/dev/null 2>&1 && zen=true
  jq -cn \
    --arg backend "$backend" \
    --arg modelsDir "$models_dir" \
    --argjson models "$models" \
    --argjson zenity "$zen" \
    --argjson missing "$(missing_json)" \
    '{backend: (if $backend == "" then null else $backend end),
      modelsDir: (if $modelsDir == "" then null else $modelsDir end),
      models: $models, zenity: $zenity, missing: $missing}'
}

# Input geometry for the panel's size preview: "DIMS <w> <h> <bytes>".
# A bare "DIMS" means "no answer" — ImageMagick missing, or a file identify
# cannot read. The panel just hides the preview line, so this never fails the
# flow. `identify` is header-only, so it is instant even on a huge TIFF.
# head -n1 because a multi-frame image (animated GIF) prints one line per frame.
cmd_dims() { # $1 = image path
  local out
  if ! command -v identify >/dev/null 2>&1 || [ ! -f "$1" ]; then
    echo "DIMS"; return 0
  fi
  out="$(identify -format '%w %h %B\n' "$1" 2>/dev/null | head -n1)" || true
  case "$out" in
    [0-9]*' '[0-9]*' '[0-9]*) printf 'DIMS %s\n' "$out" ;;
    *) echo "DIMS" ;;
  esac
}

cmd_pick() {
  local path
  path="$(zenity --file-selection --title="Choose an image to upscale" \
    --file-filter='Images | *.png *.jpg *.jpeg *.webp *.PNG *.JPG *.JPEG *.WEBP' \
    2>/dev/null || true)"
  printf 'PICK %s\n' "$path"
}

cmd_run() {
  local input="$1" model="$2" scale="$3"
  local backend models_dir
  backend="$(find_backend)" || { echo "ERROR backend not installed"; exit 0; }
  models_dir="$(find_models_dir "$backend")" || { echo "ERROR no models found"; exit 0; }
  [ -f "$input" ] || { echo "ERROR no such file: $input"; exit 0; }

  local dir stem out n=2
  dir="$(dirname "$input")"
  stem="$(basename "$input")"; stem="${stem%.*}"
  out="$dir/${stem}_x${scale}.png"
  while [ -e "$out" ]; do out="$dir/${stem}_x${scale}-$((n++)).png"; done

  # Progress goes to stderr mixed with Vulkan device chatter; keep only the
  # percentage lines and rewrite them into the line protocol. The trailing
  # `|| true` swallows the pipeline status (under pipefail a failing backend
  # would otherwise abort the whole script via set -e before we can report);
  # success is judged by the output file instead — the binary writes it only
  # when it worked.
  "$backend" -i "$input" -o "$out" -n "$model" -s "$scale" -m "$models_dir" 2>&1 \
    | { grep --line-buffered -oE '^[0-9]+\.[0-9]+%' || true; } \
    | while IFS= read -r line; do printf 'PROGRESS %s\n' "${line%\%}"; done \
    || true

  if [ -s "$out" ]; then
    printf 'DONE %s\n' "$out"
  else
    echo "ERROR upscale failed (run 'upscale.sh run' by hand to see why)"
  fi
}

case "${1:-}" in
  probe)        cmd_probe ;;
  pick)         cmd_pick ;;
  dims)         [ $# -eq 2 ] || { echo "DIMS"; exit 0; }
                cmd_dims "$2" ;;
  install-deps) cmd_install_deps ;;
  run)          [ $# -eq 4 ] || { echo "ERROR usage: run <input> <model> <scale>"; exit 0; }
                cmd_run "$2" "$3" "$4" ;;
  *)            echo "usage: upscale.sh probe|pick|dims|install-deps|run" >&2; exit 2 ;;
esac
