import QtQuick
import QtQuick.Effects
import Quickshell
import Quickshell.Wayland
import Quickshell.Hyprland
import Quickshell.Services.Polkit
import "I18n.js" as I18n

Scope {
    id: root
    property var hub: null
    readonly property var dock: hub ? hub.dock : null
    readonly property var bar: hub ? hub.bar : null
    readonly property bool darkMode: bar ? bar.darkMode : (dock ? dock.darkMode : true)
    readonly property string fam: dock ? dock.fontFamily : "Open Runde"
    readonly property string boldFam: hub && hub.boldFontFamily ? hub.boldFontFamily : "Open Runde Semibold"
    readonly property color accent: bar ? bar.accent : (dock ? dock.accent : "#0A84FF")
    readonly property real uiS: bar ? bar.uiScale : 1

    readonly property var flow: agent.flow
    readonly property bool showing: agent.isActive && flow !== null && !flow.isCompleted
    property bool busy: false

    readonly property string userName: {
        var id = flow ? flow.selectedIdentity : null;
        var n = id && id.displayName ? String(id.displayName) : "";
        n = n.replace(/^unix-user:/, "");
        return n || Quickshell.env("USER") || "";
    }

    readonly property var targetScreen: {
        var m = Hyprland.focusedMonitor, s = Quickshell.screens;
        for (var i = 0; m && i < s.length; i++) if (s[i].name === m.name) return s[i];
        return s.length ? s[0] : null;
    }

    PolkitAgent {
        id: agent
        onAuthenticationRequestStarted: root.busy = false
    }

    Connections {
        target: root.flow
        ignoreUnknownSignals: true
        function onAuthenticationFailed() { root.busy = false; sheet.fail(); }
        function onIsResponseRequiredChanged() { if (root.flow && root.flow.isResponseRequired) { root.busy = false; sheet.focusField(); } }
        function onSupplementaryMessageChanged() { if (root.flow && root.flow.supplementaryIsError) { root.busy = false; sheet.fail(); } }
    }

    function submit() {
        if (!flow || busy || !flow.isResponseRequired) return;
        busy = true;
        flow.submit(sheet.password);
        sheet.clear();
    }
    function cancel() {
        if (flow) flow.cancelAuthenticationRequest();
        busy = false;
        sheet.clear();
    }

    PanelWindow {
        id: win
        visible: root.showing
        screen: root.targetScreen
        color: "transparent"
        anchors { top: true; bottom: true; left: true; right: true }
        exclusionMode: ExclusionMode.Ignore
        WlrLayershell.layer: WlrLayer.Overlay
        WlrLayershell.namespace: "macshell-polkit"
        WlrLayershell.keyboardFocus: root.showing ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

        Rectangle {
            anchors.fill: parent
            color: "transparent"
            MouseArea { anchors.fill: parent }
        }

        Item {
            id: sheet
            property alias password: pw.text
            function clear() { pw.text = ""; }
            function focusField() { pw.forceActiveFocus(); }
            function fail() { pw.text = ""; shake.restart(); pw.forceActiveFocus(); }

            width: Math.round(268 * root.uiS)
            height: card.height
            x: Math.round((parent.width - width) / 2)
            y: Math.round(parent.height * 0.26)
            opacity: root.showing ? 1 : 0
            scale: root.showing ? 1 : 0.94
            Behavior on opacity { NumberAnimation { duration: 160; easing.type: Easing.OutCubic } }
            Behavior on scale { NumberAnimation { duration: 220; easing.type: Easing.OutBack; easing.overshoot: 1.4 } }

            transform: Translate { id: shakeT }
            SequentialAnimation {
                id: shake
                NumberAnimation { target: shakeT; property: "x"; to: -12; duration: 50 }
                NumberAnimation { target: shakeT; property: "x"; to: 11; duration: 70 }
                NumberAnimation { target: shakeT; property: "x"; to: -8; duration: 70 }
                NumberAnimation { target: shakeT; property: "x"; to: 5; duration: 60 }
                NumberAnimation { target: shakeT; property: "x"; to: 0; duration: 50 }
            }

            Connections {
                target: root
                function onShowingChanged() {
                    if (root.showing) { pw.text = ""; pw.forceActiveFocus(); }
                }
            }

            RectangularShadow {
                anchors.fill: card
                radius: card.radius
                blur: 40 * root.uiS
                spread: 0
                offset.y: 12 * root.uiS
                color: Qt.rgba(0, 0, 0, root.darkMode ? 0.55 : 0.3)
            }

            Rectangle {
                id: card
                width: parent.width
                height: col.implicitHeight + 2 * pad
                readonly property real pad: 20 * root.uiS
                radius: 20 * root.uiS
                color: root.darkMode ? Qt.rgba(0.24, 0.24, 0.25, 0.86) : Qt.rgba(0.93, 0.92, 0.91, 0.86)
                border.width: 1
                border.color: root.darkMode ? Qt.rgba(1, 1, 1, 0.16) : Qt.rgba(1, 1, 1, 0.5)

                Column {
                    id: col
                    x: card.pad; y: card.pad
                    width: card.width - 2 * card.pad
                    spacing: 10 * root.uiS

                    Item {
                        width: parent.width
                        height: 64 * root.uiS
                        Item {
                            id: lockIcon
                            width: 46 * root.uiS; height: 56 * root.uiS
                            anchors.centerIn: parent
                            readonly property color tint: "#c9ccd1"
                            Rectangle {
                                width: parent.width * 0.64; height: parent.height * 0.62
                                anchors.horizontalCenter: parent.horizontalCenter
                                y: 0
                                radius: width / 2
                                color: "transparent"
                                border.width: Math.max(4, 6 * root.uiS)
                                border.color: lockIcon.tint
                            }
                            Rectangle {
                                width: parent.width; height: parent.height * 0.56
                                anchors.bottom: parent.bottom
                                radius: 8 * root.uiS
                                gradient: Gradient {
                                    GradientStop { position: 0; color: "#f7c96a" }
                                    GradientStop { position: 0.55; color: "#e6a33c" }
                                    GradientStop { position: 1; color: "#c97f22" }
                                }
                                border.width: 1
                                border.color: Qt.rgba(0.55, 0.33, 0.05, 0.6)
                                Rectangle {
                                    width: 6 * root.uiS; height: 11 * root.uiS; radius: width / 2
                                    anchors.centerIn: parent
                                    color: "#8a5410"
                                }
                            }
                        }
                    }

                    Text {
                        width: parent.width
                        horizontalAlignment: Text.AlignHCenter
                        text: I18n.tr("Authentication Required")
                        font.family: root.boldFam
                        font.weight: Font.DemiBold
                        font.pixelSize: 13 * root.uiS
                        color: root.darkMode ? "#ffffff" : "#1d1d1f"
                    }

                    Text {
                        width: parent.width
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.WordWrap
                        text: root.flow ? String(root.flow.message).replace(/\//g, "\u2060/\u2060") : ""
                        font.family: root.fam
                        font.pixelSize: 12 * root.uiS
                        color: root.darkMode ? Qt.rgba(1, 1, 1, 0.88) : Qt.rgba(0, 0, 0, 0.85)
                    }

                    Item { width: 1; height: 2 * root.uiS }

                    Text {
                        width: parent.width
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.WordWrap
                        text: I18n.tr("Enter your password to allow this.")
                        font.family: root.fam
                        font.pixelSize: 12 * root.uiS
                        color: root.darkMode ? Qt.rgba(1, 1, 1, 0.88) : Qt.rgba(0, 0, 0, 0.85)
                    }

                    Rectangle {
                        width: parent.width
                        height: 26 * root.uiS
                        radius: 6 * root.uiS
                        color: root.darkMode ? Qt.rgba(1, 1, 1, 0.08) : Qt.rgba(0, 0, 0, 0.06)
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            x: 8 * root.uiS
                            width: parent.width - 16 * root.uiS
                            elide: Text.ElideRight
                            text: root.userName
                            font.family: root.fam
                            font.pixelSize: 12 * root.uiS
                            color: root.darkMode ? "#ffffff" : "#1d1d1f"
                        }
                    }

                    Rectangle {
                        width: parent.width
                        height: 26 * root.uiS
                        radius: 6 * root.uiS
                        color: root.darkMode ? Qt.rgba(1, 1, 1, 0.08) : Qt.rgba(0, 0, 0, 0.06)
                        border.width: pw.activeFocus ? 3 : 0
                        border.color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.6)
                        TextInput {
                            id: pw
                            anchors.verticalCenter: parent.verticalCenter
                            x: 8 * root.uiS
                            width: parent.width - 16 * root.uiS
                            clip: true
                            echoMode: root.flow && root.flow.responseVisible ? TextInput.Normal : TextInput.Password
                            passwordCharacter: "•"
                            enabled: !root.busy
                            font.family: root.fam
                            font.pixelSize: 12 * root.uiS
                            color: root.darkMode ? "#ffffff" : "#1d1d1f"
                            selectionColor: root.accent
                            Keys.onReturnPressed: root.submit()
                            Keys.onEnterPressed: root.submit()
                            Keys.onEscapePressed: root.cancel()
                            Text {
                                anchors.verticalCenter: parent.verticalCenter
                                visible: pw.text.length === 0
                                text: I18n.tr("Password")
                                font: pw.font
                                color: root.darkMode ? Qt.rgba(1, 1, 1, 0.35) : Qt.rgba(0, 0, 0, 0.3)
                            }
                        }
                    }

                    Text {
                        width: parent.width
                        visible: text.length > 0
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.Wrap
                        text: root.flow && root.flow.supplementaryIsError ? root.flow.supplementaryMessage : ""
                        font.family: root.fam
                        font.pixelSize: 11 * root.uiS
                        color: "#ff453a"
                    }

                    Item { width: 1; height: 4 * root.uiS }

                    Column {
                        width: parent.width
                        spacing: 8 * root.uiS
                        Repeater {
                            model: [{ t: I18n.tr("OK"), main: true }, { t: I18n.tr("Cancel"), main: false }]
                            Rectangle {
                                required property var modelData
                                width: col.width
                                height: 30 * root.uiS
                                radius: height / 2
                                color: modelData.main ? root.accent
                                                      : (root.darkMode ? Qt.rgba(1, 1, 1, 0.14) : Qt.rgba(0, 0, 0, 0.09))
                                opacity: (modelData.main && root.busy) ? 0.55 : (ma.pressed ? 0.8 : 1)
                                Text {
                                    anchors.centerIn: parent
                                    text: parent.modelData.t
                                    font.family: root.fam
                                    font.pixelSize: 13 * root.uiS
                                    color: parent.modelData.main ? "#ffffff" : (root.darkMode ? "#ffffff" : "#1d1d1f")
                                }
                                MouseArea {
                                    id: ma
                                    anchors.fill: parent
                                    onClicked: parent.modelData.main ? root.submit() : root.cancel()
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
