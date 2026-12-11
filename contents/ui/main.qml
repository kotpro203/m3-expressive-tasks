pragma ComponentBehavior: Bound

import QtCore
import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import Qt.labs.folderlistmodel
import org.kde.kirigami as Kirigami
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasmoid
import org.kde.plasma.plasma5support as Plasma5Support

PlasmoidItem {
    id: root

    Plasmoid.backgroundHints: PlasmaCore.Types.NoBackground
    preferredRepresentation: (Plasmoid.formFactor === PlasmaCore.Types.Horizontal || Plasmoid.formFactor === PlasmaCore.Types.Vertical)
        ? null
        : fullRepresentation

    onExpandedChanged: function(isExpanded) { if (isExpanded) root.pollNow() }

    property bool paletteOpen: false
    property int doneCount: 0
    property int saveSeq: 0
    property int readSeq: 0
    property int saveEpoch: 0
    property int pollEpoch: 0
    property bool saveInFlight: false
    property bool saveQueued: false
    property bool watchInFlight: false
    property bool watchQueued: false
    property bool loaded: false
    property bool dirReady: false
    property bool fileCorrupt: false
    property double lastReadMs: 0
    property bool hasSynced: false
    property string lastSyncedJson: ""
    property string lastGoodJson: ""
    property bool revertPending: false
    property bool dirRecreated: false
    property string lastReadError: ""
    property var saveChunks: []
    property int saveChunkIdx: 0
    property string activeSaveCmd: ""
    property string activeWatchCmd: ""

    readonly property string instanceTag: Math.floor(Math.random() * 2147483647).toString(36)

    readonly property bool systemIsDark: {
        const c = Kirigami.Theme.backgroundColor
        return (0.299 * c.r + 0.587 * c.g + 0.114 * c.b) < 0.5
    }

    M3Palette {
        id: m3
        isDark: root.systemIsDark
        seedHue: 0.75
    }

    ListModel {
        id: tasksModel
    }

    function recalcDone() {
        let count = 0
        for (let i = 0; i < tasksModel.count; i++) {
            if (tasksModel.get(i).done) count++
        }
        root.doneCount = count
    }

    function addTask(rawText) {
        const text = rawText.replace(/[\r\n]+/g, " ").trim()
        if (!text.length) return false
        tasksModel.append({ text: text, done: false })
        recalcDone()
        saveState()
        return true
    }

    function toggleTask(idx) {
        if (idx < 0 || idx >= tasksModel.count) return
        tasksModel.setProperty(idx, "done", !tasksModel.get(idx).done)
        recalcDone()
        saveState()
    }

    function removeTask(idx) {
        if (idx < 0 || idx >= tasksModel.count) return
        tasksModel.remove(idx)
        recalcDone()
        saveState()
    }

    function selectHue(hue) {
        m3.seedHue = hue
        saveState()
    }

    function applyTasks(list) {
        // Remove deleted rows in place so surviving delegates keep identity and slide smoothly.
        let idx = 0
        while (idx < tasksModel.count && idx < list.length && tasksModel.count > list.length) {
            const cur = tasksModel.get(idx)
            const target = list[idx]
            let shouldRemove = cur.text !== target.text
            if (!shouldRemove && cur.done !== target.done) {
                const maxLook = idx + (tasksModel.count - list.length)
                for (let k = idx + 1; k <= maxLook; k++) {
                    const cand = tasksModel.get(k)
                    if (cand.text === target.text && cand.done === target.done) {
                        shouldRemove = true
                        break
                    }
                }
            }
            if (shouldRemove) {
                tasksModel.remove(idx)
            } else {
                idx++
            }
        }
        const minLen = Math.min(tasksModel.count, list.length)
        for (let i = 0; i < minLen; i++) {
            const cur = tasksModel.get(i)
            const next = list[i]
            if (cur.text !== next.text) tasksModel.setProperty(i, "text", next.text)
            if (cur.done !== next.done) tasksModel.setProperty(i, "done", next.done)
        }
        while (tasksModel.count > list.length) {
            tasksModel.remove(tasksModel.count - 1)
        }
        for (let i = minLen; i < list.length; i++) {
            tasksModel.append({ text: list[i].text, done: list[i].done })
        }
        root.recalcDone()
    }

    function applyJson(raw) {
        if (root.hasSynced && raw === root.lastSyncedJson) return
        root.hasSynced = true
        if (raw.length === 0) {
            root.lastSyncedJson = ""
            root.lastGoodJson = ""
            root.fileCorrupt = false
            applyTasks([])
            return
        }
        try {
            const parsed = JSON.parse(raw)
            if (!parsed || typeof parsed !== "object" || Array.isArray(parsed) || !Array.isArray(parsed.tasks)) {
                throw new Error("invalid tasks.json schema")
            }
            root.lastSyncedJson = raw
            root.lastGoodJson = raw
            root.fileCorrupt = false
            if (typeof parsed.seedHue === "number" && isFinite(parsed.seedHue)) {
                m3.seedHue = Math.max(0, Math.min(1, parsed.seedHue))
            }
            const clean = []
            for (let i = 0; i < parsed.tasks.length; i++) {
                const t = parsed.tasks[i]
                if (t && typeof t.text === "string" && t.text.trim().length > 0) {
                    clean.push({ text: t.text, done: Boolean(t.done) })
                }
            }
            applyTasks(clean)
        } catch (e) {
            // Warn once and back the broken file up on the next save instead of silently overwriting it.
            root.lastSyncedJson = raw
            root.fileCorrupt = true
            console.warn("M3 Expressive Tasks: failed to parse tasks.json, will back it up to tasks.json.bak:", e)
        }
    }

    function escapeLoneSurrogates(str) {
        let out = ""
        let last = 0
        for (let i = 0; i < str.length; i++) {
            const c = str.charCodeAt(i)
            if (c >= 0xD800 && c <= 0xDBFF) {
                if (i + 1 < str.length) {
                    const next = str.charCodeAt(i + 1)
                    if (next >= 0xDC00 && next <= 0xDFFF) {
                        i++
                        continue
                    }
                }
            } else if (c < 0xDC00 || c > 0xDFFF) {
                continue
            }
            out += str.slice(last, i) + "\\u" + c.toString(16)
            last = i + 1
        }
        return last === 0 ? str : out + str.slice(last)
    }

    function toUtf8Base64(str) {
        const utf8 = unescape(encodeURIComponent(escapeLoneSurrogates(str)))
        const bytes = new Uint8Array(utf8.length)
        for (let i = 0; i < utf8.length; i++) bytes[i] = utf8.charCodeAt(i)
        return String(Qt.btoa(bytes.buffer))
    }

    function saveState() {
        if (!root.loaded || root.saveInFlight) {
            root.saveQueued = true
            return
        }
        const items = []
        for (let i = 0; i < tasksModel.count; i++) {
            const it = tasksModel.get(i)
            items.push({ text: String(it.text), done: Boolean(it.done) })
        }
        const payload = escapeLoneSurrogates(JSON.stringify({ seedHue: m3.seedHue, tasks: items }, null, 2))
        root.saveEpoch += 1
        root.hasSynced = true
        root.lastSyncedJson = payload
        const b64 = toUtf8Base64(payload)
        // Chunk base64 to <= 64 KiB (multiple of 4) so sh -c never hits Linux MAX_ARG_STRLEN (128 KiB).
        const chunkSize = 65536
        const chunks = []
        for (let i = 0; i < b64.length; i += chunkSize) {
            chunks.push(b64.slice(i, i + chunkSize))
        }
        if (chunks.length === 0) chunks.push("")
        root.saveChunks = chunks
        root.saveChunkIdx = 0
        root.saveInFlight = true
        root.saveQueued = false
        root.dirRecreated = false
        dispatchSaveChunk()
    }

    function dispatchSaveChunk() {
        const idx = root.saveChunkIdx
        const isFirst = idx === 0
        const isLast = idx === root.saveChunks.length - 1
        const chunk = root.saveChunks[idx]
        root.saveSeq += 1
        const resolve = "od=\"$HOME/.local/share/m3-expressive-tasks\"; d=\"$od\"; f=\"$d/tasks.json\"; sl=0; "
            + "if [ -L \"$f\" ]; then sl=1; f=\"$(readlink -f -- \"$f\")\" || { echo 'broken tasks.json symlink' >&2; exit 1; }; d=\"$(dirname -- \"$f\")\"; fi; "
            + "t=\"$d/tasks." + root.instanceTag + ".tmp\"; "
        const prep = isFirst ? "mk=0; [ -d \"$od\" ] || mk=1; mkdir -p -- \"$d\" && { [ \"$mk\" -eq 0 ] || echo RECREATED; } && " : ""
        const guard = isLast ? "if [ -d \"$f\" ]; then echo 'tasks.json is a directory' >&2; exit 1; fi; if [ -e \"$f\" ] && [ ! -r \"$f\" ]; then echo 'tasks.json is not readable' >&2; exit 1; fi; " : ""
        const backup = (isLast && root.fileCorrupt) ? "([ ! -e \"$f\" ] || cp -f -- \"$f\" \"$f.bak\") && " : ""
        const redir = isFirst ? "> \"$t\"" : ">> \"$t\""
        const nudge = isLast ? " && { [ \"$sl\" -eq 0 ] || { s=\"$od/.sync." + root.instanceTag + "\"; (: > \"$s\" && rm -f -- \"$s\") 2>/dev/null || true; }; }" : ""
        const finalize = isLast ? " && mv -fT -- \"$t\" \"$f\"" + nudge : ""
        // Unique trailing comment ensures Plasma5Support executes consecutive rapid saves.
        const cmd = resolve + prep
            + "(" + guard + backup + "printf %s '" + chunk + "' | base64 -d " + redir + finalize + ") || { rm -f -- \"$t\"; exit 1; } #save-" + root.instanceTag + "-" + root.saveSeq
        root.activeSaveCmd = cmd
        saveWatchdog.restart()
        saveSource.connectSource(cmd)
    }

    function pollNow() {
        if (root.saveInFlight || root.saveQueued) return
        if (root.watchInFlight) {
            root.watchQueued = true
            return
        }
        root.watchInFlight = true
        root.watchQueued = false
        root.pollEpoch = root.saveEpoch
        root.lastReadMs = Date.now()
        root.readSeq += 1
        const prep = root.loaded
            ? "[ -d \"$d\" ] || exit 3; "
            : "(mkdir -p \"$d\" || exit 2) && "
        const cmd = "d=\"$HOME/.local/share/m3-expressive-tasks\"; f=\"$d/tasks.json\"; "
            + prep + "{ [ -e \"$f\" ] || [ -L \"$f\" ] || exit 0; cat \"$f\"; } #r-"
            + root.instanceTag + "-" + root.readSeq
        root.activeWatchCmd = cmd
        watchWatchdog.restart()
        watchSource.connectSource(cmd)
    }

    // Event-driven sync via kernel inotify on the storage directory (zero background processes when idle).
    // shortcut: FolderListModel only catches atomic rename/create/delete; HoverHandler covers in-place edits on hover.
    FolderListModel {
        id: dirWatcher
        folder: root.dirReady
            ? StandardPaths.writableLocation(StandardPaths.HomeLocation) + "/.local/share/m3-expressive-tasks"
            : ""
        showDirs: false
        showHidden: true
        onCountChanged: if (root.dirReady) syncDebounce.restart()
        onStatusChanged: if (root.dirReady && status === FolderListModel.Ready) syncDebounce.restart()
    }

    // Fallback watcher on ~/.local/share only while storage dir is missing (e.g. after external rm -rf).
    FolderListModel {
        id: parentWatcher
        folder: (root.loaded && !root.dirReady)
            ? StandardPaths.writableLocation(StandardPaths.HomeLocation) + "/.local/share"
            : ""
        showDirs: true
        showFiles: false
        onCountChanged: if (root.loaded && !root.dirReady) syncDebounce.restart()
        onStatusChanged: if (root.loaded && !root.dirReady && status === FolderListModel.Ready) syncDebounce.restart()
    }

    Timer {
        id: syncDebounce
        interval: 40
        repeat: false
        onTriggered: root.pollNow()
    }

    Timer {
        id: saveWatchdog
        interval: 10000
        repeat: false
        onTriggered: {
            if (root.activeSaveCmd.length > 0) {
                saveSource.disconnectSource(root.activeSaveCmd)
                root.activeSaveCmd = ""
            }
            console.warn("M3 Expressive Tasks: save timed out, resetting save queue")
            root.hasSynced = false
            root.lastSyncedJson = ""
            root.revertPending = true
            root.dirRecreated = false
            root.saveChunks = []
            root.saveChunkIdx = 0
            root.saveInFlight = false
            if (root.saveQueued) {
                root.saveState()
            } else {
                syncDebounce.restart()
            }
        }
    }

    Timer {
        id: watchWatchdog
        interval: 10000
        repeat: false
        onTriggered: {
            if (root.activeWatchCmd.length > 0) {
                watchSource.disconnectSource(root.activeWatchCmd)
                root.activeWatchCmd = ""
            }
            console.warn("M3 Expressive Tasks: read timed out, recovering")
            root.watchInFlight = false
            root.loaded = true
            if (root.saveQueued && !root.saveInFlight) {
                root.saveState()
            } else if (root.watchQueued) {
                root.watchQueued = false
                syncDebounce.restart()
            }
        }
    }

    Plasma5Support.DataSource {
        id: watchSource
        engine: "executable"
        connectedSources: []

        onNewData: function(sourceName, data) {
            watchSource.disconnectSource(sourceName)
            if (sourceName !== root.activeWatchCmd) return
            watchWatchdog.stop()
            root.activeWatchCmd = ""
            const exitCode = data["exit code"]
            const dirMissing = exitCode === 3
            const readOk = exitCode === 0 || exitCode === undefined
            root.watchInFlight = false
            root.loaded = true
            if (dirMissing) {
                root.dirReady = false
                root.lastReadError = ""
                root.revertPending = false
                if (root.pollEpoch === root.saveEpoch && !root.saveInFlight && !root.saveQueued) {
                    root.applyJson("")
                }
            } else if (!readOk) {
                if (exitCode !== 2) root.dirReady = true
                const errText = (data["stderr"] && data["stderr"].trim().length > 0)
                    ? data["stderr"].trim()
                    : ("exit code " + exitCode)
                if (errText !== root.lastReadError) {
                    root.lastReadError = errText
                    console.warn("M3 Expressive Tasks read error:", errText)
                }
                if (root.revertPending && !root.saveInFlight && !root.saveQueued) {
                    root.revertPending = false
                    root.applyJson(root.lastGoodJson)
                    root.hasSynced = false
                    root.lastSyncedJson = ""
                }
            } else {
                root.dirReady = true
                root.lastReadError = ""
                root.revertPending = false
                if (root.pollEpoch === root.saveEpoch && !root.saveInFlight && !root.saveQueued) {
                    const raw = (data["stdout"] || "").trim()
                    root.applyJson(raw)
                }
            }
            if (root.saveQueued && !root.saveInFlight) {
                root.saveState()
            } else if (root.watchQueued) {
                root.watchQueued = false
                syncDebounce.restart()
            }
        }
    }

    Plasma5Support.DataSource {
        id: saveSource
        engine: "executable"
        connectedSources: []

        onNewData: function(sourceName, data) {
            saveSource.disconnectSource(sourceName)
            if (sourceName !== root.activeSaveCmd) return
            saveWatchdog.stop()
            root.activeSaveCmd = ""
            const exitOk = data["exit code"] === 0 || data["exit code"] === undefined
            if (!exitOk || (data["stderr"] && data["stderr"].trim().length > 0)) {
                console.warn("M3 Expressive Tasks save error:", data["stderr"] || ("exit code " + data["exit code"]))
                root.hasSynced = false
                root.lastSyncedJson = ""
                root.revertPending = true
                root.dirRecreated = false
                root.saveChunks = []
                root.saveChunkIdx = 0
                root.saveInFlight = false
                if (root.saveQueued) {
                    root.saveState()
                } else {
                    syncDebounce.restart()
                }
                return
            }
            if ((data["stdout"] || "").indexOf("RECREATED") !== -1) {
                root.dirRecreated = true
            }
            root.saveChunkIdx += 1
            if (root.saveChunkIdx < root.saveChunks.length) {
                if (root.saveQueued) {
                    root.saveChunks = []
                    root.saveChunkIdx = 0
                    root.saveInFlight = false
                    root.saveState()
                } else {
                    root.dispatchSaveChunk()
                }
                return
            }
            root.fileCorrupt = false
            root.lastGoodJson = root.lastSyncedJson
            root.revertPending = false
            const recreated = root.dirRecreated
            root.dirRecreated = false
            root.saveChunks = []
            root.saveChunkIdx = 0
            root.saveInFlight = false
            if (recreated) {
                root.dirReady = false
                Qt.callLater(function() { root.dirReady = true })
            }
            if (root.saveQueued) {
                root.saveState()
            } else {
                syncDebounce.restart()
            }
        }
    }

    Component.onCompleted: pollNow()

    fullRepresentation: Item {
        id: fullRep
        Layout.minimumWidth: 268
        Layout.minimumHeight: 256
        Layout.preferredWidth: 320
        Layout.preferredHeight: 400

        function removeTaskWithFocus(idx, focusDeleteBtn) {
            root.removeTask(idx)
            Qt.callLater(function() {
                if (tasksModel.count === 0) {
                    newTaskField.forceActiveFocus()
                    return
                }
                const nextIdx = Math.min(idx, tasksModel.count - 1)
                taskList.positionViewAtIndex(nextIdx, ListView.Contain)
                const item = taskList.itemAtIndex(nextIdx)
                if (!item) {
                    newTaskField.forceActiveFocus()
                    return
                }
                if (focusDeleteBtn && typeof item["focusDeleteButton"] === "function") {
                    item["focusDeleteButton"]()
                } else {
                    item.forceActiveFocus()
                }
            })
        }

        // Outer M3 Expressive container (Extra Large Increased: 32px radius)
        Rectangle {
            id: surface
            anchors.fill: parent
            enabled: root.loaded
            radius: 32
            color: m3.surfaceContainer
            border.width: 1
            border.color: m3.outlineVariant
            clip: true

            Keys.onEscapePressed: function(event) {
                if (root.paletteOpen) {
                    const restoreFocus = paletteBar.activeFocus
                    root.paletteOpen = false
                    if (restoreFocus)
                        colorToggleBtn.forceActiveFocus()
                    event.accepted = true
                }
            }

            HoverHandler {
                onHoveredChanged: {
                    if (hovered && Date.now() - root.lastReadMs > 1000) {
                        root.pollNow()
                    }
                }
            }

            Behavior on color { ColorAnimation { duration: 240; easing.type: Easing.OutCubic } }
            Behavior on border.color { ColorAnimation { duration: 240; easing.type: Easing.OutCubic } }

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 18
                spacing: 12

                // Header + expandable palette grouped so closed palette adds zero extra ColumnLayout spacing.
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 0

                    // Header: Expressive title + progress pill + color picker toggle
                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 10

                    Text {
                        text: "Задачи"
                        color: m3.textOnSurface
                        font.pixelSize: 22
                        font.weight: Font.Bold
                        font.letterSpacing: -0.3
                        Layout.alignment: Qt.AlignVCenter

                        Behavior on color { ColorAnimation { duration: 200 } }
                    }

                    // Progress counter pill
                    Rectangle {
                        visible: tasksModel.count > 0
                        radius: height / 2
                        color: m3.secondaryContainer
                        implicitHeight: 26
                        implicitWidth: counterLabel.implicitWidth + 20
                        Layout.alignment: Qt.AlignVCenter

                        Behavior on color { ColorAnimation { duration: 220 } }

                        Text {
                            id: counterLabel
                            anchors.centerIn: parent
                            text: root.doneCount + " / " + tasksModel.count
                            color: m3.textOnSecondaryContainer
                            font.pixelSize: 12
                            font.weight: Font.DemiBold

                            Behavior on color { ColorAnimation { duration: 200 } }
                        }
                    }

                    Item { Layout.fillWidth: true }

                    // Color picker toggle button (morphs circle <-> squircle when open)
                    Rectangle {
                        id: colorToggleBtn
                        Layout.preferredWidth: 38
                        Layout.preferredHeight: 38
                        activeFocusOnTab: true
                        radius: root.paletteOpen ? 12 : 19
                        color: root.paletteOpen ? m3.primaryContainer : m3.surfaceContainerHigh
                        border.width: activeFocus ? 2 : 0
                        border.color: m3.primary
                        scale: colorToggleMouse.pressed ? 0.90 : 1.0

                        Keys.onSpacePressed: function(event) { root.paletteOpen = !root.paletteOpen; event.accepted = true }
                        Keys.onReturnPressed: function(event) { root.paletteOpen = !root.paletteOpen; event.accepted = true }
                        Keys.onEnterPressed: function(event) { root.paletteOpen = !root.paletteOpen; event.accepted = true }

                        Behavior on radius { NumberAnimation { duration: 300; easing.type: Easing.OutBack; easing.overshoot: 1.2 } }
                        Behavior on color { ColorAnimation { duration: 200 } }
                        Behavior on scale { NumberAnimation { duration: 140; easing.type: Easing.OutBack } }

                        Rectangle {
                            anchors.centerIn: parent
                            width: 18
                            height: 18
                            radius: 9
                            color: m3.primary
                            border.width: 2
                            border.color: root.paletteOpen ? m3.textOnPrimaryContainer : m3.surfaceContainer

                            Behavior on color { ColorAnimation { duration: 200 } }
                        }

                        MouseArea {
                            id: colorToggleMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                colorToggleBtn.forceActiveFocus()
                                root.paletteOpen = !root.paletteOpen
                            }
                        }

                        QQC2.ToolTip.visible: colorToggleMouse.containsMouse
                        QQC2.ToolTip.text: "Выбрать цвет"
                        QQC2.ToolTip.delay: 500
                    }
                }

                // Expandable M3 Expressive color swatch bar
                FocusScope {
                    id: paletteBar
                    Layout.fillWidth: true
                    Layout.topMargin: root.paletteOpen ? 12 : 0
                    Layout.preferredHeight: root.paletteOpen ? 44 : 0
                    visible: root.paletteOpen || height > 0
                    enabled: root.paletteOpen
                    opacity: root.paletteOpen ? 1.0 : 0.0
                    clip: true

                    Behavior on Layout.preferredHeight {
                        NumberAnimation {
                            duration: 280
                            easing.type: root.paletteOpen ? Easing.OutBack : Easing.OutCubic
                            easing.overshoot: 0.7
                        }
                    }
                    Behavior on Layout.topMargin {
                        NumberAnimation {
                            duration: 280
                            easing.type: root.paletteOpen ? Easing.OutBack : Easing.OutCubic
                            easing.overshoot: 0.7
                        }
                    }
                    Behavior on opacity {
                        NumberAnimation { duration: 180 }
                    }

                    Rectangle {
                        anchors.fill: parent
                        radius: 22
                        color: m3.surfaceContainerHigh

                        Behavior on color { ColorAnimation { duration: 220 } }

                        RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: 8
                            anchors.rightMargin: 8
                            spacing: 2

                            Repeater {
                                model: m3.swatches

                                delegate: Item {
                                    id: swatchItem
                                    required property var modelData
                                    readonly property bool selected: Math.abs(m3.seedHue - modelData.hue) < 0.02

                                    Layout.fillWidth: true
                                    Layout.fillHeight: true
                                    activeFocusOnTab: root.paletteOpen

                                    Keys.onSpacePressed: function(event) { root.selectHue(swatchItem.modelData.hue); event.accepted = true }
                                    Keys.onReturnPressed: function(event) { root.selectHue(swatchItem.modelData.hue); event.accepted = true }
                                    Keys.onEnterPressed: function(event) { root.selectHue(swatchItem.modelData.hue); event.accepted = true }

                                    Rectangle {
                                        anchors.centerIn: parent
                                        width: swatchItem.selected ? 24 : 18
                                        height: swatchItem.selected ? 24 : 18
                                        // M3 Expressive shape morphing: circle -> squircle when selected
                                        radius: swatchItem.selected ? 8 : 9
                                        color: swatchItem.modelData.preview
                                        border.width: swatchItem.activeFocus ? 2 : 0
                                        border.color: m3.textOnSurface
                                        scale: swatchMouse.pressed ? 0.85 : 1.0

                                        Behavior on width { NumberAnimation { duration: 260; easing.type: Easing.OutBack; easing.overshoot: 1.2 } }
                                        Behavior on height { NumberAnimation { duration: 260; easing.type: Easing.OutBack; easing.overshoot: 1.2 } }
                                        Behavior on radius { NumberAnimation { duration: 260; easing.type: Easing.OutBack; easing.overshoot: 1.2 } }
                                        Behavior on scale { NumberAnimation { duration: 120 } }

                                        Rectangle {
                                            anchors.centerIn: parent
                                            width: 7
                                            height: 7
                                            radius: 3.5
                                            color: "#FFFFFF"
                                            opacity: swatchItem.selected ? 1.0 : 0.0
                                            visible: opacity > 0.01
                                            Behavior on opacity { NumberAnimation { duration: 160 } }
                                        }
                                    }

                                    MouseArea {
                                        id: swatchMouse
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            swatchItem.forceActiveFocus()
                                            root.selectHue(swatchItem.modelData.hue)
                                        }
                                    }

                                    QQC2.ToolTip.visible: root.paletteOpen && swatchMouse.containsMouse
                                    QQC2.ToolTip.text: swatchItem.modelData.name
                                    QQC2.ToolTip.delay: 500
                                }
                            }
                        }
                    }
                }
                }

                // Segmented M3 Expressive checklist
                ListView {
                    id: taskList
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    model: tasksModel
                    spacing: 3
                    clip: true
                    boundsBehavior: Flickable.StopAtBounds

                    add: Transition {
                        ParallelAnimation {
                            NumberAnimation { property: "opacity"; from: 0; to: 1; duration: 200 }
                            NumberAnimation { property: "scale"; from: 0.92; to: 1.0; duration: 280; easing.type: Easing.OutBack; easing.overshoot: 1.0 }
                        }
                    }

                    displaced: Transition {
                        NumberAnimation { properties: "y"; duration: 240; easing.type: Easing.OutCubic }
                        // Finish an interrupted add transition, otherwise the item stays half-faded.
                        NumberAnimation { properties: "opacity,scale"; to: 1.0; duration: 200 }
                    }

                    // Empty state
                    Text {
                        anchors.centerIn: parent
                        width: Math.max(0, parent.width - 24)
                        visible: tasksModel.count === 0
                        text: "Пока пусто — добавь первую задачу"
                        color: m3.textOnSurfaceVariant
                        font.pixelSize: 13
                        wrapMode: Text.Wrap
                        horizontalAlignment: Text.AlignHCenter

                        Behavior on color { ColorAnimation { duration: 200 } }
                    }

                    delegate: Rectangle {
                        id: card

                        required property int index
                        required property string text
                        required property bool done

                        function focusDeleteButton() {
                            delBtn.forceActiveFocus()
                        }

                        readonly property bool isFirst: index === 0
                        readonly property bool isLast: index === tasksModel.count - 1
                        readonly property bool prevDone: (root.doneCount >= 0 && tasksModel.count > 0 && index > 0)
                            ? Boolean(tasksModel.get(index - 1).done) : false
                        readonly property bool nextDone: (root.doneCount >= 0 && index >= 0 && index < tasksModel.count - 1)
                            ? Boolean(tasksModel.get(index + 1).done) : false

                        // M3 Expressive segmented corners: outer 20px (at list ends or adjacent to checked pill), inner 4px; morphs to uniform 16px when checked
                        readonly property real targetTopRadius: done ? 16 : ((isFirst || prevDone) ? 20 : 4)
                        readonly property real targetBottomRadius: done ? 16 : ((isLast || nextDone) ? 20 : 4)

                        width: taskList.width
                        height: Math.max(48, taskText.implicitHeight + 22)
                        activeFocusOnTab: true
                        onActiveFocusChanged: if (activeFocus && card.index >= 0) taskList.positionViewAtIndex(card.index, ListView.Contain)
                        color: done ? m3.surfaceContainerLow : m3.surfaceContainerHigh
                        border.width: activeFocus ? 2 : 0
                        border.color: m3.primary

                        Keys.onSpacePressed: function(event) { root.toggleTask(card.index); event.accepted = true }
                        Keys.onReturnPressed: function(event) { root.toggleTask(card.index); event.accepted = true }
                        Keys.onEnterPressed: function(event) { root.toggleTask(card.index); event.accepted = true }
                        Keys.onDeletePressed: function(event) { fullRep.removeTaskWithFocus(card.index, false); event.accepted = true }

                        topLeftRadius: targetTopRadius
                        topRightRadius: targetTopRadius
                        bottomLeftRadius: targetBottomRadius
                        bottomRightRadius: targetBottomRadius

                        Behavior on topLeftRadius { NumberAnimation { duration: 300; easing.type: Easing.OutBack; easing.overshoot: 0.9 } }
                        Behavior on topRightRadius { NumberAnimation { duration: 300; easing.type: Easing.OutBack; easing.overshoot: 0.9 } }
                        Behavior on bottomLeftRadius { NumberAnimation { duration: 300; easing.type: Easing.OutBack; easing.overshoot: 0.9 } }
                        Behavior on bottomRightRadius { NumberAnimation { duration: 300; easing.type: Easing.OutBack; easing.overshoot: 0.9 } }
                        Behavior on color { ColorAnimation { duration: 220; easing.type: Easing.OutCubic } }

                        MouseArea {
                            id: rowMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                card.forceActiveFocus()
                                root.toggleTask(card.index)
                            }
                        }

                        RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: 14
                            anchors.rightMargin: 10
                            spacing: 12

                            // Expressive Checkbox: rounded square (7px) -> circle (12px) with spring pop
                            Rectangle {
                                id: checkBox
                                Layout.preferredWidth: 24
                                Layout.preferredHeight: 24
                                radius: card.done ? 12 : 7
                                color: card.done ? m3.primary : "transparent"
                                border.width: card.done ? 0 : 2
                                border.color: m3.outline
                                Layout.alignment: Qt.AlignTop
                                Layout.topMargin: 12

                                Behavior on radius { NumberAnimation { duration: 280; easing.type: Easing.OutBack; easing.overshoot: 1.2 } }
                                Behavior on color { ColorAnimation { duration: 180 } }
                                Behavior on border.color { ColorAnimation { duration: 180 } }

                                SequentialAnimation {
                                    id: popAnim
                                    NumberAnimation { target: checkBox; property: "scale"; to: 1.18; duration: 110; easing.type: Easing.OutCubic }
                                    NumberAnimation { target: checkBox; property: "scale"; to: 1.0; duration: 220; easing.type: Easing.OutBack; easing.overshoot: 1.3 }
                                }

                                Connections {
                                    target: card
                                    function onDoneChanged() { popAnim.restart() }
                                }

                                Canvas {
                                    id: checkCanvas
                                    anchors.fill: parent
                                    opacity: card.done ? 1.0 : 0.0
                                    visible: opacity > 0.01
                                    Behavior on opacity { NumberAnimation { duration: 140 } }

                                    onPaint: {
                                        const ctx = getContext("2d")
                                        ctx.reset()
                                        ctx.strokeStyle = m3.textOnPrimary
                                        ctx.lineWidth = 2.4
                                        ctx.lineCap = "round"
                                        ctx.lineJoin = "round"
                                        ctx.beginPath()
                                        ctx.moveTo(6.5, 12.2)
                                        ctx.lineTo(10.3, 15.8)
                                        ctx.lineTo(17.5, 8.2)
                                        ctx.stroke()
                                    }

                                    Connections {
                                        target: m3
                                        function onTextOnPrimaryChanged() { checkCanvas.requestPaint() }
                                    }
                                }
                            }

                            Text {
                                id: taskText
                                text: card.text
                                textFormat: Text.PlainText
                                color: card.done ? m3.textOnSurfaceVariant : m3.textOnSurface
                                font.pixelSize: 14
                                font.weight: card.done ? Font.Normal : Font.Medium
                                font.strikeout: card.done
                                wrapMode: Text.Wrap
                                Layout.fillWidth: true
                                Layout.alignment: Qt.AlignVCenter

                                Behavior on color { ColorAnimation { duration: 180 } }
                            }

                            // Delete button
                            Rectangle {
                                id: delBtn
                                Layout.preferredWidth: 30
                                Layout.preferredHeight: 30
                                activeFocusOnTab: true
                                onActiveFocusChanged: if (activeFocus && card.index >= 0) taskList.positionViewAtIndex(card.index, ListView.Contain)
                                radius: 15
                                color: delMouse.containsMouse ? m3.surfaceContainerHighest : "transparent"
                                border.width: activeFocus ? 2 : 0
                                border.color: m3.primary
                                opacity: (rowMouse.containsMouse || delMouse.containsMouse || activeFocus) ? 1.0 : 0.35
                                Layout.alignment: Qt.AlignTop
                                Layout.topMargin: 9

                                Keys.onSpacePressed: function(event) { fullRep.removeTaskWithFocus(card.index, true); event.accepted = true }
                                Keys.onReturnPressed: function(event) { fullRep.removeTaskWithFocus(card.index, true); event.accepted = true }
                                Keys.onEnterPressed: function(event) { fullRep.removeTaskWithFocus(card.index, true); event.accepted = true }

                                Behavior on opacity { NumberAnimation { duration: 150 } }
                                Behavior on color { ColorAnimation { duration: 150 } }

                                Text {
                                    anchors.centerIn: parent
                                    text: "×"
                                    color: m3.textOnSurfaceVariant
                                    font.pixelSize: 18
                                    font.weight: Font.Medium
                                }

                                MouseArea {
                                    id: delMouse
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: root.removeTask(card.index)
                                }
                            }
                        }
                    }
                }

                // Bottom Expressive Add Bar: pill input + squircle FAB-style "+" button
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 8

                    Rectangle {
                        Layout.fillWidth: true
                        Layout.preferredHeight: 44
                        radius: 22
                        color: m3.surfaceContainerHighest
                        border.width: newTaskField.activeFocus ? 2 : 0
                        border.color: m3.primary
                        clip: true

                        Behavior on color { ColorAnimation { duration: 220 } }

                        QQC2.TextField {
                            id: newTaskField
                            anchors.fill: parent
                            leftPadding: 14
                            rightPadding: 14
                            topPadding: 0
                            bottomPadding: 0
                            placeholderText: "Новая задача…"
                            placeholderTextColor: m3.textOnSurfaceVariant
                            color: m3.textOnSurface
                            selectionColor: m3.primaryContainer
                            selectedTextColor: m3.textOnPrimaryContainer
                            font.pixelSize: 14
                            background: Item {}
                            verticalAlignment: TextInput.AlignVCenter
                            selectByMouse: true
                            clip: true

                            onTextChanged: {
                                if (/[\r\n]/.test(text)) {
                                    const pos = cursorPosition
                                    const cleaned = text.replace(/[\r\n]+/g, " ")
                                    const diff = text.length - cleaned.length
                                    text = cleaned
                                    cursorPosition = Math.max(0, pos - diff)
                                }
                            }

                            onAccepted: {
                                if (root.addTask(text)) {
                                    text = ""
                                    Qt.callLater(function() { taskList.positionViewAtEnd() })
                                }
                            }
                        }
                    }

                    Rectangle {
                        id: addBtn
                        Layout.preferredWidth: 44
                        Layout.preferredHeight: 44
                        activeFocusOnTab: true
                        radius: addMouse.pressed ? 10 : 16
                        color: m3.primary
                        border.width: activeFocus ? 2 : 0
                        border.color: m3.textOnSurface
                        scale: addMouse.pressed ? 0.92 : 1.0

                        Keys.onSpacePressed: function(event) {
                            if (root.addTask(newTaskField.text)) {
                                newTaskField.text = ""
                                Qt.callLater(function() { taskList.positionViewAtEnd() })
                            }
                            event.accepted = true
                        }
                        Keys.onReturnPressed: function(event) {
                            if (root.addTask(newTaskField.text)) {
                                newTaskField.text = ""
                                Qt.callLater(function() { taskList.positionViewAtEnd() })
                            }
                            event.accepted = true
                        }
                        Keys.onEnterPressed: function(event) {
                            if (root.addTask(newTaskField.text)) {
                                newTaskField.text = ""
                                Qt.callLater(function() { taskList.positionViewAtEnd() })
                            }
                            event.accepted = true
                        }

                        Behavior on radius { NumberAnimation { duration: 220; easing.type: Easing.OutBack; easing.overshoot: 1.2 } }
                        Behavior on color { ColorAnimation { duration: 200 } }
                        Behavior on scale { NumberAnimation { duration: 140; easing.type: Easing.OutBack } }

                        // Geometric "+" avoids font baseline offset and stays pixel-symmetric at 1x/1.5x/2x
                        Rectangle {
                            anchors.centerIn: parent
                            width: 14
                            height: 2
                            radius: 1
                            color: m3.textOnPrimary
                            Behavior on color { ColorAnimation { duration: 180 } }
                        }
                        Rectangle {
                            anchors.centerIn: parent
                            width: 2
                            height: 14
                            radius: 1
                            color: m3.textOnPrimary
                            Behavior on color { ColorAnimation { duration: 180 } }
                        }

                        MouseArea {
                            id: addMouse
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                if (root.addTask(newTaskField.text)) {
                                    newTaskField.text = ""
                                    Qt.callLater(function() { taskList.positionViewAtEnd() })
                                }
                                newTaskField.forceActiveFocus()
                            }
                        }
                    }
                }
            }
        }
    }
}
