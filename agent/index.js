const http = require('http');
const { WebSocketServer } = require('ws');
const bonjour = require('bonjour')();
const os = require('os');
const path = require('path');
const fs = require('fs').promises;
const { execFile, exec } = require('child_process');

const PORT = 4242;
const IGNORED_APPS = new Set(['osascript']);
const OPEN_APPS_POLL_MS = 3000;
const ACTIVE_APP_POLL_MS = 700;

const C = {
  cyan: '\x1b[36m',
  green: '\x1b[32m',
  yellow: '\x1b[33m',
  red: '\x1b[31m',
  dim: '\x1b[2m',
  bold: '\x1b[1m',
  reset: '\x1b[0m',
};

function shortAddr(addr) {
  if (!addr) return '?';
  return addr.replace(/^::ffff:/, '');
}

function nowTime() {
  return new Date().toTimeString().slice(0, 8);
}

function logEvent(symbol, color, text) {
  console.log(`  ${color}${symbol}${C.reset} ${C.dim}${nowTime()}${C.reset}  ${text}`);
}

function runAppleScript(lines) {
  return new Promise((resolve, reject) => {
    const args = [];
    for (const line of lines) {
      args.push('-e', line);
    }
    execFile('osascript', args, (error, stdout, stderr) => {
      if (error) {
        reject(new Error(stderr?.trim() || error.message));
        return;
      }
      resolve(String(stdout).trim());
    });
  });
}

function shell(cmd) {
  return new Promise((resolve, reject) => {
    exec(cmd, (error, stdout, stderr) => {
      if (error) reject(new Error(stderr?.trim() || error.message));
      else resolve(stdout.trim());
    });
  });
}

/** Prefer macOS ComputerName — os.hostname() is often just "Mac". */
let macDisplayName = os.hostname() || 'Mac';

async function resolveMacDisplayName() {
  async function scutil(key) {
    try {
      const value = String(await shell(`scutil --get ${key}`)).trim();
      return value || null;
    } catch {
      return null;
    }
  }

  macDisplayName =
    (await scutil('ComputerName')) ||
    (await scutil('LocalHostName')) ||
    os.hostname() ||
    'Mac';
  return macDisplayName;
}

void resolveMacDisplayName();

