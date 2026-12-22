'use strict';
// A stand-in for the app's helper, only for trying the extension: it writes each message to try/chats.log.
const fs = require('node:fs');
const path = require('node:path');
const { extensionOrigin } = require('./setup.js');

const log = process.env.CHATS_LOG || path.join(__dirname, 'chats.log');
const write = (line) => fs.appendFileSync(log, `${line}\n`);

if (process.argv[2] !== extensionOrigin()) {
  write('refused: started by something else');
  process.exit(1);
}
write('connected');
let waiting = Buffer.alloc(0);
process.stdin.on('data', (bytes) => {
  waiting = Buffer.concat([waiting, bytes]);
  while (waiting.length >= 4) {
    const length = waiting.readUInt32LE(0); // Macs are little-endian
    if (length > 1024) {
      write('refused: message too long');
      process.exit(1);
    }
    if (waiting.length < 4 + length) return;
    write(waiting.toString('utf8', 4, 4 + length));
    waiting = waiting.subarray(4 + length);
  }
});
process.stdin.on('end', () => write('disconnected: every chat counts as closed'));
