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
#       Installs every missing dependency: repo packages, plus the backend
#       built from source at a pinned commit, with checksum-verified model
#       weights (no AUR involved). Run in a terminal — sudo needs a tty.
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
# The upscaling backend. Not a package: the AUR's realesrgan-ncnn-vulkan-bin
# is a mutable pointer (its PKGBUILD can change between review and install).
# The EXECUTABLE IS BUILT FROM SOURCE at the exact commit pinned below —
# submodules (ncnn, libwebp, and ncnn's own) are bound by that commit's
# gitlinks — with TWO deliberate, equally pinned overrides for decoders the
# 2022 tree vendors with known input-reachable CVEs: libwebp is checked out
# at its v1.6.0 release commit (the gitlink predates the CVE-2023-4863
# out-of-bounds-write fix), and src/stb_image.h +
# src/stb_image_write.h are replaced with v2.30/v1.16 from a pinned stb
# commit, each verified by a SHA-256 spelled out in the chain (the vendored
# stb_image v2.26 predates the CVE-2021-28021 malformed-JPEG bounds fix;
# the writer is bumped alongside it so the whole stb surface is current). The model weights are
# trained data with no source to build; they come from one immutable
# upstream release asset whose SHA-256 is committed here, and anything that
# does not match is refused. There is no prebuilt-executable path at all:
# upstream's 2022 release binary statically links the vulnerable libwebp.
# (The clone/checkout chain in install_backend spells the repo URLs and both
# commits out literally — the pins must be readable in place.)
BACKEND_SRC_COMMIT="37026f49824c5cf84062e7c6a5dd71445dcf610f"
BACKEND_URL="https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesrgan-ncnn-vulkan-20220424-ubuntu.zip"
BACKEND_SHA256="e5aa6eb131234b87c0c51f82b89390f5e3e642b7b70f2b9bbe95b6a285a40c96"
BACKEND_HOME="${XDG_DATA_HOME:-$HOME/.local/share}/quattro4x4/backend"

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

