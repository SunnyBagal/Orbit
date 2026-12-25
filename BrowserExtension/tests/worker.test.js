'use strict';
// Runs the shipped worker.js, unchanged, against a made-up browser. No real browser is used.
const assert = require('node:assert/strict');
const { webcrypto } = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { afterEach, test } = require('node:test');
const vm = require('node:vm');

const folder = path.join(__dirname, '../extension');
const source = fs.readFileSync(path.join(folder, 'worker.js'), 'utf8');
const manifest = JSON.parse(fs.readFileSync(path.join(folder, 'manifest.json'), 'utf8'));
const settle = () => new Promise((done) => setImmediate(() => setImmediate(done)));

// Everything the worker touched that it isn't meant to. The worker catches errors, so throwing alone could go unseen.
const forbidden = [];
afterEach(() => assert.deepEqual(forbidden.splice(0), []));

function only(name, parts) {
  return new Proxy(parts, {
    get(target, key) {
      if (!(key in target)) {
        forbidden.push(`${name}.${String(key)}`);
        throw new Error(`touched ${name}.${String(key)}`);
      }
      return target[key];
    },
  });
}

class Browser {
  constructor() {
    this.addresses = new Map(); // tab ID -> address
    this.memory = {};
    this.ports = [];
    this.helperMissing = false;
    this.clock = 1_800_000_000_000;
  }

  tab(id) {
    const tab = { id };
    for (const key of ['url', 'pendingUrl', 'title', 'favIconUrl']) {
      Object.defineProperty(tab, key, { get() { forbidden.push(`tab.${key}`); return ''; } });
    }
    return tab;
  }

  // Starts the worker afresh, as the browser does after putting it to sleep.
  start() {
    const listeners = {};
    const event = (name) => ({ addListener: (run) => { listeners[name] = run; } });
    this.fire = async (name, ...values) => { listeners[name](...values); await settle(); };
    const browser = this;
    const chrome = only('chrome', {
      runtime: only('runtime', {
        onInstalled: event('installed'),
        onStartup: event('startup'),
        lastError: undefined,
        connectNative(host) {
          const port = {
            host, sent: [], open: true,
            postMessage(message) {
              if (!port.open) throw new Error('port is closed');
              port.sent.push(structuredClone(message));
            },
            disconnect() { port.open = false; },
            onDisconnect: { addListener: (run) => { port.drop = () => { port.open = false; run(port); }; } },
          };
          browser.ports.push(port);
          if (browser.helperMissing) setImmediate(() => port.drop());
          return only('port', port);
        },
      }),
      storage: only('storage', {
        session: only('session', {
          async get(defaults) { return structuredClone({ ...defaults, ...browser.memory }); },
          async set(values) { Object.assign(browser.memory, structuredClone(values)); },
        }),
      }),
      tabs: only('tabs', {
        onCreated: event('created'),
        onRemoved: event('removed'),
        onReplaced: event('replaced'),
        onUpdated: event('updated'),
        async query(filter) {
          assert.deepEqual(Object.keys(filter), ['url']);
          assert.ok(manifest.host_permissions.includes(filter.url), 'asked for a site it has no access to');
          const start = filter.url.slice(0, -1);
          const found = [...browser.addresses].filter(([, address]) => address.startsWith(start)).map(([id]) => browser.tab(id));
          browser.afterQuery?.(filter.url);
          if (browser.afterQuery) await settle();
          return found;
        },
      }),
    });
    const clock = class extends Date { static now() { return browser.clock; } };
    vm.runInNewContext(source, {
      chrome, crypto: webcrypto, Date: clock, fetch: () => forbidden.push('fetch'), setTimeout: () => forbidden.push('setTimeout'),
    });
    return settle();
  }

  async go(id, address) {
    this.addresses.set(id, address);
    await this.fire('updated', id, { status: 'loading' });
  }

  async close(id) {
    this.addresses.delete(id);
    await this.fire('removed', id, {});
  }

  get port() { return this.ports.at(-1); }
}

async function started(...addresses) {
  const browser = new Browser();
  addresses.forEach((address, index) => browser.addresses.set(index + 1, address));
  await browser.start();
  return browser;
}

test('a chat that opens and closes gives exactly the four agreed values', async () => {
  const browser = await started('https://example.com/');
  assert.equal(browser.ports.length, 0, 'no helper while no chat is open');
  await browser.go(1, 'https://chatgpt.com/c/secret-id?q=secret');
  const [open] = browser.port.sent;
  assert.deepEqual(Object.keys(open), ['site', 'state', 'tab', 'time']);
  assert.equal(open.site, 'chatgpt');
  assert.equal(open.state, 'open');
  assert.equal(open.time, 1_800_000_000);
  assert.ok(Number.isSafeInteger(open.tab) && open.tab !== 1);
  browser.clock += 60_000;
  await browser.close(1);
  assert.deepEqual(browser.port.sent.slice(1), [{ site: 'chatgpt', state: 'closed', tab: open.tab, time: 1_800_000_060 }]);
  assert.equal(browser.port.open, false, 'the helper is let go when the last chat closes');
  assert.equal(browser.port.host, 'com.sunnybagal.orbit.chats');
});

test('every allowed site is reported, and look-alike or other sites are not', async () => {
  const browser = await started(
    'https://chatgpt.com/', 'https://claude.ai/new', 'https://gemini.google.com/app', 'https://grok.com/', 'https://higgsfield.ai/',
    'https://mail.google.com/', 'https://chatgpt.com.example.com/', 'http://claude.ai/', 'https://x.com/i/grok',
  );
  assert.deepEqual(browser.port.sent.map((message) => message.site), ['chatgpt', 'claude', 'gemini', 'grok', 'higgsfield']);
  assert.equal(new Set(browser.port.sent.map((message) => message.tab)).size, 5);
});

