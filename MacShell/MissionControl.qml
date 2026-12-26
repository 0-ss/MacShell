// MissionControl — every open window of the current desktop at a glance, plus a strip of the desktops (workspaces) on top.
//
// How it works (the same split macOS uses: the compositor knows the windows, the Dock process draws the view):
//   * Hyprland (the "WindowServer" here) is asked for monitors and windows (Quickshell's Hyprland IPC, lastIpcObject).
//   * The view is drawn here, one overlay layer per monitor (namespace "macmission"). Each window is a capture (SafeCapture,
//     admitted through the hub's capture gate like every other capture in the shell).
//   * Opening has to be instant, so the expensive parts are done before it is asked for:
//       - the layer stays mapped, empty and click-through, while it is closed (mapping a layer costs a frame or two); it is
//         unmapped in gaming mode, so nothing sits above a full-screen game;
//       - the windows of each monitor's current desktop are kept as tiles with ONE still frame each (no stream, nothing is
//         captured again while closed). Opening shows that frame at once and switches the capture to live;
//       - rounded corners use a fixed-size texture (an animated size used to reallocate it on every frame) and the shadow is an
//         analytic RectangularShadow (no blur pass).
//   * Opening: every thumbnail starts exactly over its real window and springs to its slot, while the wallpaper fades in under it.
//     Closing runs the same motion backwards; the window you picked ends up focused and on top.
//   * The layout is the "natural" one macOS uses, not a grid: every window starts at its real place and size, windows that overlap
//     push each other apart (along the shorter overlap, away from each other's centre) until none overlaps, and then the whole group
//     is shrunk by ONE factor and centred. Sizes stay proportional and what is on the left stays on the left.
//   * The strip on top shows the desktops of that monitor (names, thumbnails while the pointer is over it or a window is being
//     dragged). Click one to go there; drop a window on one to move it there; "+" (or dropping on it) opens a new desktop.
//   * App Exposé: only the windows of the app you are in, with its minimized windows in a row at the bottom.
//   * Changing desktop while it is open keeps Mission Control open. The desktops on both sides are laid out next to the current one
//     (off screen), so a three-finger sideways swipe drags them in under the fingers, 1:1, and on release a spring that carries the
//     swipe's speed either lands on the next desktop or slides back. Past the last desktop the empty space on the right reads
//     "New Desktop": landing there creates it (Ctrl+Right on the last desktop too). Only one spare: from an empty last desktop, and
//     before the first one, the swipe only gives a little. The tiles that slide in BECOME the current desktop (same
//     items, same captures): nothing is rebuilt, nothing blinks. While Mission Control is open the shell borrows Hyprland's
//     three-finger horizontal gesture (start / update / finish callbacks that send their progress as custom events); it gives
//     Hyprland's workspace swipe back when it closes. Ctrl+Left / Ctrl+Right slide the same way.
//
// Open / close:
//   trackpad: swipe up with three fingers = Mission Control, swipe down = App Exposé (or leave Mission Control). `start` fires as soon
//   as Hyprland has recognised the swipe, not when the fingers are lifted:
//     hl.gesture({ fingers = 3, direction = "up",   action = { start = function() hl.dispatch(hl.dsp.global("macshell:missionControl")) end } })
//     hl.gesture({ fingers = 3, direction = "down", action = { start = function() hl.dispatch(hl.dsp.global("macshell:appExpose")) end } })
//   keyboard / scripts:  qs -c MacShell ipc call missioncontrol toggle | app | open | close
// Inside: click a window to go to it, Esc or a click on the empty background leaves, arrows + Enter pick a window,
// Ctrl+Left / Ctrl+Right change desktop.
import QtQuick
import QtQuick.Effects
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import "I18n.js" as I18n