# Install whatever is missing. Meant to be run in a terminal — pacman needs a
# tty for the sudo password. Repo packages go through omarchy-pkg-add when it
# exists (it is idempotent and handles the sudo/root split); the backend comes
# from install_backend below, pinned and checksum-verified, no root needed.
cmd_install_deps() {
  local dep bin rest pkg pkgs=()
  for dep in "${REPO_DEPS[@]}"; do
    bin="${dep%%:*}"; rest="${dep#*:}"; pkg="${rest%%:*}"
    command -v "$bin" >/dev/null 2>&1 || pkgs+=("$pkg")
  done

  # When the backend will be built from source, fold whatever the toolchain
  # is missing into the same pacman run, so one Install click covers
  # everything.
  if ! find_backend >/dev/null; then
    local bd
    while IFS= read -r bd; do
      [ -n "$bd" ] && pkgs+=("$bd")
    done < <(missing_build_deps)
  fi

  if [ ${#pkgs[@]} -gt 0 ]; then
    echo "Installing from the official repos: ${pkgs[*]}"
    if command -v omarchy-pkg-add >/dev/null 2>&1; then
      omarchy-pkg-add "${pkgs[@]}" || return 1
    else
      sudo pacman -S --needed --noconfirm "${pkgs[@]}" || return 1
    fi
  fi

  if ! find_backend >/dev/null; then
    install_backend || return 1
  fi

  echo "Quattro 4x4 is ready. Reopen the panel."
}

# The toolchain the source build needs, as "probe:package" pairs. A probe
# starting with / is a file test (headers have no binary to ask for).
BUILD_DEPS=(
  "git:git" "cmake:cmake" "make:make" "c++:gcc"
  "glslangValidator:glslang" "/usr/include/vulkan/vulkan.h:vulkan-headers"
)

missing_build_deps() {
  local dep probe pkg
  for dep in "${BUILD_DEPS[@]}"; do
    probe="${dep%%:*}"; pkg="${dep#*:}"
    case "$probe" in
      /*) [ -e "$probe" ] || printf '%s\n' "$pkg" ;;
      *)  command -v "$probe" >/dev/null 2>&1 || printf '%s\n' "$pkg" ;;
    esac
  done
}

# Download the pinned release zip and refuse it unless its SHA-256 matches
# the one committed above. Only the model weights are ever taken from it —
# never the executable it also contains (pre-CVE-2023-4863 libwebp).
fetch_backend_zip() { # $1 = destination
  if ! curl -fsSL -o "$1" "$BACKEND_URL"; then
    echo "Download failed: $BACKEND_URL"
    return 1
  fi
  if ! printf '%s  %s\n' "$BACKEND_SHA256" "$1" | sha256sum -c --quiet -; then
    echo "Checksum mismatch — the download does not match the pinned release"
    echo "this plugin was reviewed with. Refusing to install it."
    return 1
  fi
}

# Install binary + models under BACKEND_HOME. The executable is compiled
# from source at BACKEND_SRC_COMMIT (libwebp overridden to its v1.6.0
# release commit — see the note above the pins) — one fail-closed chain from
# clone to build, so a failed checkout can never fall through to building a
# moving branch — and only the model weights (trained data, nothing to
# build) are taken from the checksummed release zip. Needs no root. Upstream
# lists its submodules with git@ SSH URLs, hence the insteadOf rewrite for
# anonymous clones.
install_backend() {
  local tmpdir zip
  tmpdir="$(mktemp -d)" || return 1
  zip="$tmpdir/backend.zip"

  local missing
  missing="$(missing_build_deps)"
  if [ -n "$missing" ]; then
    echo "Building the backend from source needs:"
    # shellcheck disable=SC2086
    echo "  sudo pacman -S --needed" $missing
    rm -rf "$tmpdir"; return 1
  fi

  echo "Building the upscaling backend from source at ${BACKEND_SRC_COMMIT:0:12} — a few minutes, one time…"
  if ! ( cd "$tmpdir" &&
         git clone --quiet https://github.com/xinntao/Real-ESRGAN-ncnn-vulkan backend-src &&
         git -C backend-src checkout --quiet --detach 37026f49824c5cf84062e7c6a5dd71445dcf610f &&
         git -C backend-src -c url.https://github.com/.insteadOf=git@github.com: submodule update --init --recursive --quiet &&
         git -C backend-src/src/libwebp fetch --quiet --depth 1 origin tag v1.6.0 &&
         git -C backend-src/src/libwebp checkout --quiet --detach 4fa21912338357f89e4fd51cf2368325b59e9bd9 &&
         git -C backend-src checkout --quiet --detach 37026f49824c5cf84062e7c6a5dd71445dcf610f &&
         curl -fsSL -o backend-src/src/stb_image.h https://raw.githubusercontent.com/nothings/stb/2c980bb59875b0d32144a71867fbdebb2f77cd20/stb_image.h &&
         printf '594c2fe35d49488b4382dbfaec8f98366defca819d916ac95becf3e75f4200b3  backend-src/src/stb_image.h\n' | sha256sum -c --quiet - &&
         curl -fsSL -o backend-src/src/stb_image_write.h https://raw.githubusercontent.com/nothings/stb/2c980bb59875b0d32144a71867fbdebb2f77cd20/stb_image_write.h &&
         printf 'cbd5f0ad7a9cf4468affb36354a1d2338034f2c12473cf1a8e32053cb6914a05  backend-src/src/stb_image_write.h\n' | sha256sum -c --quiet - &&
         cmake -S backend-src/src -B backend-src/build -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 &&
         cmake --build backend-src/build -j"$(nproc)" ) > "$tmpdir/build.log" 2>&1; then
    echo "Build failed — log kept at $tmpdir/build.log; last lines:"
    tail -n 20 "$tmpdir/build.log"
    return 1
  fi
  if ! { mkdir -p "$BACKEND_HOME/models" &&
         install -m755 "$tmpdir/backend-src/build/realesrgan-ncnn-vulkan" \
                       "$BACKEND_HOME/realesrgan-ncnn-vulkan"; }; then
    echo "Could not install the built backend."; rm -rf "$tmpdir"; return 1
  fi
  echo "Fetching the model weights (pinned release, checksum committed here)…"
  fetch_backend_zip "$zip" || { rm -rf "$tmpdir"; return 1; }
  if ! { bsdtar -x -f "$zip" -C "$tmpdir" 'models/*' &&
         install -m644 "$tmpdir"/models/* "$BACKEND_HOME/models/"; }; then
    echo "Could not unpack the model weights."; rm -rf "$tmpdir"; return 1
  fi
  rm -rf "$tmpdir"
  echo "Backend built from source (${BACKEND_SRC_COMMIT:0:12}) in $BACKEND_HOME; weights checksum-verified."
}

# Search order: explicit override, then anything the user put on PATH (their
# choice of build — an AUR package, a manual compile), then our own pinned
# install under BACKEND_HOME.
find_backend() {
  if [ -n "${QUATTRO4X4_BACKEND:-}" ] && [ -x "$QUATTRO4X4_BACKEND" ]; then
    printf '%s' "$QUATTRO4X4_BACKEND"; return 0
  fi
  if command -v realesrgan-ncnn-vulkan 2>/dev/null; then return 0; fi
  if [ -x "$BACKEND_HOME/realesrgan-ncnn-vulkan" ]; then
    printf '%s' "$BACKEND_HOME/realesrgan-ncnn-vulkan"; return 0
  fi
  return 1
}

# The AUR -bin package, a manual install and the upstream zip all lay models
# out differently, so probe the known homes and fall back to "any dir with
# .param files next to the binary".
find_models_dir() { # $1 = backend path
  # The models beside the chosen binary outrank the fixed system paths, so a
  # backend from BACKEND_HOME always runs with the weights that shipped in
  # the same verified zip, even when a stale system install is also present.
  local cand
  for cand in \
    "${QUATTRO4X4_MODELS:-}" \
    "$(dirname "$1")/models" \
    /usr/share/realesrgan-ncnn-vulkan/models \
    /usr/share/realesrgan-ncnn-vulkan \
    /opt/realesrgan/models; do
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

  # The backend never writes the user-visible name directly. It writes a
  # temp file mktemp created with O_EXCL in the destination directory, and
  # the final <stem>_x<scale>.png name is claimed afterwards with ln(1) —
  # link(2) is atomic, refuses ANY existing name (a dangling symlink
  # included, which a -e test does not see), and never follows a symlink at
  # the destination. So a name planted between "pick a name" and "write it"
  # can neither be overwritten nor redirect the write elsewhere.
  local dir stem tmp
  dir="$(dirname "$input")"
  stem="$(basename "$input")"; stem="${stem%.*}"
  tmp="$(mktemp --suffix=.png "$dir/.${stem}_x${scale}.XXXXXX")" \
    || { echo "ERROR cannot write to $dir"; exit 0; }

  # Progress goes to stderr mixed with Vulkan device chatter; keep only the
  # percentage lines and rewrite them into the line protocol. The trailing
  # `|| true` swallows the pipeline status (under pipefail a failing backend
  # would otherwise abort the whole script via set -e before we can report);
  # success is judged by the output file instead — the binary writes it only
  # when it worked.
  "$backend" -i "$input" -o "$tmp" -n "$model" -s "$scale" -m "$models_dir" 2>&1 \
    | { grep --line-buffered -oE '^[0-9]+\.[0-9]+%' || true; } \
    | while IFS= read -r line; do printf 'PROGRESS %s\n' "${line%\%}"; done \
    || true

  if [ ! -s "$tmp" ]; then
    rm -f -- "$tmp"
    echo "ERROR upscale failed (run 'upscale.sh run' by hand to see why)"
    exit 0
  fi
  # mktemp creates 0600; give the finished image the perms a plain creat()
  # under the user's umask would have, or every upscale comes out unreadable
  # to anything running as another uid (thumbnailers, a web root, …).
  chmod "$(printf '%03o' "$((0666 & ~0$(umask)))")" "$tmp"

  local out n=2
  out="$dir/${stem}_x${scale}.png"
  until ln -- "$tmp" "$out" 2>/dev/null; do
    # ln failing for any reason other than "name taken" (a filesystem with no
    # hard links, say) would loop forever — bail, keeping the temp file so
    # the finished upscale is not thrown away.
    if [ ! -e "$out" ] && [ ! -L "$out" ]; then
      printf 'DONE %s\n' "$tmp"; exit 0
    fi
    out="$dir/${stem}_x${scale}-$((n++)).png"
  done
  rm -f -- "$tmp"
  printf 'DONE %s\n' "$out"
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