function escapeAppleScriptString(value) {
  return String(value).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

/** Map AppleScript-ish modifier phrases → bridge tokens. */
function bridgeModsFromApple(usingMods = '') {
  const raw = String(usingMods || '').toLowerCase();
  const mods = [];
  if (raw.includes('command')) mods.push('cmd');
  if (raw.includes('option') || raw.includes('alternate')) mods.push('opt');
  if (raw.includes('shift')) mods.push('shift');
  if (raw.includes('control')) mods.push('ctrl');
  return mods;
}

/** HID key via DeckerMac bridge (CGEvent). Do NOT gate on AXIsProcessTrusted —
 * ad-hoc signed DeckerMac often reports false even when TCC already allows it. */
async function pressKeyCode(keyCode, mods = []) {
  const code = Number(keyCode);
  if (!Number.isFinite(code)) throw new Error(`bad keycode: ${keyCode}`);
  const args = ['key', String(Math.round(code)), ...mods.map(String)];
  await runPointer(args);
}

/** System media key via DeckerMac (play/rewind/fast). */
async function pressMedia(kind) {
  await runPointer(['media', String(kind)]);
}

function appleKeyLine(keyCode, mods) {
  if (!mods.length) return `key code ${keyCode}`;
  const mapped = mods
    .map((m) => ({ cmd: 'command down', opt: 'option down', shift: 'shift down', ctrl: 'control down' }[m]))
    .filter(Boolean);
  return `key code ${keyCode} using {${mapped.join(', ')}}`;
}

/** Classic path that used to work: System Events key code (needs Accessibility on osascript/node). */
async function pressFrontmostKeyAppleScript(keyCode, mods = []) {
  const keyLine = appleKeyLine(keyCode, mods);
  await runAppleScript([
    'tell application "System Events"',
    'tell (first application process whose frontmost is true)',
    keyLine,
    'end tell',
    'end tell',
  ]);
}

const VIDEO_BROWSERS = [
  { name: 'Google Chrome', dialect: 'chrome' },
  { name: 'Dia', dialect: 'dia' },
  { name: 'Arc', dialect: 'arc' },
  { name: 'Safari', dialect: 'safari' },
  { name: 'Brave Browser', dialect: 'chrome' },
  { name: 'Microsoft Edge', dialect: 'chrome' },
  { name: 'Chromium', dialect: 'chrome' },
];
const VIDEO_PLAYERS = ['IINA', 'VLC', 'QuickTime Player', 'mpv'];

function isVideoUrl(url) {
  const u = String(url || '').toLowerCase();
  if (!/^https?:\/\//.test(u)) return false;
  if (/youtube\.com|youtu\.be/.test(u)) return true;
  if (/netflix\.com\/(watch|title)/.test(u)) return true;
  if (/kinopoisk\.(ru|com)\/(film|series|watch)/.test(u)) return true;
  if (/twitch\.tv\/(videos\/|[^/]+\/?(\?|$))/.test(u)) return true;
  if (/vimeo\.com\/\d+/.test(u)) return true;
  if (/(disneyplus|primevideo)\.com/.test(u) && /watch|play|video/.test(u)) return true;
  if (/tv\.apple\.com/.test(u)) return true;
  if (/ivi\.(tv|ru)/.test(u)) return true;
  if (/(okko\.tv|more\.tv|wink\.ru|premier\.one|amediateka)/.test(u)) return true;
  if (/\/watch(\/|\?)/.test(u) && !/github\.com|gitlab\.com/.test(u)) return true;
  if (/rutube\.ru\/(video|play)/.test(u)) return true;
  if (/tiktok\.com\/@.+\/video/.test(u)) return true;
  if (/instagram\.com\/(reel|p|tv)\//.test(u)) return true;
  if (/(max\.com|hbomax\.com)\/(video|watch|show)/.test(u)) return true;
  if (/crunchyroll\.com\/watch/.test(u)) return true;
  return false;
}

function parseTabDump(app, raw) {
  const rows = [];
  for (const line of String(raw || '').split(/\r?\n/)) {
    if (!line.trim()) continue;
    const [windowIndex, tabIndex, active, windowIndexOnScreen, url, ...titleParts] = line.split('\t');
    const wi = Number(windowIndex);
    const ti = Number(tabIndex);
    if (!wi || !ti || !url) continue;
    rows.push({
      app,
      windowIndex: wi,
      tabIndex: ti,
      active: active === '1' || active === 'true',
      windowOrder: Number(windowIndexOnScreen) || wi,
      url,
      title: titleParts.join('\t').trim(),
    });
  }
  return rows;
}

function pickVideoTab(rows, frontmostApp) {
  const videos = rows.filter((r) => isVideoUrl(r.url));
  if (!videos.length) return null;
  const inFront = videos.find((r) => r.app === frontmostApp && r.active && r.windowOrder === 1);
  if (inFront) return { ...inFront, alreadyFront: true };
  const active = videos.find((r) => r.active);
  return { ...(active || videos[0]), alreadyFront: false };
}

async function listActiveTabOnly(app) {
  const safe = escapeAppleScriptString(app);
  const raw = await runAppleScript([
    `tell application "${safe}"`,
    'if (count of windows) is 0 then return ""',
    'set u to URL of active tab of front window as text',
    'set ttl to title of active tab of front window as text',
    'return "1" & tab & "1" & tab & "1" & tab & "1" & tab & u & tab & ttl',
    'end tell',
  ]);
  return parseTabDump(app, raw);
}

async function listChromeTabs(app) {
  const safe = escapeAppleScriptString(app);
  const raw = await runAppleScript([
    `tell application "${safe}"`,
    'set out to ""',
    'set wi to 0',
    'repeat with w in windows',
    'set wi to wi + 1',
    'set ti to 0',
    'set wix to index of w',
    'set activeTi to active tab index of w',
    'repeat with t in tabs of w',
    'set ti to ti + 1',
    'try',
    'set u to URL of t as text',
    'set ttl to title of t as text',
    'set act to "0"',
    'if ti is activeTi then set act to "1"',
    'set out to out & wi & tab & ti & tab & act & tab & wix & tab & u & tab & ttl & return',
    'end try',
    'end repeat',
    'end repeat',
    'return out',
    'end tell',
  ]);
  return parseTabDump(app, raw);
}

async function listSafariTabs() {
  const raw = await runAppleScript([
    'tell application "Safari"',
    'set out to ""',
    'set wi to 0',
    'repeat with w in windows',
    'set wi to wi + 1',
    'set ti to 0',
    'set wix to index of w',
    'repeat with t in tabs of w',
    'set ti to ti + 1',
    'try',
    'set u to URL of t as text',
    'set ttl to name of t as text',
    'set act to "0"',
    'if t is current tab of w then set act to "1"',
    'set out to out & wi & tab & ti & tab & act & tab & wix & tab & u & tab & ttl & return',
    'end try',
    'end repeat',
    'end repeat',
    'return out',
    'end tell',
  ]);
  return parseTabDump('Safari', raw);
}

async function listArcTabs() {
  const raw = await runAppleScript([
    'tell application "Arc"',
    'set out to ""',
    'set wi to 0',
    'repeat with w in windows',
    'set wi to wi + 1',
    'set ti to 0',
    'set wix to index of w',
    'repeat with t in tabs of w',
    'set ti to ti + 1',
    'try',
    'set u to URL of t as text',
    'set ttl to title of t as text',
    'set act to "0"',
    'try',
    'if t is active tab of w then set act to "1"',
    'end try',
    'set out to out & wi & tab & ti & tab & act & tab & wix & tab & u & tab & ttl & return',
    'end try',
    'end repeat',
    'end repeat',
    'return out',
    'end tell',
  ]);
  return parseTabDump('Arc', raw);
}

async function focusBrowserTab(tab) {
  const safe = escapeAppleScriptString(tab.app);
  if (tab.app === 'Dia') {
    await runAppleScript([
      'tell application "Dia" to activate',
    ]);
    return;
  }
  if (tab.app === 'Safari') {
    await runAppleScript([
      'tell application "Safari"',
      `set current tab of window ${tab.windowIndex} to tab ${tab.tabIndex} of window ${tab.windowIndex}`,
      `set index of window ${tab.windowIndex} to 1`,
      'activate',
      'end tell',
    ]);
    return;
  }
  await runAppleScript([
    `tell application "${safe}"`,
    `set index of window ${tab.windowIndex} to 1`,
    `set active tab index of window 1 to ${tab.tabIndex}`,
    'activate',
    'end tell',
  ]);
}

let videoCache = { at: 0, target: null };
let onVideoTarget = () => {};

function videoLabel(target) {
  if (!target) return '';
  const title = (target.title || '').replace(/\s+-\s+YouTube$/i, '').trim();
  if (title) return `${title} · ${target.app}`;
  return target.app;
}

async function findVideoTarget() {
  if (Date.now() - videoCache.at < 1200 && videoCache.target) return videoCache.target;
  const open = await getOpenApplications().catch(() => []);
  const openSet = new Set(open);
  const frontmost = await getFrontmostApplication().catch(() => '');

  const rows = [];
  for (const browser of VIDEO_BROWSERS) {
    if (!openSet.has(browser.name)) continue;
    try {
      if (browser.dialect === 'safari') rows.push(...(await listSafariTabs()));
      else if (browser.dialect === 'arc') rows.push(...(await listArcTabs()));
      else if (browser.dialect === 'dia') rows.push(...(await listActiveTabOnly(browser.name)));
      else rows.push(...(await listChromeTabs(browser.name)));
    } catch {
      try {
        rows.push(...(await listActiveTabOnly(browser.name)));
      } catch {
        // app has no AppleScript dictionary
      }
    }
  }

  const tab = pickVideoTab(rows, frontmost);
  if (tab) {
    videoCache = { at: Date.now(), target: tab };
    return tab;
  }

  const player = VIDEO_PLAYERS.find((name) => openSet.has(name));
  if (player) {
    const target = {
      app: player,
      title: player,
      url: '',
      alreadyFront: frontmost === player,
      player: true,
    };
    videoCache = { at: Date.now(), target };
    return target;
  }

  videoCache = { at: Date.now(), target: null };
  return null;
}

async function ensureVideoFocused() {
  const target = await findVideoTarget();
  if (!target) return null;
  if (target.alreadyFront) return target;
  if (target.player) {
    await runAppleScript([
      `tell application "${escapeAppleScriptString(target.app)}" to activate`,
    ]);
  } else {
    await focusBrowserTab(target);
  }
  target.alreadyFront = true;
  await new Promise((r) => setTimeout(r, 40));
  return target;
}

function sendActiveVideo(ws, target) {
  if (ws.readyState !== ws.OPEN) return;
  ws.send(JSON.stringify({
    type: 'active_video',
    app: target?.app || null,
    title: target?.title || null,
    url: target?.url || null,
    label: target ? videoLabel(target) : null,
  }));
}

async function videoKey(keyCode) {
  // Browser players (YouTube etc.) ignore NX media keys. HID "success" does not
  // mean the video moved. Find the tab that actually has a video, focus it if
  // needed, then send Space / arrows into that app.
  const target = await ensureVideoFocused();
  if (target) {
    logEvent('…', C.cyan, `video → ${videoLabel(target)}`);
    onVideoTarget(target);
  } else {
    logEvent('…', C.yellow, 'video → no tab matched, key to frontmost');
    onVideoTarget(null);
  }
  await pressKeyCode(keyCode);
}

async function pressShortcut(appName, keyCode, mods = []) {
  const safeName = escapeAppleScriptString(appName);
  await runAppleScript([`tell application "${safeName}" to activate`, 'delay 0.08']);
  await pressFrontmostKey(keyCode, mods);
}

async function pressChromeShortcut(keyCode, mods = []) {
  await runAppleScript([
    'tell application "Google Chrome" to activate',
    'delay 0.1',
  ]);
  await pressFrontmostKey(keyCode, mods);
}

/** Send a key to the frontmost app. Prefer AppleScript first (original working path),
 * then DeckerMac bridge. Never block solely on DeckerMac AXIsProcessTrusted. */
async function pressFrontmostKey(keyCode, usingMods = '') {
  const mods = Array.isArray(usingMods)
    ? usingMods
    : bridgeModsFromApple(usingMods);

  let appleErr;
  try {
    await pressFrontmostKeyAppleScript(keyCode, mods);
    return;
  } catch (error) {
    appleErr = error;
  }

  try {
    await pressKeyCode(keyCode, mods);
    return;
  } catch (bridgeErr) {
    const a = String(appleErr?.message || appleErr);
    const b = String(bridgeErr.message || bridgeErr);
    if (/1002|not allowed to send keystrokes|accessibility/i.test(`${a}\n${b}`)) {
      throw new Error(
        `Keystrokes blocked. Enable Accessibility for both: (1) Decker  (2) node / osascript. Apple: ${a} | Bridge: ${b}`
      );
    }
    throw new Error(`Key failed. Apple: ${a} | Bridge: ${b}`);
  }
}

async function logAccessibilityStatus() {
  // Functional probe — don't trust DeckerMac AXIsProcessTrusted alone (adhoc false negatives).
  try {
    await pressFrontmostKeyAppleScript(63);
    logEvent('✓', C.green, 'Accessibility: AppleScript keystrokes OK');
    return;
  } catch (appleErr) {
    try {
      await pressKeyCode(63);
      logEvent('✓', C.green, 'Accessibility: DeckerMac bridge keystrokes OK');
      return;
    } catch (bridgeErr) {
      console.log(`\n  ${C.yellow}⚠${C.reset}  Keystroke probe failed`);
      console.log(`      AppleScript: ${appleErr.message}`);
      console.log(`      Bridge: ${bridgeErr.message}`);
      console.log(`      System Settings → Privacy & Security → Accessibility`);
      console.log(`      Enable: Decker  AND  node (${process.execPath})\n`);
    }
  }
}

function clampPointerDelta(value, max = 90) {
  const n = Math.round(Number(value) || 0);
  return Math.max(-max, Math.min(max, n));
}

const POINTER_BIN = path.join(__dirname, 'decker-pointer');
const POINTER_SRC = path.join(__dirname, 'pointer.swift');
let pointerBinaryReady = false;

async function ensurePointerBinary() {
  if (pointerBinaryReady) return;
  try {
    await fs.access(POINTER_BIN);
    pointerBinaryReady = true;
    return;
  } catch {
    // compile on first use
  }
  logEvent('…', C.yellow, 'Compiling decker-pointer (one-time)…');
  await shell(`swiftc -O "${POINTER_SRC}" -o "${POINTER_BIN}"`);
  pointerBinaryReady = true;
  logEvent('✓', C.green, 'decker-pointer ready');
}

let pointerQueue = Promise.resolve();
const POINTER_BRIDGE_PORT = 4243;

/** Persistent TCP to DeckerMac — reconnecting per move made the edge feel laggy. */
let bridgeSocket = null;
let bridgeBuf = '';
let bridgeWaiters = [];
let bridgeConnecting = null;

function rejectBridgeWaiters(err) {
  const waiters = bridgeWaiters;
  bridgeWaiters = [];
  for (const w of waiters) {
    clearTimeout(w.timer);
    w.reject(err);
  }
}

function dropBridge(err) {
  if (bridgeSocket) {
    bridgeSocket.removeAllListeners();
    bridgeSocket.destroy();
  }
  bridgeSocket = null;
  bridgeBuf = '';
  bridgeConnecting = null;
  rejectBridgeWaiters(err || new Error('pointer bridge closed'));
}

function ensureBridgeSocket() {
  if (bridgeSocket && !bridgeSocket.destroyed) return Promise.resolve(bridgeSocket);
  if (bridgeConnecting) return bridgeConnecting;
  const net = require('net');
  bridgeConnecting = new Promise((resolve, reject) => {
    const socket = net.createConnection({ host: '127.0.0.1', port: POINTER_BRIDGE_PORT });
    const timer = setTimeout(() => {
      socket.destroy();
      bridgeConnecting = null;
      reject(new Error('pointer bridge connect timeout'));
    }, 800);
    socket.setEncoding('utf8');
    socket.setNoDelay(true);
    socket.on('connect', () => {
      clearTimeout(timer);
      bridgeSocket = socket;
      bridgeBuf = '';
      bridgeConnecting = null;
      resolve(socket);
    });
    socket.on('data', (chunk) => {
      bridgeBuf += chunk;
      while (true) {
        const nl = bridgeBuf.indexOf('\n');
        if (nl < 0) break;
        const line = bridgeBuf.slice(0, nl).trim();
        bridgeBuf = bridgeBuf.slice(nl + 1);
        const waiter = bridgeWaiters.shift();
        if (!waiter) continue;
        clearTimeout(waiter.timer);
        if (line === 'OK' || line.startsWith('OK ')) waiter.resolve(line);
        else waiter.reject(new Error(line || 'pointer bridge error'));
      }
    });
    socket.on('error', (error) => {
      clearTimeout(timer);
      if (bridgeSocket === socket || bridgeConnecting) dropBridge(error);
      else reject(error);
    });
    socket.on('close', () => {
      if (bridgeSocket === socket) dropBridge(new Error('pointer bridge closed'));
    });
  });
  return bridgeConnecting;
}

function runPointerBridge(commandLine) {
  return ensureBridgeSocket().then(
    (socket) =>
      new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          dropBridge(new Error('pointer bridge timeout'));
          reject(new Error('pointer bridge timeout'));
        }, 1500);
        bridgeWaiters.push({ resolve, reject, timer });
        try {
          socket.write(`${commandLine}\n`);
        } catch (error) {
          clearTimeout(timer);
          bridgeWaiters.pop();
          dropBridge(error);
          reject(error);
        }
      })
  );
}

