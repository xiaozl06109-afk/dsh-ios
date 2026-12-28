#!/usr/bin/env node
// Prune/stub the CI-assembled dsh bundle and write bundle-manifest.json.
//
// This file is our own build tooling. It does not import or execute dsh code;
// it only rewrites files inside the bundle directory produced by
// build-dsh-bundle.sh in CI.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const bundleDir = path.resolve(process.argv[2] || '');
const dshVersion = process.argv[3] || '0.3.0-rc.5';
if (!bundleDir || !fs.existsSync(bundleDir)) {
  console.error('Usage: node build-dsh-bundle.mjs <bundle-dir> [dsh-version]');
  process.exit(2);
}

const nodeModulesDir = path.join(bundleDir, 'node_modules');
if (!fs.existsSync(nodeModulesDir)) {
  console.error(`node_modules not found under ${bundleDir}`);
  process.exit(1);
}

const stubKinds = new Map([
  ['sharp', 'throw'],
  ['@vscode/ripgrep', 'ripgrep'],
  ['node-addon-system', 'flock'],
  ['koffi', 'throw'],
  ['landlock-run', 'throw'],
  ['node-pty', 'throw'],
  ['sherpa-onnx', 'throw'],
  ['libreoffice-wasm', 'throw'],
  ['node-addon-require-builtin', 'throw'],
]);
const stubScopes = new Map([
  ['@img', 'throw'],
]);
const criticalNativeHints = [
  'sharp', '@img', 'ripgrep', 'koffi', 'landlock', 'node-pty',
  'sherpa', 'libreoffice', 'node-addon-system',
];
const pruneDirNames = new Set([
  '.github', 'test', 'tests', '__tests__', 'coverage', 'benchmark',
  'benchmarks', 'example', 'examples', 'fixtures',
]);
const pruneFilePatterns = [
  { reason: 'sourcemap', test: (name) => name.endsWith('.map') },
  { reason: 'typescript-declaration', test: (name) => /\.d\.(ts|mts|cts)$/.test(name) },
  { reason: 'tsbuildinfo', test: (name) => name.endsWith('.tsbuildinfo') },
];
const nativeExtensions = new Set(['.node', '.dylib', '.so', '.dll', '.exe']);

const manifest = {
  generatedAt: new Date().toISOString(),
  dshPackage: '@deepseek-ai/dsh',
  dshVersion,
  ciNodeVersion: process.versions.node,
  packageLockSha256: null,
  fileCount: 0,
  totalBytes: 0,
  stubbedPackages: [],
  removedNativeFiles: [],
  residualNativeFiles: [],
  pruned: { files: 0, bytes: 0, byReason: {} },
  warnings: [],
};

function rel(file) {
  return path.relative(bundleDir, file).split(path.sep).join('/');
}

function fileSize(file) {
  try { return fs.statSync(file).size; } catch { return 0; }
}

function dirStats(dir) {
  let files = 0;
  let bytes = 0;
  const stack = [dir];
  while (stack.length) {
    const cur = stack.pop();
    let entries = [];
    try { entries = fs.readdirSync(cur, { withFileTypes: true }); } catch { continue; }
    for (const entry of entries) {
      const full = path.join(cur, entry.name);
      if (entry.isDirectory()) stack.push(full);
      else if (entry.isFile() || entry.isSymbolicLink()) {
        files += 1;
        bytes += fileSize(full);
      }
    }
  }
  return { files, bytes };
}

function recordPrune(reason, files, bytes) {
  manifest.pruned.files += files;
  manifest.pruned.bytes += bytes;
  const bucket = manifest.pruned.byReason[reason] || { files: 0, bytes: 0 };
  bucket.files += files;
  bucket.bytes += bytes;
  manifest.pruned.byReason[reason] = bucket;
}

function readJson(file) {
  try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return null; }
}

function stubPackageJson(name, version) {
  return {
    name,
    version: version || '0.0.0-poc-stub',
    private: true,
    description: `NodeMobile PoC stub for ${name}; native implementation is unavailable on iOS.`,
    main: 'index.js',
    module: 'index.mjs',
    exports: {
      '.': {
        import: './index.mjs',
        require: './index.js',
        default: './index.js',
      },
      './package.json': './package.json',
    },
  };
}

