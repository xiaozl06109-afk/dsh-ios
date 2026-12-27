// Stage-0 step 1: hello + diagnostics http server.
// Step 2 (next): require('./dsh-bundle/...') to boot dsh 0.3 web instead.
const http = require('http');
const t0 = Date.now();
function diag() {
  const out = { ok: true, bootMs: Date.now() - t0, version: process.version,
    platform: process.platform, arch: process.arch, pid: process.pid,
    memory: process.memoryUsage(), features: {} };
  const probe = (name, fn) => { try { out.features[name] = fn(); } catch (e) { out.features[name] = 'ERR ' + e.message; } };
  probe('Intl.Segmenter', () => typeof Intl.Segmenter);
  probe('WebAssembly', () => typeof WebAssembly);
  probe('node:sqlite', () => typeof require('node:sqlite').DatabaseSync);
  probe('zstd', () => typeof require('node:zlib').zstdCompressSync);
  probe('fetch', () => typeof fetch);
  probe('worker_threads', () => typeof require('worker_threads').Worker);
  probe('child_process.spawn', () => { try { require('child_process').spawnSync('echo', ['hi']); return 'spawned?!'; } catch (e) { return 'blocked: ' + e.code; } });
  return out;
}
http.createServer((req, res) => {
  if (req.url === '/diag') { res.writeHead(200, {'Content-Type':'application/json'}); return res.end(JSON.stringify(diag(), null, 2)); }
  res.writeHead(200, {'Content-Type':'text/html; charset=utf-8'});
  res.end(`<meta name=viewport content="width=device-width,initial-scale=1">
    <h2>NodeMobile PoC OK</h2><p>node ${process.version} ${process.platform}/${process.arch}</p>
    <pre id=d>loading diag…</pre><script>fetch('/diag').then(r=>r.text()).then(t=>d.textContent=t)</script>`);
}).listen(18787, '127.0.0.1', () => console.log('poc server on 127.0.0.1:18787'));
