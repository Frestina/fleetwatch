import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Bar widget for the bundled `fleetwatch` command (bin/fleetwatch). That command
// decides what counts as a problem and reports each machine's status, issues
// and display text in --json; this widget only shows it.
//
// left = popup · middle = refresh now · right = full table in a terminal.
// Clicking a machine in the popup opens an ssh session to it, its arrow lists
// its pending updates, and each issue can be handed to the agent to explain.
// The popup's footer edits the hosts
// file and settings, hands the setup to an agent, or uninstalls; saving either
// file checks again.
Panel {
  id: root
  moduleName: "io.github.frestina.fleetwatch"
  ipcTarget: "io.github.frestina.fleetwatch"
  // Own the target so it can carry refresh alongside open/close/toggle.
  manageIpc: false

  property var machines: []
  property bool loading: false
  property string error: ""
  property var checkedAt: null
  // The machine whose pending updates are open, one at a time so the popup
  // stays on screen. Held here because a refresh rebuilds the rows.
  property string expandedLabel: ""
  // Per run: a binary that fails to start only flips proc.running, with no
  // exited or stream signals, so finish() keys off running and these.
  property bool procStarted: false
  property int procExitCode: 0
  // A refresh-now that arrived mid-run (Unix seconds), replayed once it ends.
  property real pendingSince: 0
  // Panel, unlike BarWidget, does not lift the bar's orientation; a left or
  // right bar is too narrow for the count beside the glyph.
  readonly property bool vertical: bar ? bar.vertical : false

  readonly property string command: decodeURIComponent(Qt.resolvedUrl("bin/fleetwatch").toString().replace(/^file:\/\//, ""))
  // Matches HOSTS_FILE and CONFIG_FILE in bin/fleetwatch, which creates both on first run.
  readonly property string fleetDir: (Quickshell.env("XDG_CONFIG_HOME") || Quickshell.env("HOME") + "/.config") + "/fleet"
  readonly property string hostsFile: fleetDir + "/hosts"
  readonly property string configFile: fleetDir + "/watch/config.toml"
  // Matches DISMISSED_FILE in bin/fleetwatch.
  readonly property string dismissedFile: (Quickshell.env("XDG_STATE_HOME") || Quickshell.env("HOME") + "/.local/state") + "/fleet/watch/dismissed-crashes.json"
  // Matches QUIETED_FILE in bin/fleetwatch.
  readonly property string quietedFile: dismissedFile.replace(/dismissed-crashes\.json$/, "dismissed-warnings.json")
  readonly property int refreshSec: Math.max(60, Number(setting("refreshIntervalSec", 600)) || 600)

  // At least one machine is checked over ssh.
  readonly property bool hasRemote: machines.some(function(m) { return !m.local })
  // Nothing listed yet but the machine this runs on.
  readonly property bool onlyThisMachine: error === "" && machines.length > 0 && machines.every(function(m) { return m.local })
  // When the hosts file, settings or dismissals were saved (Unix
  // seconds); see fileSaved().
  property real savedAt: 0
  // A watch only takes on a file that exists, and the script creates all four
  // on its first run, so the watchers start once a check has succeeded.
  property bool filesReady: false

  readonly property var needAttention: machines.filter(function(m) {
    return m.view && m.view.status !== "ok"
  })
  // bad outranks warn; the bar icon turns urgent only for it.
  readonly property bool urgent: error !== "" || machines.some(function(m) {
    return m.view && m.view.status === "bad"
  })

  // Warnings in the theme's orange (or yellow), which the shell's palette
  // lacks; its accent can be any hue, red included.
  property color warnColor: Commons.Color.accent

  readonly property string statusText: {
    if (loading && machines.length === 0) return "Checking…"
    if (error !== "") return "Check failed"
    if (needAttention.length === 0) return "All good"
    return needAttention.length + (needAttention.length === 1 ? " needs" : " need") + " attention"
  }

  readonly property string tooltipText: {
    if (error !== "") return "Fleetwatch: " + error
    if (needAttention.length === 0) return "Fleetwatch: all good"
    return "Fleetwatch: " + needAttention.map(function(m) { return m.label }).join(", ")
  }

  // maxAge lets every monitor's copy of this widget share one collection:
  // `fleetwatch` holds a lock and serves its cached result while it is fresh.
  function refresh(maxAge) {
    root.check(["--max-age", String(maxAge === undefined ? root.refreshSec - 30 : maxAge)])
  }

  // Collect unless a collection started at or after `since` (Unix seconds).
  function refreshSince(since) {
    if (proc.running) {
      pendingSince = Math.max(pendingSince, since)
      return
    }
    root.check(["--since", String(since)])
  }

  // Refresh every monitor's copy with one shared timestamp: the first to get
  // the lock collects and the rest read its result, instead of each forcing
  // its own collection.
  function refreshNow() {
    var since = Date.now() / 1000
    var items = root.bar && typeof root.bar.moduleWidgets === "function"
      ? root.bar.moduleWidgets(root.moduleName) : []
    if (items.indexOf(root) < 0) items = items.concat([root])
    for (var i = 0; i < items.length; i++)
      if (items[i] && typeof items[i].refreshSince === "function") items[i].refreshSince(since)
  }

  function check(args) {
    if (proc.running) return
    loading = true
    procStarted = false
    procExitCode = 0
    proc.command = [root.command, "--json"].concat(args)
    proc.running = true
  }

  function finish() {
    loading = false
    if (!procStarted) {
      error = "could not run " + root.command
    } else {
      var reason = errOut.text.trim().split("\n").pop()
      try {
        if (procExitCode !== 0) throw new Error(reason || "`fleetwatch --json` exited " + procExitCode)
        var data = JSON.parse(out.text)
        if (!Array.isArray(data)) throw new Error("unexpected output from `fleetwatch --json`")
        machines = data
        error = ""
        filesReady = true
        checkedAt = new Date()
      } catch (e) {
        error = e.message || reason || "`fleetwatch --json` failed"
      }
    }
    if (pendingSince > 0) {
      var since = pendingSince
      pendingSince = 0
      Qt.callLater(root.refreshSince, since)
    }
  }

  // Plugins get a scoped bar facade with run() but no shellQuote(); quote here.
  function openTable() {
    if (root.bar) root.bar.run("omarchy-launch-floating-terminal-with-presentation " + Util.shellQuote(root.command))
  }

  // --edit hosts|config, --ask-agent [label issue]: the script opens the editor or agent.
  function runCommand(args) {
    if (!root.bar) return
    root.close()
    root.bar.run([root.command].concat(args).map(Util.shellQuote).join(" "))
  }

  // The rest of a long list; less keeps its top, the reboot ones, in view.
  function openUpdates(machine) {
    if (!root.bar) return
    root.close()
    root.bar.run("omarchy-launch-floating-terminal-with-presentation "
      + Util.shellQuote([root.command, "--updates", machine.label].map(Util.shellQuote).join(" ") + " | less -FX"))
  }

  function uninstall() {
    if (!root.bar) return
    root.close()
    root.bar.run("omarchy-launch-floating-terminal-with-presentation " + Util.shellQuote(Util.shellQuote(root.command) + " --uninstall"))
  }

  // The popup stays open: the dismissed file's watcher checks again, and the
  // crash line goes away.
  function dismissCrashes(machine, ids) {
    if (!root.bar || !ids || ids.length === 0) return
    root.bar.run([root.command, "--dismiss-crashes", machine.label].concat(ids).map(Util.shellQuote).join(" "))
  }

  // A warning with a key hides until a check finds it gone.
  function dismissWarning(machine, key) {
    if (!root.bar || !key) return
    root.bar.run([root.command, "--dismiss-warning", machine.label, key].map(Util.shellQuote).join(" "))
  }

  function ssh(machine) {
    if (!root.bar || machine.local) return
    root.close()
    root.bar.run("omarchy-launch-tui --app-id=org.omarchy.ssh ssh -- " + Util.shellQuote(machine.target))
  }

  // Muted text as see-through bar foreground, so it recedes on light and dark
  // themes alike (Qt.darker only mutes light-on-dark).
  function dim(alpha) {
    return Qt.rgba(root.barForeground.r, root.barForeground.g, root.barForeground.b, alpha)
  }

  function statusColor(status) {
    if (status === "bad") return Commons.Color.urgent
    if (status === "warn") return root.warnColor
    return root.dim(0.35)
  }

  // The first of orange, yellow and ANSI yellow that colors.toml has.
  function loadWarnColor(raw) {
    var found = {}
    String(raw || "").split("\n").forEach(function(line) {
      var match = line.match(/^\s*([A-Za-z0-9_-]+)\s*=\s*["']?(#[0-9A-Fa-f]{6})/)
      if (match) found[match[1]] = match[2]
    })
    root.warnColor = found.orange || found.yellow || found.color3 || Commons.Color.accent
  }

  function column(machine, name) {
    var c = machine.view && machine.view.columns ? machine.view.columns[name] : null
    return c ? c.text : ""
  }

  function statsLine(machine) {
    if (machine.error) return "unreachable"
    var parts = ["load " + column(machine, "LOAD"), "mem " + column(machine, "MEM"),
                 "disk " + column(machine, "DISK /").split(" ")[0]]
    var summary = machine.view && machine.view.updates ? machine.view.updates.summary : ""
    if (summary) parts.push(summary)
    return parts.join(" · ")
  }

  // "updated 12d ago · " ahead of the uptime; a "?" is an issue line instead.
  function updatedText(machine) {
    var updated = column(machine, "UPDATED")
    return /ago$|^today$/.test(updated) ? "updated " + updated + " · " : ""
  }

  onOpenedChanged: {
    // Opening shows whatever is cached at once; refresh if it is getting old.
    if (opened && (!checkedAt || Date.now() - checkedAt.getTime() > 60000)) refresh(60)
    if (!opened) expandedLabel = ""
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  IpcHandler {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    // The target routes to one instance; refreshNow() relays to the others.
    function refresh(): void { root.refreshNow() }
  }

  // Both streams finish and exited fires before running drops, so finish()
  // sees this run's complete output.
  Process {
    id: proc
    onStarted: root.procStarted = true
    onExited: function(exitCode) { root.procExitCode = exitCode }
    onRunningChanged: if (!running) root.finish()
    stdout: StdioCollector { id: out; waitForEnd: true }
    stderr: StdioCollector { id: errOut; waitForEnd: true }
  }

  // Every monitor's copy sees the save; collecting only if no collection
  // started after it lets them share one, like refreshNow().
  function fileSaved() {
    if (!saveSettle.running) root.savedAt = Date.now() / 1000
    saveSettle.restart()
  }

  FileView {
    id: themeColors
    path: Commons.Color.currentThemePath + "/colors.toml"
    printErrors: false
    onLoaded: root.loadWarnColor(text())
    onLoadFailed: root.loadWarnColor("")
  }

  // A theme switch reaches the shell's palette over IPC, without a file
  // change to watch; read the new theme when the palette changes.
  Connections {
    target: Commons.Color
    function onAccentChanged() { themeColors.reload() }
    function onUrgentChanged() { themeColors.reload() }
    function onBackgroundChanged() { themeColors.reload() }
  }

  FileView {
    path: root.filesReady ? root.hostsFile : ""
    watchChanges: true
    printErrors: false
    onFileChanged: root.fileSaved()
  }

  FileView {
    path: root.filesReady ? root.configFile : ""
    watchChanges: true
    printErrors: false
    onFileChanged: root.fileSaved()
  }

  FileView {
    path: root.filesReady ? root.dismissedFile : ""
    watchChanges: true
    printErrors: false
    onFileChanged: root.fileSaved()
  }

  FileView {
    path: root.filesReady ? root.quietedFile : ""
    watchChanges: true
    printErrors: false
    onFileChanged: root.fileSaved()
  }

  // Editors save in several steps; check once they are done.
  Timer {
    id: saveSettle
    interval: 500
    onTriggered: root.refreshSince(root.savedAt)
  }

  Timer {
    interval: root.refreshSec * 1000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    // The count beside the glyph, on a horizontal bar; a vertical one has no
    // room, and the tooltip says it. From Omarchy 4.5.0 the count goes in
    // labelText, as the battery's percentage does: the shell fits all of
    // text into one icon's box, so a count there would shrink the glyph with
    // it. An older shell has no labelText, and draws text at its own size,
    // so there the count stays in text. Assigning labelText where it does
    // not exist would fail the whole icon, hence the check.
    readonly property string countText: root.needAttention.length > 0 && !root.vertical
      ? String(root.needAttention.length) : ""
    readonly property bool hasLabel: "labelText" in button
    text: countText !== "" && !hasLabel ? "󰒋 " + countText : "󰒋"
    Component.onCompleted: {
      if (hasLabel) button.labelText = Qt.binding(function() { return button.countText })
    }
    // A label widens the button by its own width; only a count in text needs
    // the wider slot.
    slotSize: Style.bar.iconSlot * (countText !== "" && !hasLabel ? 1.1 + 0.5 * countText.length : 1)
    active: root.urgent
    // Dim while only this machine is listed; with others it stays in full.
    dimmed: !root.hasRemote && !root.urgent && root.needAttention.length === 0 && root.error === ""
    tooltipText: root.opened ? "" : root.tooltipText
    onPressed: function(b) {
      if (b === Qt.RightButton) root.openTable()
      else if (b === Qt.MiddleButton) root.refreshNow()
      else root.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(400))
    contentHeight: panel.fittedContentHeight(content.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) { if (t === "r") root.refreshNow() }

      Column {
        id: content
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: Style.space(12)

        // ---------- Hero: icon · title/status · actions ----------
        RowLayout {
          width: parent.width
          spacing: Style.space(12)

          Text {
            text: "󰒋"
            color: root.urgent ? Commons.Color.urgent : root.needAttention.length > 0 ? root.warnColor : root.barForeground
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.display
          }

          Column {
            Layout.fillWidth: true
            spacing: Style.space(2)

            Text {
              text: "Fleetwatch"
              color: root.barForeground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.title
              font.bold: true
            }

            Text {
              textFormat: Text.PlainText
              text: (root.loading ? "Checking… " : root.statusText + (root.checkedAt
                ? " · " + Qt.formatTime(root.checkedAt, "HH:mm") : "")).toUpperCase()
              color: root.error !== "" ? Commons.Color.urgent : root.dim(0.6)
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
              font.letterSpacing: 1.2
              elide: Text.ElideRight
              width: parent.width
            }
          }

          PanelActionButton {
            iconText: "󰑐"
            tooltipText: "Check now (r)"
            foreground: root.barForeground
            fontFamily: root.bar.fontFamily
            enabled: !root.loading
            onClicked: root.refreshNow()
          }

          PanelActionButton {
            iconText: "󰆍"
            tooltipText: "Full table in a terminal"
            foreground: root.barForeground
            fontFamily: root.bar.fontFamily
            onClicked: { root.close(); root.openTable() }
          }
        }

        Text {
          visible: root.error !== ""
          width: parent.width
          textFormat: Text.PlainText
          text: root.error
          wrapMode: Text.Wrap
          color: Commons.Color.urgent
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.bodySmall
        }

        PanelSeparator { foreground: root.barForeground }

        // ---------- One block per machine ----------
        Repeater {
          model: root.machines

          delegate: Rectangle {
            id: machineRow
            required property var modelData
            readonly property var issues: modelData.view ? modelData.view.issues : []
            readonly property var updates: modelData.view ? modelData.view.updates : null
            readonly property bool hasUpdates: !!updates && updates.list.length + updates.held.length > 0
            readonly property int moreUpdates: updates ? updates.more + updates.held_more : 0
            readonly property string sizes: modelData.view && modelData.view.sizes ? modelData.view.sizes : ""
            readonly property bool expandable: hasUpdates || sizes !== ""
            readonly property bool expanded: expandable && root.expandedLabel === modelData.label

            width: content.width
            implicitHeight: rowColumn.implicitHeight + Style.space(12)
            radius: Style.cornerRadius
            color: rowMouse.containsMouse && !modelData.local
              ? root.dim(0.06)
              : "transparent"

            MouseArea {
              id: rowMouse
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: machineRow.modelData.local ? Qt.ArrowCursor : Qt.PointingHandCursor
              onClicked: root.ssh(machineRow.modelData)
            }

            Column {
              id: rowColumn
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.leftMargin: Style.space(6)
              anchors.rightMargin: Style.space(6)
              spacing: Style.space(3)

              RowLayout {
                width: parent.width
                spacing: Style.space(8)

                Rectangle {
                  implicitWidth: Style.space(8)
                  implicitHeight: Style.space(8)
                  radius: width / 2
                  color: root.statusColor(machineRow.modelData.view ? machineRow.modelData.view.status : "bad")
                }

                Text {
                  Layout.fillWidth: true
                  textFormat: Text.PlainText
                  text: machineRow.modelData.label + (machineRow.modelData.local ? "  (this machine)" : "")
                  color: root.barForeground
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.body
                  font.bold: true
                  elide: Text.ElideRight
                }

                Text {
                  textFormat: Text.PlainText
                  text: machineRow.modelData.error ? ""
                    : root.updatedText(machineRow.modelData) + "up " + root.column(machineRow.modelData, "UP")
                  color: root.dim(0.6)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                }
              }

              RowLayout {
                width: parent.width
                spacing: Style.space(4)

                Text {
                  Layout.fillWidth: true
                  leftPadding: Style.space(16)
                  textFormat: Text.PlainText
                  text: root.statsLine(machineRow.modelData)
                  color: root.dim(0.6)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }

                PanelActionButton {
                  visible: machineRow.expandable
                  iconText: machineRow.expanded ? "󰅃" : "󰅀"
                  tooltipText: machineRow.expanded ? "Hide the details"
                    : machineRow.hasUpdates ? "Show RAM, disk and pending updates" : "Show RAM and disk"
                  size: Style.space(16)
                  fontSize: Style.font.caption
                  foreground: root.barForeground
                  fontFamily: root.bar.fontFamily
                  onClicked: root.expandedLabel = machineRow.expanded ? "" : machineRow.modelData.label
                }
              }

              // ---------- Sizes and pending updates, the arrow above opens them ----------
              Column {
                id: updateList
                visible: machineRow.expanded
                width: parent.width
                spacing: Style.space(2)

                Text {
                  visible: machineRow.sizes !== ""
                  width: parent.width
                  leftPadding: Style.space(16)
                  bottomPadding: machineRow.hasUpdates ? Style.space(4) : 0
                  textFormat: Text.PlainText
                  text: machineRow.sizes
                  color: root.dim(0.6)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }

                // The held ones come last, under a heading of their own.
                Repeater {
                  model: machineRow.expanded ? machineRow.updates.list.concat(machineRow.updates.held) : []

                  delegate: Column {
                    id: updateRow
                    required property var modelData
                    required property int index
                    width: updateList.width
                    spacing: Style.space(2)

                    Text {
                      visible: updateRow.index === machineRow.updates.list.length
                      topPadding: updateRow.index > 0 ? Style.space(4) : 0
                      leftPadding: Style.space(16)
                      textFormat: Text.PlainText
                      text: "Held back on purpose"
                      color: root.dim(0.6)
                      font.family: root.bar.fontFamily
                      font.pixelSize: Style.font.caption
                      font.bold: true
                    }

                    RowLayout {
                      width: updateRow.width
                      spacing: Style.space(8)

                      // Fills only up to its text; the spacer takes what is left, so
                      // the tag stays beside the name and the versions on the right.
                      Text {
                        Layout.fillWidth: true
                        Layout.maximumWidth: implicitWidth
                        leftPadding: Style.space(16)
                        textFormat: Text.PlainText
                        text: updateRow.modelData.name
                        color: root.barForeground
                        font.family: root.bar.fontFamily
                        font.pixelSize: Style.font.caption
                        elide: Text.ElideRight
                      }

                      Text {
                        visible: updateRow.modelData.tag !== ""
                        textFormat: Text.PlainText
                        text: updateRow.modelData.tag
                        color: updateRow.modelData.tag === "reboot" ? root.warnColor : root.dim(0.6)
                        font.family: root.bar.fontFamily
                        font.pixelSize: Style.font.caption
                      }

                      Item { Layout.fillWidth: true }

                      Text {
                        Layout.maximumWidth: updateList.width * 0.6
                        textFormat: Text.PlainText
                        text: updateRow.modelData.old + " → " + updateRow.modelData.new
                        color: root.dim(0.6)
                        font.family: root.bar.fontFamily
                        font.pixelSize: Style.font.caption
                        elide: Text.ElideMiddle
                      }
                    }
                  }
                }

                RowLayout {
                  visible: machineRow.hasUpdates
                  width: parent.width
                  spacing: Style.space(4)

                  Text {
                    Layout.fillWidth: true
                    leftPadding: Style.space(16)
                    textFormat: Text.PlainText
                    text: machineRow.moreUpdates > 0 ? "+" + machineRow.moreUpdates + " more" : ""
                    color: root.dim(0.6)
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.caption
                  }

                  PanelActionButton {
                    visible: machineRow.moreUpdates > 0
                    iconText: "󰆍"
                    tooltipText: "All of them in a terminal"
                    foreground: root.barForeground
                    fontFamily: root.bar.fontFamily
                    onClicked: root.openUpdates(machineRow.modelData)
                  }

                  PanelActionButton {
                    iconText: "󰚩"
                    tooltipText: "Ask your agent whether to update now"
                    foreground: root.barForeground
                    fontFamily: root.bar.fontFamily
                    onClicked: root.runCommand(["--ask-agent", machineRow.modelData.label, machineRow.updates.issue])
                  }
                }
              }

              Repeater {
                model: machineRow.issues

                delegate: RowLayout {
                  id: issueRow
                  required property var modelData
                  width: rowColumn.width
                  spacing: Style.space(4)

                  Text {
                    Layout.fillWidth: true
                    leftPadding: Style.space(16)
                    textFormat: Text.PlainText
                    text: "• " + issueRow.modelData.text
                    wrapMode: Text.Wrap
                    color: issueRow.modelData.severity === "bad" ? Commons.Color.urgent
                      : issueRow.modelData.severity === "warn" ? root.warnColor : root.barForeground
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.bodySmall
                  }

                  PanelActionButton {
                    iconText: "󰚩"
                    tooltipText: "Ask your agent about this"
                    foreground: root.barForeground
                    fontFamily: root.bar.fontFamily
                    onClicked: root.runCommand(["--ask-agent", machineRow.modelData.label, issueRow.modelData.text])
                  }

                  // Crash lines hide exactly these crashes, so later ones show;
                  // warnings hide until they clear.
                  PanelActionButton {
                    visible: !!issueRow.modelData.crashes || !!issueRow.modelData.until
                    iconText: "󰃢"
                    tooltipText: issueRow.modelData.crashes ? "Dismiss these crashes" : "Dismiss " + issueRow.modelData.until
                    foreground: root.barForeground
                    fontFamily: root.bar.fontFamily
                    onClicked: issueRow.modelData.crashes
                      ? root.dismissCrashes(machineRow.modelData, issueRow.modelData.crashes)
                      : root.dismissWarning(machineRow.modelData, issueRow.modelData.key)
                  }
                }
              }
            }
          }
        }

        Text {
          visible: root.hasRemote
          width: parent.width
          textFormat: Text.PlainText
          text: "Click a machine to ssh in"
          horizontalAlignment: Text.AlignHCenter
          color: root.dim(0.45)
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.caption
        }

        Text {
          visible: root.onlyThisMachine
          width: parent.width
          textFormat: Text.PlainText
          text: "Only this machine is listed so far. Add your others to the list, or let your coding agent find them with you."
          wrapMode: Text.Wrap
          horizontalAlignment: Text.AlignHCenter
          color: root.dim(0.6)
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.bodySmall
        }

        PanelSeparator { foreground: root.barForeground }

        // ---------- Footer: the two files, then uninstall · agent setup, each split left and right ----------
        RowLayout {
          width: parent.width
          spacing: Style.space(4)

          Button {
            iconText: "󰏫"
            text: "Machines"
            tooltipText: "Edit the list of machines"
            foreground: root.barForeground
            fontFamily: root.bar.fontFamily
            fontSize: Style.font.bodySmall
            onClicked: root.runCommand(["--edit", "hosts"])
          }

          Item { Layout.fillWidth: true }

          Button {
            iconText: "󰒓"
            text: "Settings"
            tooltipText: "Edit the optional settings"
            foreground: root.barForeground
            fontFamily: root.bar.fontFamily
            fontSize: Style.font.bodySmall
            onClicked: root.runCommand(["--edit", "config"])
          }
        }

        RowLayout {
          width: parent.width
          spacing: Style.space(4)

          // Asks in a terminal what to remove before it removes anything.
          Button {
            iconText: "󰆴"
            text: "Uninstall"
            tooltipText: "Asks what to remove, then uninstalls Fleetwatch"
            foreground: root.barForeground
            fontFamily: root.bar.fontFamily
            fontSize: Style.font.bodySmall
            onClicked: root.uninstall()
          }

          Item { Layout.fillWidth: true }

          // The guide tells a first setup from a later visit by the files.
          Button {
            iconText: "󰚩"
            text: root.onlyThisMachine ? "Set up with agent" : "Ask agent"
            tooltipText: root.onlyThisMachine
              ? "Your default coding agent finds your machines and fills in the list with you"
              : "Your default coding agent goes through your setup with you, or explains what it shows"
            foreground: root.barForeground
            fontFamily: root.bar.fontFamily
            fontSize: Style.font.bodySmall
            bordered: root.onlyThisMachine
            onClicked: root.runCommand(["--ask-agent"])
          }
        }
      }
    }
  }
}
