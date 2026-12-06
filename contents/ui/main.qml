import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasmoid
import org.kde.plasma.plasma5support as Plasma5Support

PlasmoidItem {
    id: root

    Plasmoid.backgroundHints: PlasmaCore.Types.NoBackground
    preferredRepresentation: fullRepresentation

    Layout.minimumWidth: 260
    Layout.minimumHeight: 240
    Layout.preferredWidth: 320
    Layout.preferredHeight: 400

    property bool paletteOpen: false
    property int doneCount: 0
    property int saveSeq: 0
    property bool saveInFlight: false
    property bool saveQueued: false
    property bool watchInFlight: false
    property double localRev: 0
    property bool loaded: false
    property bool fileCorrupt: false
    property string lastSyncedJson: ""

    readonly property string instanceTag: Math.floor(Math.random() * 1000000).toString(36)
    readonly property string readCmd: "cat \"$HOME/.local/share/m3-expressive-tasks/tasks.json\" 2>/dev/null || true #r-" + instanceTag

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
        const text = rawText.trim()
        if (!text.length) return
        tasksModel.append({ text: text, done: false })
        recalcDone()
        saveState()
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
        if (raw === root.lastSyncedJson) return
        if (raw.length === 0) {
            if (root.localRev > 0) return
            root.lastSyncedJson = ""
            applyTasks([])
            return
        }
        try {
            const parsed = JSON.parse(raw)
            const rev = (typeof parsed.rev === "number" && isFinite(parsed.rev)) ? parsed.rev : 0
            // Ignore stale reads from before our latest local save.
            if (rev < root.localRev) return
            if (rev > root.localRev) root.localRev = rev
            root.lastSyncedJson = raw
            if (typeof parsed.seedHue === "number" && isFinite(parsed.seedHue)) {
                m3.seedHue = Math.max(0, Math.min(1, parsed.seedHue))
            }
            if (Array.isArray(parsed.tasks)) {
                const clean = []
                for (let i = 0; i < parsed.tasks.length; i++) {
                    const t = parsed.tasks[i]
                    if (t && typeof t.text === "string" && t.text.trim().length > 0) {
                        clean.push({ text: t.text, done: Boolean(t.done) })
                    }
                }
                applyTasks(clean)
            }
        } catch (e) {
            // Warn once and back the broken file up on the next save instead of silently overwriting it.
            root.lastSyncedJson = raw
            root.fileCorrupt = true
            console.warn("M3 Expressive Tasks: failed to parse tasks.json, will back it up to tasks.json.bak:", e)
        }
    }

    function toUtf8Base64(str) {
        const utf8 = unescape(encodeURIComponent(str))
        const bytes = new Uint8Array(utf8.length)
        for (let i = 0; i < utf8.length; i++) bytes[i] = utf8.charCodeAt(i)
        return Qt.btoa(bytes.buffer)
    }

    function saveState() {
        if (!root.loaded) return
        if (root.saveInFlight) {
            root.saveQueued = true
            return
        }
        const items = []
        for (let i = 0; i < tasksModel.count; i++) {
            const it = tasksModel.get(i)
            items.push({ text: String(it.text), done: Boolean(it.done) })
        }
        root.localRev = Math.max(root.localRev + 1, Date.now())
        const payload = JSON.stringify({ rev: root.localRev, seedHue: m3.seedHue, tasks: items }, null, 2)
        root.lastSyncedJson = payload
        const b64 = toUtf8Base64(payload)
        root.saveSeq += 1
        root.saveInFlight = true
        root.saveQueued = false
        const backup = root.fileCorrupt ? "cp -f \"$f\" \"$f.bak\" && " : ""
        root.fileCorrupt = false
        // Unique trailing comment ensures Plasma5Support executes consecutive rapid saves.
        const cmd = "d=\"$HOME/.local/share/m3-expressive-tasks\"; f=\"$d/tasks.json\"; t=\"$d/tasks.$$.tmp\"; "
            + "mkdir -p \"$d\" && " + backup
            + "printf %s '" + b64 + "' | base64 -d > \"$t\" && mv -f \"$t\" \"$f\" #save-" + root.saveSeq
        saveSource.connectSource(cmd)
    }

    // Polls tasks.json every 400ms via QML Timer (Plasma5Support DataSource.interval is clamped by DataEngine).
    // shortcut: 400ms cat poll instead of inotify, upgrade if instant sub-100ms sync is needed.
    function pollNow() {
        if (root.watchInFlight || root.saveInFlight || root.saveQueued) return
        root.watchInFlight = true
        watchSource.connectSource(root.readCmd)
    }

    Timer {
        interval: 400
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: root.pollNow()
    }

    Plasma5Support.DataSource {
        id: watchSource
        engine: "executable"
        connectedSources: []

        onNewData: function(sourceName, data) {
            watchSource.disconnectSource(sourceName)
            root.watchInFlight = false
            if (root.saveInFlight || root.saveQueued) return
            const raw = (data["stdout"] || "").trim()
            root.applyJson(raw)
            root.loaded = true
        }
    }

    Plasma5Support.DataSource {
        id: saveSource
        engine: "executable"
        connectedSources: []

        onNewData: function(sourceName, data) {
            if (data["stderr"] && data["stderr"].trim().length > 0) {
                console.warn("M3 Expressive Tasks save error:", data["stderr"])
            }
            saveSource.disconnectSource(sourceName)
            root.saveInFlight = false
            if (root.saveQueued) {
                root.saveState()
            }
        }
    }

    fullRepresentation: Item {
        anchors.fill: parent

        // Outer M3 Expressive container (Extra Large Increased: 32px radius)
        Rectangle {
            id: surface
            anchors.fill: parent
            radius: 32
            color: m3.surfaceContainer
            border.width: 1
            border.color: m3.outlineVariant
            clip: true

            Behavior on color { ColorAnimation { duration: 240; easing.type: Easing.OutCubic } }
            Behavior on border.color { ColorAnimation { duration: 240; easing.type: Easing.OutCubic } }

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 18
                spacing: 12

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
                        }
                    }

                    Item { Layout.fillWidth: true }

                    // Color picker toggle button (morphs circle <-> squircle when open)
                    Rectangle {
                        id: colorToggleBtn
                        width: 38
                        height: 38
                        radius: root.paletteOpen ? 12 : 19
                        color: root.paletteOpen ? m3.primaryContainer : m3.surfaceContainerHigh
                        scale: colorToggleMouse.pressed ? 0.90 : 1.0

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
                            onClicked: root.paletteOpen = !root.paletteOpen
                        }

                        QQC2.ToolTip.visible: colorToggleMouse.containsMouse
                        QQC2.ToolTip.text: "Выбрать цвет"
                        QQC2.ToolTip.delay: 500
                    }
                }

                // Expandable M3 Expressive color swatch bar
                Item {
                    Layout.fillWidth: true
                    Layout.preferredHeight: root.paletteOpen ? 46 : 0
                    opacity: root.paletteOpen ? 1.0 : 0.0
                    clip: true

                    Behavior on Layout.preferredHeight {
                        NumberAnimation { duration: 300; easing.type: Easing.OutBack; easing.overshoot: 0.7 }
                    }
                    Behavior on opacity {
                        NumberAnimation { duration: 180 }
                    }

                    Rectangle {
                        anchors.fill: parent
                        radius: 23
                        color: m3.surfaceContainerHigh

                        Behavior on color { ColorAnimation { duration: 220 } }

                        RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: 10
                            anchors.rightMargin: 10
                            spacing: 4

                            Repeater {
                                model: m3.swatches

                                delegate: Item {
                                    required property var modelData
                                    readonly property bool selected: Math.abs(m3.seedHue - modelData.hue) < 0.02

                                    Layout.fillWidth: true
                                    Layout.fillHeight: true

                                    Rectangle {
                                        anchors.centerIn: parent
                                        width: selected ? 28 : 22
                                        height: selected ? 28 : 22
                                        // M3 Expressive shape morphing: circle -> squircle when selected
                                        radius: selected ? 9 : 11
                                        color: modelData.preview
                                        scale: swatchMouse.pressed ? 0.85 : 1.0

                                        Behavior on width { NumberAnimation { duration: 260; easing.type: Easing.OutBack; easing.overshoot: 1.2 } }
                                        Behavior on height { NumberAnimation { duration: 260; easing.type: Easing.OutBack; easing.overshoot: 1.2 } }
                                        Behavior on radius { NumberAnimation { duration: 260; easing.type: Easing.OutBack; easing.overshoot: 1.2 } }
                                        Behavior on scale { NumberAnimation { duration: 120 } }

                                        Rectangle {
                                            anchors.centerIn: parent
                                            width: 8
                                            height: 8
                                            radius: 4
                                            color: "#FFFFFF"
                                            visible: selected
                                            opacity: selected ? 1.0 : 0.0
                                            Behavior on opacity { NumberAnimation { duration: 160 } }
                                        }
                                    }

                                    MouseArea {
                                        id: swatchMouse
                                        anchors.fill: parent
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: root.selectHue(modelData.hue)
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
                        visible: tasksModel.count === 0
                        text: "Пока пусто — добавь первую задачу"
                        color: m3.textOnSurfaceVariant
                        font.pixelSize: 13
                        horizontalAlignment: Text.AlignHCenter
                    }

                    delegate: Rectangle {
                        id: card

                        required property int index
                        required property string text
                        required property bool done

                        readonly property bool isFirst: index === 0
                        readonly property bool isLast: index === tasksModel.count - 1

                        // M3 Expressive segmented corners: outer 20px, inner 4px; morphs to uniform 16px when checked
                        readonly property real targetTopRadius: done ? 16 : (isFirst ? 20 : 4)
                        readonly property real targetBottomRadius: done ? 16 : (isLast ? 20 : 4)

                        width: taskList.width
                        height: Math.max(48, taskText.implicitHeight + 22)
                        color: done ? m3.surfaceContainerLow : m3.surfaceContainerHigh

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
                            onClicked: root.toggleTask(card.index)
                        }

                        RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: 14
                            anchors.rightMargin: 10
                            spacing: 12

                            // Expressive Checkbox: rounded square (7px) -> circle (12px) with spring pop
                            Rectangle {
                                id: checkBox
                                width: 24
                                height: 24
                                radius: card.done ? 12 : 7
                                color: card.done ? m3.primary : "transparent"
                                border.width: card.done ? 0 : 2
                                border.color: m3.outline
                                Layout.alignment: Qt.AlignVCenter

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
                                    function onDoneChanged() {
                                        popAnim.restart()
                                        checkCanvas.requestPaint()
                                    }
                                }

                                Canvas {
                                    id: checkCanvas
                                    anchors.fill: parent
                                    opacity: card.done ? 1.0 : 0.0
                                    Behavior on opacity { NumberAnimation { duration: 140 } }

                                    onPaint: {
                                        const ctx = getContext("2d")
                                        ctx.reset()
                                        if (!card.done) return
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
                                opacity: card.done ? 0.65 : 1.0
                                font.pixelSize: 14
                                font.weight: card.done ? Font.Normal : Font.Medium
                                font.strikeout: card.done
                                wrapMode: Text.Wrap
                                Layout.fillWidth: true
                                Layout.alignment: Qt.AlignVCenter

                                Behavior on color { ColorAnimation { duration: 180 } }
                                Behavior on opacity { NumberAnimation { duration: 180 } }
                            }

                            // Delete button
                            Rectangle {
                                id: delBtn
                                width: 30
                                height: 30
                                radius: 15
                                color: delMouse.containsMouse ? m3.surfaceContainerHighest : "transparent"
                                opacity: (rowMouse.containsMouse || delMouse.containsMouse) ? 1.0 : 0.35
                                Layout.alignment: Qt.AlignVCenter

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
                        height: 44
                        radius: 22
                        color: m3.surfaceContainerHighest
                        border.width: newTaskField.activeFocus ? 2 : 0
                        border.color: m3.primary

                        Behavior on color { ColorAnimation { duration: 220 } }

                        QQC2.TextField {
                            id: newTaskField
                            anchors.fill: parent
                            anchors.leftMargin: 14
                            anchors.rightMargin: 14
                            placeholderText: "Новая задача…"
                            placeholderTextColor: m3.textOnSurfaceVariant
                            color: m3.textOnSurface
                            font.pixelSize: 14
                            background: Item {}
                            verticalAlignment: TextInput.AlignVCenter
                            selectByMouse: true

                            onAccepted: {
                                root.addTask(text)
                                text = ""
                            }
                        }
                    }

                    Rectangle {
                        id: addBtn
                        width: 44
                        height: 44
                        radius: addMouse.pressed ? 10 : 16
                        color: m3.primary
                        scale: addMouse.pressed ? 0.92 : 1.0

                        Behavior on radius { NumberAnimation { duration: 220; easing.type: Easing.OutBack; easing.overshoot: 1.2 } }
                        Behavior on color { ColorAnimation { duration: 200 } }
                        Behavior on scale { NumberAnimation { duration: 140; easing.type: Easing.OutBack } }

                        Text {
                            anchors.centerIn: parent
                            text: "+"
                            color: m3.textOnPrimary
                            font.pixelSize: 22
                            font.weight: Font.Bold
                        }

                        MouseArea {
                            id: addMouse
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                root.addTask(newTaskField.text)
                                newTaskField.text = ""
                                newTaskField.forceActiveFocus()
                            }
                        }
                    }
                }
            }
        }
    }
}