async function runPointer(args) {
  const commandLine = args.map(String).join(' ');
  const job = async () => {
    // Prefer DeckerMac bridge so HID events come from the trusted GUI app.
    try {
      return await runPointerBridge(commandLine);
    } catch {
      dropBridge();
    }
    await ensurePointerBinary();
    const escaped = args.map((a) => String(a).replace(/"/g, '\\"'));
    return shell(`"${POINTER_BIN}" ${escaped.join(' ')}`);
  };
  // Serialize moves/clicks so relative warps don't race.
  pointerQueue = pointerQueue.then(job, job);
  return pointerQueue;
}

async function pointerMove(dx, dy) {
  const x = clampPointerDelta(dx);
  const y = clampPointerDelta(dy);
  if (x === 0 && y === 0) return;
  await runPointer(['move', x, y]);
}

async function pointerClick(button = 1) {
  await runPointer(['click', button === 2 ? 'right' : 'left']);
}

async function pointerScroll(dy) {
  const lines = clampPointerDelta(dy, 12);
  if (lines === 0) return;
  await runPointer(['scroll', lines]);
}

async function getOpenApplications() {
  const output = await runAppleScript([
    'tell application "System Events"',
    'set appNames to name of every process whose background only is false',
    'end tell',
    'set AppleScript\'s text item delimiters to "|||"',
    'set output to appNames as string',
    'set AppleScript\'s text item delimiters to ""',
    'return output',
  ]);
  if (!output) return [];
  return output
    .split('|||')
    .map((n) => n.trim())
    .filter((name) => Boolean(name) && !IGNORED_APPS.has(name.toLowerCase()));
}

async function getFrontmostApplication() {
  const output = await runAppleScript([
    'tell application "System Events"',
    'name of first application process whose frontmost is true',
    'end tell',
  ]);
  const name = String(output || '').trim();
  if (!name || IGNORED_APPS.has(name.toLowerCase())) return '';
  return name;
}

async function getInstalledApplications() {
  const output = await shell(
    'find /Applications /System/Applications /System/Library/CoreServices -maxdepth 3 -name "*.app" -print 2>/dev/null'
  );
  if (!output) return [];
  const unique = new Set(
    output
      .split('\n')
      .map((line) => path.basename(line.trim()))
      .filter(Boolean)
      .map((name) => name.replace(/\.app$/i, ''))
  );
  return Array.from(unique).sort((a, b) => a.localeCompare(b));
}

function sendOpenApps(ws, apps) {
  if (ws.readyState === ws.OPEN) {
    ws.send(JSON.stringify({ type: 'open_apps', apps }));
  }
}

function sendActiveApp(ws, appName) {
  if (ws.readyState === ws.OPEN) {
    ws.send(JSON.stringify({ type: 'active_app', appName }));
  }
}

function startPolling(ws) {
  let lastKey = '';
  let lastFrontmost = '';
  let lastVideoKey = '';
  let running = true;

  async function tickOpenApps() {
    if (!running || ws.readyState !== ws.OPEN) return;
    try {
      const apps = await getOpenApplications();
      const key = apps.join('|');
      if (key !== lastKey) {
        lastKey = key;
        sendOpenApps(ws, apps);
      }
    } catch {
      // ignore polling errors silently
    }
    if (running) setTimeout(tickOpenApps, OPEN_APPS_POLL_MS);
  }

  async function tickActiveApp() {
    if (!running || ws.readyState !== ws.OPEN) return;
    try {
      const activeApp = await getFrontmostApplication().catch(() => '');
      if (activeApp && activeApp !== lastFrontmost) {
        lastFrontmost = activeApp;
        sendActiveApp(ws, activeApp);
      }
    } catch {
      // ignore polling errors silently
    }
    if (running) setTimeout(tickActiveApp, ACTIVE_APP_POLL_MS);
  }

  async function tickVideo() {
    if (!running || ws.readyState !== ws.OPEN) return;
    try {
      const target = await findVideoTarget();
      const key = target ? `${target.app}|${target.url}` : '';
      if (key !== lastVideoKey) {
        lastVideoKey = key;
        sendActiveVideo(ws, target);
      }
    } catch {
      // ignore
    }
    if (running) setTimeout(tickVideo, 1500);
  }

  // send immediately on connect, then start polling
  Promise.all([getOpenApplications(), getFrontmostApplication().catch(() => '')])
    .then(([apps, activeApp]) => {
      lastKey = apps.join('|');
      sendOpenApps(ws, apps);
      if (activeApp) {
        lastFrontmost = activeApp;
        sendActiveApp(ws, activeApp);
      }
      setTimeout(tickOpenApps, OPEN_APPS_POLL_MS);
      setTimeout(tickActiveApp, ACTIVE_APP_POLL_MS);
      setTimeout(tickVideo, 400);
    })
    .catch(() => {
      setTimeout(tickOpenApps, OPEN_APPS_POLL_MS);
      setTimeout(tickActiveApp, ACTIVE_APP_POLL_MS);
      setTimeout(tickVideo, 400);
    });

  return () => { running = false; };
}

// --- App icon extraction ---
const iconCache = new Map();

async function getAppIconBase64(appName) {
  if (iconCache.has(appName)) return iconCache.get(appName);
  try {
    const appPath = (await shell(
      `find /Applications /System/Applications /System/Library/CoreServices -name "${appName}.app" -maxdepth 4 2>/dev/null | head -1`
    )).trim();
    if (!appPath) return null;

    const iconFile = (await shell(
      `/usr/libexec/PlistBuddy -c "Print CFBundleIconFile" "${appPath}/Contents/Info.plist" 2>/dev/null`
    ).catch(() => '')).trim();
    if (!iconFile) return null;

    const iconName = iconFile.endsWith('.icns') ? iconFile : `${iconFile}.icns`;
    const iconPath = path.join(appPath, 'Contents', 'Resources', iconName);
    const tmpPath = `/tmp/decker_icon_${appName.replace(/[^a-z0-9]/gi, '_')}.png`;

    await shell(`sips -s format png "${iconPath}" --out "${tmpPath}" --resampleWidth 64 2>/dev/null`);
    const data = await fs.readFile(tmpPath);
    await fs.unlink(tmpPath).catch(() => {});
    const result = `data:image/png;base64,${data.toString('base64')}`;
    iconCache.set(appName, result);
    return result;
  } catch {
    return null;
  }
}

// --- Action registry ---
const actions = {};

actions['launch-app'] = async ({ appName }) => {
  await shell(`open -a "${String(appName).replace(/"/g, '\\"')}"`);
};

actions['media-play-pause'] = async () => {
  await runAppleScript(['tell application "Spotify" to playpause']);
};

actions['media-next'] = async () => {
  await runAppleScript(['tell application "Spotify" to next track']);
};

actions['media-prev'] = async () => {
  await runAppleScript(['tell application "Spotify" to previous track']);
};

actions['quit-app'] = async ({ appName }) => {
  const name = String(appName).replace(/"/g, '\\"');
  await runAppleScript([`tell application "${name}" to quit`]);
};

actions['volume-up'] = async () => {
  await runAppleScript([
    'set curVol to output volume of (get volume settings)',
    'set volume output volume (curVol + 10)',
  ]);
};

actions['volume-down'] = async () => {
  await runAppleScript([
    'set curVol to output volume of (get volume settings)',
    'set volume output volume (curVol - 10)',
  ]);
};

actions['mute'] = async () => {
  await runAppleScript([
    'set curMute to output muted of (get volume settings)',
    'set volume output muted (not curMute)',
  ]);
};

let typeQueue = Promise.resolve();

function enqueueType(job) {
  typeQueue = typeQueue.then(job, job);
  return typeQueue;
}

/** Type into the frontmost app via real keystrokes — never touches the clipboard. */
async function typeTextViaKeystrokes(text) {
  const value = String(text ?? '');
  if (!value) return;

  // DeckerMac bridge injects unicode HID events (works when only Decker is trusted).
  try {
    const STEP = 48;
    for (let start = 0; start < value.length; start += STEP) {
      await runPointer(['type', value.slice(start, start + STEP)]);
    }
    return;
  } catch (bridgeErr) {
    logEvent('…', C.yellow, `type via bridge failed, osascript fallback: ${bridgeErr.message}`);
  }

  // Fallback: AppleScript (needs osascript Accessibility).
  const parts = value.split(/\r\n|\n|\r/);
  for (let i = 0; i < parts.length; i++) {
    const chunk = parts[i];
    if (chunk) {
      const STEP = 24;
      for (let start = 0; start < chunk.length; start += STEP) {
        const piece = chunk.slice(start, start + STEP);
        const safe = escapeAppleScriptString(piece);
        await runAppleScript([
          'tell application "System Events"',
          'tell (first application process whose frontmost is true)',
          `keystroke "${safe}"`,
          'end tell',
          'end tell',
        ]);
      }
    }
    if (i < parts.length - 1) {
      await pressFrontmostKey(36);
    }
  }
}

actions['type-text'] = async ({ text }) => {
  await enqueueType(() => typeTextViaKeystrokes(text));
};

actions['type-key'] = async ({ key, count }) => {
  const k = String(key ?? '');
  const n = Math.max(1, Math.min(64, Math.round(Number(count) || 1)));
  await enqueueType(async () => {
    if (k === 'enter') {
      for (let i = 0; i < n; i++) await pressFrontmostKey(36);
      return;
    }
    if (k === 'backspace') {
      for (let i = 0; i < n; i++) await pressFrontmostKey(51);
      return;
    }
    if (k === 'escape') {
      await pressFrontmostKey(53);
      return;
    }
    throw new Error(`unknown key: ${k}`);
  });
};

/** Hotfix: pull frontmost (or Arc) window onto primary display and park the cursor. */
actions['window-to-main'] = async ({ appName } = {}) => {
  const preferred = String(appName || '').trim();
  const targetScript = preferred
    ? [
        `set targetName to "${escapeAppleScriptString(preferred)}"`,
        'tell application targetName to activate',
        'delay 0.2',
      ]
    : [
        'tell application "System Events"',
        'set targetName to name of first application process whose frontmost is true',
        'end tell',
        'tell application targetName to activate',
        'delay 0.15',
      ];

  await runAppleScript([
    ...targetScript,
    'tell application "System Events"',
    'tell process targetName',
    'set frontmost to true',
    'if (count of windows) is 0 then error "No visible window"',
    'try',
    'set value of attribute "AXFullScreen" of window 1 to false',
    'end try',
    'set position of window 1 to {0, 0}',
    'set size of window 1 to {1800, 1100}',
    'end tell',
    'end tell',
  ]);

  // Park cursor near top-left of the external/main screen so it isn't lost off-display.
  try {
    await runPointer(['move', -4000, -4000]);
    await runPointer(['move', 200, 200]);
  } catch {
    // best effort
  }
};

actions['video-play-pause'] = async () => {
  await videoKey(49); // Space
};

actions['video-seek-back'] = async () => {
  await videoKey(123); // left arrow
};

actions['video-seek-forward'] = async () => {
  await videoKey(124); // right arrow
};

actions['pointer-click-left'] = async () => {
  await pointerClick(1);
};

actions['pointer-click-right'] = async () => {
  await pointerClick(2);
};

actions['pointer-scroll'] = async ({ dy }) => {
  await pointerScroll(dy);
};

actions['chrome-tab-left'] = async () => {
  await pressChromeShortcut(123, ['cmd', 'opt']);
};

actions['chrome-reload'] = async () => {
  // No keyboard simulation — keystrokes were causing select-all / no reload on some layouts.

  try {
    await runAppleScript([
      'tell application "Google Chrome"',
      'if (count of windows) = 0 then error "No Chrome window"',
      'activate',
      'reload active tab of front window',
      'end tell',
    ]);
    return;
  } catch {
    // continue to next strategy
  }

  try {
    await runAppleScript([
      'tell application "Google Chrome"',
      'activate',
      'tell active tab of front window',
      'execute javascript "location.reload()"',
      'end tell',
      'end tell',
    ]);
    return;
  } catch {
    // continue to next strategy
  }

  await runAppleScript([
    'tell application "Google Chrome" to activate',
    'delay 0.2',
    'tell application "System Events"',
    'tell process "Google Chrome"',
    'set viewMenu to menu bar item "View" of menu bar 1',
    'try',
    'click menu item "Reload This Page" of menu 1 of viewMenu',
    'on error',
    'try',
    'click menu item "Reload" of menu 1 of viewMenu',
    'on error',
    'set viewMenuRu to menu bar item "Вид" of menu bar 1',
    'click menu item "Обновить эту страницу" of menu 1 of viewMenuRu',
    'end try',
    'end try',
    'end tell',
    'end tell',
  ]);
};

actions['chrome-tab-right'] = async () => {
  await pressChromeShortcut(124, ['cmd', 'opt']);
};

actions['word-save'] = async () => {
  await runAppleScript([
    'tell application "Microsoft Word"',
    'if not (exists active document) then error "No active Word document"',
    'save active document',
    'end tell',
  ]);
};

actions['word-print'] = async () => {
  const frontmostApp = await runAppleScript([
    'tell application "System Events"',
    'name of first application process whose frontmost is true',
    'end tell',
  ]).catch(() => '');

  const script = [
    'tell application "Microsoft Word"',
    'if not (exists active document) then error "No active Word document"',
  ];

  if (frontmostApp !== 'Microsoft Word') {
    script.push('activate', 'delay 0.05');
  }

  script.push('end tell');
  await runAppleScript(script);
  await pressKeyCode(35, ['cmd']); // P — print
};

actions['word-copy-file'] = async () => {
  const posixPath = await runAppleScript([
    'tell application "Microsoft Word"',
    'if not (exists active document) then error "No active Word document"',
    'save active document',
    'set docPath to full name of active document',
    'end tell',
    'return POSIX path of docPath',
  ]);

  const escapedPath = escapeAppleScriptString(posixPath);
  await runAppleScript([
    `set targetFile to POSIX file "${escapedPath}" as alias`,
    'tell application "Finder"',
    'activate',
    'reveal targetFile',
    'delay 0.15',
    'set selection to {targetFile}',
    'end tell',
    'delay 0.12',
  ]);
  await pressKeyCode(8, ['cmd']); // C — copy
};

// --- Resolve local LAN IP ---
function getLocalIP() {
  const ifaces = os.networkInterfaces();
  for (const name of Object.keys(ifaces)) {
    for (const iface of ifaces[name]) {
      if (iface.family === 'IPv4' && !iface.internal) {
        return iface.address;
      }
    }
  }
  return '127.0.0.1';
}

// Lock Screen / Dynamic Island buttons run as short background App Intents on the
// phone, which can't hold the WebSocket open — they POST here instead. Media
// actions only: this endpoint must never reach launch-app or anything shell-shaped.
const REMOTE_HTTP_ACTIONS = new Set([
  'video-play-pause',
  'video-seek-back',
  'video-seek-forward',
  'volume-up',
  'volume-down',
  'mute',
]);
let lastPlayPauseAt = 0;

function handleRemoteHttp(req, res) {
  const id = decodeURIComponent(req.url.slice('/remote/'.length).split('?')[0]);
  const reply = (status, body) => {
    res.writeHead(status, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(body));
  };
  // Browsers always send Origin on cross-site POSTs; the iOS intent never does.
  if (req.method !== 'POST' || req.headers.origin) {
    reply(403, { ok: false, error: 'forbidden' });
    return;
  }
  if (!REMOTE_HTTP_ACTIONS.has(id)) {
    reply(404, { ok: false, error: 'unknown action' });
    return;
  }
  const addr = shortAddr(req.socket?.remoteAddress);
  const now = Date.now();
  if (id === 'video-play-pause' && now - lastPlayPauseAt < 500) {
    reply(200, { ok: true, deduped: true });
    return;
  }
  if (id === 'video-play-pause') lastPlayPauseAt = now;
  actions[id]({})
    .then(() => {
      reply(200, { ok: true });
      logEvent('✓', C.green, `lock-screen ${C.bold}${id}${C.reset} by ${addr}`);
    })
    .catch((error) => {
      reply(500, { ok: false, error: error.message });
      logEvent('!', C.red, `lock-screen ${id} failed: ${error.message}`);
    });
}

// --- HTTP server (health + lock-screen remote + WS upgrade) ---
const server = http.createServer((req, res) => {
  if (req.method === 'GET' && req.url === '/health') {
    res.writeHead(200, { 'Content-Type': 'application/json', 'Access-Control-Allow-Origin': '*' });
    res.end(JSON.stringify({ status: 'ok', port: PORT, name: macDisplayName }));
    return;
  }
  if (req.url && req.url.startsWith('/remote/')) {
    handleRemoteHttp(req, res);
    return;
  }
  res.writeHead(404);
  res.end();
});

// --- WebSocket server ---
const wss = new WebSocketServer({ server });
const clients = new Set();

onVideoTarget = (target) => {
  for (const client of clients) sendActiveVideo(client, target);
};

function broadcastPeers() {
  const msg = JSON.stringify({ type: 'peers', count: clients.size });
  for (const client of clients) {
    if (client.readyState === client.OPEN) {
      client.send(msg);
    }
  }
}

wss.on('connection', (ws) => {
  clients.add(ws);
  broadcastPeers();
  const addr = shortAddr(ws._socket?.remoteAddress);
  logEvent('▲', C.green, `client connected  ${C.bold}${addr}${C.reset}  (peers: ${clients.size})`);
  if (ws.readyState === ws.OPEN) {
    ws.send(JSON.stringify({ type: 'hello', name: macDisplayName }));
  }
  const stopPolling = startPolling(ws);

  ws.on('message', (data) => {
    let msg;
    try {
      msg = JSON.parse(data);
    } catch {
      return;
    }

    if (msg.type === 'pointer_move') {
      pointerMove(msg.dx, msg.dy).catch((error) => {
        logEvent('!', C.red, `pointer move: ${error.message}`);
      });
      return;
    }

    if (msg.type === 'get_icons' && Array.isArray(msg.apps)) {
      Promise.all(msg.apps.map(async (appName) => [appName, await getAppIconBase64(appName)]))
        .then((entries) => {
          const icons = Object.fromEntries(entries.filter(([, v]) => v !== null));
          if (ws.readyState === ws.OPEN) {
            ws.send(JSON.stringify({ type: 'icons', icons, tag: msg.tag ?? null }));
          }
          logEvent('✓', C.green, `sent icons for: ${Object.keys(icons).join(', ')}`);
        })
        .catch((error) => logEvent('!', C.red, `icon fetch failed: ${error.message}`));
      return;
    }

    if (msg.type === 'list_installed_apps') {
      getInstalledApplications()
        .then((apps) => {
          if (ws.readyState === ws.OPEN) {
            ws.send(JSON.stringify({ type: 'installed_apps', apps }));
          }
          logEvent('✓', C.green, `sent installed apps: ${apps.length}`);
        })
        .catch((error) => {
          if (ws.readyState === ws.OPEN) {
            ws.send(JSON.stringify({ type: 'installed_apps', apps: [], error: error.message }));
          }
          logEvent('!', C.red, `installed apps failed: ${error.message}`);
        });
      return;
    }

    if (msg.type === 'action') {
      const handler = actions[msg.id];
      if (!handler) {
        if (ws.readyState === ws.OPEN) {
          ws.send(JSON.stringify({ type: 'ack', id: msg.id, ok: false, error: 'unknown action', reqId: msg.reqId }));
        }
        return;
      }
      handler(msg.payload ?? {})
        .then(() => {
          if (ws.readyState === ws.OPEN) {
            ws.send(JSON.stringify({ type: 'ack', id: msg.id, ok: true, reqId: msg.reqId }));
          }
          logEvent('✓', C.green, `action ${C.bold}${msg.id}${C.reset} by ${addr}`);
        })
        .catch((error) => {
          if (ws.readyState === ws.OPEN) {
            ws.send(JSON.stringify({ type: 'ack', id: msg.id, ok: false, error: error.message, reqId: msg.reqId }));
          }
          logEvent('!', C.red, `action ${msg.id} failed: ${error.message}`);
        });
    }
  });

  ws.on('close', () => {
    stopPolling();
    clients.delete(ws);
    broadcastPeers();
    logEvent('▽', C.yellow, `client disconnected  ${addr}  (peers: ${clients.size})`);
  });

  ws.on('error', () => {
    stopPolling();
    clients.delete(ws);
    broadcastPeers();
  });
});

// --- Start ---
server.on('error', (err) => {
  if (err.code === 'EADDRINUSE') {
    console.error(`\n  ✖ Port ${PORT} is already in use.`);
    console.error(`  Run:  lsof -ti :${PORT} | xargs kill -9\n`);
  } else {
    console.error(err);
  }
  process.exit(1);
});

server.listen(PORT, () => {
  const ip = getLocalIP();
  const wsUrl = `ws://${ip}:${PORT}`;

  void resolveMacDisplayName().then((name) => {
    console.log('\n╔══════════════════════════════════════╗');
    console.log('║        Decker Agent — Running        ║');
    console.log('╚══════════════════════════════════════╝\n');
    console.log(`  Mac       : ${name}`);
    console.log(`  Local IP  : ${ip}`);
    console.log(`  Port      : ${PORT}`);
    console.log(`  WebSocket : ${wsUrl}`);
    console.log(`  Health    : http://${ip}:${PORT}/health`);
    console.log(`  Actions   : ${Object.keys(actions).join(', ')}`);

    bonjour.publish({ name: `Decker (${name})`, type: 'decker', protocol: 'tcp', port: PORT });

    void logAccessibilityStatus();

    console.log(`\n  ${C.dim}Waiting for the iPhone to connect…${C.reset}\n`);
  });
});

process.on('SIGINT', () => {
  bonjour.unpublishAll(() => {
    bonjour.destroy();
    process.exit(0);
  });
});
