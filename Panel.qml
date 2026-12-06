import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Quattro 4x4 panel. Summoned/toggled through the shell host:
//   omarchy-shell shell toggle nosignal.quattro4x4
// The host calls open(payloadJson) / close() and reads `opened`; it also
// injects `shell` right after the Loader resolves (see onShellChanged).
//
// All the upscaling lives in upscale.sh next to this file — a real script
// rather than a QML string so it stays shellcheck-able and runnable by hand.
// Everything crosses that boundary as single lines on stdout:
//
//   upscale.sh probe                       one JSON object: backend, models,
//                                          zenity availability
//   upscale.sh pick                        zenity chooser → "PICK <path>"
//   upscale.sh run <input> <model> <scale> "PROGRESS <n>"… then
//                                          "DONE <path>" | "ERROR <msg>"
//
// One centered card, one state at a time:
//
//   probing → nobackend | idle → picked → running → done | error
//
// Esc closes the panel in every state. A run in progress is deliberately NOT
// killed on close — a large image takes minutes and the output lands on disk
// either way; the panel just shows the result on the next open. This depends
// on `"keepLoaded": true` in manifest.json: without it the host's Loader
// destroys this instance on hide, wiping all state and killing the run. That run is
// the only thing allowed to outlive a close: probe fires only from open() and
// the Re-check button, pick only from its button, so nothing else can be
// running while the panel is shut.
Item {
  id: root

  property bool opened: false

  readonly property string selfId: "nosignal.quattro4x4"

  // Injected by the shell host after the Loader resolves. Used to keep the
  // host's open-flag honest on close(), and to self-restore if the host's
  // panel Instantiator rebuild destroys a visibly-open instance.
  property var shell: null
  onShellChanged: {
    if (!root.opened && root.shell && root.shell.openPanelIds
        && root.shell.openPanelIds[root.selfId] === true)
      root.open("{}")
  }

  // upscale.sh sits beside this file; strip the file:// scheme for argv.
  // Invoked through bash explicitly — the script uses bash-isms, and going
  // through the interpreter means it works even if the exec bit was lost.
  // decodeURIComponent undoes the URL percent-encoding (a space or non-ASCII
  // char in the install path would otherwise yield a nonexistent argv path).
  readonly property string scriptPath: decodeURIComponent(String(Qt.resolvedUrl("upscale.sh")).replace(/^file:\/\//, ""))

  // ------------------------------------------------------------------ state

  // What the probe reported. `probe` stays null until the first result lands.
  property var probe: null            // { backend, modelsDir, models, zenity }
  property bool probed: false
  property bool probeFailed: false    // probe emitted no parseable JSON (jq missing?)
  readonly property bool backendOk: root.probe !== null && !!root.probe.backend
  readonly property var models: root.probe && root.probe.models ? root.probe.models : []
  readonly property bool modelsOk: root.models.length > 0
  readonly property bool haveZenity: root.probe !== null && root.probe.zenity === true

  // Dependencies the probe found absent. A plugin installed with a bare
  // `omarchy plugin add` never runs install.sh, so the panel has to be able to
  // fix itself up rather than just complain.
  readonly property var missingDeps:
    root.probe && root.probe.missing ? root.probe.missing : []
  readonly property bool anythingMissing:
    root.missingDeps.length > 0 || !root.backendOk || !root.modelsOk

  function depSentence() {
    var parts = []
    for (var i = 0; i < root.missingDeps.length; i++)
      parts.push(String(root.missingDeps[i].bin) + " — " + String(root.missingDeps[i].why))
    return parts.join("\n")
  }

  // Single-quote for /bin/sh: wrap, and close-escape-reopen any quote inside.
  // The install path can contain spaces, so this cannot be skipped.
  function shQuote(s) {
    return "'" + String(s).replace(/'/g, "'\\''") + "'"
  }

  // Hand the install to a terminal rather than trying to do it headlessly:
  // pacman needs a tty for the sudo password. Omarchy's floating-terminal
  // wrapper gives it the themed presentation every other omarchy install
  // flow uses.
  function installDeps() {
    Quickshell.execDetached([
      "omarchy-launch-floating-terminal-with-presentation",
      "bash " + root.shQuote(root.scriptPath) + " install-deps"
    ])
  }

  // The step machine. The backend gate is separate: `view` below overrides
  // any uiState with "nobackend" until the probe says the tool is usable, so
  // a mid-flow uninstall can't leave a dead Upscale button on screen.
  property string uiState: "idle"     // idle | picked | running | done | error

  property string pickedPath: ""
  // Geometry of the picked file, from `upscale.sh dims`. Zero means "not
  // known yet, or not readable" — the preview line hides itself rather than
  // guessing, so a box without ImageMagick simply doesn't show it.
  property int inputW: 0
  property int inputH: 0
  property real inputBytes: 0
  property int modelIndex: 0
  property int scaleValue: 4
  property real progress: 0
  property string outputPath: ""
  property string errorMsg: ""

  // What the card should show right now.
  readonly property string view: !root.probed ? "probing"
                               : (!root.backendOk || !root.modelsOk) ? "nobackend"
                               : root.uiState

  readonly property var currentModel:
    root.modelIndex >= 0 && root.modelIndex < root.models.length
      ? root.models[root.modelIndex] : null
  readonly property var currentScales:
    root.currentModel && root.currentModel.scales ? root.currentModel.scales : []

  // Output pixel count at the selected factor. Real, not int: a 24MP scan at
  // x4 is 384 million, and int would overflow at ~2.1 billion (a 33MP source).
  readonly property real outputPixels:
    root.inputW * root.scaleValue * root.inputH * root.scaleValue
  // Past this, the job stops being a quick one — minutes of GPU time and a
  // file big enough that some viewers struggle to open it.
  readonly property bool outputIsHuge: root.outputPixels > 100000000

  // Shares the [menu] surface tokens so themes that style the menu style this
  // panel too — same approach as the sibling nosignal.* panels.
  property color background: Commons.Color.menu.background
  property color foreground: Commons.Color.menu.text
  property color border: Commons.Color.menu.border
  property var borderSpec: Border.surfaceSpec("menu", "border", border, Math.max(1, Style.space(2)))
  property color accent: Commons.Color.accent
  property color urgent: Commons.Color.urgent
  readonly property int cornerRadius: Style.cornerRadius
  property string fontFamily: Style.font.menuFamily
  property int contentMargin: Style.spacing.panelPadding
  property int sectionGap: Style.spacing.xxl

  // ------------------------------------------------------- self-registration

  // `omarchy plugin enable` only writes the bar.layout entry for a
  // panel+bar-widget plugin, so the keybinding dies with the bar icon unless
  // the plugin claims its own plugins[] entry. Upstream fix is PR #6510; until
  // it lands, self-register on first open. Idempotent, jq-guarded.
  //
  // Harness: sh -c <script> plugin-selfref <id> — $0 is the label, $1 the id.
  property bool selfRefEnsured: false
  readonly property string ensureSelfRefScript: [
    'id="$1"',
    'f="$HOME/.config/omarchy/shell.json"',
    '[ -f "$f" ] || exit 0',
    'jq -e --arg id "$id" \'any(.plugins[]?; (.id // empty) == $id)\' "$f" >/dev/null && exit 0',
    'tmp="$f.selfref.$$"',
    'jq --arg id "$id" \'.plugins = ((.plugins // []) + [{id: $id}])\' "$f" > "$tmp" || {',
    '  rm -f "$tmp"; exit 1;',
    '}',
    '[ -s "$tmp" ] || { rm -f "$tmp"; exit 1; }',
    'mv "$tmp" "$f"'
  ].join("\n")

  function ensureSelfReference() {
    if (root.selfRefEnsured) return
    root.selfRefEnsured = true
    Quickshell.execDetached(["sh", "-c", root.ensureSelfRefScript, "plugin-selfref", root.selfId])
  }

  // ------------------------------------------------------------- open/close

  function open(payloadJson) {
    root.opened = true
    root.ensureSelfReference()

    // A payload may hand us an image directly (scripted `shell show` with
    // {"path": "..."}), skipping the chooser. Ignored while a run is going —
    // the progress view must not be yanked away under it.
    if (root.uiState !== "running") {
      try {
        var p = JSON.parse(String(payloadJson || "{}"))
        if (p && typeof p.path === "string" && p.path.trim() !== "") {
          root.pickedPath = p.path.trim()
          root.uiState = "picked"
        }
      } catch (e) {}
    }

    // Re-probe on every open — it's one exec and it means installing the
    // backend while the panel is closed is noticed without a Re-check click.
    // Skipped mid-run only because the run view shouldn't flash "probing".
    if (root.uiState !== "running") root.runProbe()

    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function close() {
    if (!root.opened) return
    root.opened = false

    // A finished job is history the moment you look away. keepLoaded exists so
    // a RUNNING upscale survives a close, not so last time's result greets you
    // on every reopen — you have already seen it, and the file is on disk.
    // Done clears completely; an error drops back to the picked file so
    // reopening lets you retry it, exactly as the Try again button does.
    if (root.uiState === "done") root.resetToIdle()
    else if (root.uiState === "error") root.backFromError()

    // A running upscale is left alone here on purpose — see the header note.
    // Keep the host's openPanelIds in sync so an Esc-closed panel doesn't
    // wrongly self-restore on the next delegate rebuild.
    if (root.shell && typeof root.shell.hide === "function")
      root.shell.hide(root.selfId)
  }

  function toggle() {
    if (root.opened) root.close()
    else root.open("{}")
  }

  // ------------------------------------------------------------ transitions

  function runProbe() {
    if (probeProc.running) return
    probeProc.running = true
  }

  function applyProbe(raw) {
    var parsed = null
    try { parsed = JSON.parse(String(raw || "").trim()) } catch (e) {}
    // A probe resolving mid-run must not touch anything the run view depends
    // on: nulling `probe` would swap the progress view for "nobackend", and
    // reselecting a model would make the running caption lie about the argv
    // captured at spawn. Keep a good result, drop a bad one, change nothing.
    if (root.uiState === "running") {
      if (parsed !== null) { root.probe = parsed; root.probed = true; root.probeFailed = false }
      return
    }
    root.probeFailed = parsed === null
    root.probe = parsed
    root.probed = true
    if (parsed === null) return

    // Keep whatever model was selected if the new list still has it;
    // otherwise prefer the general-purpose photo model over list order.
    var keep = root.currentModel ? String(root.currentModel.name) : ""
    var idx = -1
    for (var i = 0; i < root.models.length; i++) {
      var n = String(root.models[i].name)
      if (n === keep) { idx = i; break }
      if (idx < 0 && n === "realesrgan-x4plus") idx = i
    }
    root.selectModel(idx >= 0 ? idx : 0)
  }

  function selectModel(i) {
    if (i < 0 || i >= root.models.length) return
    root.modelIndex = i
    // Clamp the scale to what the model's weights actually offer; x4 is the
    // preferred default since every shipped model has it.
    var scales = root.models[i].scales || []
    if (scales.indexOf(root.scaleValue) < 0)
      root.scaleValue = scales.indexOf(4) >= 0 ? 4 : Number(scales[scales.length - 1])
  }

  function startPick() {
    if (!root.haveZenity || pickProc.running || root.uiState === "running") return
    // The whole window unmaps while zenity is up (see PanelWindow.visible):
    // a keyboard-exclusive overlay covering the screen would sit on top of
    // the GTK dialog and swallow every click and keystroke meant for it.
    pickProc.running = true
  }

  function applyPick(raw) {
    // Single "PICK <path>" line; bare "PICK" is a cancel. Everything after
    // the space is the path — paths with spaces arrive intact.
    var lines = String(raw || "").split("\n")
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].indexOf("PICK") !== 0) continue
      var path = lines[i].slice(5).trim()
      if (path !== "") {
        root.pickedPath = path
        root.uiState = "picked"
      }
      break
    }
    if (root.opened) Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  function startRun() {
    if (runProc.running || root.uiState !== "picked" || !root.currentModel) return
    root.progress = 0
    root.outputPath = ""
    root.errorMsg = ""
    root.runSawResult = false
    root.uiState = "running"
    runProc.running = true
  }

  function backFromError() {
    root.uiState = root.pickedPath !== "" ? "picked" : "idle"
  }

  function resetToIdle() {
    root.pickedPath = ""
    root.outputPath = ""
    root.errorMsg = ""
    root.progress = 0
    root.uiState = "idle"
  }

  // ------------------------------------------------------------ formatting

  function basename(p) {
    var s = String(p)
    var i = s.lastIndexOf("/")
    return i >= 0 ? s.slice(i + 1) : s
  }

  function dirname(p) {
    var s = String(p)
    var i = s.lastIndexOf("/")
    return i > 0 ? s.slice(0, i) : "/"
  }

  // A decimal below 10 of a unit, whole numbers above: "1.9 MB", not "2 MB",
  // which reads as careless next to a file manager showing the real figure.
  function humanBytes(b) {
    if (b >= 1e9) return (b / 1e9).toFixed(1) + " GB"
    if (b >= 1e6) return (b < 1e7 ? (b / 1e6).toFixed(1) : String(Math.round(b / 1e6))) + " MB"
    if (b >= 1e3) return (b < 1e4 ? (b / 1e3).toFixed(1) : String(Math.round(b / 1e3))) + " KB"
    return Math.round(b) + " B"
  }

  // A range, not a figure. PNG size is content-dependent: measured across a
  // photograph, an illustration and a UI screenshot the output ran 0.84, 1.37
  // and 1.71 bytes per pixel, so 0.8–1.8 brackets the realistic span. Quoting
  // a single number would be wrong by ~2x half the time.
  function byteRange(px) {
    var lo = px * 0.8, hi = px * 1.8
    if (hi >= 1e9) return (lo / 1e9).toFixed(1) + "–" + (hi / 1e9).toFixed(1) + " GB"
    if (hi >= 1e6) return Math.round(lo / 1e6) + "–" + Math.round(hi / 1e6) + " MB"
    return Math.round(lo / 1e3) + "–" + Math.round(hi / 1e3) + " KB"
  }

  // "1031 × 1000 → 4124 × 4000 · 16.5 MP · PNG roughly 14–30 MB (from 167 KB)"
  // The source size earns its place: output is always PNG, so a modest JPEG
  // can come back two orders of magnitude larger, and that surprises people.
  readonly property string sizePreview: {
    if (root.inputW <= 0 || root.inputH <= 0) return ""
    var ow = root.inputW * root.scaleValue
    var oh = root.inputH * root.scaleValue
    var s = root.inputW + " × " + root.inputH + "  →  " + ow + " × " + oh
          + "   ·   " + (root.outputPixels / 1e6).toFixed(1) + " MP"
          + "   ·   PNG roughly " + root.byteRange(root.outputPixels)
    if (root.inputBytes > 0) s += " (from " + root.humanBytes(root.inputBytes) + ")"
    return s
  }

  // Friendly labels for the models the -bin package ships; anything the probe
  // finds beyond those shows under its file name rather than being hidden.
  function modelLabel(name) {
    var n = String(name)
    if (n === "realesrgan-x4plus") return "Photo (x4plus)"
    if (n === "realesrgan-x4plus-anime") return "Anime (x4plus-anime)"
    if (n === "realesrnet-x4plus") return "Photo, softer (x4plus net)"
    return n
  }

  // ------------------------------------------------------------- processes

  Process {
    id: probeProc
    command: ["bash", root.scriptPath, "probe"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyProbe(text)
    }
  }

  // Fires whenever a new file is chosen — by the picker or by an open()
  // payload. Clearing first means a stale preview never sits under a new
  // filename during the (brief) gap before identify answers.
  onPickedPathChanged: {
    root.inputW = 0
    root.inputH = 0
    root.inputBytes = 0
    if (root.pickedPath === "") return
    // argv is assigned here, NOT bound to pickedPath. A `command:` binding and
    // this handler are both connected to the same change signal and the
    // handler runs first, so the binding would still hold the PREVIOUS path —
    // empty on the first pick, which made the preview silently never appear.
    // Stopping first covers picking a second file while the first is in
    // flight; identify is fast enough that this is nearly always a no-op.
    dimsProc.running = false
    dimsProc.command = ["bash", root.scriptPath, "dims", root.pickedPath]
    dimsProc.running = true
  }

  Process {
    id: dimsProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        // "DIMS <w> <h> <bytes>"; a bare "DIMS" leaves the zeros in place.
        var parts = String(text || "").trim().split(/\s+/)
        if (parts.length < 4 || parts[0] !== "DIMS") return
        var w = parseInt(parts[1]), h = parseInt(parts[2]), b = parseFloat(parts[3])
        if (isNaN(w) || isNaN(h) || w <= 0 || h <= 0) return
        root.inputW = w
        root.inputH = h
        root.inputBytes = isNaN(b) ? 0 : b
      }
    }
  }

  Process {
    id: pickProc
    command: ["bash", root.scriptPath, "pick"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyPick(text)
    }
  }

  // The run streams, so it gets a SplitParser rather than a collector — a
  // multi-minute upscale must move the bar as PROGRESS lines arrive, not
  // report everything at exit.
  property bool runSawResult: false

  Process {
    id: runProc
    command: ["bash", root.scriptPath, "run",
              root.pickedPath, root.currentModel ? String(root.currentModel.name) : "",
              String(root.scaleValue)]
    stdout: SplitParser {
      onRead: function(line) {
        var l = String(line).trim()
        if (l.indexOf("PROGRESS ") === 0) {
          var v = parseFloat(l.slice(9))
          // Only ever forward: the backend restarts its count for tiled
          // passes on large images, and a bar that runs backwards reads as
          // a hang.
          if (!isNaN(v)) root.progress = Math.max(root.progress, Math.min(100, v))
        } else if (l.indexOf("DONE ") === 0) {
          root.runSawResult = true
          root.progress = 100
          root.outputPath = l.slice(5)
          root.uiState = "done"
          root.notifyIfClosed("Upscale finished", root.outputPath)
        } else if (l.indexOf("ERROR ") === 0) {
          root.runSawResult = true
          root.errorMsg = l.slice(6)
          root.uiState = "error"
          root.notifyIfClosed("Upscale failed", root.errorMsg)
        }
      }
    }
    // The script always speaks before exiting; silence means it died (OOM,
    // Vulkan device loss). Don't leave the panel stuck at "running".
    onExited: function(exitCode, exitStatus) {
      if (root.uiState === "running" && !root.runSawResult) {
        root.errorMsg = "backend exited unexpectedly (code " + exitCode + ")"
        root.uiState = "error"
        root.notifyIfClosed("Upscale failed", root.errorMsg)
      }
    }
  }

  // The panel is a modal overlay, so clicking away to work dismisses it while
  // the run carries on — this is the only feedback path for a job that ends
  // with the panel shut. Silent when the panel is on screen (the card itself
  // shows the result there).
  function notifyIfClosed(title, body) {
    if (root.opened) return
    Quickshell.execDetached(["notify-send", "-a", "Quattro 4x4", title, String(body)])
  }

  // ------------------------------------------------------------------- UI

  // Label + caption stack used by the picked/done views for a file path:
  // basename readable, full path dim beneath it.
  component PathBlock: Column {
    id: pathBlock
    property string path: ""
    spacing: Style.spacing.xxs

    Text {
      width: parent.width
      text: root.basename(pathBlock.path)
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.title
      font.bold: true
      elide: Text.ElideMiddle
    }
    Text {
      width: parent.width
      text: pathBlock.path
      color: root.foreground
      opacity: 0.45
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      elide: Text.ElideMiddle
    }
  }

  // Muted single-word caption above a control group.
  component FieldLabel: Text {
    color: root.foreground
    opacity: 0.5
    font.family: root.fontFamily
    font.pixelSize: Style.font.caption
    font.bold: true
  }

  PanelWindow {
    id: panel
    // Unmapped while the zenity chooser is up — the dialog can't take input
    // underneath a keyboard-exclusive fullscreen overlay. `opened` stays
    // true, so the card returns the moment the chooser resolves.
    visible: root.opened && !pickProc.running
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    WlrLayershell.namespace: "omarchy-quattro4x4"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: root.opened ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
    exclusionMode: ExclusionMode.Ignore

    MouseArea {
      anchors.fill: parent
      onClicked: root.close()
    }

    BorderSurface {
      id: card
      width: Math.min(Style.space(560), panel.width - Style.gapsOut * 2)
      // The card hugs its content: each view contributes only while visible
      // (Column skips hidden children), so switching states resizes it.
      height: Math.min(card.contentTopInset + card.contentBottomInset + contentCol.implicitHeight,
                       Math.min(panel.height * 0.8,
                                panel.height - Style.bar.sizeHorizontal - Style.gapsOut * 2))
      radius: root.cornerRadius
      // Top-right, tucked under the bar — same spot network-scan and the
      // first-party network/bluetooth popups land.
      anchors.top: parent.top
      anchors.right: parent.right
      anchors.topMargin: Style.bar.sizeHorizontal + Style.gapsOut
      anchors.rightMargin: Style.gapsOut
      color: root.background
      borderSpec: root.borderSpec
      padding: root.contentMargin
      clip: true

      // Swallow clicks so a click on the card body doesn't fall through to
      // the close-on-click backdrop.
      MouseArea { anchors.fill: parent; onClicked: {} }

      Item {
        id: keyCatcher
        anchors.fill: parent
        focus: true
        Keys.onPressed: function(event) {
          if (event.key === Qt.Key_Escape || event.key === Qt.Key_Q) {
            root.close()
            event.accepted = true
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
            // Enter drives the primary action of whichever view is up.
            if (root.view === "nobackend") root.runProbe()
            else if (root.view === "idle") root.startPick()
            else if (root.view === "picked") root.startRun()
            else if (root.view === "done" && root.outputPath !== "")
              Quickshell.execDetached(["xdg-open", root.outputPath])
            else if (root.view === "error") root.backFromError()
            event.accepted = true
          }
        }
      }

      // BorderSurface does not inset children itself — its padding only feeds
      // the content*Inset helpers, which children apply as margins.
      Column {
        id: contentCol
        anchors.top: parent.top
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.topMargin: card.contentTopInset
        anchors.rightMargin: card.contentRightInset
        anchors.leftMargin: card.contentLeftInset
        spacing: root.sectionGap

        // ---------------------------------------------------------- header
        Item {
          width: parent.width
          height: Style.font.title + Style.spacing.lg

          Text {
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            // Same glyph as the bar icon, so the panel reads as its own.
            text: "󰩨  Quattro 4x4"
            color: root.accent
            font.family: root.fontFamily
            font.pixelSize: Style.font.title
            font.bold: true
          }

          Text {
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: root.view === "running" ? "esc close · runs on in background" : "esc close"
            color: root.foreground
            opacity: 0.45
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }
        }

        PanelSeparator { width: parent.width }

        // --------------------------------------------------------- probing
        Text {
          visible: root.view === "probing"
          width: parent.width
          text: "Checking for the upscaler backend…"
          color: root.foreground
          opacity: 0.6
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
        }

        // ------------------------------------------------------- nobackend
        Column {
          visible: root.view === "nobackend"
          width: parent.width
          spacing: Style.spacing.lg

          Text {
            width: parent.width
            text: root.probeFailed ? "Backend probe failed"
                : !root.backendOk ? "Backend not installed"
                : "No models found"
            color: root.urgent
            font.family: root.fontFamily
            font.pixelSize: Style.font.subtitle
            font.bold: true
          }

          Text {
            width: parent.width
            wrapMode: Text.Wrap
            text: root.probeFailed
                  ? "The probe returned nothing readable — jq may be missing."
                  : !root.backendOk
                  ? "Quattro 4x4 upscales with Real-ESRGAN (Vulkan, works on any GPU). Install everything builds the engine from pinned source and fetches checksum-verified model weights — or run the same setup yourself:"
                  : "The realesrgan-ncnn-vulkan binary is present but no model weights were found beside it. Running the setup below restores them:"
            color: root.foreground
            opacity: 0.7
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
          }

          // The install command in a quiet chip, with a copy affordance so
          // nobody retypes a package name off a screenshot.
          Rectangle {
            width: parent.width
            height: cmdText.implicitHeight + Style.spacing.lg * 2
            radius: root.cornerRadius
            color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.06)

            Text {
              id: cmdText
              anchors.left: parent.left
              anchors.leftMargin: Style.spacing.xl
              anchors.right: parent.right
              anchors.rightMargin: Style.spacing.xl * 2
              anchors.verticalCenter: parent.verticalCenter
              wrapMode: Text.WrapAnywhere
              text: "bash ~/.config/omarchy/plugins/nosignal.quattro4x4/upscale.sh install-deps"
              color: root.accent
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
            }

            Button {
              anchors.right: parent.right
              anchors.rightMargin: Style.spacing.sm
              anchors.verticalCenter: parent.verticalCenter
              iconText: "󰆏"
              tooltipText: "Copy command"
              onClicked: Quickshell.execDetached(["sh", "-c",
                "command -v wl-copy >/dev/null 2>&1 && printf %s \"$1\" | wl-copy",
                "copy-cmd", cmdText.text])
            }
          }

          // Anything else the app shells out to that is absent. Listed by what
          // it costs you, not by package name — "xdg-utils" means nothing, but
          // "the Open image and Open folder buttons" does.
          Text {
            visible: root.missingDeps.length > 0
            width: parent.width
            wrapMode: Text.Wrap
            text: "Also missing:\n" + root.depSentence()
            color: root.foreground
            opacity: 0.6
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }

          Row {
            spacing: Style.spacing.md

            Button {
              text: "Install everything"
              iconText: "󰆼"
              bordered: true
              accent: root.accent
              foreground: root.accent
              onClicked: root.installDeps()
            }
            Button {
              text: "Re-check"
              bordered: true
              onClicked: root.runProbe()
            }
          }

          Text {
            width: parent.width
            wrapMode: Text.Wrap
            text: "Install everything opens a terminal — the package manager needs it to ask for your password. Come back and hit Re-check when it finishes."
            color: root.foreground
            opacity: 0.45
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }
        }

        // ------------------------------------------------------------ idle
        Column {
          visible: root.view === "idle"
          width: parent.width
          spacing: Style.spacing.lg

          // Action first, full width, accented the same way the Upscale button
          // is: opening the panel should present one unmistakable thing to do.
          // Leading with a paragraph put the explanation where the eye lands
          // and left the only control looking like dim secondary text.
          Button {
            width: parent.width
            text: "Choose image…"
            iconText: "󰋩"
            bordered: true
            accent: root.accent
            foreground: root.accent
            enabled: root.haveZenity
            opacity: root.haveZenity ? 1.0 : 0.4
            onClicked: root.startPick()
          }

          Text {
            width: parent.width
            wrapMode: Text.Wrap
            text: "Real-ESRGAN rebuilds the image at 4× the size on your own GPU. The result is written beside the original as a PNG — nothing is overwritten."
            color: root.foreground
            opacity: 0.55
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }

          // The backend is fine but something else is absent — the app works,
          // just not all of it. Say which part is affected and offer the same
          // one-click install the no-backend view has.
          Column {
            visible: root.missingDeps.length > 0
            width: parent.width
            spacing: Style.spacing.sm

            Text {
              width: parent.width
              wrapMode: Text.Wrap
              text: "Some pieces are missing:\n" + root.depSentence()
              color: root.urgent
              opacity: 0.85
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }

            Button {
              text: "Install the missing pieces"
              iconText: "󰆼"
              bordered: true
              accent: root.accent
              foreground: root.accent
              onClicked: root.installDeps()
            }
          }
        }

        // ---------------------------------------------------------- picked
        Column {
          visible: root.view === "picked"
          width: parent.width
          spacing: Style.spacing.xl

          PathBlock { width: parent.width; path: root.pickedPath }

          Column {
            visible: root.sizePreview !== ""
            width: parent.width
            spacing: Style.spacing.xs

            Text {
              width: parent.width
              wrapMode: Text.Wrap
              text: root.sizePreview
              color: root.outputIsHuge ? root.urgent : root.foreground
              opacity: root.outputIsHuge ? 0.9 : 0.55
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }

            Text {
              visible: root.outputIsHuge
              width: parent.width
              wrapMode: Text.Wrap
              text: "That is a very large output — expect several minutes of GPU time, and check you have the disk space before starting."
              color: root.urgent
              opacity: 0.75
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }
          }

          Column {
            width: parent.width
            spacing: Style.spacing.sm

            FieldLabel { text: "MODEL" }

            // Wrapping flow, not a Row: a probe can surface more models than
            // one line holds and clipped buttons would be unpickable.
            Flow {
              width: parent.width
              spacing: Style.spacing.sm

              Repeater {
                model: root.models
                delegate: Button {
                  required property var modelData
                  required property int index
                  text: root.modelLabel(modelData.name)
                  selected: index === root.modelIndex
                  bordered: true
                  onClicked: root.selectModel(index)
                }
              }
            }
          }

          // Both shipped models are x4-only, so this is normally a row with a
          // single chip you can't change — a dead control. Show it only when
          // the probe finds a model with real per-scale weights; otherwise the
          // factor rides on the Upscale button instead.
          Column {
            visible: root.currentScales.length > 1
            width: parent.width
            spacing: Style.spacing.sm

            FieldLabel { text: "SCALE" }

            Row {
              spacing: Style.spacing.sm

              Repeater {
                model: root.currentScales
                delegate: Button {
                  required property var modelData
                  text: "x" + modelData
                  selected: Number(modelData) === root.scaleValue
                  bordered: true
                  onClicked: root.scaleValue = Number(modelData)
                }
              }
            }
          }

          Row {
            spacing: Style.spacing.md

            Button {
              text: "Upscale ×" + root.scaleValue
              iconText: "󰩨"
              bordered: true
              accent: root.accent
              foreground: root.accent
              onClicked: root.startRun()
            }
            Button {
              text: "Choose different image"
              onClicked: root.startPick()
            }
          }
        }

        // --------------------------------------------------------- running
        Column {
          visible: root.view === "running"
          width: parent.width
          spacing: Style.spacing.xl

          PathBlock { width: parent.width; path: root.pickedPath }

          Column {
            width: parent.width
            spacing: Style.spacing.sm

            // Track + fill. The backend reports few, coarse steps, so the
            // fill glides toward each report instead of jumping — it reads
            // as steady work rather than a stalled bar.
            Rectangle {
              id: barTrack
              width: parent.width
              height: Style.space(8)
              radius: height / 2
              color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.12)

              Rectangle {
                id: barFill
                anchors.left: parent.left
                anchors.top: parent.top
                anchors.bottom: parent.bottom
                radius: parent.radius
                color: root.accent
                width: barTrack.width * root.progress / 100
                Behavior on width { NumberAnimation { duration: 500; easing.type: Easing.OutCubic } }
              }
            }

            Item {
              width: parent.width
              height: Style.font.caption + Style.spacing.xs

              Text {
                anchors.left: parent.left
                text: "Upscaling x" + root.scaleValue + " — "
                      + root.modelLabel(root.currentModel ? root.currentModel.name : "")
                color: root.foreground
                opacity: 0.6
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
              Text {
                anchors.right: parent.right
                text: Math.round(root.progress) + "%"
                color: root.accent
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
            }
          }

          Text {
            width: parent.width
            wrapMode: Text.Wrap
            text: "Large images can take a few minutes. Esc hides this panel; the upscale keeps running and the result will be here when you come back."
            color: root.foreground
            opacity: 0.45
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }
        }

        // ------------------------------------------------------------ done
        Column {
          visible: root.view === "done"
          width: parent.width
          spacing: Style.spacing.xl

          Text {
            text: "󰄬  Done"
            color: root.accent
            font.family: root.fontFamily
            font.pixelSize: Style.font.subtitle
            font.bold: true
          }

          PathBlock { width: parent.width; path: root.outputPath }

          Row {
            spacing: Style.spacing.md

            Button {
              text: "Open image"
              iconText: "󰋩"
              bordered: true
              accent: root.accent
              onClicked: Quickshell.execDetached(["xdg-open", root.outputPath])
            }
            Button {
              text: "Open folder"
              iconText: "󰉋"
              bordered: true
              onClicked: Quickshell.execDetached(["xdg-open", root.dirname(root.outputPath)])
            }
            Button {
              text: "Upscale another"
              onClicked: root.resetToIdle()
            }
          }
        }

        // ----------------------------------------------------------- error
        Column {
          visible: root.view === "error"
          width: parent.width
          spacing: Style.spacing.lg

          Text {
            text: "Upscale failed"
            color: root.urgent
            font.family: root.fontFamily
            font.pixelSize: Style.font.subtitle
            font.bold: true
          }

          Text {
            width: parent.width
            wrapMode: Text.Wrap
            text: root.errorMsg
            color: root.foreground
            opacity: 0.75
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
          }

          Button {
            text: "Try again"
            bordered: true
            onClicked: root.backFromError()
          }
        }

        // Breathing room under the last control; Column height feeds the
        // card, so this is the bottom padding of every view.
        Item { width: 1; height: Style.spacing.xs }
      }
    }
  }
}
