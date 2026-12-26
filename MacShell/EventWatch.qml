// EventWatch: runs a program that prints a line whenever something changes (nmcli monitor, udevadm monitor, inotifywait -m ...) and reports it.
//
//   EventWatch { id: watch; command: ["nmcli", "monitor"]; settle: 400; onHappened: root.refreshWifi() }
//   Timer { interval: watch.alive ? 60000 : 6000; ... }          // the poll it replaces stays as the fallback
//
// `alive` is false while the program is not running: it is not installed, the service it talks to is missing, or it stopped. It is then tried
// again once a minute.
import QtQuick
import Quickshell.Io

Item {
    id: ew
    property var command: []
    property bool active: true
    property string match: ""            // only lines that contain this count
    property int settle: 200             // ms of quiet after the last line before it is reported: one change often prints several lines
    readonly property bool alive: proc.running
    signal happened()
    property double since: 0

    visible: false
    onActiveChanged: proc.running = active
    onCommandChanged: if (proc.running) { proc.running = false; retry.restart(); }
    Component.onCompleted: proc.running = active

    Process {
        id: proc
        // setpriv (util-linux) ends the program together with the shell, also when the shell is killed or crashes; without it the program
        // would stay behind, one more after every restart
        command: ["sh", "-c", "setpriv --pdeathsig TERM true 2>/dev/null && exec setpriv --pdeathsig TERM -- \"$@\"; exec \"$@\"", "sh"].concat(ew.command)
        stdout: SplitParser {
            onRead: data => {
                if (ew.match !== "" && data.indexOf(ew.match) < 0) return;
                if (!quiet.running) ew.since = Date.now();
                if (Date.now() - ew.since < 5000) quiet.restart();           // a stream that never pauses is reported every 5 s
            }
        }
        onExited: quiet.stop()
    }
    Timer { id: quiet; interval: ew.settle; onTriggered: ew.happened() }
    Timer { id: retry; interval: 60000; repeat: true; running: ew.active && !proc.running; onTriggered: proc.running = true }
}
