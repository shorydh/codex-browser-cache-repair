'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const script = fs.readFileSync(path.join(__dirname, '..', 'Start-CodexBrowserDeployment.js'), 'utf8');
const fixtureHome = 'X:\\Synthetic Test Profile\\.codex';
const launcher = path.win32.join(fixtureHome, 'browser-deployment', 'Start-CodexBrowserDeployment.js');
const expectedCommand = '"X:\\Synthetic Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"' +
    ' -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "' +
    path.win32.join(path.win32.dirname(launcher), 'Invoke-InstalledCodexBrowserCache.ps1') +
    '" -CodexHome "' + fixtureHome + '"';

const results = [];
for (const exitCode of [0, 1, 2, 23]) {
    const calls = [];
    const sandbox = {
        ActiveXObject: function ActiveXObject(name) {
            if (name === 'Scripting.FileSystemObject') {
                return { GetParentFolderName: path.win32.dirname, BuildPath: path.win32.join };
            }
            assert.equal(name, 'WScript.Shell');
            return {
                ExpandEnvironmentStrings(value) {
                    assert.equal(value, '%SystemRoot%');
                    return 'X:\\Synthetic Windows';
                },
                Run(command, windowStyle, wait) {
                    calls.push([command, windowStyle, wait]);
                    return exitCode;
                }
            };
        },
        WScript: {
            ScriptFullName: launcher,
            Quit(result) { calls.push(result); }
        }
    };
    vm.runInNewContext(script, sandbox, { timeout: 1000 });
    assert.deepEqual(calls, [[expectedCommand, 0, true], exitCode]);
    results.push({ childExit: exitCode, forwardedExit: calls[1], hidden: true, waits: true });
}
process.stdout.write(JSON.stringify({ host: 'isolated WSH object substitute', node: process.version, results }));