Scope {
    id: mc

    required property var hub
    readonly property var bar: hub ? hub.bar : null

    // ── state ──
    property bool open: false            // the view is wanted (opening or open); false while it closes
    property string mode: "all"          // "all" (Mission Control) | "app" (App Exposé)
    property string appClass: ""         // App Exposé: the class of the app that had the focus
    property string focusMon: ""         // the monitor that gets the keyboard
    property var data: ({})              // monitor name -> { mon, wins, minis, wss, active }
    property int gen: 0                  // bumped on every new snapshot
    property string pickAddr: ""         // the window chosen on the way out (drawn on top while it flies home)
    property bool fadeExit: false        // leaving to another desktop: the thumbnails fade where they are instead of flying back
    property bool dragging: false        // a window is being dragged (the strip opens up)

    readonly property bool shown: open || prog.value > 0.002
    readonly property bool gaming: bar && bar.gaming === true      // gaming mode: no mapped layer, no kept frames
    readonly property real p: Math.max(0, prog.value)
    readonly property bool settled: open && prog.value > 0.985      // the opening animation is over

    Spring { id: prog; target: mc.open ? 1 : 0; response: 0.42; damping: 1.0; epsilon: 0.0015 }

    // ── open / close ──
    function show(m) {
        if (mc.open && mc.mode === m) return;
        try { Hyprland.refreshMonitors(); Hyprland.refreshToplevels(); } catch (e) { }
        mc.mode = m;
        mc.fadeExit = false;
        mc.pickAddr = "";
        mc.open = true;           // first: the snapshot below then also lays out the desktops on both sides
        snapshot();
        // the answer to the refresh above arrives a moment later: take it (a window that moved since the last poll lands right)
        refreshT.restart();
    }
    function close() { mc.open = false; mc.dragging = false; }
    function toggle(m) { if (mc.open) close(); else show(m); }
    // three fingers down: leaves Mission Control, otherwise opens App Exposé
    function downGesture() { if (mc.open) close(); else show("app"); }

    Timer { id: refreshT; interval: 90; onTriggered: if (mc.open) mc.snapshot() }
    // windows opening / closing / moving while the view is up
    // (closed: the warm snapshot follows the same events, a little later; nothing runs while nothing happens)
    Timer {
        id: rebuildT; interval: mc.open ? 140 : 400
        onTriggered: {
            if (mc.gaming || (mc.shown && !mc.open)) return;          // never while it is closing
            try { Hyprland.refreshToplevels(); Hyprland.refreshMonitors(); } catch (e) { }
            if (mc.open) refreshT.restart(); else warmT.restart();
        }
    }
    Connections {
        target: Hyprland
        function onRawEvent(event) {
            var n = event.name;
            if (n === "custom") {
                var t = String(event.data);
                if (t.indexOf("macshell-mcswipe:") === 0) { var f = t.split(":"); mc.swipe(f[1], Number(f[2]) || 0); }
                return;
            }
            if (n === "openwindow" || n === "closewindow" || n === "movewindowv2" || n === "changefloatingmode" || n === "fullscreen"
                || n === "createworkspacev2" || n === "destroyworkspacev2") rebuildT.restart();
            // another desktop (the three-finger sideways swipe, Ctrl+arrows, a bind): the monitors' active workspace is already
            // known from the event, and windows do not move between desktops by it, so the snapshot can be taken right away
            else if (n === "workspacev2" || n === "focusedmonv2") {
                if (mc.open) Qt.callLater(mc.snapshot);
                else if (!mc.shown) rebuildT.restart();
            }
        }
    }
    // ── the sideways swipe while open ──
    // Hyprland's own workspace swipe would change the desktop UNDER the view (hidden) and only tell us once the fingers are lifted.
    // So while Mission Control is open, the three-finger horizontal gesture is swapped for one that reports its progress (custom events
    // on Hyprland's event socket: no process per update), and Hyprland's workspace swipe is put back when it closes. A config reload
    // while it is open simply restores Hyprland's gesture (the swipe then falls back to the slide after the change).
    // MACSHELL_MC_SWIPE=0 (environment) leaves the gesture alone.
    signal swipe(string phase, real dx)
    property real swipeDistance: 300           // touchpad units for one whole desktop: Hyprland's gestures:workspace_swipe_distance (sent on start)
    readonly property bool swipeTakeover: Quickshell.env("MACSHELL_MC_SWIPE") !== "0"
    property bool swipeTaken: false
    readonly property string luaTake: 'pcall(hl.gesture, { fingers = 3, direction = "horizontal", action = "unset" }); '
        + 'hl.gesture({ fingers = 3, direction = "horizontal", action = { '
        + 'start = function(e) local ok, d = pcall(hl.get_config, "gestures.workspace_swipe_distance"); '
        + 'hl.dispatch(hl.dsp.event("macshell-mcswipe:start:" .. tostring(ok and tonumber(d) or 0))) end, '
        + 'update = function(e) hl.dispatch(hl.dsp.event("macshell-mcswipe:update:" .. tostring((e.delta and e.delta.x) or 0))) end, '
        + 'finish = function(e) hl.dispatch(hl.dsp.event("macshell-mcswipe:finish:0")) end } })'
    readonly property string luaGive: 'pcall(hl.gesture, { fingers = 3, direction = "horizontal", action = "unset" }); '
        + 'hl.gesture({ fingers = 3, direction = "horizontal", action = "workspace" })'
    function takeSwipe(on) {
        if (!swipeTakeover || on === swipeTaken) return;
        swipeTaken = on;
        // through Hyprland's socket, not a hyprctl process: starting a process stalled the first frame of the animation
        Hyprland.dispatch("function() " + (on ? luaTake : luaGive) + " end");
    }
    readonly property bool wantSwipe: open && mode === "all"
    onWantSwipeChanged: takeSwipe(wantSwipe)
    Component.onDestruction: takeSwipe(false)
    // a new desktop for the swipe: the first number after every desktop that exists (so it is the last one, on the right)
    function newDeskId() {
        var used = {}, top = 0, ws = Hyprland.workspaces.values;
        for (var i = 0; i < ws.length; i++) { used[ws[i].id] = true; if (ws[i].id > top) top = ws[i].id; }
        var id = top + 1;
        while (used[id]) id++;
        return id;
    }
    function gotoDesk(id) { if (id > 0) Hyprland.dispatch("hl.dsp.focus({ workspace = \"" + id + "\" })"); }

    // Ctrl+Left / Ctrl+Right: the previous / next desktop of the monitor, Mission Control stays open
    function switchDesktop(monName, dir) {
        var d = mc.data[monName];
        if (!d || d.wss.length < 1) return;
        var i = 0;
        for (var k = 0; k < d.wss.length; k++) if (d.wss[k].id === d.active) i = k;
        var j = i + dir;
        if (j < 0) return;
        if (j >= d.wss.length && d.wins.length === 0) return;               // one spare desktop at most: the last one is empty already
        mc.gotoDesk(j < d.wss.length ? d.wss[j].id : mc.newDeskId());     // past the last one: a new desktop
    }
    // once the view is gone: back to the plain Mission Control snapshot, kept warm for the next opening
    onShownChanged: if (!shown) { mc.pickAddr = ""; mc.fadeExit = false; mc.dragging = false; mc.mode = "all"; warmT.restart(); }
    onGamingChanged: { if (gaming) { mc.data = ({}); mc.snapKey = ""; mc.gen++; } else warmT.restart(); }
    Timer { id: warmT; interval: 60; onTriggered: { if (!mc.shown && !mc.gaming) mc.snapshot(); } }
    Component.onCompleted: warmT.restart()

    // pick a window: leave, then focus it once the layer has given the keyboard back (Hyprland can refuse to focus while an
    // exclusive layer is up). A minimized window is brought to the current desktop first.
    property var pending: null
    function pick(w) {
        if (!w) { close(); return; }
        mc.pickAddr = w.addr;
        mc.pending = w;
        close();
        focusT.restart();
    }
    Timer {
        id: focusT; interval: 40
        onTriggered: {
            var w = mc.pending; mc.pending = null;
            if (!w) return;
            // waits inside Hyprland until the layer lets go of the keyboard, then focuses the window and raises it. Hyprland always draws
            // tiled windows below floating ones: a tiled pick that is covered becomes floating at its own place and size. The windows
            // covering it are left alone (minimizing them would take them out of Mission Control).
            var lua = "function() local a = \"address:0x" + w.addr + "\"; local function go() ";
            if (w.minimized && w.toWs > 0) lua += "hl.dispatch(hl.dsp.window.move({ workspace = \"" + w.toWs + "\", follow = false, window = a })); ";
            lua += "hl.dispatch(hl.dsp.focus({ window = a })); hl.dispatch(hl.dsp.window.bring_to_top()); "
                 + "local w = hl.get_window(a); "
                 + "if w and not w.floating and (w.fullscreen or 0) == 0 and w.workspace and (w.workspace.id or 0) > 0 then "
                 +   "local cov, x, y, ww, wh = false, w.at.x, w.at.y, w.size.x, w.size.y; "
                 +   "for _, o in ipairs(hl.get_windows({ workspace = tostring(w.workspace.id) })) do "
                 +     "if o.address ~= w.address and o.floating and not o.pinned and o.mapped and not o.hidden "
                 +       "and o.at.x < x + ww and o.at.x + o.size.x > x and o.at.y < y + wh and o.at.y + o.size.y > y then cov = true end "
                 +   "end; "
                 +   "if cov then "
                 +     "hl.dispatch(hl.dsp.window.float({ action = \"enable\", window = a })); "
                 +     "hl.dispatch(hl.dsp.window.resize({ x = ww, y = wh, \"exact\", window = a })); "
                 +     "hl.dispatch(hl.dsp.window.move({ x = x, y = y, \"exact\", window = a })); "
                 +     "hl.dispatch(hl.dsp.focus({ window = a })); hl.dispatch(hl.dsp.window.bring_to_top()) "
                 +   "end "
                 + "end "
                 + "end; "
                 + "local function busy() for _, l in ipairs(hl.get_layers()) do "
                 +   "if l.namespace == \"macmission\" and l.mapped and l.keyboard_interactivity ~= 0 then return true end end; return false end; "
                 + "if not busy() then go() return end; "
                 + "local n, tm = 0, nil; "
                 + "tm = hl.timer(function() n = n + 1; if not busy() or n >= 40 then tm:set_enabled(false); go() end end, { timeout = 5, type = \"repeat\" }) "
                 + "end";
            Hyprland.dispatch(lua);
        }
    }
    function gotoWorkspace(id) {
        mc.fadeExit = true;
        close();
        wsT.target = id;
        wsT.restart();
    }
    Timer {
        id: wsT; interval: 40
        property int target: 0
        onTriggered: if (target !== 0) Hyprland.dispatch("hl.dsp.focus({ workspace = \"" + target + "\" })")
    }
    // drop a window on a desktop of the strip (it stays where it is on screen: the view re-lays out without it)
    function moveToWorkspace(addr, id) {
        Hyprland.dispatch("hl.dsp.window.move({ workspace = \"" + id + "\", follow = false, window = \"address:0x" + addr + "\" })");
        rebuildT.restart();
    }
    // the first desktop number nobody uses
    function freeWorkspace() {
        var used = {}, ws = Hyprland.workspaces.values;
        for (var i = 0; i < ws.length; i++) used[ws[i].id] = true;
        for (var id = 1; id < 1000; id++) if (!used[id]) return id;
        return 1000;
    }

    // ── what is on screen: monitors + windows (Hyprland's IPC answers, no process spawned) ──
    property string snapKey: ""
    function snapshot() {
        var ms = Hyprland.monitors.values, ts = Hyprland.toplevels.values;
        var mons = {}, byId = {}, i, o;
        for (i = 0; i < ms.length; i++) {
            o = ms[i].lastIpcObject;
            if (!o || o.name === undefined) continue;
            var sc = o.scale || 1, w = o.width / sc, h = o.height / sc;
            if (o.transform % 2 === 1) { var t = w; w = h; h = t; }
            var live = ms[i].activeWorkspace, ws = live && live.id > 0 ? live.id : (o.activeWorkspace ? o.activeWorkspace.id : 0);
            var foc = Hyprland.focusedMonitor ? Hyprland.focusedMonitor.name === o.name : !!o.focused;
            mons[o.name] = { name: o.name, x: o.x, y: o.y, w: w, h: h, ws: ws, focused: foc };
            byId[o.id] = o.name;
            if (foc) mc.focusMon = o.name;
        }
        var all = [], focusedCls = "", focusedMon = "";
        for (i = 0; i < ts.length; i++) {
            o = ts[i].lastIpcObject;
            if (!o || o.address === undefined || !o.at || !o.size) continue;
            if (o.mapped === false || o.hidden === true) continue;
            // a closed window can linger in Quickshell's list (seen after a config reload): no Wayland handle = no window
            if (!ts[i].wayland) continue;
            var rec = {
                addr: String(o.address).replace(/^0x/, ""),
                cls: String(o["class"] || o.initialClass || ""),
                title: String(o.title || ""),
                x: o.at[0], y: o.at[1], w: o.size[0], h: o.size[1],
                // Hyprland 0.57 leaves `id` out of special workspaces (minimized windows): those count as negative
                ws: !o.workspace ? 0 : (o.workspace.id !== undefined ? o.workspace.id : (String(o.workspace.name || "").indexOf("special") === 0 ? -99 : 0)),
                wsName: o.workspace ? String(o.workspace.name || "") : "",
                fh: o.focusHistoryID === undefined ? 99 : o.focusHistoryID,
                mon: byId[o.monitor] || ""
            };
            if (rec.w < 2 || rec.h < 2) continue;
            if (rec.fh === 0 && rec.ws > 0) { focusedCls = rec.cls; focusedMon = rec.mon; }
            all.push(rec);
        }
        if (mc.mode === "app") {
            if (focusedCls === "") mc.mode = "all";          // nothing focused: plain Mission Control
            else { mc.appClass = focusedCls; if (focusedMon !== "") mc.focusMon = focusedMon; }
        }
        // desktops per monitor (named workspaces too; specials such as the minimized one are not desktops)
        var wsByMon = {}, wv = Hyprland.workspaces.values;
        for (i = 0; i < wv.length; i++) {
            var wo = wv[i].lastIpcObject || {}, mname = wo.monitor !== undefined ? String(wo.monitor) : (wv[i].monitor ? wv[i].monitor.name : "");
            if (wv[i].id <= 0 || !mons[mname]) continue;
            (wsByMon[mname] = wsByMon[mname] || []).push({ id: wv[i].id, name: String(wv[i].name || wv[i].id) });
        }
        var out = {};
        for (var mn in mons) {
            var m = mons[mn], wins = [], minis = [], wss = wsByMon[mn] || [], seen = {};
            for (i = 0; i < wss.length; i++) seen[wss[i].id] = true;
            if (m.ws > 0 && !seen[m.ws]) wss.push({ id: m.ws, name: String(m.ws) });
            wss.sort(function (a, b) { return a.id - b.id; });
            for (i = 0; i < wss.length; i++) wss[i].wins = [];
            for (i = 0; i < all.length; i++) {
                var c = all[i];
                if (c.ws === m.ws && c.mon === mn && (mc.mode === "all" || c.cls === mc.appClass)) wins.push(c);
                for (var k = 0; k < wss.length; k++) if (wss[k].id === c.ws) wss[k].wins.push(c);
                // App Exposé: the app's minimized windows, on the monitor it is used on
                if (mc.mode === "app" && mn === mc.focusMon && c.ws < 0 && c.wsName === "special:minimized" && c.cls === mc.appClass) minis.push(c);
            }
            // the topmost window last, so it is drawn on top (focus history: 0 = focused)
            wins.sort(function (a, b) { return b.fh - a.fh; });
            for (i = 0; i < wss.length; i++) wss[i].wins.sort(function (a, b) { return b.fh - a.fh; });
            // the desktops on both sides (Mission Control only, while open): laid out off screen, ready to be swiped in
            var ai = -1;
            for (i = 0; i < wss.length; i++) if (wss[i].id === m.ws) ai = i;
            var prev = (mc.open && mc.mode === "all" && ai > 0) ? wss[ai - 1] : null;
            var next = (mc.open && mc.mode === "all" && ai >= 0 && ai < wss.length - 1) ? wss[ai + 1] : null;
            out[mn] = { mon: m, wins: wins, minis: minis, wss: wss, active: m.ws, activeIdx: ai,
                        prevWins: prev ? prev.wins : [], nextWins: next ? next.wins : [] };
        }
        // nothing changed since the last snapshot (the usual case for the refresh 90 ms into the opening): leave the tiles alone
        var key = JSON.stringify(out);
        if (key === snapKey && mc.data !== null) return true;
        snapKey = key;
        mc.data = out;
        mc.gen++;
        return true;
    }

    // ── natural layout (Mission Control): separate overlapping windows, then fit the group ──
    // separate(): items [{ addr, x, y, w, h }] in screen coordinates, `margin` = the space kept between two windows (same units).
    // Returns a copy with no two rectangles closer than `margin`. Two ways of pushing a pair apart:
    //   bias = 0: along the line between their centres ("radial", spreads a pile out in every direction);
    //   bias > 0: along one axis only, x when the x overlap is under bias times the y overlap.
    // Windows at the very same place (centred floating windows of the same size are common) are split along a fixed spiral of
    // angles, so the result is the same every time.
    function separate(items, margin, bias) {
        var r = [], i, j;
        for (i = 0; i < items.length; i++) r.push({ addr: items[i].addr, x: items[i].x, y: items[i].y, w: items[i].w, h: items[i].h });
        for (var iter = 0; iter < 800; iter++) {
            var moved = false;
            for (i = 0; i < r.length; i++) {
                for (j = i + 1; j < r.length; j++) {
                    var a = r[i], b = r[j];
                    var dx = (b.x + b.w / 2) - (a.x + a.w / 2), dy = (b.y + b.h / 2) - (a.y + a.h / 2);
                    var ox = (a.w + b.w) / 2 + margin - Math.abs(dx), oy = (a.h + b.h) / 2 + margin - Math.abs(dy);
                    if (ox <= 0.5 || oy <= 0.5) continue;                     // apart already
                    if (Math.abs(dx) < 1 && Math.abs(dy) < 1) {               // same centre: a direction from the pair's index
                        var ang = (i * 7 + j * 3) * 2.399963;
                        dx = Math.cos(ang); dy = Math.sin(ang);
                    }
                    if (bias <= 0) {
                        var len = Math.sqrt(dx * dx + dy * dy), ux = Math.abs(dx / len), uy = Math.abs(dy / len);
                        // the distance along the centre line that clears one of the two axes
                        var t = Math.min(ux > 0.001 ? ox / ux : 1e9, uy > 0.001 ? oy / uy : 1e9) / 2 + 0.5;
                        a.x -= dx / len * t; a.y -= dy / len * t;
                        b.x += dx / len * t; b.y += dy / len * t;
                    } else if (ox <= oy * bias) {
                        var sx = (dx >= 0 ? 1 : -1) * (ox / 2 + 0.5);
                        a.x -= sx; b.x += sx;
                    } else {
                        var sy = (dy >= 0 ? 1 : -1) * (oy / 2 + 0.5);
                        a.y -= sy; b.y += sy;
                    }
                    moved = true;
                }
            }
            if (!moved) break;
        }
        return r;
    }
    function scaleFor(rects, area, maxS) {
        var x0 = 1e9, y0 = 1e9, x1 = -1e9, y1 = -1e9;
        for (var i = 0; i < rects.length; i++) {
            x0 = Math.min(x0, rects[i].x); y0 = Math.min(y0, rects[i].y);
            x1 = Math.max(x1, rects[i].x + rects[i].w); y1 = Math.max(y1, rects[i].y + rects[i].h);
        }
        return Math.min(maxS, area.w / Math.max(1, x1 - x0), area.h / Math.max(1, y1 - y0));
    }
    // fit(): one scale for the whole group (never larger than maxS), centred in area. Returns addr -> { x, y, w, h }.
    function fit(rects, area, maxS) {
        var res = {};
        if (rects.length === 0 || area.w <= 0 || area.h <= 0) return res;
        var x0 = 1e9, y0 = 1e9, x1 = -1e9, y1 = -1e9, i;
        for (i = 0; i < rects.length; i++) {
            x0 = Math.min(x0, rects[i].x); y0 = Math.min(y0, rects[i].y);
            x1 = Math.max(x1, rects[i].x + rects[i].w); y1 = Math.max(y1, rects[i].y + rects[i].h);
        }
        var s = Math.min(maxS, area.w / Math.max(1, x1 - x0), area.h / Math.max(1, y1 - y0));
        var ox = area.x + (area.w - (x1 - x0) * s) / 2, oy = area.y + (area.h - (y1 - y0) * s) / 2;
        for (i = 0; i < rects.length; i++) {
            var q = rects[i];
            res[q.addr] = { x: ox + (q.x - x0) * s, y: oy + (q.y - y0) * s, w: q.w * s, h: q.h * s };
        }
        return res;
    }
    // Each way of pushing is tried and the one that leaves the windows LARGEST on screen wins (radial first: on a tie it looks the
    // most like where the windows really are). The space between windows must be `gap` pixels on screen, after the group is
    // shrunk, so each try separates again with the margin its scale needs (up to three passes).
    function natural(items, area, gap, maxS) {
        if (items.length === 0) return { s: 1, rects: [] };
        var biases = [0, 1.15, 0.6, 2.5], best = null;
        for (var k = 0; k < biases.length; k++) {
            var margin = gap, rects = items, s = maxS;
            for (var pass = 0; pass < 3; pass++) {
                rects = separate(items, margin, biases[k]);
                s = scaleFor(rects, area, maxS);
                var need = gap / Math.max(0.05, s);
                if (need <= margin * 1.1) break;
                margin = need;
            }
            if (best === null || s > best.s * 1.04) best = { s: s, rects: rects };
        }
        return best;
    }

    // ── grid layout (App Exposé's row of minimized windows): one scale, rows by vertical centre, order by horizontal centre ──
    // items: [{ addr, x, y, w, h }] (any coordinates), area: { x, y, w, h }. Returns addr -> { x, y, w, h } inside area.
    // unaligned = true: the rows are not a grid. Inside its row each window keeps some of its real vertical place, the spare width
    // of a row is shared out by where the windows really are (left ones lean left), and the rows spread the same way.
    function layout(items, area, gap, maxS, unaligned) {
        var n = items.length, res = {};
        if (n === 0 || area.w <= 0 || area.h <= 0) return res;
        var byY = items.slice().sort(function (a, b) { return (a.y + a.h / 2) - (b.y + b.h / 2); });
        var best = null;
        for (var r = 1; r <= n; r++) {
            var rows = [], base = Math.floor(n / r), extra = n % r, at = 0;
            for (var i = 0; i < r; i++) {
                var cnt = base + (i < extra ? 1 : 0);
                var row = byY.slice(at, at + cnt).sort(function (a, b) { return (a.x + a.w / 2) - (b.x + b.w / 2); });
                at += cnt;
                rows.push(row);
            }
            var s = maxS, sumH = 0;
            for (i = 0; i < rows.length; i++) {
                var sw = 0, mh = 0;
                for (var j = 0; j < rows[i].length; j++) { sw += rows[i][j].w; mh = Math.max(mh, rows[i][j].h); }
                s = Math.min(s, (area.w - gap * (rows[i].length - 1)) / sw);
                sumH += mh;
            }
            s = Math.min(s, (area.h - gap * (r - 1)) / sumH);
            if (best === null || s > best.s + 0.001) best = { s: s, rows: rows };
            if (s * sumH < area.h * 0.35 && best.s > s) break;      // more rows only make everything smaller from here on
        }
        var S = Math.max(0.02, best.s), total = 0, hs = [];
        for (i = 0; i < best.rows.length; i++) {
            var hmax = 0;
            for (j = 0; j < best.rows[i].length; j++) hmax = Math.max(hmax, best.rows[i][j].h * S);
            hs.push(hmax); total += hmax;
        }
        total += gap * (best.rows.length - 1);
        // where a value sits between the smallest and the largest of its group (0.5 when they are all the same)
        function frac(v, lo, hi) { return hi - lo < 1 ? 0.5 : (v - lo) / (hi - lo); }
        var cys = [], cyLo = 1e9, cyHi = -1e9;
        for (i = 0; i < best.rows.length; i++) {
            var sum = 0;
            for (j = 0; j < best.rows[i].length; j++) sum += best.rows[i][j].y + best.rows[i][j].h / 2;
            cys.push(sum / best.rows[i].length); cyLo = Math.min(cyLo, cys[i]); cyHi = Math.max(cyHi, cys[i]);
        }
        var spareH = Math.max(0, area.h - total), lean = unaligned ? 0.6 : 0;
        var y = area.y + spareH / 2;
        for (i = 0; i < best.rows.length; i++) {
            var row = best.rows[i], rw = gap * (row.length - 1), yLo = 1e9, yHi = -1e9, cxLo = 1e9, cxHi = -1e9;
            for (j = 0; j < row.length; j++) {
                rw += row[j].w * S;
                yLo = Math.min(yLo, row[j].y + row[j].h / 2); yHi = Math.max(yHi, row[j].y + row[j].h / 2);
                cxLo = Math.min(cxLo, row[j].x + row[j].w / 2); cxHi = Math.max(cxHi, row[j].x + row[j].w / 2);
            }
            var spareW = Math.max(0, area.w - rw);
            // rows spread apart by their real height on screen (always in order, so they never overlap)
            var rowY = y + spareH * lean * (frac(cys[i], cyLo, cyHi) - 0.5);
            var x = area.x + spareW / 2;
            for (j = 0; j < row.length; j++) {
                var it = row[j];
                // left-to-right order is kept, so a window only ever moves away from its left neighbour
                var dx = spareW * lean * (frac(it.x + it.w / 2, cxLo, cxHi) - 0.5);
                var fy = unaligned ? frac(it.y + it.h / 2, yLo, yHi) : 0.5;
                res[it.addr] = { x: x + dx, y: rowY + (hs[i] - it.h * S) * fy, w: it.w * S, h: it.h * S };
                x += it.w * S + gap;
            }
            y += hs[i] + gap;
        }
        return res;
    }

    // ── app icons / names ──
    function entryFor(cls) {
        if (!cls) return null;
        try { return DesktopEntries.heuristicLookup ? DesktopEntries.heuristicLookup(cls) : null; } catch (e) { return null; }
    }
    function iconFor(cls) {
        var e = entryFor(cls), p = "";
        if (e && e.icon) p = String(e.icon).indexOf("/") === 0 ? "file://" + e.icon : Quickshell.iconPath(e.icon, true);
        if (!p) p = Quickshell.iconPath(cls, true) || Quickshell.iconPath(String(cls).toLowerCase(), true);
        return p || Quickshell.iconPath("application-x-executable", true) || "";
    }
    function appName(cls) { var e = entryFor(cls); return e && e.name ? e.name : cls; }
    function wsLabel(w, index) {
        // numbered desktops are "Desktop 1, 2, …" in order, like macOS; a named workspace keeps its name
        return /^-?\d+$/.test(w.name) ? I18n.tr("Desktop") + " " + (index + 1) : w.name;
    }
    function wallFor(screenName) {
        if (!bar || !bar.wallpaperFor) return "";
        var p = bar.wallpaperFor(screenName);
        return p && bar.fileUrl ? bar.fileUrl(p) : "";
    }
    readonly property string uiFont: bar && bar.fontFamily ? bar.fontFamily : "Open Runde"

    // ── open it ──
    IpcHandler {
        target: "missioncontrol"
        function toggle(): void { mc.toggle("all"); }
        function app(): void { if (mc.open && mc.mode === "app") mc.close(); else mc.show("app"); }
        function open(): void { mc.show("all"); }
        function close(): void { mc.close(); }
    }
    // global shortcuts (hl.dsp.global("macshell:missionControl")): no process is spawned, so the gesture opens it at once
    GlobalShortcut { appid: "macshell"; name: "missionControl"; description: "Mission Control"; onPressed: mc.toggle("all") }
    GlobalShortcut { appid: "macshell"; name: "appExpose"; description: "App Exposé (or leave Mission Control)"; onPressed: mc.downGesture() }

    // ═════════ one layer per monitor ═════════
    Variants {
        model: Quickshell.screens

        PanelWindow {
            id: win
            required property var modelData
            screen: modelData
            readonly property string monName: modelData.name
            readonly property var d: { mc.gen; return mc.data[monName] || null; }
            readonly property var mon: d ? d.mon : null

            // mapped all the time (empty and click-through while closed), so opening costs no new surface; not in gaming mode
            visible: !mc.gaming || mc.shown
            mask: Region { item: inputArea }
            Item { id: inputArea; width: mc.open ? win.width : 0; height: mc.open ? win.height : 0 }
            anchors { left: true; right: true; top: true; bottom: true }
            color: "transparent"
            exclusionMode: ExclusionMode.Ignore
            WlrLayershell.namespace: "macmission"
            WlrLayershell.layer: WlrLayer.Overlay
            WlrLayershell.keyboardFocus: (mc.open && mc.focusMon === monName) ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

            // ── the windows, kept in a ListModel so a capture is never recreated when the list changes ──
            ListModel { id: wm }
            property var list: []          // same rows as plain objects (for the layout)
            property int listTick: 0
            function sync() {
                function tag(arr, desk, mini) { return arr.map(function (m) { var c = {}; for (var k in m) c[k] = m[k]; c.desk = desk; c.minimized = mini; return c; }); }
                var src = d ? tag(d.wins, 0, false).concat(tag(d.minis, 0, true), tag(d.prevWins || [], -1, false), tag(d.nextWins || [], 1, false)) : [];
                var keep = {}, i;
                for (i = 0; i < src.length; i++) keep[src[i].addr] = src[i];
                for (i = wm.count - 1; i >= 0; i--) if (!keep[wm.get(i).addr]) wm.remove(i);
                var have = {};
                for (i = 0; i < wm.count; i++) have[wm.get(i).addr] = i;
                for (i = 0; i < src.length; i++) {
                    var s = src[i], row = {
                        addr: s.addr, cls: s.cls, title: s.title, minimized: !!s.minimized, zi: i, desk: s.desk,
                        sx: s.x - mon.x, sy: s.y - mon.y, sw: s.w, sh: s.h
                    };
                    if (have[s.addr] === undefined) wm.append(row);
                    else for (var k in row) wm.setProperty(have[s.addr], k, row[k]);
                }
                list = src;
                listTick++;
                if (sel !== "" && !keep[sel]) sel = "";
            }
            Connections { target: mc; function onGenChanged() { win.sync(); } }
            // ── desktops side by side: the current one at 0, the previous one at -width, the next one at +width, all moved by swipeX ──
            Spring { id: swp; target: 0; response: 0.34; damping: 1.0; epsilon: 0.3 }
            readonly property real swipeX: swp.value
            function springTo(v) { if (swp.target === v) swp.target = v + 0.5; swp.target = v; }   // (re)start it even if the target is the same
            function hasDesk(dir) { return d !== null && d.activeIdx >= 0 && d.activeIdx + dir >= 0 && (d.activeIdx + dir < d.wss.length || (dir > 0 && nextIsNew)); }
            // on the last desktop the right side is a desktop that does not exist yet, but only ONE spare: from an empty last desktop
            // a swipe only gives a little, like at the first one
            readonly property bool nextIsNew: d !== null && d.activeIdx >= 0 && d.activeIdx === d.wss.length - 1 && d.wins.length > 0
            property bool swiping: false
            property real swRaw: 0
            property real swVel: 0
            property real swT: 0
            property int pendingDir: 0
            // past the last desktop the content only gives a little (rubber band), like macOS
            function rubber(v) { var c = width * 0.12; return c * (1 - Math.exp(-v / (c * 2.5))); }
            Connections {
                target: mc
                function onSwipe(phase, dx) {
                    if (!mc.open || mc.mode !== "all" || mc.focusMon !== win.monName) return;
                    var now = Date.now(), k = win.width / mc.swipeDistance;
                    if (phase === "start") {
                        if (dx > 10) mc.swipeDistance = dx;                         // the user's own swipe distance, same feel as outside
                        win.swiping = true; win.swRaw = swp.value; win.swVel = 0; win.swT = now;   // grabbed mid-flight: from where it is
                        return;
                    }
                    if (!win.swiping) return;
                    if (phase === "update") {
                        win.swRaw += dx * k;
                        var dt = Math.max(4, now - win.swT) / 1000;
                        win.swVel = win.swVel * 0.5 + (dx * k / dt) * 0.5;
                        win.swT = now;
                        var v = win.swRaw;
                        if (v < 0 && !win.hasDesk(1)) v = -win.rubber(-v);
                        if (v > 0 && !win.hasDesk(-1)) v = win.rubber(v);
                        v = Math.max(-win.width, Math.min(win.width, v));
                        swp.target = v; swp.snap();                   // 1:1 under the fingers
                    } else if (phase === "finish") {
                        win.swiping = false;
                        var off = swp.value, vel = (now - win.swT > 80) ? 0 : win.swVel, dir = 0;
                        // a quarter of the way, or a flick, lands on the neighbour (a flick back the other way cancels)
                        if ((off < -win.width * 0.25 || vel < -900) && vel < 400 && win.hasDesk(1)) dir = 1;
                        else if ((off > win.width * 0.25 || vel > 900) && vel > -400 && win.hasDesk(-1)) dir = -1;
                        swp.velocity = vel;
                        win.springTo(-dir * win.width);
                        if (dir !== 0) {
                            win.pendingDir = dir;
                            mc.gotoDesk(dir > 0 && win.nextIsNew ? mc.newDeskId() : win.d.wss[win.d.activeIdx + dir].id);
                        }
                    }
                }
            }
            Connections { target: mc; function onOpenChanged() { if (!mc.open) { win.swiping = false; win.springTo(0); } } }
            // the active desktop changed (the swipe above landed, Ctrl+arrows, a bind): what was one desktop over IS now the current
            // desktop, so the whole row is shifted by one width in the same instant sync() re-tags the tiles: nothing moves on screen,
            // and the spring carries on to 0 from there (a change nobody swiped slides in from that side)
            property int lastWs: 0
            onDChanged: {
                var ws = d ? d.active : 0;
                if (mc.open && mc.mode === "all" && lastWs !== 0 && ws !== 0 && ws !== lastWs && !swiping) {
                    var dir = ws > lastWs ? 1 : -1, v = swp.velocity;
                    swp.value = swp.value + dir * width;
                    swp.velocity = v;
                    springTo(0);
                }
                pendingDir = 0;
                lastWs = ws;
            }
            Component.onCompleted: sync()

            // ── geometry ──
            readonly property real sideM: Math.round(width * 0.045)
            readonly property real stripCollapsed: mc.mode === "all" ? 54 : 0
            readonly property real stripExpanded: mc.mode === "all" ? Math.round(height * 0.115) + 44 : 0
            readonly property bool stripOpen: mc.mode === "all" && (stripHover.hovered || mc.dragging)
            property real stripH: stripOpen ? stripExpanded : stripCollapsed
            Behavior on stripH { NumberAnimation { duration: 260; easing.type: Easing.OutCubic } }
            readonly property bool hasMinis: d !== null && d.minis.length > 0
            readonly property real minisH: hasMinis ? Math.round(height * 0.2) : 0
            readonly property var mainArea: ({ x: sideM, y: stripH + 30, w: width - 2 * sideM, h: height - stripH - 30 - 48 - minisH })
            // separated once per window list (the expensive part); opening the strip only re-fits the same group.
            // If pushing the windows apart from where they really are leaves them almost as large as compact rows would, that wins
            // (it looks like macOS); otherwise (many windows piled up) the rows, unaligned, so it still does not read as a grid.
            function arrange(desk) {
                var mains = [];
                for (var i = 0; i < list.length; i++) if (!list[i].minimized && list[i].desk === desk) mains.push({ addr: list[i].addr, x: list[i].x, y: list[i].y, w: list[i].w, h: list[i].h });
                var probe = { x: 0, y: 0, w: width - 2 * sideM, h: height - stripExpanded - 78 - minisH };
                // the same windows at the same places as last time (the warm snapshot taken while closed): reuse the result, so
                // the opening never waits for the separation (it can take a few ms with many windows)
                var key = mc.mode + "|" + Math.round(probe.w) + "x" + Math.round(probe.h);
                for (var q = 0; q < mains.length; q++) key += "|" + mains[q].addr + "," + mains[q].x + "," + mains[q].y + "," + mains[q].w + "," + mains[q].h;
                var memo = spreadMemo[desk] || (spreadMemo[desk] = { key: "", val: null });
                if (memo.key === key) return memo.val;
                var nat = mc.natural(mains, probe, 36, maxScale);
                var rows = mc.layout(mains, probe, 36, maxScale, true), rs = 0;
                for (var a in rows) { var m0 = null; for (var k = 0; k < mains.length; k++) if (mains[k].addr === a) m0 = mains[k]; if (m0) rs = Math.max(rs, rows[a].w / m0.w); }
                var val = { natural: nat.s >= rs * 0.85, rects: nat.rects, items: mains };
                memo.key = key; memo.val = val;          // plain bookkeeping: mutated without notifying
                return val;
            }
            property var spreadMemo: ({})
            readonly property var spread: { listTick; return arrange(0); }
            readonly property var spreadPrev: { listTick; return arrange(-1); }
            readonly property var spreadNext: { listTick; return arrange(1); }
            function place(sp) { return sp.natural ? mc.fit(sp.rects, mainArea, maxScale) : mc.layout(sp.items, mainArea, 36, maxScale, true); }
            // the neighbours' slots (same area, same rules as the current desktop, so a desktop that slides in is already in place)
            readonly property var sideSlots: {
                var r = place(spreadPrev), n = place(spreadNext);
                for (var a in n) r[a] = n[a];
                return r;
            }
            readonly property real maxScale: mc.mode === "app" ? 0.9 : 0.82
            readonly property var slots: {
                listTick;
                var minis = [];
                for (var i = 0; i < list.length; i++) if (list[i].minimized) minis.push(list[i]);
                var r = place(spread);
                if (minis.length > 0) {
                    var mr = mc.layout(minis.map(function (m, j) { return { addr: m.addr, x: j * 10000, y: 0, w: m.w, h: m.h }; }),
                                       { x: sideM, y: height - minisH - 24, w: width - 2 * sideM, h: minisH - 16 }, 28, 0.3);
                    for (var a in mr) r[a] = mr[a];
                }
                return r;
            }

            // ── keyboard ──
            property string sel: ""          // selected window (hover or arrows)
            function moveSel(dx, dy) {
                var cur = slots[sel], best = "", bestD = 1e9;
                if (!cur) { for (var a0 in slots) { sel = a0; return; } return; }
                var cx = cur.x + cur.w / 2, cy = cur.y + cur.h / 2;
                for (var a in slots) {
                    if (a === sel) continue;
                    var s = slots[a], vx = s.x + s.w / 2 - cx, vy = s.y + s.h / 2 - cy;
                    var along = vx * dx + vy * dy, across = Math.abs(vx * dy) + Math.abs(vy * dx);
                    if (along <= 1) continue;
                    var dist = along + across * 2;
                    if (dist < bestD) { bestD = dist; best = a; }
                }
                if (best !== "") sel = best;
            }
            function pickSel() {
                for (var i = 0; i < list.length; i++) if (list[i].addr === sel) { pickRow(list[i]); return; }
            }
            function pickRow(r) {
                mc.pick({ addr: r.addr, minimized: !!r.minimized, toWs: mon ? mon.ws : 0 });
            }

            Item {
                id: root
                anchors.fill: parent
                visible: mc.shown && win.d !== null
                focus: true
                Keys.onPressed: event => {
                    if (event.key === Qt.Key_Escape) { mc.close(); event.accepted = true; }
                    else if ((event.modifiers & Qt.ControlModifier) && (event.key === Qt.Key_Left || event.key === Qt.Key_Right)) {
                        if (mc.mode === "all") mc.switchDesktop(win.monName, event.key === Qt.Key_Left ? -1 : 1);
                        event.accepted = true;
                    }
                    else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter || event.key === Qt.Key_Space) { if (win.sel !== "") win.pickSel(); else mc.close(); event.accepted = true; }
                    else if (event.key === Qt.Key_Left) { win.moveSel(-1, 0); event.accepted = true; }
                    else if (event.key === Qt.Key_Right) { win.moveSel(1, 0); event.accepted = true; }
                    else if (event.key === Qt.Key_Up) { win.moveSel(0, -1); event.accepted = true; }
                    else if (event.key === Qt.Key_Down) { win.moveSel(0, 1); event.accepted = true; }
                }

                // ── backdrop: the wallpaper, dimmed (it fades in while the windows fly to their slots) ──
                Item {
                    anchors.fill: parent
                    opacity: mc.p
                    Rectangle { anchors.fill: parent; color: "#1c1c1e" }
                    // stays decoded between openings (half size, shared with the strip through Qt's image cache): decoding a 5K / 6K
                    // picture when Mission Control opens took longer than the whole opening animation
                    Image {
                        id: wallImg
                        anchors.fill: parent
                        source: mc.wallFor(win.monName)
                        fillMode: Image.PreserveAspectCrop
                        sourceSize.width: Math.round(win.width / 2); sourceSize.height: Math.round(win.height / 2)
                        asynchronous: true; cache: true; smooth: true
                    }
                    Rectangle { anchors.fill: parent; color: "black"; opacity: mc.mode === "app" ? 0.42 : 0.22 }
                }
                // a click on the empty background leaves
                MouseArea { anchors.fill: parent; onClicked: mc.close() }

                // ── App Exposé: the app's name on top ──
                Text {
                    visible: mc.mode === "app"
                    opacity: mc.p
                    anchors.horizontalCenter: parent.horizontalCenter
                    y: 26
                    text: mc.appName(mc.appClass)
                    color: "white"
                    font.family: mc.uiFont; font.pixelSize: 17; font.weight: Font.DemiBold
                    style: Text.Raised; styleColor: Qt.rgba(0, 0, 0, 0.35)
                }
                Rectangle {           // the line above the minimized windows
                    visible: win.hasMinis
                    opacity: mc.p * 0.35
                    x: win.sideM; width: win.width - 2 * win.sideM; height: 1
                    y: win.height - win.minisH - 34
                    color: "white"
                }

                // ── the windows ──
                Item {
                    id: tiles
                    width: parent.width; height: parent.height     // not anchors.fill: that would pin x
                    x: win.swipeX
                // the desktop that a swipe past the last one creates
                    Column {
                        visible: win.nextIsNew && mc.mode === "all"
                        // centred in the part already uncovered (ends centred on the new desktop when it has slid all the way in)
                        x: win.width - win.swipeX / 2 - width / 2
                        y: win.mainArea.y + (win.mainArea.h - height) / 2
                        spacing: 8
                        opacity: Math.min(1, Math.max(0, -win.swipeX / (win.width * 0.3)))
                        Text {
                            anchors.horizontalCenter: parent.horizontalCenter
                            text: "+"; color: "white"; font.pixelSize: 54; font.weight: Font.Light
                            style: Text.Raised; styleColor: Qt.rgba(0, 0, 0, 0.3)
                        }
                        Text {
                            anchors.horizontalCenter: parent.horizontalCenter
                            text: I18n.tr("New Desktop"); color: "white"
                            font.family: mc.uiFont; font.pixelSize: 17; font.weight: Font.DemiBold
                            style: Text.Raised; styleColor: Qt.rgba(0, 0, 0, 0.35)
                        }
                    }
                Repeater {
                    model: wm
                    delegate: Item {
                        id: tile
                        required property string addr
                        required property string cls
                        required property string title
                        required property bool minimized
                        required property int zi
                        required property int desk           // 0 = the current desktop, -1 / 1 = the one on the left / right
                        required property real sx
                        required property real sy
                        required property real sw
                        required property real sh

                        readonly property var slot: (desk === 0 ? win.slots[addr] : win.sideSlots[addr]) || { x: sx, y: sy, w: sw, h: sh }
                        Spring { id: kx; target: tile.slot.x; response: 0.35 }
                        Spring { id: ky; target: tile.slot.y; response: 0.35 }
                        Spring { id: kw; target: tile.slot.w; response: 0.35 }
                        Spring { id: kh; target: tile.slot.h; response: 0.35 }

                        // the motion: real place (p = 0) -> slot (p = 1). Minimized windows have no real place: they fade in at their slot.
                        // Leaving to another desktop: everything stays in its slot and fades.
                        readonly property bool fly: !minimized && !mc.fadeExit && desk === 0
                        readonly property real deskX: desk * win.width
                        readonly property real t: fly ? mc.p : 1
                        property bool held: false            // being dragged
                        property real hx: 0; property real hy: 0
                        readonly property real dragS: held ? Math.min(1, 180 / Math.max(kw.value, 1)) : 1
                        x: held ? hx - kw.value * dragS / 2 - win.swipeX : (desk === 0 ? sx + (kx.value - sx) * t : kx.value + deskX)
                        y: held ? hy - kh.value * dragS / 2 : sy + (ky.value - sy) * t
                        width: held ? kw.value * dragS : sw + (kw.value - sw) * t
                        height: held ? kh.value * dragS : sh + (kh.value - sh) * t
                        opacity: (fly ? 1 : mc.p) * (cap.hasContent === true || mc.p > 0.25 ? 1 : 0)
                        // the one being picked flies home on top of the others; the rest keep the real stacking order
                        z: held ? 1000 : (mc.pickAddr === addr ? 900 : 10 + zi)

                        readonly property bool hot: win.sel === addr && mc.open
                        readonly property real radius: Math.max(4, 10 * (0.6 + 0.4 * t))

                        // the texture of the rounded picture keeps ONE size (the window's real one) for the whole animation: an item
                        // layer follows the item's size, and a size that changes on every frame reallocated it on every frame
                        readonly property size texSize: Qt.size(Math.min(2048, Math.ceil(sw * win.devicePixelRatio)), Math.min(2048, Math.ceil(sh * win.devicePixelRatio)))
                        RectangularShadow {
                            anchors.fill: parent
                            visible: mc.p > 0.02 && !tile.held
                            radius: tile.radius; blur: 26; offset.y: 6
                            color: Qt.rgba(0, 0, 0, 0.38 * mc.p)
                        }
                        // live picture of the window, with rounded corners
                        // drawn at the window's real size and only SCALED into place: the texture is redrawn when the window has a new
                        // picture, not on every frame of the animation
                        Item {
                            id: face
                            width: tile.sw; height: tile.sh
                            transform: Scale { xScale: tile.width / Math.max(1, tile.sw); yScale: tile.height / Math.max(1, tile.sh) }
                            layer.enabled: true
                            layer.textureSize: tile.texSize
                            layer.smooth: true
                            layer.effect: MultiEffect {
                                maskEnabled: true
                                maskSource: faceMask
                                maskThresholdMin: 0.5; maskSpreadAtMin: 1.0
                            }
                            Rectangle {          // shown until the capture has a picture (or when captures are off)
                                anchors.fill: parent
                                color: Qt.rgba(0.17, 0.17, 0.19, 0.92)
                                visible: cap.hasContent !== true
                                Image {
                                    anchors.centerIn: parent
                                    width: Math.min(64, parent.width * 0.4, parent.height * 0.4); height: width
                                    source: tile.visible ? mc.iconFor(tile.cls) : ""
                                    sourceSize.width: 128; sourceSize.height: 128
                                    asynchronous: true; smooth: true; mipmap: true
                                }
                            }
                            SafeCapture {
                                id: cap
                                anchors.fill: parent
                                // kept while closed (its last frame is what the opening shows), streamed only while open
                                want: (!mc.gaming && !mc.hub.previewHold && !mc.hub.closingWins[tile.addr]) ? (mc.hub.tlTick, mc.hub.tlFor(tile.addr)) : null
                                // no 60 fps stream per window: one frame when the view opens, then 15 fps once everything has landed
                                wantLive: false
                            }
                            Timer {
                                interval: 66; repeat: true
                                running: mc.settled && tile.desk === 0 && !mc.hub.storm
                                onTriggered: cap.snap()
                            }
                            Connections { target: mc; function onOpenChanged() { if (mc.open && tile.desk === 0) cap.snap(); } }
                        }
                        Item {
                            id: faceMask
                            width: tile.sw; height: tile.sh
                            layer.enabled: true
                            layer.textureSize: Qt.size(Math.ceil(tile.texSize.width / 2), Math.ceil(tile.texSize.height / 2))
                            visible: false
                            // the corners look the same size at any scale; rounded to 2 px so the mask is only redrawn a few times
                            Rectangle { anchors.fill: parent; radius: 2 * Math.round(tile.radius * tile.sw / Math.max(1, tile.width) / 2); color: "black" }
                        }
                        // hover / keyboard selection: the macOS blue ring
                        Rectangle {
                            anchors.fill: parent
                            anchors.margins: -4
                            radius: tile.radius + 4
                            color: "transparent"
                            border.width: 3
                            border.color: "#3D8BFF"
                            opacity: tile.hot && !tile.held ? 1 : 0
                            Behavior on opacity { NumberAnimation { duration: 120 } }
                        }
                        // the window's title under it (hover / keyboard selection)
                        Rectangle {
                            id: titlePill
                            readonly property string label: tile.title !== "" ? tile.title : mc.appName(tile.cls)
                            visible: tile.hot && !tile.held
                            anchors.horizontalCenter: parent.horizontalCenter
                            y: parent.height + 18
                            width: Math.min(titleText.implicitWidth + 22, Math.max(parent.width + 60, 160))
                            height: titleText.implicitHeight + 8
                            radius: height / 2
                            color: Qt.rgba(0.12, 0.12, 0.13, 0.82)
                            border.width: 1; border.color: Qt.rgba(1, 1, 1, 0.10)
                            Text {
                                id: titleText
                                anchors.centerIn: parent
                                width: parent.width - 22
                                horizontalAlignment: Text.AlignHCenter
                                elide: Text.ElideRight
                                text: titlePill.label
                                color: "white"
                                font.family: mc.uiFont; font.pixelSize: 12; font.weight: Font.Medium
                            }
                        }

                        MouseArea {
                            anchors.fill: parent
                            enabled: mc.open && tile.desk === 0
                            hoverEnabled: true
                            property real px: 0; property real py: 0
                            property bool moved: false
                            onEntered: win.sel = tile.addr
                            onPositionChanged: mouse => {
                                win.sel = tile.addr;
                                if (!pressed || tile.minimized || mc.mode !== "all") return;
                                var g = mapToItem(root, mouse.x, mouse.y);
                                if (!moved && Math.abs(g.x - px) + Math.abs(g.y - py) < 8) return;
                                moved = true;
                                tile.held = true; mc.dragging = true;
                                tile.hx = g.x; tile.hy = g.y;
                            }
                            onPressed: mouse => { var g = mapToItem(root, mouse.x, mouse.y); px = g.x; py = g.y; moved = false; }
                            onReleased: mouse => {
                                if (!tile.held) return;
                                var g = mapToItem(root, mouse.x, mouse.y);
                                tile.held = false; mc.dragging = false;
                                var target = strip.dropAt(g.x, g.y);
                                if (target > 0 && mon && target !== mon.ws) mc.moveToWorkspace(tile.addr, target);
                            }
                            onClicked: { if (!moved) win.pickRow({ addr: tile.addr, minimized: tile.minimized }); }
                        }
                    }
                }

                }

                // ── the desktops strip (Mission Control only) ──
                Item {
                    id: strip
                    visible: mc.mode === "all"
                    x: 0; width: parent.width
                    height: win.stripH
                    y: -12 * (1 - mc.p)
                    opacity: mc.p
                    z: 1100

                    HoverHandler { id: stripHover }

                    readonly property var wss: win.d ? win.d.wss : []
                    readonly property real thumbH: Math.round(win.height * 0.115)
                    readonly property real thumbW: Math.round(thumbH * win.width / Math.max(win.height, 1))
                    readonly property real open01: Math.max(0, Math.min(1, (win.stripH - win.stripCollapsed) / Math.max(1, win.stripExpanded - win.stripCollapsed)))
                    readonly property real cellW: Math.max(110, thumbW * open01 + 110 * (1 - open01))
                    readonly property real gap: 22

                    // the desktop under a point (window drag and drop): its id, a new one for "+", 0 for none
                    function dropAt(px, py) {
                        if (py > height + 10) return 0;
                        for (var i = 0; i < cells.count; i++) {
                            var c = cells.itemAt(i);
                            if (!c) continue;
                            var q = c.mapFromItem(root, px, py);
                            if (q.x >= -8 && q.x <= c.width + 8 && q.y >= -8 && q.y <= c.height + 8) return c.wsId;
                        }
                        var pq = plus.mapFromItem(root, px, py);
                        if (pq.x >= -8 && pq.x <= plus.width + 8 && pq.y >= -8 && pq.y <= plus.height + 8) return mc.freeWorkspace();
                        return 0;
                    }

                    Row {
                        id: cellsRow
                        anchors.horizontalCenter: parent.horizontalCenter
                        y: 12
                        spacing: strip.gap
                        Repeater {
                            id: cells
                            model: strip.wss
                            delegate: Item {
                                id: cell
                                required property var modelData
                                required property int index
                                readonly property int wsId: modelData.id
                                readonly property bool current: win.mon && modelData.id === win.mon.ws
                                width: strip.cellW
                                height: win.stripH - 18

                                // the desktop's picture (wallpaper + its windows as small tiles), only while the strip is open
                                Rectangle {
                                    id: thumb
                                    visible: strip.open01 > 0.02
                                    opacity: strip.open01
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    width: strip.thumbW * strip.open01; height: strip.thumbH * strip.open01
                                    radius: 7
                                    color: "#2a2a2e"
                                    border.width: cell.current || cellHover.hovered ? 2 : 1
                                    border.color: cell.current ? "white" : (cellHover.hovered ? "#3D8BFF" : Qt.rgba(1, 1, 1, 0.25))
                                    clip: true
                                    readonly property real k: width / Math.max(1, win.width)
                                    Image {
                                        anchors.fill: parent; anchors.margins: 1
                                        source: wallImg.source
                                        fillMode: Image.PreserveAspectCrop
                                        sourceSize: wallImg.sourceSize
                                        asynchronous: true; smooth: true
                                    }
                                    Repeater {
                                        model: cell.modelData.wins
                                        delegate: Rectangle {
                                            required property var modelData
                                            x: (modelData.x - (win.mon ? win.mon.x : 0)) * thumb.k
                                            y: (modelData.y - (win.mon ? win.mon.y : 0)) * thumb.k
                                            width: Math.max(4, modelData.w * thumb.k); height: Math.max(4, modelData.h * thumb.k)
                                            radius: 2
                                            color: Qt.rgba(0.85, 0.85, 0.88, 0.85)
                                            border.width: 1; border.color: Qt.rgba(0, 0, 0, 0.25)
                                            Image {
                                                anchors.centerIn: parent
                                                width: Math.min(parent.width, parent.height) * 0.6; height: width
                                                source: mc.iconFor(parent.modelData.cls)
                                                sourceSize.width: 48; sourceSize.height: 48
                                                asynchronous: true; smooth: true
                                            }
                                        }
                                    }
                                }
                                Text {
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    y: strip.open01 > 0.02 ? thumb.height + 5 : 6
                                    text: mc.wsLabel(cell.modelData, cell.index)
                                    color: "white"
                                    opacity: cell.current ? 1 : 0.78
                                    font.family: mc.uiFont; font.pixelSize: 13
                                    font.weight: cell.current ? Font.DemiBold : Font.Normal
                                    style: Text.Raised; styleColor: Qt.rgba(0, 0, 0, 0.35)
                                }
                                HoverHandler { id: cellHover }
                                TapHandler { onTapped: mc.gotoWorkspace(cell.wsId) }
                            }
                        }
                    }
                    // "+": a new desktop
                    Rectangle {
                        id: plus
                        visible: strip.open01 > 0.02
                        opacity: strip.open01
                        anchors.right: parent.right; anchors.rightMargin: win.sideM
                        y: 12
                        width: Math.round(strip.thumbH * 0.62); height: strip.thumbH * strip.open01
                        radius: 9
                        color: plusHover.hovered ? Qt.rgba(1, 1, 1, 0.28) : Qt.rgba(1, 1, 1, 0.16)
                        border.width: 1; border.color: Qt.rgba(1, 1, 1, 0.22)
                        Text { anchors.centerIn: parent; text: "+"; color: "white"; font.pixelSize: 26; font.weight: Font.Light }
                        HoverHandler { id: plusHover }
                        TapHandler { onTapped: mc.gotoWorkspace(mc.freeWorkspace()) }
                    }
                }
            }
        }
    }
}