function cjsStub(name, kind) {
  const message = `${name} is stubbed in the NodeMobile PoC bundle; native implementation is unavailable on iOS.`;
  if (kind === 'flock') {
    return `'use strict';
// Single-process PoC: flock is represented as in-process success. The real
// node-addon-system binding is fail-closed when missing, so this stub must
// exist even though cross-process locking is meaningless inside one app.
function ok() { return true; }
function handle() {
  return { release: ok, unlock: ok, close: ok, dispose: ok };
}
function flock() { return handle(); }
flock.flock = flock;
flock.lock = ok;
flock.tryLock = ok;
flock.acquire = function acquire() { return Promise.resolve(handle()); };
flock.release = ok;
flock.unlock = ok;
flock.default = flock;
module.exports = flock;
`;
  }
  if (kind === 'ripgrep') {
    return `'use strict';
const message = ${JSON.stringify(message + ' Pure-JS search replacement is stage 1 work.')};
function unavailable() { throw new Error(message); }
Object.defineProperty(exports, 'rgPath', {
  enumerable: true,
  get() { throw new Error(message); },
});
exports.default = unavailable;
exports.ripgrep = unavailable;
`;
  }
  return `'use strict';
const message = ${JSON.stringify(message)};
function unavailable() { throw new Error(message); }
const stub = new Proxy(unavailable, {
  get(target, prop) {
    if (prop === 'default') return stub;
    if (prop === Symbol.toPrimitive) return () => message;
    if (prop === 'then') return undefined;
    return unavailable;
  },
  apply() { throw new Error(message); },
  construct() { throw new Error(message); },
});
module.exports = stub;
module.exports.default = stub;
`;
}

function esmStub(name, kind) {
  const message = `${name} is stubbed in the NodeMobile PoC bundle; native implementation is unavailable on iOS.`;
  if (kind === 'flock') {
    return `// Single-process PoC flock stub: in-process success.
const ok = () => true;
const handle = () => ({ release: ok, unlock: ok, close: ok, dispose: ok });
export function flock() { return handle(); }
export const lock = ok;
export const tryLock = ok;
export const acquire = async () => handle();
export const release = ok;
export const unlock = ok;
export default flock;
`;
  }
  if (kind === 'ripgrep') {
    return `const message = ${JSON.stringify(message + ' Pure-JS search replacement is stage 1 work.')};
function unavailable() { throw new Error(message); }
export const rgPath = '';
export const ripgrep = unavailable;
export default unavailable;
`;
  }
  return `const message = ${JSON.stringify(message)};
function unavailable() { throw new Error(message); }
const stub = new Proxy(unavailable, {
  get(target, prop) {
    if (prop === 'default') return stub;
    if (prop === Symbol.toPrimitive) return () => message;
    if (prop === 'then') return undefined;
    return unavailable;
  },
  apply() { throw new Error(message); },
  construct() { throw new Error(message); },
});
export const load = unavailable;
export const spawn = unavailable;
export const fork = unavailable;
export default stub;
`;
}

function replaceWithStub(pkgDir, name, kind) {
  const original = readJson(path.join(pkgDir, 'package.json'));
  const before = dirStats(pkgDir);
  fs.rmSync(pkgDir, { recursive: true, force: true });
  fs.mkdirSync(pkgDir, { recursive: true });
  fs.writeFileSync(
    path.join(pkgDir, 'package.json'),
    JSON.stringify(stubPackageJson(name, original && original.version), null, 2) + '\n',
  );
  fs.writeFileSync(path.join(pkgDir, 'index.js'), cjsStub(name, kind));
  fs.writeFileSync(path.join(pkgDir, 'index.mjs'), esmStub(name, kind));
  const after = dirStats(pkgDir);
  recordPrune(`stub:${name}`, Math.max(0, before.files - after.files), Math.max(0, before.bytes - after.bytes));
  manifest.stubbedPackages.push({ name, kind, path: rel(pkgDir) });
}

function packageDirsUnder(nodeModules) {
  const out = [];
  let entries = [];
  try { entries = fs.readdirSync(nodeModules, { withFileTypes: true }); } catch { return out; }
  for (const entry of entries) {
    if (!entry.isDirectory() || entry.name === '.bin') continue;
    const full = path.join(nodeModules, entry.name);
    if (entry.name.startsWith('@')) {
      let scoped = [];
      try { scoped = fs.readdirSync(full, { withFileTypes: true }); } catch { continue; }
      for (const child of scoped) {
        if (child.isDirectory()) out.push({ name: `${entry.name}/${child.name}`, dir: path.join(full, child.name) });
      }
    } else {
      out.push({ name: entry.name, dir: full });
    }
  }
  return out;
}

function findNodeModulesDirs(root) {
  const out = path.basename(root) === 'node_modules' ? [root] : [];
  const stack = [root];
  while (stack.length) {
    const cur = stack.pop();
    let entries = [];
    try { entries = fs.readdirSync(cur, { withFileTypes: true }); } catch { continue; }
    for (const entry of entries) {
      if (!entry.isDirectory()) continue;
      const full = path.join(cur, entry.name);
      if (entry.name === 'node_modules') out.push(full);
      stack.push(full);
    }
  }
  return out;
}

