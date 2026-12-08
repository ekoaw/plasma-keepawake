import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2

import org.kde.plasma.plasmoid
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasma5support as P5Support
import org.kde.plasma.components as PlasmaComponents
import org.kde.plasma.extras as PlasmaExtras
import org.kde.kirigami as Kirigami

PlasmoidItem {
    id: root

    // Everything below is read from / written to the daemon's own D-Bus
    // service (org.plasmakeepawake.Daemon1) via `busctl`, run through the
    // plasma5support "executable" data engine - there is no generic
    // D-Bus-from-pure-QML binding in Plasma 6 (confirmed by checking how
    // KDE Connect's own widget does it: a compiled C++ QML plugin). Using
    // busctl --json=short instead of parsing plain text output keeps this
    // a plain KPackage with no C++/CMake build step. See PLAN.md.

    readonly property string busName: "org.plasmakeepawake.Daemon1"
    readonly property string objectPath: "/org/plasmakeepawake/Daemon1"
    readonly property string statusCmd: "busctl --user --json=short call " + busName + " " + objectPath
        + " org.freedesktop.DBus.Properties GetAll s " + busName

    property bool daemonRunning: false
    property bool inhibiting: false
    property string reason: ""
    property string reloadError: ""
    property var rules: [] // [{name, enabled, value, error, expr}]
    property string actionError: ""
    property string infoMessage: ""

    // How many AI coding-agent sessions currently hold the
    // "ai-agent-thinking" signal, across every harness that writes it
    // (Claude Code and DeepSeek Harness today) - one shared signal rather
    // than one per harness, so a single rule covers "some agent is
    // working" and the count is the total. Still one specific signal name
    // rather than a generic per-rule count: a UI element only this kind of
    // integration needs, and the rule model itself stays general.
    readonly property string agentSignalName: "ai-agent-thinking"
    readonly property string agentCountCmd: daemonCall("SignalCount", "s", [shellQuote(agentSignalName)])
    property int agentSessionCount: 0

    // How many SSH sessions are currently connected, and their remote
    // hosts (comma-joined) for a tooltip - same "specific to this one
    // integration, not a generic per-rule count" reasoning as the agent
    // counter above.
    readonly property string sshExprMarker: "ssh_active()"
    readonly property string sshStatusCmd: daemonCall("SshStatus", "", [])
    property int sshSessionCount: 0
    property string sshHosts: ""

    // cmd string -> callback(ok, stdout), for calls whose own result (not
    // just the refreshed status) matters - AddRule/UpdateRule/RemoveRule.
    property var pendingCallbacks: ({})

    Plasmoid.status: inhibiting ? PlasmaCore.Types.ActiveStatus : PlasmaCore.Types.PassiveStatus
    toolTipMainText: daemonRunning
        ? (inhibiting ? "Sleep inhibited" : "Sleep allowed")
        : "plasma-keepawaked not running"
    toolTipSubText: daemonRunning ? reason : ""

    // Breeze's "status/" context icons (system-suspend-inhibited/
    // -uninhibited) look like the obvious fit, but breeze-dark's own
    // index.theme marks that bucket "Icon(s) for ... System Tray. Not
    // particularly used on Plasma. - DO_NOT_USE_ANYWHERE_ELSE" - and
    // trying them rendered blank in this widget (confirmed in
    // plasmoidviewer). Sticking to a normal, generically-reused action
    // icon instead, recolored via isMask.
    readonly property string statusIconSource: "system-suspend-symbolic"
    // Red = inhibited (sleep blocked, the attention-worthy state), green =
    // allowed (sleep can happen, all clear), gray = daemon unreachable
    // (a neutral "no data" state, distinct from either sleep state).
    readonly property color statusIconColor: !daemonRunning
        ? Kirigami.Theme.disabledTextColor
        : (inhibiting ? Kirigami.Theme.negativeTextColor : Kirigami.Theme.positiveTextColor)

    P5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []

        onNewData: (sourceName, data) => {
            disconnectSource(sourceName)
            const exitCode = data["exit code"]
            const stdout = data["stdout"] || ""

            if (sourceName === root.statusCmd) {
                root.applyStatus(exitCode === 0, stdout)
                return
            }
            if (sourceName === root.agentCountCmd) {
                root.applyAgentCount(exitCode === 0, stdout)
                return
            }
            if (sourceName === root.sshStatusCmd) {
                root.applySshStatus(exitCode === 0, stdout)
                return
            }

            const callback = root.pendingCallbacks[sourceName]
            if (callback) {
                delete root.pendingCallbacks[sourceName]
                callback(exitCode === 0, stdout)
            }
            // Always refresh too, so the rule list reflects whatever
            // actually happened rather than what the caller assumed would.
            root.refresh()
        }

        function run(cmd) {
            connectSource(cmd)
        }
    }

    function refresh() {
        exec.run(statusCmd)
        exec.run(agentCountCmd)
        exec.run(sshStatusCmd)
    }

    // Runs a daemon method that returns "(b success, s error)" and reports
    // the result back via onResult(success, error).
    function runAction(cmd, onResult) {
        pendingCallbacks[cmd] = (ok, stdout) => {
            if (!ok) {
                onResult(false, "command failed to run")
                return
            }
            try {
                const d = JSON.parse(stdout)["data"]
                onResult(d[0], d[1])
            } catch (e) {
                onResult(false, "couldn't parse daemon response: " + e)
            }
        }
        exec.run(cmd)
    }

    function applyStatus(ok, stdout) {
        if (!ok || stdout.length === 0) {
            daemonRunning = false
            inhibiting = false
            reason = ""
            rules = []
            return
        }
        try {
            // busctl --json=short GetAll: {"type":"a{sv}","data":[{ "Rules": {...}, "Inhibiting": {...}, ... }]}
            const props = JSON.parse(stdout)["data"][0]
            daemonRunning = true
            inhibiting = props["Inhibiting"]["data"]
            reason = props["Reason"]["data"]
            reloadError = props["ReloadError"]["data"]
            rules = props["Rules"]["data"].map(r => ({
                name: r[0],
                enabled: r[1],
                value: r[2],
                error: r[3],
                expr: r[4],
            }))
        } catch (e) {
            console.warn("plasma-keepawake widget: couldn't parse daemon status:", e, stdout)
            daemonRunning = false
        }
    }

    function applyAgentCount(ok, stdout) {
        if (!ok) {
            agentSessionCount = 0
            return
        }
        try {
            // busctl --json=short wraps even a single scalar return value
            // in an array: {"type":"u","data":[1]}, not {"data":1}.
            agentSessionCount = JSON.parse(stdout)["data"][0]
        } catch (e) {
            agentSessionCount = 0
        }
    }

    function applySshStatus(ok, stdout) {
        if (!ok) {
            sshSessionCount = 0
            sshHosts = ""
            return
        }
        try {
            const d = JSON.parse(stdout)["data"]
            sshSessionCount = d[0]
            sshHosts = d[1]
        } catch (e) {
            sshSessionCount = 0
            sshHosts = ""
        }
    }

    function shellQuote(s) {
        return "'" + String(s).replace(/'/g, "'\\''") + "'"
    }

    function setRuleEnabled(name, enabled) {
        exec.run("busctl --user --json=short call " + busName + " " + objectPath + " " + busName
            + " SetRuleEnabled sb " + shellQuote(name) + " " + (enabled ? "true" : "false"))
    }

    function reloadConfig() {
        exec.run("busctl --user --json=short call " + busName + " " + objectPath + " " + busName + " ReloadConfig")
    }

    function daemonCall(method, argSig, args) {
        return "busctl --user --json=short call " + busName + " " + objectPath + " " + busName
            + " " + method + (argSig.length > 0 ? " " + argSig : "") + " " + args.join(" ")
    }

    // Each takes onResult(success, error) - error is "" on success.
    function addRule(name, expr, enabled, onResult) {
        runAction(daemonCall("AddRule", "ssb",
            [shellQuote(name), shellQuote(expr), enabled ? "true" : "false"]), onResult)
    }

    function updateRule(name, expr, onResult) {
        runAction(daemonCall("UpdateRule", "ss", [shellQuote(name), shellQuote(expr)]), onResult)
    }

    function renameRule(oldName, newName, onResult) {
        runAction(daemonCall("RenameRule", "ss", [shellQuote(oldName), shellQuote(newName)]), onResult)
    }

    // Renames the rule first (if the name changed) and only then updates
    // its expr, so a failed rename (e.g. name clash) never gets masked by
    // a subsequent UpdateRule call against the old name.
    function saveRule(oldName, newName, expr, onResult) {
        if (newName !== oldName) {
            renameRule(oldName, newName, (ok, error) => {
                if (!ok) {
                    onResult(false, error)
                    return
                }
                root.updateRule(newName, expr, onResult)
            })
        } else {
            root.updateRule(oldName, expr, onResult)
        }
    }

    function removeRule(name, onResult) {
        runAction(daemonCall("RemoveRule", "s", [shellQuote(name)]), onResult)
    }

    // ClearStaleSignals returns a bare count (not the (success, error)
    // shape runAction expects), so it gets its own small parse instead.
    function clearStaleSignals() {
        const cmd = daemonCall("ClearStaleSignals", "", [])
        pendingCallbacks[cmd] = (ok, stdout) => {
            if (!ok) {
                root.actionError = "Couldn't clear stale signals"
                return
            }
            try {
                const n = JSON.parse(stdout)["data"]
                root.actionError = ""
                root.infoMessage = n === 0
                    ? "No stale signals to clear"
                    : "Cleared " + n + " stale signal file" + (n === 1 ? "" : "s")
            } catch (e) {
                root.actionError = "Couldn't parse daemon response: " + e
            }
        }
        exec.run(cmd)
    }

    Timer {
        interval: 3000
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: root.refresh()
    }

    compactRepresentation: Kirigami.Icon {
        source: root.statusIconSource
        isMask: true
        color: root.statusIconColor
        active: mouseArea.containsMouse

        MouseArea {
            id: mouseArea
            anchors.fill: parent
            hoverEnabled: true
            onClicked: root.expanded = !root.expanded
        }
    }

    fullRepresentation: ColumnLayout {
        Layout.preferredWidth: Kirigami.Units.gridUnit * 20
        Layout.preferredHeight: implicitHeight
        spacing: Kirigami.Units.smallSpacing

        RowLayout {
            Layout.fillWidth: true
            Kirigami.Icon {
                source: root.statusIconSource
                isMask: true
                color: root.statusIconColor
                Layout.preferredWidth: Kirigami.Units.iconSizes.small
                Layout.preferredHeight: Kirigami.Units.iconSizes.small
            }
            PlasmaExtras.Heading {
                level: 3
                Layout.fillWidth: true
                text: !root.daemonRunning
                    ? "plasma-keepawaked not running"
                    : (root.inhibiting ? "Sleep inhibited" : "Sleep allowed")
            }
        }

        PlasmaComponents.Label {
            visible: root.daemonRunning && root.reason.length > 0
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            opacity: 0.7
            text: "Because: " + root.reason
        }

        PlasmaComponents.Label {
            visible: root.reloadError.length > 0
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            color: Kirigami.Theme.negativeTextColor
            text: "Config reload failed, showing last-good rules: " + root.reloadError
        }

        Kirigami.Separator {
            Layout.fillWidth: true
            visible: root.daemonRunning
        }

        PlasmaComponents.Label {
            visible: root.actionError.length > 0
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            color: Kirigami.Theme.negativeTextColor
            text: root.actionError
        }

        Repeater {
            model: root.daemonRunning ? root.rules : []
            delegate: ColumnLayout {
                id: ruleDelegate
                required property var modelData
                property bool editing: false
                Layout.fillWidth: true
                spacing: 0

                RowLayout {
                    Layout.fillWidth: true
                    visible: !ruleDelegate.editing

                    QQC2.CheckBox {
                        checked: ruleDelegate.modelData.enabled
                        onToggled: root.setRuleEnabled(ruleDelegate.modelData.name, checked)
                    }
                    PlasmaComponents.Label {
                        id: ruleNameLabel
                        readonly property bool isSshRule: ruleDelegate.modelData.expr.indexOf(root.sshExprMarker) !== -1
                        Layout.fillWidth: true
                        // "[N]" appended for a rule whose expr references
                        // the ai-agent-thinking signal or ssh_active(),
                        // while N (currently active sessions) is nonzero -
                        // not a generic per-rule count, just those two
                        // integrations' own counters.
                        text: ruleDelegate.modelData.name
                            + (ruleDelegate.modelData.expr.indexOf(root.agentSignalName) !== -1
                                    && root.agentSessionCount > 0
                                ? " [" + root.agentSessionCount + "]"
                                : "")
                            + (isSshRule && root.sshSessionCount > 0
                                ? " [" + root.sshSessionCount + "]"
                                : "")
                        elide: Text.ElideRight
                        QQC2.ToolTip.text: root.sshHosts
                        QQC2.ToolTip.visible: isSshRule && root.sshSessionCount > 0 && nameMouse.containsMouse
                        MouseArea {
                            id: nameMouse
                            anchors.fill: parent
                            hoverEnabled: true
                        }
                    }
                    Kirigami.Icon {
                        Layout.preferredWidth: Kirigami.Units.iconSizes.small
                        Layout.preferredHeight: Kirigami.Units.iconSizes.small
                        source: ruleDelegate.modelData.error.length > 0
                            ? "data-error"
                            : (ruleDelegate.modelData.value ? "emblem-checked" : "emblem-question")
                        QQC2.ToolTip.text: ruleDelegate.modelData.error.length > 0
                            ? ruleDelegate.modelData.error
                            : (ruleDelegate.modelData.value ? "currently true" : "currently false")
                        QQC2.ToolTip.visible: iconMouse.containsMouse
                        MouseArea {
                            id: iconMouse
                            anchors.fill: parent
                            hoverEnabled: true
                        }
                    }
                    PlasmaComponents.ToolButton {
                        icon.name: "document-edit"
                        display: QQC2.AbstractButton.IconOnly
                        onClicked: {
                            nameField.text = ruleDelegate.modelData.name
                            exprField.text = ruleDelegate.modelData.expr
                            ruleDelegate.editing = true
                        }
                    }
                    PlasmaComponents.ToolButton {
                        icon.name: "edit-delete"
                        display: QQC2.AbstractButton.IconOnly
                        onClicked: root.removeRule(ruleDelegate.modelData.name, (ok, error) => {
                            root.actionError = ok ? "" : ("Couldn't remove rule: " + error)
                        })
                    }
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    visible: ruleDelegate.editing
                    spacing: Kirigami.Units.smallSpacing

                    QQC2.TextField {
                        id: nameField
                        Layout.fillWidth: true
                        placeholderText: "Rule name"
                    }
                    RowLayout {
                        Layout.fillWidth: true

                        QQC2.TextField {
                            id: exprField
                            Layout.fillWidth: true
                            font.family: "monospace"
                            onAccepted: saveButton.clicked()
                        }
                        PlasmaComponents.ToolButton {
                            id: saveButton
                            icon.name: "dialog-ok"
                            display: QQC2.AbstractButton.IconOnly
                            enabled: nameField.text.length > 0 && exprField.text.length > 0
                            onClicked: root.saveRule(ruleDelegate.modelData.name, nameField.text, exprField.text, (ok, error) => {
                                root.actionError = ok ? "" : ("Couldn't save rule: " + error)
                                if (ok) ruleDelegate.editing = false
                            })
                        }
                        PlasmaComponents.ToolButton {
                            icon.name: "dialog-cancel"
                            display: QQC2.AbstractButton.IconOnly
                            onClicked: ruleDelegate.editing = false
                        }
                    }
                }
            }
        }

        PlasmaExtras.PlaceholderMessage {
            visible: root.daemonRunning && root.rules.length === 0
            Layout.fillWidth: true
            text: "No rules configured"
        }

        Kirigami.Separator {
            Layout.fillWidth: true
        }

        RowLayout {
            Layout.fillWidth: true
            visible: !addRuleForm.visible

            PlasmaComponents.Button {
                text: "Add rule"
                enabled: root.daemonRunning
                onClicked: addRuleForm.visible = true
            }
            Item { Layout.fillWidth: true }
            PlasmaComponents.Button {
                text: "Clear stuck signals"
                enabled: root.daemonRunning
                onClicked: root.clearStaleSignals()
            }
            PlasmaComponents.Button {
                text: "Reload config"
                enabled: root.daemonRunning
                onClicked: root.reloadConfig()
            }
        }

        PlasmaComponents.Label {
            visible: root.infoMessage.length > 0
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            opacity: 0.7
            text: root.infoMessage
        }

        PlasmaComponents.Label {
            Layout.fillWidth: true
            horizontalAlignment: Text.AlignRight
            opacity: 0.5
            font.pointSize: Kirigami.Theme.smallFont.pointSize
            text: "widget v0.5.0"
        }

        ColumnLayout {
            id: addRuleForm
            visible: false
            Layout.fillWidth: true

            QQC2.TextField {
                id: newRuleName
                Layout.fillWidth: true
                placeholderText: "Rule name"
            }
            QQC2.TextField {
                id: newRuleExpr
                Layout.fillWidth: true
                placeholderText: "Rhai expression, e.g. mpris_playing(\"cliamp\")"
                font.family: "monospace"
            }
            RowLayout {
                Layout.fillWidth: true
                PlasmaComponents.Button {
                    text: "Add"
                    enabled: newRuleName.text.length > 0 && newRuleExpr.text.length > 0
                    onClicked: root.addRule(newRuleName.text, newRuleExpr.text, true, (ok, error) => {
                        if (ok) {
                            root.actionError = ""
                            newRuleName.text = ""
                            newRuleExpr.text = ""
                            addRuleForm.visible = false
                        } else {
                            root.actionError = "Couldn't add rule: " + error
                        }
                    })
                }
                PlasmaComponents.Button {
                    text: "Cancel"
                    onClicked: {
                        newRuleName.text = ""
                        newRuleExpr.text = ""
                        addRuleForm.visible = false
                    }
                }
            }
        }
    }
}
