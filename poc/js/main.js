// Stage-0 PoC entry: landing/diag server on 18787, dsh web on 18788.
//
// The dsh bundle is assembled in CI into ./dsh-bundle (gitignored). Locally,
// without a bundle, this file only serves landing + /diag and reports the
// missing bundle clearly. It never writes the dsh token to /diag or logs.
const http = require('http');
const fs = require('fs');
const path = require('path');
const { pathToFileURL } = require('url');

const t0 = Date.now();
const LANDING_PORT = 18787;
const DSH_PORT = Number(process.env.DSH_PORT || 18788);
const docsDir = process.env.HOME || __dirname;
const dshHome = process.env.DSH_HOME || path.join(docsDir, '.dsh');
const workspaceDir = process.env.DSH_WORKSPACE || path.join(docsDir, 'workspace');
const bundleDir = path.join(__dirname, 'dsh-bundle');
const binPath = path.join(bundleDir, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'bin.js');
const manifestPath = path.join(bundleDir, 'bundle-manifest.json');

const state = {
  phase: 'starting', // starting | ready | error | missing-bundle
  startedAt: new Date(t0).toISOString(),
  readyAt: null,
  error: null,
  tokenCaptured: false,
};
let tokenUrl = null;
const logRing = [];
function pushLog(level, text) {
  logRing.push(`[${new Date().toISOString()}] ${level}: ${redact(text).slice(0, 500)}`);
  if (logRing.length > 80) logRing.shift();
}

