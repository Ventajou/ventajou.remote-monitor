import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Ui
import qs.Commons
import qs.Commons as Commons
import "RemoteModel.js" as Model

// Remote-monitor bar widget. One `ssh` invocation per machine per poll
// collects CPU, memory, disk and temperature; polls run every 30 s while a
// machine is reachable and every 5 minutes while it is not. Left click opens
// a popup with horizontal bars, history graphs, drag-to-reorder, add and
// remove. Machine configuration lives in this widget's shell.json entry;
// history aggregates live in a separate state file so polling never churns
// shell.json.
BarWidget {
  id: root
  moduleName: "ventajou.remote-monitor"

  // Set with `omarchy agent look plugin --set previewDemo=true` to preview
  // the bar and popup without touching a real host.
  property bool previewDemo: false

  property bool popupOpen: false
  function close() { popupOpen = false }
  function open() { popupOpen = true }
  function togglePanel() { popupOpen = !popupOpen }
  readonly property bool opened: popupOpen

  property var machines: []
  // Display order everywhere (bar and panel) is alphabetical by name;
  // the stored array keeps insertion order.
  readonly property var sortedMachines: {
    var copy = root.machines.slice()
    copy.sort(function (a, b) { return String(a.name).localeCompare(String(b.name)) })
    return copy
  }
  property string historyRange: "1h"
  property var stateById: ({})
  property var rawHistory: ({})
  property var buckets5: ({})
  property var buckets1h: ({})
  property bool historyLoaded: false

  property string confirmingRemoveId: ""

  property string newOs: "linux"
  property bool addExpanded: false
  property bool adding: false
  property string addErrorKey: ""
  property string addErrorTarget: ""
  property int addErrorExit: 0

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  readonly property string historyDir: (Quickshell.env("HOME") || "") + "/.local/state/omarchy/plugins/ventajou.remote-monitor"
  readonly property string historyPath: historyDir + "/history.json"

  // ------------------------------------------------------------------ state

  function defaultState(nextPollAt) {
    return { online: false, cpu: null, mem: null, disk: null, temp: null,
      diskUsed: null, diskTotal: null,
      hasTemp: false, lastOk: 0, nextPollAt: nextPollAt || 0, inFlight: false,
      lastErrorKey: "", consecutiveFails: 0 }
  }

  function stateFor(machine) {
    return root.stateById[machine.id] || root.defaultState(0)
  }

  function setState(id, patch) {
    var next = {}
    for (var key in root.stateById) next[key] = root.stateById[key]
    var current = next[id] || root.defaultState(0)
    for (var p in patch) current[p] = patch[p]
    next[id] = current
    root.stateById = next
  }

  function findMachine(id) {
    for (var i = 0; i < root.machines.length; i++)
      if (root.machines[i].id === id) return root.machines[i]
    return null
  }

  // ---------------------------------------------------------------- settings

  function persistSettings(values) {
    var entry = { id: root.moduleName }
    for (var existing in root.settings) if (existing !== "id") entry[existing] = root.settings[existing]
    for (var key in values) {
      if (values[key] === undefined) delete entry[key]
      else entry[key] = values[key]
    }
    root.settings = entry
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function")
      root.bar.shell.updateEntryInline(root.moduleName, entry)
  }

  function persistMachines(next) { persistSettings({ machines: next }) }

  function refreshMachinesFromSettings() {
    var raw = root.settings ? root.settings.machines : undefined
    var list = []
    var changed = false
    if (Array.isArray(raw)) {
      for (var i = 0; i < raw.length; i++) {
        var m = raw[i]
        if (!m || typeof m.name !== "string" || typeof m.ssh !== "string") continue
        if (m.os !== "linux" && m.os !== "mac") continue
        var entry = { id: typeof m.id === "string" && m.id !== "" ? m.id : Model.makeId(),
          name: m.name, ssh: m.ssh, os: m.os }
        if (entry.id !== m.id) changed = true
        list.push(entry)
      }
    }
    if (JSON.stringify(list) === JSON.stringify(root.machines)) {
      if (typeof raw === "string" || (raw && !Array.isArray(raw))) changed = false
    } else {
      root.machines = list
    }
    if (changed) persistMachines(root.machines)
    // Stagger first polls so all machines do not SSH at once.
    for (var j = 0; j < root.machines.length; j++) {
      if (!root.stateById[root.machines[j].id])
        root.setState(root.machines[j].id, { nextPollAt: Date.now() + j * 2000 })
    }
    var range = root.setting("historyRange", "1h")
    root.historyRange = Model.RANGES.indexOf(range) >= 0 ? range : "1h"
  }

  onSettingsChanged: refreshMachinesFromSettings()

  // ---------------------------------------------------------------- polling

  Component {
    id: sshComponent
    Process {
      id: proc
      property var done: null
      stdout: StdioCollector { id: out; waitForEnd: true }
      stderr: StdioCollector { id: err; waitForEnd: true }
      onExited: function (code) {
        var cb = proc.done
        proc.done = null
        if (cb) cb(code, out.text, err.text)
        proc.destroy()
      }
    }
  }

  // Process is not an Item, so its kill timer lives at root scope instead.
  Component {
    id: killTimerComponent
    Timer {
      property var proc: null
      interval: 20000
      repeat: false
      onTriggered: {
        if (proc && proc.running && typeof proc.kill === "function") {
          proc.kill()
        }
      }
    }
  }

  function runProbe(command, callback) {
    var proc = sshComponent.createObject(root, { command: command })
    var timer = killTimerComponent.createObject(root)
    timer.proc = proc
    proc.done = function (code, stdout, stderr) {
      timer.stop()
      timer.destroy()
      callback(code, stdout, stderr)
    }
    timer.start()
    proc.running = true
  }

  function pollMachine(machine, manual) {
    if (root.stateFor(machine).inFlight) return
    root.setState(machine.id, { inFlight: true })
    root.runProbe(Model.sshCommand(machine.ssh, machine.os),
      function (code, stdout, stderr) { root.handlePollResult(machine, code, stdout, stderr) })
  }

  function handlePollResult(machine, code, stdout, stderr) {
    if (!root.findMachine(machine.id)) return
    var values = Model.parseOutput(stdout)
    if (code === 0 && values) {
      var now = Date.now()
      root.recordSample(machine.id, now, values)
      root.setState(machine.id, { online: true, cpu: values.cpu, mem: values.mem,
        disk: values.disk, diskUsed: values.diskUsed, diskTotal: values.diskTotal,
        temp: values.temp, hasTemp: values.temp !== null,
        lastOk: now, inFlight: false, nextPollAt: now + 30000, lastErrorKey: "",
        consecutiveFails: 0 })
    } else {
      // A lone transient failure (SSH timeout, DNS hiccup) should not blind
      // the widget for five minutes: keep the 30 s cadence for the first two
      // failures and only escalate to the 5-minute retry when it keeps failing.
      var fails = (root.stateFor(machine).consecutiveFails || 0) + 1
      root.setState(machine.id, { online: false, cpu: null, mem: null, disk: null,
        temp: null, inFlight: false, nextPollAt: Date.now() + (fails <= 2 ? 30000 : 300000),
        lastErrorKey: Model.describeError(code, stderr, values), consecutiveFails: fails })
    }
  }

  function refreshAll() {
    for (var i = 0; i < root.machines.length; i++) pollMachine(root.machines[i], true)
  }

  Timer {
    id: scheduler
    interval: 1000
    running: root.machines.length > 0 && !root.previewDemo
    repeat: true
    onTriggered: {
      var now = Date.now()
      for (var i = 0; i < root.machines.length; i++) {
        var st = root.stateFor(root.machines[i])
        if (!st.inFlight && now >= st.nextPollAt) root.pollMachine(root.machines[i], false)
      }
    }
  }

  // ---------------------------------------------------------------- history

  Process {
    id: historyDirProc
    command: ["mkdir", "-p", root.historyDir]
  }

  FileView {
    id: historyFile
    path: root.historyPath
    blockLoading: true
    atomicWrites: true
    printErrors: false
    onLoaded: root.loadHistory(text())
    onLoadFailed: root.historyLoaded = true
  }

  function loadHistory(text) {
    try {
      var parsed = JSON.parse(text)
      var clean = Model.validateHistoryData(parsed, Date.now())
      root.buckets5 = clean.buckets5
      root.buckets1h = clean.buckets1h
    } catch (e) {
      // A half-written file keeps empty history; aggregates rebuild over time.
    }
    root.historyLoaded = true
  }

  function recordSample(id, t, values) {
    var raw = (root.rawHistory[id] || []).slice()
    raw.push({ t: t, cpu: values.cpu, mem: values.mem, disk: values.disk, temp: values.temp })
    while (raw.length > Model.RAW_CAP) raw.shift()
    var nextRaw = {}
    for (var key in root.rawHistory) nextRaw[key] = root.rawHistory[key]
    nextRaw[id] = raw
    root.rawHistory = nextRaw

    var five = Model.addToBucket(root.buckets5[id] || [], t, values,
      Model.BUCKET_5MIN, Model.BUCKETS_5MIN_CAP, Model.RANGE_24H)
    var nextFive = {}
    for (var k5 in root.buckets5) nextFive[k5] = root.buckets5[k5]
    nextFive[id] = five
    root.buckets5 = nextFive

    var hourly = Model.addToBucket(root.buckets1h[id] || [], t, values,
      Model.BUCKET_1H, Model.BUCKETS_1H_CAP, Model.RANGE_7D)
    var nextHourly = {}
    for (var k1 in root.buckets1h) nextHourly[k1] = root.buckets1h[k1]
    nextHourly[id] = hourly
    root.buckets1h = nextHourly
  }

  function persistHistory() {
    if (!root.historyLoaded) return
    var now = Date.now()
    var payload = {
      version: 1,
      buckets5: {},
      buckets1h: {}
    }
    for (var a in root.buckets5) payload.buckets5[a] = Model.pruneBuckets(root.buckets5[a], Model.RANGE_24H, now)
    for (var b in root.buckets1h) payload.buckets1h[b] = Model.pruneBuckets(root.buckets1h[b], Model.RANGE_7D, now)
    historyFile.setText(JSON.stringify(payload) + "\n")
  }

  Timer {
    id: historyPersistTimer
    interval: 300000
    running: root.historyLoaded && root.machines.length > 0
    repeat: true
    onTriggered: root.persistHistory()
  }

  function seriesFor(machine) {
    return Model.seriesForRange(root.rawHistory[machine.id] || [],
      root.buckets5[machine.id] || [], root.buckets1h[machine.id] || [],
      root.historyRange, Date.now())
  }

  function setHistoryRange(range) {
    if (Model.RANGES.indexOf(range) < 0 || range === root.historyRange) return
    root.historyRange = range
    root.persistSettings({ historyRange: range })
  }

  // ------------------------------------------------------------ metric views

  // Bar: an unreachable machine collapses to a single "n/a"; a reachable one
  // shows every metric except a temperature the machine does not report.
  function barMetricKeys(machine) {
    var st = root.stateFor(machine)
    if (!st.online) return []
    var keys = ["cpu", "mem", "disk"]
    if (st.hasTemp) keys.push("temp")
    return keys
  }

  // Panel: always the three base metrics (n/a when unreachable), plus temp
  // once the machine has ever reported one.
  function panelMetricKeys(machine) {
    var keys = ["cpu", "mem", "disk"]
    if (root.stateFor(machine).hasTemp) keys.push("temp")
    return keys
  }

  function barMetricDefs(machine) {
    var st = root.stateFor(machine)
    return barMetricKeys(machine).map(function (key) {
      return { key: key, icon: Model.METRIC_ICONS[key], color: Model.METRIC_COLORS[key], value: st[key] }
    })
  }

  // Approximate card height, only used to size the scrollable list: the
  // cards themselves size from their inner column's implicitHeight, so a
  // small overshoot here just leaves breathing room, never an overlap.
  function cardHeight(machine) {
    return Style.space(60) + panelMetricKeys(machine).length * Style.space(58)
  }

  function listHeight() {
    var total = 0
    for (var i = 0; i < root.sortedMachines.length; i++) total += cardHeight(root.sortedMachines[i])
    if (root.sortedMachines.length > 1) total += Style.spacing.panelGap * (root.sortedMachines.length - 1)
    return Math.min(total, Style.space(520))
  }

  function valueColor(key, value) {
    if (value === null || value === undefined) return Commons.Color.popups.text
    if (key === "temp") return value >= 95 ? Commons.Color.urgent : Commons.Color.popups.text
    return value >= 95 ? Commons.Color.urgent : Commons.Color.popups.text
  }

  function formatValue(key, value) {
    if (value === null || value === undefined) return strings.t("bar.na")
    if (key === "temp") return Commons.I18n.formatNumber(value) + "°C"
    return Commons.I18n.formatNumber(value) + "%"
  }

  // Panel value: disk gets its capacity, e.g. "230GB/1TB (23%)"; everything
  // else falls back to the plain percentage / temperature.
  function metricValueText(key, machine) {
    var st = root.stateFor(machine)
    if (key === "disk" && st.diskUsed !== null && st.diskUsed !== undefined
        && st.diskTotal !== null && st.diskTotal !== undefined
        && st.disk !== null && st.disk !== undefined)
      return Model.formatBytes(st.diskUsed) + "/" + Model.formatBytes(st.diskTotal)
        + " (" + Commons.I18n.formatNumber(st.disk) + "%)"
    return root.formatValue(key, st[key])
  }

  readonly property string tooltipText: {
    if (root.machines.length === 0) return strings.t("bar.noMachines")
    var lines = []
    for (var i = 0; i < root.machines.length; i++) {
      var m = root.machines[i]
      var st = root.stateFor(m)
      if (!st.online) {
        lines.push(strings.t("bar.unreachable").arg(Model.sanitizeForTooltip(m.name)))
      } else {
        var tempPart = st.temp === null || st.temp === undefined ? ""
          : strings.t("bar.tooltipTemp").arg(Commons.I18n.formatNumber(st.temp))
        lines.push(strings.t("bar.tooltip")
          .arg(Model.sanitizeForTooltip(m.name))
          .arg(st.cpu === null || st.cpu === undefined ? "?" : Commons.I18n.formatNumber(st.cpu))
          .arg(st.mem === null || st.mem === undefined ? "?" : Commons.I18n.formatNumber(st.mem))
          .arg(st.disk === null || st.disk === undefined ? "?" : Commons.I18n.formatNumber(st.disk))
          .arg(tempPart))
      }
    }
    return lines.join("\n")
  }

  function errorMessage(key, target, exitCode) {
    if (!key) return ""
    if (key === "unknown") return strings.t("error.unknown").arg(target).arg(exitCode)
    var text = strings.t("error." + key)
    return text.indexOf("%1") >= 0 ? text.arg(target) : text
  }

  // ------------------------------------------------------------- mutations

  function removeMachine(id) {
    var next = root.machines.filter(function (m) { return m.id !== id })
    root.machines = next
    root.persistMachines(next)
    if (root.stateById[id]) {
      var nextState = {}
      for (var k in root.stateById) if (k !== id) nextState[k] = root.stateById[k]
      root.stateById = nextState
    }
    if (root.rawHistory[id]) {
      var nextRaw = {}
      for (var r in root.rawHistory) if (r !== id) nextRaw[r] = root.rawHistory[r]
      root.rawHistory = nextRaw
    }
    if (root.buckets5[id]) {
      var nextFive = {}
      for (var f in root.buckets5) if (f !== id) nextFive[f] = root.buckets5[f]
      root.buckets5 = nextFive
    }
    if (root.buckets1h[id]) {
      var nextHourly = {}
      for (var h in root.buckets1h) if (h !== id) nextHourly[h] = root.buckets1h[h]
      root.buckets1h = nextHourly
    }
    root.confirmingRemoveId = ""
    root.persistHistory()
  }

  function addMachine() {
    var nameCheck = Model.validateName(nameField.text)
    if (!nameCheck.ok) { root.addErrorKey = nameCheck.error; root.addErrorTarget = ""; return }
    var targetCheck = Model.validateTarget(sshField.text)
    if (!targetCheck.ok) { root.addErrorKey = targetCheck.error; root.addErrorTarget = targetCheck.value || sshField.text; return }
    for (var i = 0; i < root.machines.length; i++) {
      if (root.machines[i].ssh.toLowerCase() === targetCheck.value.toLowerCase()) {
        root.addErrorKey = "duplicate"; root.addErrorTarget = targetCheck.value; return
      }
    }
    root.addErrorKey = ""
    root.addErrorTarget = ""
    root.adding = true
    var cfg = { id: Model.makeId(), name: nameCheck.value, ssh: targetCheck.value, os: root.newOs }
    root.runProbe(Model.sshCommand(cfg.ssh, cfg.os), function (code, stdout, stderr) {
      root.adding = false
      var values = Model.parseOutput(stdout)
      if (code === 0 && values) {
        root.finishAdd(cfg, values)
      } else {
        root.addErrorKey = Model.describeError(code, stderr, values)
        root.addErrorTarget = cfg.ssh
        root.addErrorExit = code
      }
    })
  }

  function cancelAdd() {
    root.addExpanded = false
    root.addErrorKey = ""
    root.addErrorTarget = ""
    nameField.text = ""
    sshField.text = ""
  }

  function finishAdd(cfg, values) {
    var next = root.machines.concat([cfg])
    root.machines = next
    root.persistMachines(next)
    root.addExpanded = false
    nameField.text = ""
    sshField.text = ""
    var now = Date.now()
    root.recordSample(cfg.id, now, values)
    root.setState(cfg.id, { online: true, cpu: values.cpu, mem: values.mem,
      disk: values.disk, diskUsed: values.diskUsed, diskTotal: values.diskTotal,
      temp: values.temp, hasTemp: values.temp !== null,
      lastOk: now, inFlight: false, nextPollAt: now + 30000, lastErrorKey: "" })
  }

  Timer {
    id: confirmTimer
    interval: 3000
    repeat: false
    onTriggered: root.confirmingRemoveId = ""
  }

  // ------------------------------------------------------------- demo data

  function seedDemo() {
    var now = Date.now()
    root.machines = [
      { id: "demo-1", name: "Workstation", ssh: "user@workstation.example.com", os: "linux" },
      { id: "demo-2", name: "Laptop", ssh: "user@laptop.example.com", os: "mac" },
      { id: "demo-3", name: "Raspberry Pi", ssh: "user@raspberrypi.example.com", os: "linux" }
    ]
    root.setState("demo-1", { online: true, cpu: 34, mem: 52, disk: 23, diskUsed: 230 * 1024 * 1024 * 1024, diskTotal: 1024 * 1024 * 1024 * 1024, temp: 63, hasTemp: true, lastOk: now, nextPollAt: now + 30000 })
    root.setState("demo-2", { online: true, cpu: 12, mem: 38, disk: 44, diskUsed: 220 * 1024 * 1024 * 1024, diskTotal: 500 * 1024 * 1024 * 1024, temp: null, hasTemp: false, lastOk: now, nextPollAt: now + 30000 })
    root.setState("demo-3", { online: false, nextPollAt: now + 300000 })
    var demo1 = [], demo2 = []
    for (var i = 60; i >= 0; i--) {
      var t = now - i * 30000
      demo1.push({ t: t, cpu: Math.round(30 + 18 * Math.sin(i / 9)), mem: Math.round(50 + 6 * Math.sin(i / 17)), disk: 23, temp: Math.round(62 + 3 * Math.sin(i / 11)) })
      demo2.push({ t: t, cpu: Math.round(12 + 8 * Math.sin(i / 7 + 1)), mem: Math.round(38 + 4 * Math.sin(i / 13)), disk: 44, temp: null })
    }
    root.rawHistory = { "demo-1": demo1, "demo-2": demo2 }
    root.historyLoaded = true
  }

  onPreviewDemoChanged: {
    if (root.previewDemo) seedDemo()
  }

  Component.onCompleted: {
    refreshMachinesFromSettings()
    if (root.previewDemo) seedDemo()
    historyDirProc.running = true
  }

  // ------------------------------------------------------------------- bar

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.machines.length === 0 ? Model.ICON_SERVER : ""
    labelVisible: root.machines.length === 0
    hasVisualContent: true
    fixedWidth: root.machines.length === 0 ? -1
      : barRow.implicitWidth + scaledHorizontalMargin * 2
    tooltipText: root.tooltipText
    onPressed: function (mouseButton) {
      if (mouseButton === Qt.LeftButton) root.togglePanel()
    }

    Row {
      id: barRow
      visible: root.machines.length > 0
      anchors.centerIn: parent
      spacing: Style.space(10)

      Repeater {
        model: root.sortedMachines

        Row {
          id: machineBar
          required property var modelData
          spacing: Style.space(5)
          anchors.verticalCenter: parent.verticalCenter

          Text {
            textFormat: Text.PlainText
            text: modelData.name
            color: button.foreground
            font.family: button.fontFamily
            font.pixelSize: button.fontSize
            anchors.verticalCenter: parent.verticalCenter
          }

          Text {
            textFormat: Text.PlainText
            text: strings.t("bar.na")
            color: Qt.darker(button.foreground, 1.4)
            font.family: button.fontFamily
            font.pixelSize: button.fontSize
            anchors.verticalCenter: parent.verticalCenter
            visible: root.barMetricKeys(modelData).length === 0
          }

          Repeater {
            model: root.barMetricDefs(modelData)

            Row {
              required property var modelData
              spacing: Style.space(3)
              anchors.verticalCenter: parent.verticalCenter

              Text {
                textFormat: Text.PlainText
                text: modelData.icon
                color: modelData.color
                font.family: button.fontFamily
                font.pixelSize: button.fontSize
                horizontalAlignment: Text.AlignHCenter
                anchors.verticalCenter: parent.verticalCenter
              }

              Rectangle {
                width: Style.space(5)
                height: Style.space(14)
                radius: 2
                anchors.verticalCenter: parent.verticalCenter
                color: Qt.rgba(button.foreground.r, button.foreground.g, button.foreground.b, 0.18)
                Rectangle {
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.bottom: parent.bottom
                  height: parent.height * (Model.clampPercent(modelData.value) / 100)
                  radius: 2
                  color: modelData.color
                }
              }
            }
          }
        }
      }
    }
  }

  // ----------------------------------------------------------------- popup

  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(420))
    contentHeight: popup.fittedContentHeight(popupContent.implicitHeight, Style.space(860))

    Column {
      id: popupContent
      anchors.fill: parent
      width: parent.width
      spacing: Style.space(10)

      // One row: title anchored left, range selector + refresh anchored
      // right. Anchors, not a spacer Item, so the right group always takes
      // the whole leftover width.
      Item {
        width: parent.width
        height: Style.space(28)

        Text {
          textFormat: Text.PlainText
          text: strings.t("panel.title")
          color: Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.subtitle
          font.bold: true
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
        }

        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(8)

          Row {
            spacing: Style.space(4)
            anchors.verticalCenter: parent.verticalCenter

            Repeater {
              model: Model.RANGES
              delegate: Button {
                required property string modelData
                text: modelData
                foreground: Commons.Color.popups.text
                selected: root.historyRange === modelData
                onClicked: root.setHistoryRange(modelData)
              }
            }
          }

          Button {
            iconText: Model.ICON_REFRESH
            foreground: Commons.Color.popups.text
            tooltipText: strings.t("panel.refresh")
            anchors.verticalCenter: parent.verticalCenter
            onClicked: root.refreshAll()
          }
        }
      }

      Text {
        textFormat: Text.PlainText
        text: strings.t("panel.empty") + " " + strings.t("panel.emptyHint")
        color: Qt.darker(Commons.Color.popups.text, 1.4)
        font.family: Style.font.family
        font.pixelSize: Style.font.bodySmall
        width: parent.width
        wrapMode: Text.WordWrap
        visible: root.machines.length === 0
      }

      ListView {
        id: machineList
        width: parent.width
        height: root.listHeight()
        model: root.sortedMachines
        clip: true
        visible: root.machines.length > 0
        spacing: Style.spacing.panelGap
        ScrollBar.vertical: ScrollBar {}

        // One card per machine, the way the world clock panel does it:
        // rounded, slightly lifted fill, sized by its own content.
        delegate: Rectangle {
          id: machineCard
          required property var modelData
          width: machineList.width
          implicitHeight: Style.space(24) + cardContent.implicitHeight
          radius: Style.cornerRadius
          HoverHandler { id: cardHover }
          color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g,
            Commons.Color.popups.text.b, cardHover.hovered ? 0.10 : 0.06)

          Column {
            id: cardContent
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.leftMargin: Style.spacing.rowPaddingX
            anchors.rightMargin: Style.spacing.rowPaddingX
            anchors.topMargin: Style.space(12)
            spacing: Style.space(6)

            // [name] ............ [x]  (anchors: name left, remove right)
            Item {
              width: parent.width
              height: Style.space(28)

              Text {
                textFormat: Text.PlainText
                text: modelData.name
                color: Commons.Color.popups.text
                font.family: Style.font.family
                font.pixelSize: Style.font.body
                font.bold: true
                elide: Text.ElideRight
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.rightMargin: Style.space(48)
                anchors.verticalCenter: parent.verticalCenter
              }

              Button {
                text: root.confirmingRemoveId === modelData.id ? strings.t("row.confirmRemove") : Model.ICON_CLOSE
                foreground: root.confirmingRemoveId === modelData.id ? Commons.Color.urgent : Commons.Color.popups.text
                tooltipText: strings.t("row.remove")
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                onClicked: function () {
                  if (root.confirmingRemoveId === modelData.id) {
                    root.removeMachine(modelData.id)
                  } else {
                    root.confirmingRemoveId = modelData.id
                    confirmTimer.restart()
                  }
                }
              }
            }

            Repeater {
              model: root.panelMetricKeys(modelData)

              Column {
                id: metricBlock
                required property string modelData
                width: parent.width
                spacing: Style.space(4)

                // [icon] [label] ............ [value]  (anchors: label left,
                // value right, taking the whole leftover width)
                Item {
                  width: parent.width
                  height: Style.space(20)

                  Row {
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: Style.space(8)

                    Text {
                      textFormat: Text.PlainText
                      text: Model.METRIC_ICONS[modelData]
                      color: Model.METRIC_COLORS[modelData]
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                      width: Style.space(18)
                      horizontalAlignment: Text.AlignHCenter
                    }

                    Text {
                      textFormat: Text.PlainText
                      text: strings.t("metric." + modelData)
                      color: Commons.Color.popups.text
                      font.family: Style.font.family
                      font.pixelSize: Style.font.bodySmall
                      width: Style.space(58)
                    }
                  }

                  Text {
                    textFormat: Text.PlainText
                    text: root.metricValueText(modelData, machineCard.modelData)
                    color: root.valueColor(modelData, root.stateFor(machineCard.modelData)[modelData])
                    font.family: Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    horizontalAlignment: Text.AlignRight
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }

                // Full-width graph under the label/value line.
                Canvas {
                  id: graph
                  property var points: root.seriesFor(machineCard.modelData)
                  property string metricKey: modelData
                  property color metricColor: Model.METRIC_COLORS[modelData]
                  width: parent.width
                  height: Style.space(28)
                  onPointsChanged: requestPaint()
                  onWidthChanged: requestPaint()
                  onHeightChanged: requestPaint()
                  Component.onCompleted: requestPaint()

                  // Draw one unbroken run of points: translucent fill
                  // under the polyline, then the line itself.
                  function drawRun(ctx, run) {
                    if (run.length < 2) return
                    function px(i) { return (i / Math.max(1, points.length - 1)) * (width - 4) + 2 }
                    function py(v) { return height - 2 - (Model.clampPercent(v) / 100) * (height - 4) }
                    ctx.beginPath()
                    for (var s = 0; s < run.length; s++) {
                      if (s === 0) ctx.moveTo(px(run[s].i), py(run[s].v))
                      else ctx.lineTo(px(run[s].i), py(run[s].v))
                    }
                    ctx.lineTo(px(run[run.length - 1].i), height)
                    ctx.lineTo(px(run[0].i), height)
                    ctx.closePath()
                    ctx.fillStyle = Qt.rgba(metricColor.r, metricColor.g, metricColor.b, 0.15)
                    ctx.fill()
                    ctx.beginPath()
                    for (var t = 0; t < run.length; t++) {
                      if (t === 0) ctx.moveTo(px(run[t].i), py(run[t].v))
                      else ctx.lineTo(px(run[t].i), py(run[t].v))
                    }
                    ctx.strokeStyle = metricColor
                    ctx.lineWidth = 1.5
                    ctx.lineJoin = "round"
                    ctx.lineCap = "round"
                    ctx.stroke()
                  }

                  onPaint: {
                    var ctx = getContext("2d")
                    ctx.clearRect(0, 0, width, height)
                    if (!points || points.length < 2) return
                    var run = []
                    for (var i = 0; i <= points.length; i++) {
                      var v = i < points.length ? points[i][metricKey] : null
                      if (v === null || v === undefined) {
                        if (run.length) { drawRun(ctx, run); run = [] }
                      } else {
                        run.push({ i: i, v: v })
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }

      PanelSeparator {
        foreground: Commons.Color.popups.text
        visible: root.machines.length > 0
      }

      // Collapsed by default: a single button at the bottom expands the form.
      Button {
        visible: !root.addExpanded
        iconText: Model.ICON_PLUS
        text: strings.t("add.showButton")
        foreground: Commons.Color.popups.text
        onClicked: {
          root.addExpanded = true
          Qt.callLater(function () { nameField.forceActiveFocus() })
        }
      }

      Column {
        visible: root.addExpanded
        width: parent.width
        spacing: Style.space(6)

        Text {
          textFormat: Text.PlainText
          text: strings.t("add.title")
          color: Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.subtitle
          font.bold: true
        }

        TextField {
          id: nameField
          foreground: Commons.Color.popups.text
          placeholderText: strings.t("add.namePlaceholder")
          width: parent.width
        }

        TextField {
          id: sshField
          foreground: Commons.Color.popups.text
          placeholderText: strings.t("add.sshPlaceholder")
          width: parent.width
        }

        Text {
          textFormat: Text.PlainText
          text: strings.t("add.os")
          color: Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
        }

        ButtonGroup {
          value: root.newOs
          foreground: Commons.Color.popups.text
          focusable: false
          options: [
            { value: "linux", label: strings.t("add.linux") },
            { value: "mac", label: strings.t("add.mac") }
          ]
          onChanged: function (value) { root.newOs = value }
        }

        Row {
          spacing: Style.space(4)

          Button {
            text: strings.t("add.save")
            foreground: Commons.Color.popups.text
            enabled: !root.adding
            onClicked: root.addMachine()
          }
          Button {
            text: strings.t("add.cancel")
            foreground: Commons.Color.popups.text
            enabled: !root.adding
            onClicked: root.cancelAdd()
          }
        }

        Text {
          textFormat: Text.PlainText
          text: root.adding ? strings.t("add.probing")
            : root.errorMessage(root.addErrorKey, root.addErrorTarget, root.addErrorExit)
          color: root.adding ? Qt.darker(Commons.Color.popups.text, 1.3) : Commons.Color.urgent
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
          width: parent.width
          wrapMode: Text.WordWrap
          visible: root.adding || root.addErrorKey !== ""
        }
      }
    }
  }
}
