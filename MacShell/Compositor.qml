// Compositor.qml — unified compositor abstraction for Hyprland and Niri.
//
// Detects the running Wayland compositor ($NIRI_SOCKET vs $HYPRLAND_INSTANCE_SIGNATURE) and exposes:
//   * normalized monitor geometry (monData) and window geometry (glassClients),
//   * workspace list & focused monitor/workspace tracking,
//   * keyboard layout list & switching,
//   * window & compositor actions (focus, close, minimize, zoom/fullscreen, reload, logout, color pick),
//   * ToplevelManager matching (toplevelFor) for ScreencopyView & live previews.
import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland

Item {
    id: root
    visible: false

    readonly property string niriSocket: Quickshell.env("NIRI_SOCKET") || ""
    readonly property string hyprSig: Quickshell.env("HYPRLAND_INSTANCE_SIGNATURE") || ""
    readonly property string xdgDesktop: (Quickshell.env("XDG_CURRENT_DESKTOP") || "").toLowerCase()
    readonly property bool isNiri: niriSocket !== "" || xdgDesktop === "niri"
    readonly property bool isHyprland: !isNiri && hyprSig !== ""
    readonly property string name: isNiri ? "Niri" : (isHyprland ? "Hyprland" : "Wayland")

    // Normalized state consumed by MacShell components
    property var monData: []
    property var glassClients: []
    property var workspaces: []          // [{ id, idx, name, output, active, focused }]
    property int focusedWorkspaceId: -1
    property string focusedMonitorName: ""
    property var activeWindow: null      // normalized active client object
    property string activeAddress: ""

    // Keyboard layouts
    property var keyboardLayouts: []     // [ "English (US)", ... ]
    property int keyboardLayoutIdx: 0

    // Niri-specific raw state
    property var _niriOutputs: ({})
    property var _niriWorkspaces: []
    property var _niriWindows: []
    property bool overviewOpen: false

    // Signals for shellHub / MacBar / MacDock reactivity
    signal windowChurn()
    signal windowClosed(string addr)
    signal workspaceChanged()
    signal geometryChanged()
    signal configReloaded()

    // ═════════════ NIRI IPC & EVENT STREAM ═════════════
    Process {
        id: niriOutputsProc
        command: ["niri", "msg", "-j", "outputs"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    var parsed = JSON.parse(text);
                    if (parsed && typeof parsed === "object") {
                        root._niriOutputs = parsed;
                        root._rebuildNiriState();
                    }
                } catch (e) { }
            }
        }
    }

    function refreshOutputs() {
        if (isNiri && !niriOutputsProc.running) niriOutputsProc.running = true;
    }

    Timer {
        id: niriReconnect
        interval: 1000
        onTriggered: if (root.isNiri && !niriStream.running) niriStream.running = true
    }

    Process {
        id: niriStream
        running: root.isNiri
        command: ["niri", "msg", "--json", "event-stream"]
        stdout: SplitParser {
            onRead: line => {
                var s = String(line).trim();
                if (!s) return;
                try {
                    var ev = JSON.parse(s);
                    root._handleNiriEvent(ev);
                } catch (e) { }
            }
        }
        onExited: (code, status) => {
            if (root.isNiri) niriReconnect.restart();
        }
    }

    Component.onCompleted: {
        if (isNiri) refreshOutputs();
    }

    function _handleNiriEvent(ev) {
        if (!ev || typeof ev !== "object") return;
        var dirtyGeo = false;

        if (ev.WorkspacesChanged) {
            _niriWorkspaces = ev.WorkspacesChanged.workspaces || [];
            refreshOutputs();
            workspaceChanged();
            dirtyGeo = true;
        } else if (ev.WorkspaceActivated) {
            var act = ev.WorkspaceActivated;
            var wsList = _niriWorkspaces.slice();
            var targetOut = "";
            for (var i = 0; i < wsList.length; i++) {
                if (wsList[i].id === act.id) { targetOut = wsList[i].output || ""; break; }
            }
            for (var j = 0; j < wsList.length; j++) {
                var w = wsList[j];
                if (w.output === targetOut) {
                    wsList[j] = Object.assign({}, w, {
                        is_active: w.id === act.id,
                        is_focused: act.focused ? (w.id === act.id) : false
                    });
                } else if (act.focused) {
                    wsList[j] = Object.assign({}, w, { is_focused: false });
                }
            }
            _niriWorkspaces = wsList;
            workspaceChanged();
            dirtyGeo = true;
        } else if (ev.WindowsChanged) {
            _niriWindows = ev.WindowsChanged.windows || [];
            windowChurn();
            dirtyGeo = true;
        } else if (ev.WindowOpenedOrChanged) {
            var win = ev.WindowOpenedOrChanged.window;
            if (win) {
                var arr = _niriWindows.slice();
                var found = false;
                for (var k = 0; k < arr.length; k++) {
                    if (arr[k].id === win.id) { arr[k] = win; found = true; break; }
                }
                if (!found) {
                    arr.push(win);
                    windowChurn();
                }
                _niriWindows = arr;
                dirtyGeo = true;
            }
        } else if (ev.WindowClosed) {
            var cid = ev.WindowClosed.id;
            windowClosed(String(cid));
            windowChurn();
            var kept = [];
            for (var m = 0; m < _niriWindows.length; m++) {
                if (_niriWindows[m].id !== cid) kept.push(_niriWindows[m]);
            }
            _niriWindows = kept;
            dirtyGeo = true;
        } else if (ev.WindowFocusChanged) {
            var fid = ev.WindowFocusChanged.id;
            var narr = _niriWindows.slice();
            for (var n = 0; n < narr.length; n++) {
                var focused = (fid !== null && fid !== undefined && narr[n].id === fid);
                if (narr[n].is_focused !== focused) {
                    narr[n] = Object.assign({}, narr[n], { is_focused: focused });
                }
            }
            _niriWindows = narr;
            dirtyGeo = true;
        } else if (ev.WindowLayoutsChanged) {
            var changes = ev.WindowLayoutsChanged.changes || [];
            if (changes.length > 0) {
                var cmap = {};
                for (var c = 0; c < changes.length; c++) {
                    cmap[changes[c][0]] = changes[c][1];
                }
                var larr = _niriWindows.slice();
                for (var p = 0; p < larr.length; p++) {
                    if (cmap[larr[p].id] !== undefined) {
                        larr[p] = Object.assign({}, larr[p], { layout: cmap[larr[p].id] });
                    }
                }
                _niriWindows = larr;
                dirtyGeo = true;
            }
        } else if (ev.KeyboardLayoutsChanged) {
            var kbl = ev.KeyboardLayoutsChanged.keyboard_layouts;
            if (kbl) {
                keyboardLayouts = kbl.names || [];
                keyboardLayoutIdx = kbl.current_idx || 0;
            }
        } else if (ev.KeyboardLayoutSwitched) {
            keyboardLayoutIdx = ev.KeyboardLayoutSwitched.idx || 0;
        } else if (ev.OverviewOpenedOrClosed) {
            overviewOpen = !!ev.OverviewOpenedOrClosed.is_open;
        } else if (ev.ConfigLoaded) {
            if (!ev.ConfigLoaded.failed) configReloaded();
            refreshOutputs();
        }

        if (dirtyGeo) _rebuildNiriState();
    }

    function _rebuildNiriState() {
        var outs = _niriOutputs || {};
        var wsList = _niriWorkspaces || [];
        var winList = _niriWindows || [];

        // 1. Build workspace lookup & normalized workspaces
        var wsById = {};
        var activeWsByOut = {};
        var normWs = [];
        var fWsId = -1;
        var fMonName = "";

        for (var i = 0; i < wsList.length; i++) {
            var w = wsList[i];
            wsById[w.id] = w;
            if (w.is_active && w.output) activeWsByOut[w.output] = w;
            if (w.is_focused) {
                fWsId = w.id;
                fMonName = w.output || "";
            }
            normWs.push({
                id: w.id,
                idx: w.idx !== undefined ? w.idx : w.id,
                name: w.name || String(w.idx !== undefined ? w.idx : w.id),
                output: w.output || "",
                active: !!w.is_active,
                focused: !!w.is_focused
            });
        }
        normWs.sort(function (a, b) { return a.idx - b.idx; });
        workspaces = normWs;
        focusedWorkspaceId = fWsId;
        if (fMonName !== "") focusedMonitorName = fMonName;

        // 2. Build normalized monitors (monData)
        var outNames = Object.keys(outs).sort();
        // Fallback to Quickshell.screens if niri outputs haven't arrived yet
        if (outNames.length === 0 && Quickshell.screens.length > 0) {
            for (var s = 0; s < Quickshell.screens.length; s++) {
                var scr = Quickshell.screens[s];
                outs[scr.name] = {
                    name: scr.name,
                    logical: { x: scr.x, y: scr.y, width: scr.width, height: scr.height, scale: scr.devicePixelRatio || 1 }
                };
                outNames.push(scr.name);
            }
        }

        var monList = [];
        var monByName = {};
        for (var m = 0; m < outNames.length; m++) {
            var oname = outNames[m];
            var raw = outs[oname] || {};
            var log = raw.logical;
            if (!log) continue;
            var actWs = activeWsByOut[oname];
            var modes = [];
            var curRefresh = 60;
            if (raw.modes && raw.modes.length) {
                for (var mi = 0; mi < raw.modes.length; mi++) {
                    var md = raw.modes[mi];
                    var hz = md.refresh_rate ? (md.refresh_rate / 1000).toFixed(2) : "60.00";
                    modes.push(md.width + "x" + md.height + "@" + hz + "Hz");
                    if (mi === raw.current_mode && md.refresh_rate) curRefresh = md.refresh_rate / 1000;
                }
            }
            var monObj = {
                id: m,
                name: oname,
                x: log.x || 0,
                y: log.y || 0,
                width: log.width || 1920,
                height: log.height || 1080,
                scale: log.scale || 1,
                refreshRate: curRefresh,
                availableModes: modes,
                focused: oname === focusedMonitorName,
                activeWorkspace: actWs ? { id: actWs.id, name: actWs.name || String(actWs.idx) } : { id: 0, name: "" },
                specialWorkspace: { id: 0, name: "" }
            };
            monList.push(monObj);
            monByName[oname] = monObj;
        }
        monData = monList;

        // 3. Build normalized clients (glassClients)
        var cl = [];
        var actClient = null;
        var actAddr = "";
        for (var k = 0; k < winList.length; k++) {
            var nw = winList[k];
            var nws = nw.workspace_id !== null && nw.workspace_id !== undefined ? wsById[nw.workspace_id] : null;
            var wOut = nws ? (nws.output || "") : "";
            var wMon = monByName[wOut] || (monList.length > 0 ? monList[0] : null);
            var lay = nw.layout || {};
            var wSz = lay.window_size || lay.tile_size || [800, 600];
            var tPos = lay.tile_pos_in_workspace_view;
            var wOff = lay.window_offset_in_tile || [0, 0];
            var gx = (wMon ? wMon.x : 0) + (tPos ? tPos[0] : 0) + wOff[0];
            var gy = (wMon ? wMon.y : 0) + (tPos ? tPos[1] : 0) + wOff[1];
            var isFs = (wMon && !nw.is_floating && wSz[0] >= wMon.width && wSz[1] >= wMon.height) ? 1 : 0;
            var addr = String(nw.id);

            var cObj = {
                address: addr,
                class: nw.app_id || "",
                initialClass: nw.app_id || "",
                title: nw.title || "",
                initialTitle: nw.title || "",
                pid: nw.pid || 0,
                workspace: nws ? { id: nws.id, name: nws.name || String(nws.idx) } : { id: 0, name: "" },
                monitor: wMon ? wMon.id : 0,
                monitorName: wOut,
                at: [Math.round(gx), Math.round(gy)],
                size: [Math.round(wSz[0]), Math.round(wSz[1])],
                floating: !!nw.is_floating,
                fullscreen: isFs,
                pinned: false,
                mapped: true,
                hidden: nws ? !nws.is_active : false,
                urgent: !!nw.is_urgent,
                focusHistoryID: nw.is_focused ? 0 : 1
            };
            cl.push(cObj);
            if (nw.is_focused) {
                actClient = cObj;
                actAddr = addr;
            }
        }
        glassClients = cl;
        activeWindow = actClient;
        activeAddress = actAddr;
        geometryChanged();
    }

    // ═════════════ TOPLEVEL MATCHING ═════════════
    function toplevelFor(addr) {
        var a = String(addr).replace(/^0x/, "");
        if (isHyprland) {
            var hts = Hyprland.toplevels.values;
            for (var i = 0; i < hts.length; i++) {
                if (hts[i].address === a) return hts[i].wayland;
            }
            return null;
        }
        // Niri / generic Wayland: match against ToplevelManager.toplevels
        var win = null;
        for (var j = 0; j < glassClients.length; j++) {
            if (String(glassClients[j].address) === a) { win = glassClients[j]; break; }
        }
        if (!win) return null;
        var wts = ToplevelManager.toplevels.values;
        if (win.focusHistoryID === 0 && ToplevelManager.activeToplevel) {
            return ToplevelManager.activeToplevel;
        }
        // Pass 1: exact appId + title
        for (var k = 0; k < wts.length; k++) {
            if (wts[k].appId === win.class && wts[k].title === win.title) return wts[k];
        }
        // Pass 2: case-insensitive appId + title
        var lc = (win.class || "").toLowerCase();
        for (var m = 0; m < wts.length; m++) {
            if ((wts[m].appId || "").toLowerCase() === lc && wts[m].title === win.title) return wts[m];
        }
        // Pass 3: appId match
        for (var n = 0; n < wts.length; n++) {
            if ((wts[n].appId || "").toLowerCase() === lc && lc !== "") return wts[n];
        }
        return null;
    }

    function monitorForScreen(screen) {
        if (!screen) return null;
        if (isHyprland) return Hyprland.monitorFor(screen);
        for (var i = 0; i < monData.length; i++) {
            if (monData[i].name === screen.name) return monData[i];
        }
        return null;
    }

    // ═════════════ UNIFIED COMPOSITOR ACTIONS ═════════════
    function focusWindow(addr) {
        var a = String(addr);
        if (isNiri) {
            Quickshell.execDetached(["niri", "msg", "action", "focus-window", "--id", a]);
        } else if (isHyprland) {
            var ha = a.indexOf("0x") === 0 ? a : ("0x" + a);
            Hyprland.dispatch('hl.dsp.focus({ window = "address:' + ha + '" })');
        } else {
            var tl = toplevelFor(a);
            if (tl) tl.activate();
        }
    }

    function closeWindow(addr) {
        var a = String(addr);
        if (isNiri) {
            Quickshell.execDetached(["niri", "msg", "action", "close-window", "--id", a]);
        } else if (isHyprland) {
            var ha = a.indexOf("0x") === 0 ? a : ("0x" + a);
            Hyprland.dispatch('hl.dsp.window.close({ window = "address:' + ha + '" })');
        } else {
            var tl = toplevelFor(a);
            if (tl) tl.close();
        }
    }

    function minimizeWindow(addr) {
        var a = String(addr);
        if (isNiri) {
            // Niri has no special workspace; move to a "minimized" workspace without following
            Quickshell.execDetached(["sh", "-c",
                "niri msg action focus-window --id \"$1\" && niri msg action move-window-to-workspace --focus false minimized",
                "sh", a]);
        } else if (isHyprland) {
            var ha = a.indexOf("0x") === 0 ? a : ("0x" + a);
            Hyprland.dispatch('hl.dsp.window.move({ workspace = "special:minimized", follow = false, window = "address:' + ha + '" })');
        }
    }

    function zoomWindow(addr, maximizeOnly) {
        var a = String(addr);
        if (isNiri) {
            var act = maximizeOnly ? "maximize-window-to-edges" : "fullscreen-window";
            Quickshell.execDetached(["sh", "-c",
                "niri msg action focus-window --id \"$1\" && niri msg action " + act,
                "sh", a]);
        } else if (isHyprland) {
            var ha = a.indexOf("0x") === 0 ? a : ("0x" + a);
            if (maximizeOnly) Hyprland.dispatch('hl.dsp.window.fullscreen({ mode = "maximized", action = "toggle", window = "address:' + ha + '" })');
            else Hyprland.dispatch('hl.dsp.window.fullscreen_state({ internal = 2, client = 0, window = "address:' + ha + '" })');
        }
    }

    function switchWorkspace(idOrIdx) {
        if (isNiri) {
            Quickshell.execDetached(["niri", "msg", "action", "focus-workspace", String(idOrIdx)]);
        } else if (isHyprland) {
            Quickshell.execDetached(["hyprctl", "dispatch", "hl.dsp.focus({ workspace = \"" + idOrIdx + "\" })"]);
        }
    }

    function switchKeyboardLayout(idx) {
        if (isNiri) {
            Quickshell.execDetached(["niri", "msg", "action", "switch-layout", String(idx)]);
        } else if (isHyprland) {
            Quickshell.execDetached(["hyprctl", "switchxkblayout", "all", String(idx)]);
        }
    }

    function reloadConfig() {
        if (isNiri) Quickshell.execDetached(["niri", "msg", "action", "load-config-file"]);
        else if (isHyprland) Quickshell.execDetached(["hyprctl", "reload"]);
    }

    function showKeybinds() {
        if (isNiri) Quickshell.execDetached(["niri", "msg", "action", "show-hotkey-overlay"]);
        else Quickshell.execDetached(["xdg-open", "https://github.com/0-ss/MacShell#hyprland-configuration-lua"]);
    }

    function logout() {
        if (isNiri) {
            Quickshell.execDetached(["sh", "-c",
                "if command -v uwsm >/dev/null 2>&1 && uwsm check is-active >/dev/null 2>&1; then uwsm stop; " +
                "else niri msg action quit --skip-confirmation; fi"]);
        } else {
            Quickshell.execDetached(["sh", "-c",
                "if command -v uwsm >/dev/null 2>&1 && uwsm check is-active >/dev/null 2>&1; then uwsm stop; " +
                "else hyprctl dispatch \"hl.dsp.exit()\" || hyprctl dispatch exit; fi"]);
        }
    }

    function pickColor() {
        if (isNiri) {
            Quickshell.execDetached(["sh", "-c",
                "if command -v hyprpicker >/dev/null 2>&1; then c=$(hyprpicker -a); " +
                "else j=$(niri msg -j pick-color 2>/dev/null); c=$(printf '%s' \"$j\" | jq -r 'if .rgb then \"#\" + ([.rgb[] | (. * 255 | round)] | map(if . < 16 then \"0\" else \"\" end + (. | tostring)) | join(\"\")) else \"\" end' 2>/dev/null); " +
                "if [ -z \"$c\" ] && [ -n \"$j\" ]; then c=$(python3 -c 'import sys,json; d=json.load(sys.stdin); r,g,b=[max(0,min(255,round(x*255))) for x in d.get(\"rgb\",[])]; print(f\"#{r:02x}{g:02x}{b:02x}\")' <<<\"$j\" 2>/dev/null); fi; " +
                "[ -n \"$c\" ] && printf '%s' \"$c\" | wl-copy; fi; " +
                "[ -n \"$c\" ] && notify-send -a macbar 'Color copied' \"$c\""]);
        } else {
            Quickshell.execDetached(["sh", "-c", "c=$(hyprpicker -a) && [ -n \"$c\" ] && notify-send -a macbar 'Color copied' \"$c\""]);
        }
    }

    function setMonitorMode(out, mode, pos, scale) {
        if (isNiri) {
            // niri msg output <out> mode <WxH@R> / scale <scale>
            if (mode && mode !== "preferred") {
                Quickshell.execDetached(["niri", "msg", "output", out, "mode", String(mode).replace(/Hz$/i, "")]);
            }
            if (scale !== undefined) {
                Quickshell.execDetached(["niri", "msg", "output", out, "scale", String(scale)]);
            }
        } else if (isHyprland) {
            Quickshell.execDetached(["hyprctl", "eval", "hl.monitor({ output = \"" + out + "\", mode = \"" + mode + "\", position = \"" + pos + "\", scale = " + scale + " })"]);
        }
    }
}
