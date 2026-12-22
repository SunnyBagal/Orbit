'use strict';
// The stand-in helper, run for real over pipes, and its registration in a made-up home folder.
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const { extensionOrigin, register } = require('../try/setup.js');

const temporary = () => fs.mkdtempSync(path.join(os.tmpdir(), 'chats-'));
const frame = (text) => {
  const length = Buffer.alloc(4);
  length.writeUInt32LE(Buffer.byteLength(text));
  return Buffer.concat([length, Buffer.from(text)]);
};
function run(program, origin, input) {
  const log = path.join(temporary(), 'chats.log');
  const { status } = spawnSync(program, [origin], { input, env: { PATH: '/usr/bin:/bin', CHATS_LOG: log } });
  return { status, lines: fs.readFileSync(log, 'utf8').trim().split('\n') };
}

for (const [browser, place] of [['ardia', 'com.ardia.browser/Chromium'], ['brave', 'Google/Chrome']]) {
  test(`registers with ${browser} in one file, and never writes over one`, () => {
    const home = temporary();
    const file = register(browser, home);
    assert.equal(file, path.join(home, 'Library/Application Support', place, 'NativeMessagingHosts/com.sunnybagal.orbit.chats.json'));
    const manifest = JSON.parse(fs.readFileSync(file, 'utf8'));
    assert.deepEqual(manifest.allowed_origins, [extensionOrigin()]);
    assert.match(extensionOrigin(), /^chrome-extension:\/\/[a-p]{32}\/$/);
    assert.throws(() => register(browser, home), { code: 'EEXIST' });
    const { lines } = run(manifest.path, extensionOrigin(), Buffer.concat([frame('{"a":1}'), frame('{"b":2}')]));
    assert.deepEqual(lines, ['connected', '{"a":1}', '{"b":2}', 'disconnected: every chat counts as closed']);
  });
}

test('refuses another browser name, another caller and a long message', () => {
  assert.throws(() => register('safari', temporary()), /ardia or brave/);
  const host = path.join(__dirname, '../try/host.sh');
  assert.equal(run(host, 'chrome-extension://someone-else/', '').status, 1);
  const long = run(host, extensionOrigin(), frame('x'.repeat(1025)));
  assert.deepEqual([long.status, long.lines.at(-1)], [1, 'refused: message too long']);
});