function redact(text) {
  return String(text).replace(/([?&]token=)[^&\s'"]+/gi, '$1<redacted>');
}

function scanForTokenUrl(text) {
  const match = String(text).match(/https?:\/\/127\.0\.0\.1(?::\d+)?\/[^\s'"]*/);
  if (!match) return;
  try {
    const url = new URL(match[0]);
    if (Number(url.port || 80) !== DSH_PORT) return;
    if (url.searchParams.has('token')) {
      tokenUrl = url.toString();
      state.tokenCaptured = true;
    }
  } catch (_) {
    // Ignore malformed console output.
  }
}

// Capture the token URL from dsh console output, but forward only a redacted
// copy so the token does not land in device logs.
for (const level of ['log', 'info', 'warn', 'error']) {
  const original = console[level].bind(console);
  console[level] = (...args) => {
    for (const arg of args) scanForTokenUrl(arg);
    pushLog(level, args.map((a) => (typeof a === 'string' ? a : JSON.stringify(a))).join(' '));
    original(...args.map((arg) => (typeof arg === 'string' ? redact(arg) : arg)));
  };
}

function manifestSummary() {
  try {
    const m = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
    return {
      dshVersion: m.dshVersion || null,
      fileCount: m.fileCount || null,
      totalBytes: m.totalBytes || null,
      stubbedPackages: Array.isArray(m.stubbedPackages) ? m.stubbedPackages.length : null,
      residualNativeFiles: Array.isArray(m.residualNativeFiles) ? m.residualNativeFiles.length : null,
    };
  } catch (_) {
    return null;
  }
}

function diag() {
  const out = {
    ok: true,
    bootMs: Date.now() - t0,
    version: process.version,
    platform: process.platform,
    arch: process.arch,
    pid: process.pid,
    memory: process.memoryUsage(),
    landingPort: LANDING_PORT,
    dshPort: DSH_PORT,
    dsh: {
      phase: state.phase,
      startedAt: state.startedAt,
      readyAt: state.readyAt,
      tokenCaptured: state.tokenCaptured,
      error: state.error,
      bundlePresent: fs.existsSync(bundleDir),
      binPresent: fs.existsSync(binPath),
      manifest: manifestSummary(),
      dshHome,
      workspaceDir,
    },
    features: {},
    elapsedMs: Date.now() - t0,
    logs: logRing.slice(-40),
  };
  const probe = (name, fn) => {
    try { out.features[name] = fn(); } catch (e) { out.features[name] = 'ERR ' + e.message; }
  };
  probe('Intl.Segmenter', () => typeof Intl.Segmenter);
  probe('WebAssembly', () => typeof WebAssembly);
  probe('node:sqlite', () => typeof require('node:sqlite').DatabaseSync);
  probe('zstd', () => typeof require('node:zlib').zstdCompressSync);
  probe('fetch', () => typeof fetch);
  probe('worker_threads', () => typeof require('worker_threads').Worker);
  probe('child_process.spawn', () => {
    try {
      require('child_process').spawnSync('echo', ['hi']);
      return 'spawned?!';
    } catch (e) {
      return 'blocked: ' + e.code;
    }
  });
  return out;
}

function escapeHtml(text) {
  return String(text)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function landingHtml() {
  const statusText = {
    starting: 'dsh web starting…',
    ready: 'dsh web ready, opening…',
    error: 'dsh web failed to start',
    'missing-bundle': 'dsh bundle missing (CI assembly not included in this build)',
  }[state.phase] || state.phase;
  const errorHtml = state.error
    ? `<pre style="white-space:pre-wrap;color:#b00020">${escapeHtml(state.error)}</pre>`
    : '';
  return `<!doctype html>
<meta name=viewport content="width=device-width,initial-scale=1">
<title>dsh PoC</title>
<body style="font-family:-apple-system,sans-serif;margin:24px;line-height:1.45">
<h2>NodeMobile PoC</h2>
<p>node ${escapeHtml(process.version)} ${escapeHtml(process.platform)}/${escapeHtml(process.arch)}</p>
<p id=status>${escapeHtml(statusText)}</p>
${errorHtml}
<p><a href="/open">Open dsh web</a> · <a href="/diag">Diagnostics JSON</a></p>
<pre id=d>loading diag…</pre>
<script>
async function tick() {
  try {
    const s = await (await fetch('/status')).json();
    document.getElementById('status').textContent = s.message;
    if (s.ready) { location.href = '/open'; return; }
  } catch (e) {}
  setTimeout(tick, 1000);
}
fetch('/diag').then(r => r.text()).then(t => { document.getElementById('d').textContent = t; });
tick();
</script>
</body>`;
}

function statusJson() {
  return {
    phase: state.phase,
    ready: state.phase === 'ready',
    tokenCaptured: state.tokenCaptured,
    message: {
      starting: 'dsh web starting…',
      ready: 'dsh web ready, opening…',
      error: 'dsh web failed to start; see /diag',
      'missing-bundle': 'dsh bundle missing; see /diag',
    }[state.phase] || state.phase,
  };
}

http.createServer((req, res) => {
  const url = new URL(req.url || '/', `http://127.0.0.1:${LANDING_PORT}`);
  if (url.pathname === '/diag') {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    return res.end(JSON.stringify(diag(), null, 2));
  }
  if (url.pathname === '/status') {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    return res.end(JSON.stringify(statusJson()));
  }
  if (url.pathname === '/open') {
    const target = tokenUrl || `http://127.0.0.1:${DSH_PORT}/`;
    res.writeHead(302, { Location: target });
    return res.end();
  }
  res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
  return res.end(landingHtml());
}).listen(LANDING_PORT, '127.0.0.1', () => {
  console.log(`poc landing on 127.0.0.1:${LANDING_PORT}, dsh web target 127.0.0.1:${DSH_PORT}`);
});

function markReady() {
  if (state.phase === 'ready') return;
  state.phase = 'ready';
  state.readyAt = new Date().toISOString();
  console.log('dsh web ready');
}

function pollReady(deadline) {
  const req = http.get(
    { host: '127.0.0.1', port: DSH_PORT, path: '/', timeout: 1500 },
    (res) => {
      res.resume();
      // Any HTTP response means the web server is listening. Auth redirects
      // and 401/403 still count as ready; /open supplies the token URL.
      markReady();
    },
  );
  req.on('timeout', () => req.destroy(new Error('timeout')));
  req.on('error', () => {
    if (state.phase === 'error' || state.phase === 'missing-bundle') return;
    if (Date.now() > deadline) {
      state.phase = 'error';
      state.error = `dsh web did not answer on 127.0.0.1:${DSH_PORT} before timeout`;
      console.error(state.error);
      return;
    }
    setTimeout(() => pollReady(deadline), 500);
  });
}

async function bootDsh() {
  if (!fs.existsSync(binPath)) {
    state.phase = 'missing-bundle';
    state.error = `Missing ${binPath}. Build with CI bundle assembly first.`;
    console.error(state.error);
    return;
  }

  fs.mkdirSync(dshHome, { recursive: true });
  fs.mkdirSync(workspaceDir, { recursive: true });
  process.env.HOME = docsDir;
  process.env.DSH_HOME = dshHome;
  process.env.DSH_WORKSPACE = workspaceDir;
  process.env.DSH_PORT = String(DSH_PORT);
  try { process.chdir(workspaceDir); } catch (_) {}

  process.argv = [
    process.argv[0],
    binPath,
    'web',
    '--host', '127.0.0.1',
    '--port', String(DSH_PORT),
    '--no-open',
  ];

  pollReady(Date.now() + 300000);
  console.log('importing dsh bin…');
  await import(pathToFileURL(binPath).href);
  console.log('dsh bin import resolved');
}

process.on('unhandledRejection', (err) => {
  if (state.phase !== 'ready') {
    state.phase = 'error';
    state.error = redact(err && err.stack ? err.stack : err);
  }
  console.error('unhandledRejection:', redact(err && err.stack ? err.stack : err));
});
process.on('uncaughtException', (err) => {
  if (state.phase !== 'ready') {
    state.phase = 'error';
    state.error = redact(err && err.stack ? err.stack : err);
  }
  console.error('uncaughtException:', redact(err && err.stack ? err.stack : err));
});

bootDsh().catch((err) => {
  state.phase = 'error';
  state.error = redact(err && err.stack ? err.stack : err);
  console.error('dsh boot failed:', state.error);
});
