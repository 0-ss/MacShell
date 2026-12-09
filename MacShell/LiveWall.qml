// LiveWall — the animated wallpaper (video) for the Liquid Glass backdrops. The glass of the Dock, the menus, the widgets and the
// Settings window refracts a picture of the wallpaper; for an animated wallpaper this item plays a video (muted) on top of that
// picture, so the glass shows the wallpaper moving in real time.
// `video` is what the shell hands in as bar.glassVideo: "" while "Animated wallpaper in glass" is off (the default), otherwise a small
// 720 px / 30 fps copy of the wallpaper. With `video` empty, `live` false, or the wallpaper a still picture again, the Loader is inactive
// and no decoder exists at all. `paused` keeps the decoder idle (desktop covered by windows, Game Mode) without tearing it down.
import QtQuick
import QtMultimedia
import Quickshell
import Quickshell.Io

Item {
    id: lw
    property string video: ""        // absolute path of the video wallpaper, "" = a still picture
    property bool live: false        // real-time glass switched on
    property bool paused: false      // e.g. the desktop is completely covered by windows
    // While syncOn, follow the real wallpaper: ask this monitor's mpvpaper (its IPC socket) for its position when the glass
    // shows and every second after, and seek when they are >150 ms apart. Otherwise the copy resumes wherever Qt stalled it.
    property string screenName: ""
    property bool syncOn: false
    property var syncFrom: null      // a MediaPlayer in this process playing the same file: follow it instead of mpvpaper
    readonly property bool active: live && video !== ""

    Loader {
        anchors.fill: parent
        active: lw.active
        sourceComponent: Item {
            id: box
            readonly property bool run: !lw.paused
            onRunChanged: { if (run) mp.play(); else mp.pause(); }
            MediaPlayer {
                id: mp
                source: "file://" + lw.video
                loops: MediaPlayer.Infinite
                videoOutput: vo
                Component.onCompleted: { if (box.run) play(); }
            }
            Process {
                id: syncProc
                property real asked: 0
                // one request on mpv's IPC socket, exits as soon as the answer is there (~20 ms), so the round trip is short
                command: ["python3", "-c", "import socket, sys\n"
                    + "s = socket.socket(socket.AF_UNIX); s.settimeout(0.5); s.connect(sys.argv[1])\n"
                    + "s.sendall(b'{\"command\":[\"get_property\",\"time-pos\"],\"request_id\":7}\\n')\n"
                    + "for l in s.makefile():\n"
                    + "    if '\"request_id\":7' in l: print(l.strip()); break\n",
                    (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/macshell-mpv-" + lw.screenName + ".sock"]
                stdout: StdioCollector {
                    onStreamFinished: {
                        var m = /"data":([0-9.]+)/.exec(text), dur = mp.duration;
                        if (!m || dur <= 0) return;
                        var t = (parseFloat(m[1]) * 1000 + (Date.now() - syncProc.asked) / 2) % dur;
                        // signed drift, wrapping round the loop; the glass proxy has a keyframe every 8 frames, so a seek is cheap
                        var d = t - mp.position;
                        if (d > dur / 2) d -= dur; else if (d < -dur / 2) d += dur;
                        if (Math.abs(d) > 150) mp.position = Math.round(t);
                    }
                }
            }
            Timer {
                interval: 1000; repeat: true; triggeredOnStart: true
                running: lw.syncOn && !lw.syncFrom && lw.screenName !== "" && box.run && mp.hasVideo
                onTriggered: { if (syncProc.running) return; syncProc.asked = Date.now(); syncProc.running = true; }
            }
            // same-process sync: lined up when the video is up and afterwards only if it really drifted (> 200 ms). A seek in the
            // full-size file restarts decoding from a keyframe, so this happens at most a few times per opening
            property int fixes: 0
            Timer {
                interval: 1000; repeat: true; triggeredOnStart: true
                running: !!lw.syncFrom && box.run && mp.hasVideo && box.fixes < 4
                onTriggered: {
                    var src = lw.syncFrom, dur = mp.duration;
                    if (!src || dur <= 0 || Math.abs(src.duration - dur) > 100) return;
                    var d = src.position - mp.position;
                    if (d > dur / 2) d -= dur; else if (d < -dur / 2) d += dur;
                    if (Math.abs(d) > 200) { box.fixes++; mp.position = (src.position + 120) % dur; }
                }
            }
            VideoOutput {
                id: vo
                anchors.fill: parent
                fillMode: VideoOutput.PreserveAspectCrop
                // nothing is drawn until the first frame has arrived, so the still picture underneath never flashes
                visible: mp.playbackState !== MediaPlayer.StoppedState && mp.hasVideo
            }
        }
    }
}
