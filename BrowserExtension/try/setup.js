'use strict';
// Registers the stand-in helper with one browser: node setup.js ardia   or   node setup.js brave
const crypto = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const NAME = 'com.sunnybagal.orbit.chats';
const FOLDERS = {
  ardia: 'com.ardia.browser/Chromium',
  brave: 'Google/Chrome', // Brave looks in Chrome's folder
};

// The browser makes the extension's ID from the public key in its manifest.
function extensionOrigin() {
  const { key } = JSON.parse(fs.readFileSync(path.join(__dirname, '../extension/manifest.json'), 'utf8'));
  const hash = crypto.createHash('sha256').update(Buffer.from(key, 'base64')).digest('hex').slice(0, 32);
  const id = hash.replace(/./g, (digit) => String.fromCharCode(97 + parseInt(digit, 16)));
  return `chrome-extension://${id}/`;
}

function register(browser, home = os.homedir()) {
  if (!Object.hasOwn(FOLDERS, browser)) throw new Error('Say which browser: ardia or brave');
  const folder = path.join(home, 'Library/Application Support', FOLDERS[browser], 'NativeMessagingHosts');
  const file = path.join(folder, `${NAME}.json`);
  const manifest = {
    name: NAME,
    description: 'Shows which AI chat sites are open',
    path: path.join(__dirname, 'host.sh'),
    type: 'stdio',
    allowed_origins: [extensionOrigin()],
  };
  fs.mkdirSync(folder, { recursive: true, mode: 0o700 });
  // "wx" never writes over a file that is already there, such as the app's own.
  fs.writeFileSync(file, `${JSON.stringify(manifest, null, 2)}\n`, { flag: 'wx' });
  return file;
}

module.exports = { NAME, extensionOrigin, register };

if (require.main === module) {
  try {
    const file = register(process.argv[2]);
    console.log(`Wrote ${file}\nTo undo it, delete that one file.`);
  } catch (error) {
    console.error(error.code === 'EEXIST' ? `Already there, not changed: ${error.path}` : error.message);
    process.exitCode = 1;
  }
}
