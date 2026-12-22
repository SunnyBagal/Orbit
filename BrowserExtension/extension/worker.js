'use strict';
// Tells the Mac app which AI chat sites are open. The README has the message format and the rules.
// Each site is asked for by its own address pattern, so no tab's address or title is ever read here.

const HOST = 'com.sunnybagal.orbit.chats'; // a new message format gets a new name
const SITES = {
  chatgpt: 'https://chatgpt.com/*',
  claude: 'https://claude.ai/*',
  gemini: 'https://gemini.google.com/*',
  grok: 'https://grok.com/*',
  higgsfield: 'https://higgsfield.ai/*',
};
const RETRY_SECONDS = 30;

let port = null;
let running = false;
let again = false;
const replaced = []; // [new tab ID, old tab ID], when the browser swaps a tab for another

const seconds = () => Math.floor(Date.now() / 1000);

function randomNumber() {
  const [a, b] = crypto.getRandomValues(new Uint32Array(2));
  return (a % 2 ** 21) * 2 ** 32 + b; // 53 bits, the most a JavaScript number holds exactly
}

function send(chat, state, time) {
  try {
    port?.postMessage({ site: chat.site, state, tab: chat.tab, time });
  } catch {
    port = null; // the helper has gone; the next connection sends every open chat again
  }
}

function connect() {
  const opened = chrome.runtime.connectNative(HOST);
  opened.onDisconnect.addListener(() => {
    void chrome.runtime.lastError; // reading it keeps an expected failure out of the browser's error list
    if (port === opened) port = null;
  });
  port = opened;
}

async function listChats(before) {
  const now = {};
  for (const [site, url] of Object.entries(SITES)) {
    for (const { id } of await chrome.tabs.query({ url })) {
      now[id] = before[id]?.site === site ? before[id] : { site, tab: randomNumber(), time: seconds() };
    }
  }
  return now;
}

async function update() {
  // Session storage is kept in memory and emptied when the browser quits.
  const { chats: before, tried } = await chrome.storage.session.get({ chats: {}, tried: 0 });
  for (const [added, removed] of replaced.splice(0)) {
    if (before[removed]) before[added] = before[removed];
    delete before[removed];
  }
  const now = await listChats(before);
  await chrome.storage.session.set({ chats: now });

  const isIn = (chats) => ([id, chat]) => chats[id]?.tab === chat.tab;
  const open = Object.entries(now);
  if (port) {
    for (const [, chat] of Object.entries(before).filter((entry) => !isIn(now)(entry))) send(chat, 'closed', seconds());
    for (const [, chat] of open.filter((entry) => !isIn(before)(entry))) send(chat, 'open', chat.time);
  } else if (open.length > 0 && Math.abs(seconds() - tried) >= RETRY_SECONDS) {
    await chrome.storage.session.set({ tried: seconds() });
    connect();
    for (const [, chat] of open) send(chat, 'open', chat.time);
  }
  if (port && open.length === 0) {
    port.disconnect(); // lets the browser stop the helper and this worker
    port = null;
  }
}

// One update at a time. Events that arrive during one cause exactly one more.
async function refresh() {
  again = true;
  if (running) return;
  running = true;
  try {
    while (again) {
      again = false;
      await update();
    }
  } catch {
    // The browser refused a call, for example while quitting. The next tab event tries again.
  } finally {
    running = false;
  }
}

chrome.runtime.onInstalled.addListener(refresh);
chrome.runtime.onStartup.addListener(refresh);
chrome.tabs.onCreated.addListener(refresh);
chrome.tabs.onRemoved.addListener(refresh);
chrome.tabs.onReplaced.addListener((added, removed) => {
  replaced.push([added, removed]);
  refresh();
});
chrome.tabs.onUpdated.addListener((id, change) => {
  if ('status' in change || 'url' in change) refresh(); // not for a new title, icon or sound
});
refresh();