function stubNativePackages() {
  // Collect first, replace after: replacing a package can remove nested
  // node_modules that were also in the walk list.
  const targets = [];
  for (const nm of findNodeModulesDirs(nodeModulesDir)) {
    for (const pkg of packageDirsUnder(nm)) {
      const scope = pkg.name.startsWith('@') ? pkg.name.split('/')[0] : null;
      const kind = stubKinds.get(pkg.name) || (scope ? stubScopes.get(scope) : null);
      if (kind) targets.push({ ...pkg, kind });
    }
  }
  // Shallowest first so a stubbed parent wins over nested copies.
  targets.sort((a, b) => a.dir.length - b.dir.length);
  const replaced = [];
  for (const target of targets) {
    if (replaced.some((dir) => target.dir.startsWith(dir + path.sep))) continue;
    if (!fs.existsSync(target.dir)) continue;
    replaceWithStub(target.dir, target.name, target.kind);
    replaced.push(target.dir);
  }
}

function pruneTree() {
  const stack = [bundleDir];
  while (stack.length) {
    const cur = stack.pop();
    let entries = [];
    try { entries = fs.readdirSync(cur, { withFileTypes: true }); } catch { continue; }
    for (const entry of entries) {
      const full = path.join(cur, entry.name);
      if (entry.isDirectory()) {
        if (pruneDirNames.has(entry.name)) {
          const stats = dirStats(full);
          fs.rmSync(full, { recursive: true, force: true });
          recordPrune(`dir:${entry.name}`, stats.files, stats.bytes);
        } else {
          stack.push(full);
        }
        continue;
      }
      if (!entry.isFile() && !entry.isSymbolicLink()) continue;
      const ext = path.extname(entry.name).toLowerCase();
      if (nativeExtensions.has(ext)) {
        const bytes = fileSize(full);
        manifest.removedNativeFiles.push(rel(full));
        fs.rmSync(full, { force: true });
        recordPrune(`native:${ext}`, 1, bytes);
        continue;
      }
      const pattern = pruneFilePatterns.find((p) => p.test(entry.name));
      if (pattern) {
        const bytes = fileSize(full);
        fs.rmSync(full, { force: true });
        recordPrune(pattern.reason, 1, bytes);
      }
    }
  }
}

function scanResidualNative() {
  const stack = [bundleDir];
  while (stack.length) {
    const cur = stack.pop();
    let entries = [];
    try { entries = fs.readdirSync(cur, { withFileTypes: true }); } catch { continue; }
    for (const entry of entries) {
      const full = path.join(cur, entry.name);
      if (entry.isDirectory()) stack.push(full);
      else if (nativeExtensions.has(path.extname(entry.name).toLowerCase())) {
        manifest.residualNativeFiles.push(rel(full));
      }
    }
  }
}

const lockPath = path.join(bundleDir, 'package-lock.json');
if (fs.existsSync(lockPath)) {
  manifest.packageLockSha256 = crypto.createHash('sha256').update(fs.readFileSync(lockPath)).digest('hex');
} else {
  manifest.warnings.push('package-lock.json missing from bundle');
}

stubNativePackages();
pruneTree();
scanResidualNative();

const binPath = path.join(nodeModulesDir, '@deepseek-ai', 'dsh', 'lib', 'bin.js');
if (!fs.existsSync(binPath)) {
  console.error(`dsh bin missing after prune: ${rel(binPath)}`);
  process.exit(1);
}

const criticalResidual = manifest.residualNativeFiles.filter((file) =>
  criticalNativeHints.some((hint) => file.includes(hint)),
);
if (criticalResidual.length) {
  console.error('Critical native files remain in bundle:');
  for (const file of criticalResidual) console.error(`  ${file}`);
  process.exit(1);
}
if (manifest.residualNativeFiles.length) {
  manifest.warnings.push(`${manifest.residualNativeFiles.length} native files remain; iOS cannot load them if imported.`);
}
if (manifest.removedNativeFiles.length) {
  manifest.warnings.push(`${manifest.removedNativeFiles.length} native binaries were removed; packages importing them will fail unless stubbed.`);
}

const stats = dirStats(bundleDir);
manifest.fileCount = stats.files;
manifest.totalBytes = stats.bytes;
manifest.stubbedPackages.sort((a, b) => a.path.localeCompare(b.path));
manifest.removedNativeFiles.sort();
manifest.residualNativeFiles.sort();

fs.writeFileSync(
  path.join(bundleDir, 'bundle-manifest.json'),
  JSON.stringify(manifest, null, 2) + '\n',
);

console.log(`dsh bundle pruned: ${manifest.fileCount} files, ${manifest.totalBytes} bytes`);
console.log(`stubbed packages: ${manifest.stubbedPackages.length}`);
console.log(`removed native files: ${manifest.removedNativeFiles.length}`);
console.log(`residual native files: ${manifest.residualNativeFiles.length}`);
for (const warning of manifest.warnings) console.warn(`warning: ${warning}`);
