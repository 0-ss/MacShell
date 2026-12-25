const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "../MacShell/MacDock.qml"), "utf8");
const section = source.slice(source.indexOf('title: I18n.tr("Install dependencies")'));
const action = section.match(/onClicked:\s*\{([\s\S]*?)\n\s*\}/);
assert.ok(action, "dependency button action is present");

function runAction(options = {}) {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), "macshell home "));
    const data = options.customData ? path.join(home, "custom data") : path.join(home, ".local/share");
    const installer = options.override ? path.join(home, "custom installer") : path.join(data, "macshell/bin/macshell-install");
    const bin = path.join(home, "bin");
    fs.mkdirSync(bin, { recursive: true });
    fs.writeFileSync(path.join(bin, "kitty"), '#!/bin/sh\nif [ "$1" = "--title" ]; then shift 2; fi\n[ "$1" = "-e" ] || exit 99\nshift\nexec "$@"\n', { mode: 0o755 });
    if (!options.missing) {
        fs.mkdirSync(path.dirname(installer), { recursive: true });
        fs.writeFileSync(installer, `#!/bin/bash\nprintf "%s\\n" "$@" > "$HOME/installer-args"\nexit ${options.fail ? 7 : 0}\n`, { mode: 0o644 });
    }
    const env = { ...process.env, HOME: home, PATH: `${bin}:${process.env.PATH}` };
    if (options.customData) env.XDG_DATA_HOME = data;
    else delete env.XDG_DATA_HOME;
    if (options.override) env.MACSHELL_INSTALL_SH = installer;
    else delete env.MACSHELL_INSTALL_SH;
    let command;
    vm.runInNewContext(`(function () { ${action[1]} })()`, {
        Quickshell: { env: key => env[key] || "", execDetached: args => { command = args; } },
        root: { bar: { terminal: options.terminal || "kitty" } },
    });
    assert.ok(command, "button launches a terminal");
    const result = spawnSync(command[0], command.slice(1), { env, encoding: "utf8", input: "\n" });
    const args = fs.existsSync(path.join(home, "installer-args"))
        ? fs.readFileSync(path.join(home, "installer-args"), "utf8").trim()
        : "";
    fs.rmSync(home, { recursive: true, force: true });
    return { result, args };
}

for (const options of [{}, { customData: true }, { override: true }, { terminal: "kitty --title deps" }]) {
    test(`About dependencies launches the installed script ${JSON.stringify(options)}`, () => {
        const { result, args } = runAction(options);
        assert.equal(result.status, 0, result.stderr);
        assert.equal(args, "--deps-only");
    });
}

test("a missing installer reports a useful error in the terminal", () => {
    const { result, args } = runAction({ missing: true });
    assert.equal(args, "");
    assert.match(result.stdout + result.stderr, /installer.*(missing|not found)/i);
});

test("a failing installer reports its exit status in the terminal", () => {
    const { result, args } = runAction({ fail: true });
    assert.equal(args, "--deps-only");
    assert.match(result.stdout + result.stderr, /failed \(exit 7\)/);
});