test('moving inside a site says nothing, and changing site gives a new number', async () => {
  const browser = await started('https://claude.ai/chat/one');
  await browser.go(1, 'https://claude.ai/chat/two');
  assert.equal(browser.port.sent.length, 1);
  await browser.go(1, 'https://grok.com/');
  const [first, closed, second] = browser.port.sent;
  assert.deepEqual([closed.site, closed.state, closed.tab], ['claude', 'closed', first.tab]);
  assert.deepEqual([second.site, second.state], ['grok', 'open']);
  assert.notEqual(second.tab, first.tab);
});

test('leaving a chat for another site closes it', async () => {
  const browser = await started('https://claude.ai/', 'https://grok.com/');
  await browser.go(1, 'https://example.com/');
  assert.deepEqual(browser.port.sent.slice(2).map(({ site, state }) => [site, state]), [['claude', 'closed']]);
  assert.equal(browser.port.open, true);
});

test('a restarted worker sends every open chat again with its old number and time', async () => {
  const browser = await started('https://claude.ai/', 'https://grok.com/');
  const before = browser.port.sent;
  browser.clock += 3_600_000;
  await browser.start();
  assert.equal(browser.ports.length, 2);
  assert.deepEqual(browser.port.sent, before);
});

test('a missing helper is tried again only on a tab event, at most every 30 seconds', async () => {
  const browser = new Browser();
  browser.helperMissing = true;
  browser.addresses.set(1, 'https://claude.ai/');
  await browser.start();
  await browser.go(2, 'https://example.com/');
  await browser.go(2, 'https://example.org/');
  assert.equal(browser.ports.length, 1);
  browser.clock += 30_000;
  browser.helperMissing = false;
  await settle();
  assert.equal(browser.ports.length, 1, 'no timer of its own');
  await browser.go(2, 'https://example.com/');
  assert.equal(browser.ports.length, 2);
  assert.deepEqual(browser.port.sent.map(({ site, state }) => [site, state]), [['claude', 'open']]);
});

test('a helper that stops later is replaced, and gets the full list', async () => {
  const browser = await started('https://claude.ai/', 'https://grok.com/');
  browser.port.drop();
  browser.clock += 30_000;
  await browser.close(2);
  assert.equal(browser.ports.length, 2);
  assert.deepEqual(browser.port.sent.map(({ site, state }) => [site, state]), [['claude', 'open']]);
});

test('a port that closed without telling the worker yet does no harm', async () => {
  const browser = await started('https://claude.ai/');
  browser.port.open = false;
  await browser.go(2, 'https://grok.com/');
  browser.clock += 30_000;
  await browser.go(3, 'https://example.com/');
  assert.deepEqual(browser.port.sent.map((message) => message.site), ['claude', 'grok']);
});

test('a tab the browser swaps for another keeps its number', async () => {
  const browser = await started('https://claude.ai/');
  browser.addresses.delete(1);
  browser.addresses.set(9, 'https://claude.ai/');
  await browser.fire('replaced', 9, 1);
  assert.equal(browser.port.sent.length, 1);
  await browser.close(9);
  assert.equal(browser.port.sent[1].tab, browser.port.sent[0].tab);
});

test('events that arrive together give one message for each change', async () => {
  const browser = await started('https://claude.ai/');
  browser.addresses.set(2, 'https://grok.com/');
  browser.fire('created', {});
  browser.fire('updated', 2, { status: 'loading' });
  browser.fire('updated', 2, { url: 'https://grok.com/' });
  await settle();
  assert.deepEqual(browser.port.sent.map((message) => message.site), ['claude', 'grok']);
});

test('a chat that opens while a check is running is not lost', async () => {
  const browser = await started('https://claude.ai/');
  browser.afterQuery = (url) => {
    if (!url.includes('chatgpt') || browser.addresses.has(2)) return;
    browser.addresses.set(2, 'https://chatgpt.com/'); // too late for the check that has just asked
    browser.fire('updated', 2, { status: 'loading' });
  };
  await browser.fire('created', {});
  for (let turn = 0; turn < 20; turn += 1) await settle();
  assert.deepEqual(browser.port.sent.map((message) => message.site), ['claude', 'chatgpt']);
});

test('a new title, icon or sound does not start a check', async () => {
  const browser = await started();
  browser.addresses.set(1, 'https://claude.ai/'); // a check would find this
  for (const change of [{ title: 'secret' }, { favIconUrl: 'x' }, { audible: true }]) await browser.fire('updated', 1, change);
  assert.equal(browser.ports.length, 0);
});

test('the manifest asks for nothing beyond the agreed list', () => {
  assert.deepEqual(manifest.permissions, ['nativeMessaging', 'storage']);
  assert.deepEqual(manifest.host_permissions, [
    'https://chatgpt.com/*', 'https://claude.ai/*', 'https://gemini.google.com/*', 'https://grok.com/*', 'https://higgsfield.ai/*',
  ]);
  assert.equal(manifest.incognito, 'not_allowed');
  assert.deepEqual(Object.keys(manifest).sort(), [
    'background', 'description', 'host_permissions', 'incognito', 'key', 'manifest_version', 'minimum_chrome_version', 'name', 'permissions', 'version',
  ]);
});

test('the visible name is written in one place', () => {
  const shipped = fs.readdirSync(folder).sort();
  assert.deepEqual(shipped, ['manifest.json', 'worker.js']);
  const text = shipped.map((file) => fs.readFileSync(path.join(folder, file), 'utf8')).join('');
  assert.equal(text.match(/Soltro/g).length, 1);
});
