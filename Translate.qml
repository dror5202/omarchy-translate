import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "TranslateModel.js" as Model

// Translate the selected text with Crow Translate and show the result in a
// small card next to the mouse pointer. Every translation is kept in a
// history overlay, the way the clipboard manager keeps copies.
//
//   omarchy-shell drorko.translate translate   translate the selection
//   omarchy-shell drorko.translate history     open / close the history
Item {
  id: root

  Commons.Translations { id: pluginStrings; directory: Qt.resolvedUrl("i18n") }

  readonly property string home: Quickshell.env("HOME")
  readonly property string stateDir: (Quickshell.env("XDG_STATE_HOME") || (root.home + "/.local/state")) + "/omarchy"
  readonly property string historyPath: root.stateDir + "/translate-history.json"
  readonly property string settingsPath: (Quickshell.env("XDG_CONFIG_HOME") || (root.home + "/.config")) + "/omarchy/translate.json"

  property var settings: ({})
  readonly property var languages: Model.languages(root.settings, Commons.I18n.language)
  readonly property bool copyResult: root.settings.copy !== false
  property var history: []

  // Popup state: "loading", "done" or "error".
  property bool popupOpened: false
  property string popupState: "loading"
  property string popupSource: ""
  property var popupResult: null
  property string popupError: ""
  property bool popupHovered: false
  property real pointerX: 0
  property real pointerY: 0
  property string queuedText: ""
  // When a key press last closed the card (pressing the hotkey again closes it
  // through the press watcher before the hotkey itself arrives).
  property real pressClosedAt: 0

  // Which window set the primary selection last (its Hyprland address), and a
  // counter that goes up on every clipboard change. Together they make sure
  // only text selected in the focused window is translated, never a leftover
  // selection from a window on another workspace.
  property string primaryOwner: ""
  property int clipSeq: 0
  property var pending: null   // { cursor, primary, seq, until }

  // The card's window and the history overlay exist only while needed.
  property var popupScreen: null
  property bool historyOpened: false
  property bool historyLoaded: false

  // ── Translating ──────────────────────────────────────────────────────────

  readonly property var terminalClass: /alacritty|foot|kitty|ghostty|wezterm|konsole|xterm/i

  function translateSelection() {
    if (!grabProc.running && !root.pending) grabProc.running = true
  }

  // Ask the focused window for its selection with its own copy shortcut, then
  // wait for the clipboard to change. Chromium-based apps don't always put a
  // selection in the primary buffer (text boxes, keyboard selections), so the
  // primary buffer alone can still hold text from another window.
  function onGrabbed(raw) {
    var data = {}
    try { data = JSON.parse(raw) || {} } catch (e) {}
    var cursor = data.cursor && typeof data.cursor === "object" ? data.cursor : null
    var win = data.window && typeof data.window === "object" ? data.window : null
    var address = win ? Model.normAddress(win.address) : ""
    // The primary selection counts only when the focused window made it.
    var primary = address && root.primaryOwner === address ? Model.cleanSource(data.text) : ""

    if (!address) {
      root.useSelection("", cursor)
      return
    }
    var mods = root.terminalClass.test(String(win["class"] || "")) ? "CTRL SHIFT" : "CTRL"
    root.pending = { cursor: cursor, primary: primary, seq: root.clipSeq, until: Date.now() + 700 }
    Hyprland.dispatch('hl.dsp.send_shortcut({ mods = "' + mods + '", key = "code:54", window = "address:0x' + address + '" })')
    copyWait.start()
  }

  function onCopyWaited(copied) {
    var p = root.pending
    if (!p) return
    if (copied) {
      clipRead.running = true
      return
    }
    root.pending = null
    root.useSelection(p.primary, p.cursor)
  }

  function onClipboardRead(raw) {
    var p = root.pending
    root.pending = null
    if (!p) return
    root.useSelection(Model.cleanSource(raw) || p.primary, p.cursor)
  }

  function useSelection(text, cursor) {

    // Same selection again while its card is up: treat the key as "dismiss".
    if (root.popupOpened && root.popupState === "done" && text === root.popupSource) {
      root.closePopup()
      return
    }
    // The hotkey's own Super press already closed the card for the same text:
    // keep the old "press again to dismiss" behaviour instead of reopening.
    if (!root.popupOpened && text && text === root.popupSource && Date.now() - root.pressClosedAt < 1500) return

    root.showAt(cursor ? Number(cursor.x) : NaN, cursor ? Number(cursor.y) : NaN)
    if (!text) {
      root.popupSource = ""
      root.popupResult = null
      root.popupError = "nothing"
      root.popupState = "error"
      return
    }

    root.popupSource = text
    root.popupError = ""

    // Translated before: show it from the history right away.
    var target = Model.targetFor(text, root.languages)
    var cached = Model.findEntry(root.history, text, target ? [target] : root.languages)
    if (cached) {
      var result = Object.assign({}, cached, { at: Date.now() })
      root.popupResult = result
      root.popupState = "done"
      root.addHistory(result)
      if (root.copyResult) root.copyText(result.translation)
      return
    }

    root.popupResult = null
    root.popupState = "loading"
    root.startCrow(text)
  }

  readonly property string crowScript: decodeURIComponent(String(Qt.resolvedUrl("bin/crow-fallback")).replace(/^file:\/\//, ""))

  function startCrow(text) {
    if (crowProc.running) {
      // A newer selection wins; the old run is dropped when it exits.
      root.queuedText = text
      crowProc.running = false
      return
    }
    root.queuedText = ""
    // Hebrew (or whichever first language has a script rule) goes to the second
    // language, anything else to the first; decided here from the letters, not
    // by the online detection.
    var target = Model.targetFor(text, root.languages)
    crowProc.wanted = target ? [target] : root.languages
    crowProc.requestedText = text
    crowProc.command = ["timeout", "30", root.crowScript, crowProc.wanted.join("+"), text]
    crowProc.running = true
  }

  function onCrowExited(code) {
    if (root.queuedText) {
      var next = root.queuedText
      Qt.callLater(function() { root.startCrow(next) })
      return
    }
    if (crowProc.requestedText !== root.popupSource) return

    var result = code === 0 ? Model.pickResult(crowOut.text, crowProc.wanted) : null
    if (!result) {
      root.popupError = code === 124 ? "timeout" : "failed"
      root.popupState = "error"
      return
    }

    result.source = root.popupSource
    result.at = Date.now()
    root.popupResult = result
    root.popupState = "done"
    root.addHistory(result)
    if (root.copyResult) root.copyText(result.translation)
  }

  function copyText(text) {
    if (text) Quickshell.execDetached(["wl-copy", "--", text])
  }

  // ── Popup placement ──────────────────────────────────────────────────────

  function focusedScreen() {
    var monitor = Hyprland.focusedMonitor
    var name = monitor ? monitor.name : ""
    for (var i = 0; i < Quickshell.screens.length; i++)
      if (Quickshell.screens[i].name === name) return Quickshell.screens[i]
    return Quickshell.screens.length > 0 ? Quickshell.screens[0] : null
  }

  // hyprctl reports the pointer in layout coordinates, the same space the
  // screens' x/y/width/height live in.
  function showAt(x, y) {
    var screen = null
    if (isFinite(x) && isFinite(y)) {
      for (var i = 0; i < Quickshell.screens.length && !screen; i++) {
        var s = Quickshell.screens[i]
        if (x >= s.x && x < s.x + s.width && y >= s.y && y < s.y + s.height) screen = s
      }
    }
    if (!screen) {
      screen = root.focusedScreen()
      if (!screen) return
      x = screen.x + screen.width / 2
      y = screen.y + screen.height / 3
    }
    root.popupScreen = screen
    root.pointerX = x - screen.x
    root.pointerY = y - screen.y
    root.popupHovered = false
    root.popupOpened = true
  }

  function closePopup() {
    root.popupOpened = false
    root.popupHovered = false
  }

  // ── History ──────────────────────────────────────────────────────────────

  function addHistory(entry) {
    root.history = Model.addEntry(root.history, entry, Model.HISTORY_LIMIT)
    root.saveHistory()
  }

  function removeHistoryAt(index) {
    root.history = Model.removeEntryAt(root.history, index)
    root.saveHistory()
  }

  function clearHistory() {
    root.history = []
    root.saveHistory()
  }

  function saveHistory() {
    historyFile.setText(JSON.stringify(root.history, null, 2) + "\n")
  }

  function toggleHistory() {
    if (root.historyOpened) root.historyOpened = false
    else {
      root.closePopup()
      root.historyLoaded = true
      root.historyOpened = true
    }
  }

  // Drop the history overlay a little after it closes (after its fade-out).
  onHistoryOpenedChanged: {
    if (root.historyOpened) historyUnload.stop()
    else historyUnload.restart()
  }

  Timer {
    id: historyUnload
    interval: 3000
    onTriggered: if (!root.historyOpened) root.historyLoaded = false
  }

  // ── IPC, files, processes ────────────────────────────────────────────────

  ShellIpc {
    target: "drorko.translate"
    function translate(): string { root.translateSelection(); return "ok" }
    function history(): string { root.toggleHistory(); return "ok" }
    function close(): string { root.closePopup(); root.historyOpened = false; return "ok" }
    // For a "dismiss notification" key: closes the card and says whether
    // there was one, so the key can fall through to notifications otherwise.
    function dismiss(): string {
      if (!root.popupOpened) return "none"
      root.closePopup()
      return "closed"
    }
    function ping(): string { return "ok" }
  }

  FileView {
    id: historyFile
    path: root.historyPath
    watchChanges: true
    atomicWrites: true
    printErrors: false
    onLoaded: root.history = Model.parseHistory(text())
    onLoadFailed: root.history = []
    onFileChanged: reload()
  }

  FileView {
    path: root.settingsPath
    watchChanges: true
    printErrors: false
    onLoaded: root.settings = Model.parseSettings(text())
    onLoadFailed: root.settings = ({})
    onFileChanged: reload()
  }

  // Primary selection, pointer position and focused window, read together so
  // the card opens where the text was selected. The script is fixed; the
  // selected text only ever travels as data.
  Process {
    id: grabProc
    command: ["bash", "-c", [
      "t=$(timeout 2 wl-paste --primary --type text --no-newline 2>/dev/null | head -c 20000)",
      "c=$(hyprctl -j cursorpos 2>/dev/null)",
      "jq -e 'type == \"object\"' >/dev/null 2>&1 <<<\"$c\" || c=null",
      "w=$(hyprctl -j activewindow 2>/dev/null)",
      "jq -e 'type == \"object\" and (.address // \"\") != \"\"' >/dev/null 2>&1 <<<\"$w\" || w=null",
      "jq -cn --arg t \"$t\" --argjson c \"$c\" --argjson w \"$w\" '{text: $t, cursor: $c, window: (if $w then {address: $w.address, class: ($w.class // \"\")} else null end)}'"
    ].join("\n")]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.onGrabbed(text)
    }
  }

  // Waits (up to 700 ms) for the copy shortcut to change the clipboard.
  Timer {
    id: copyWait
    interval: 30
    repeat: true
    onTriggered: {
      var p = root.pending
      if (!p) { stop(); return }
      if (root.clipSeq > p.seq) { stop(); root.onCopyWaited(true) }
      else if (Date.now() > p.until) { stop(); root.onCopyWaited(false) }
    }
  }

  Process {
    id: clipRead
    command: ["bash", "-c", "timeout 2 wl-paste --type text --no-newline 2>/dev/null | head -c 20000"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.onClipboardRead(text)
    }
  }

  // Note the focused window on every primary-selection change, and count
  // clipboard changes. The selected text itself is read and thrown away.
  Process {
    id: primaryWatch
    running: true
    command: ["wl-paste", "--primary", "--watch", "bash", "-c", "cat >/dev/null; echo changed"]
    stdout: SplitParser {
      onRead: function(line) {
        if (String(line).trim() !== "changed") return
        var t = Hyprland.activeToplevel
        root.primaryOwner = t ? Model.normAddress(t.address) : ""
      }
    }
    onExited: watchRestart.restart()
  }

  Process {
    id: clipWatch
    running: true
    command: ["wl-paste", "--watch", "bash", "-c", "cat >/dev/null; echo changed"]
    stdout: SplitParser {
      onRead: function(line) { if (String(line).trim() === "changed") root.clipSeq += 1 }
    }
    onExited: watchRestart.restart()
  }

  Timer {
    id: watchRestart
    interval: 2000
    onTriggered: {
      if (!primaryWatch.running) primaryWatch.running = true
      if (!clipWatch.running) clipWatch.running = true
    }
  }

  Process {
    id: crowProc
    property string requestedText: ""
    property var wanted: []
    stdout: StdioCollector { id: crowOut; waitForEnd: true }
    onExited: function(exitCode) { Qt.callLater(function() { root.onCrowExited(exitCode) }) }
  }

  // Any key or mouse-button press anywhere closes the card. The watcher only
  // observes input (never grabs it), so the press still reaches the app.
  readonly property string pressScript: decodeURIComponent(String(Qt.resolvedUrl("bin/wait-any-press")).replace(/^file:\/\//, ""))

  Process {
    id: pressWatch
    command: ["python3", "-I", root.pressScript]
    running: root.popupOpened
    stdout: SplitParser {
      onRead: function(line) {
        if (String(line).trim() !== "pressed") return
        root.pressClosedAt = Date.now()
        root.closePopup()
      }
    }
  }

  Timer {
    id: hideTimer
    interval: root.popupState === "done"
      ? Model.popupDuration(root.popupResult ? root.popupResult.translation : "")
      : 3500
    running: root.popupOpened && !root.popupHovered && root.popupState !== "loading"
    onTriggered: root.closePopup()
  }

  // ── Popup card next to the pointer ───────────────────────────────────────

  LazyLoader {
    active: root.popupOpened

    PanelWindow {
      id: popup
      screen: root.popupScreen
      anchors { top: true; bottom: true; left: true; right: true }
      color: "transparent"
      exclusionMode: ExclusionMode.Ignore
      WlrLayershell.namespace: "drorko-translate"
      WlrLayershell.layer: WlrLayer.Overlay
      WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
      // Only the card takes clicks; everything around it reaches the windows below.
      mask: Region { item: card }

      TranslatePopup {
        id: card
        strings: pluginStrings
        phase: root.popupState
        source: root.popupSource
        result: root.popupResult
        error: root.popupError
        copied: root.copyResult
        readonly property var spot: Model.placeCard(root.pointerX, root.pointerY, width, height,
          popup.width, popup.height, Style.space(22))
        x: spot.x
        y: spot.y
        onHoveredChanged: root.popupHovered = hovered
        onCopyRequested: {
          if (root.popupResult) root.copyText(root.popupResult.translation)
          root.closePopup()
        }
        onDismissRequested: root.closePopup()
      }
    }
  }

  // ── History overlay ──────────────────────────────────────────────────────

  Loader {
    active: root.historyLoaded
    // Opened is set after loading, so the overlay sees it change to true.
    onLoaded: item.opened = Qt.binding(function() { return root.historyOpened })

    sourceComponent: HistoryOverlay {
      strings: pluginStrings
      opened: false
      history: root.history
      onCloseRequested: root.historyOpened = false
      onCopyRequested: function(text) {
        root.historyOpened = false
        root.copyText(text)
      }
      onRemoveRequested: function(index) { root.removeHistoryAt(index) }
      onClearRequested: root.clearHistory()
    }
  }
}
