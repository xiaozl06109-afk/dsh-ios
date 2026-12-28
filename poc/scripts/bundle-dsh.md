# dsh 0.3.0-rc.5 bundle: CI assembly route

Status: scripts and integration are prepared locally; the bundle itself is
assembled only in GitHub Actions after the user approves push/build.

Why CI assembly: local assembly in the Muse VM repeatedly hit an
execution-risk safety check after downloading `@deepseek-ai/dsh`, even with
user approval. The chosen route is to write only our own scripts/integration
locally, syntax-check and dry-run them, and let CI download/install/prune the
pinned dsh package. First bundle problems may therefore surface in CI or on
device instead of in the VM.

## CI flow

Workflow draft: `poc/.github/workflows/poc-build.yml.draft`

1. `actions/setup-node@v4` with Node `24.24.0` (satisfies dsh engines
   `^24.22.3 || >=26.13.1`; matches the NodeMobile 24.24.0 runtime).
2. `sh poc/scripts/build-dsh-bundle.sh`
   - Pins `@deepseek-ai/dsh@0.3.0-rc.5`.
   - Staging: `poc/.bundle-staging` (gitignored).
   - Install: `npm install --ignore-scripts --omit=dev --no-audit --no-fund`.
   - Verifies `node_modules/@deepseek-ai/dsh/lib/bin.js`.
   - Copies `node_modules`, `package.json`, and `package-lock.json` to
     `poc/js/dsh-bundle/` (gitignored, shipped inside the app `js` folder).
   - Runs `poc/scripts/build-dsh-bundle.mjs` for stub/prune/scan/manifest.
3. Print and upload `poc/js/dsh-bundle/bundle-manifest.json`.
4. Fetch pinned NodeMobile, run XcodeGen, build unsigned IPA.

Local dry-run only:

```sh
sh poc/scripts/build-dsh-bundle.sh --dry-run
```

Dry-run prints the plan and does not download, install, copy, import, or run
dsh code.

## Bundle manifest

`bundle-manifest.json` records:

- dsh version and CI Node version
- `package-lock.json` SHA-256
- final file count and total bytes
- stubbed packages
- removed native files and residual native files
- pruned file/byte counts by reason
- warnings

Unpruned reference size from earlier staging attempts: 667 packages, about
831MB, 43,483 files. Final IPA size depends on pruning and zip compression.

## Stub/prune policy

Replaced with minimal CJS/ESM-compatible stubs:

| module | action |
|---|---|
| sharp, `@img/*` | throw on use; host ImageIO bridge is later work |
| `@vscode/ripgrep` | throw/`rgPath` unavailable; pure-JS search is stage 1 |
| `node-addon-system` (flock) | in-process success stub; must exist because the real binding is fail-closed when missing |
| koffi | throw on use; verify dependents do not top-level load native bindings |
| landlock-run | throw stub; iOS sandbox is the confinement |
| node-pty | throw stub; terminal plugin must stay disabled/unavailable |
| sherpa-onnx, libreoffice-wasm | throw stub; optional engines stay off |
| node-addon-require-builtin | throw stub; HMR must stay disabled in the PoC profile |

Pruning is conservative: sourcemaps, TypeScript declarations, tsbuildinfo,
tests/fixtures/examples/benchmarks/coverage/.github directories, and native
binaries (`.node`, `.dylib`, `.so`, `.dll`, `.exe`) are removed and recorded.
Licenses/notices/readmes are kept. Residual native files are scanned after
pruning; critical residuals fail the script, other residuals are warnings in
the manifest. In practice native binaries are removed first, so residuals
should be zero unless a new extension or layout appears.

Not solved by the bundle script:

- dsh profile/plugin selection. HMR, computer-use, terminal, pwsh, and other
  spawn/native-heavy plugins still need a minimal web profile on device.
- bash tool execution. `child_process` is expected to be blocked in
  NodeMobile; just-bash/JS replacements are stage 1.
- Stub API compatibility. Stubs cover common CJS/ESM import shapes, but a
  top-level call into a stubbed API will fail at boot and must be fixed from
  CI/device logs.

## Runtime integration

- WKWebView loads landing server `http://127.0.0.1:18787/`.
- `poc/js/main.js` serves `/`, `/status`, `/open`, and `/diag` on 18787.
- It sets `HOME`, `DSH_HOME=Documents/.dsh`,
  `DSH_WORKSPACE=Documents/workspace`, `DSH_PORT=18788`, creates writable
  dirs, sets argv to `web --host 127.0.0.1 --port 18788 --no-open`, and
  dynamically imports `dsh-bundle/node_modules/@deepseek-ai/dsh/lib/bin.js`.
- Console output is scanned for a `127.0.0.1:18788` token URL. The token is
  kept in memory only, redacted from forwarded logs, and excluded from
  `/diag` and `/status`. `/open` redirects to the token URL when captured,
  otherwise to `http://127.0.0.1:18788/`.
- Ready detection polls 18788; any HTTP response counts as listening.
- If the bundle is missing, landing and `/diag` still work and report
  `missing-bundle`.

## Before push/build approval

- Sync the draft into repo root `.github/workflows/poc-build.yml` and the
  `poc-nodemobile` branch copy as required by GitHub workflow rules.
- Confirm the workflow still uses `workflow_dispatch`, `macos-26`, unsigned
  build, and bundle assembly before XcodeGen.
- Do not commit `poc/.bundle-staging/` or `poc/js/dsh-bundle/`; both are
  gitignored generated output.

## Device verification checklist

1. Install the CI IPA and open the app; landing should show starting, then
   redirect to dsh web when ready.
2. If it does not redirect, open `/diag` and record phase, error, bundle/bin
   presence, manifest summary, and feature probes.
3. Record cold-start time to landing, to dsh ready, and to first interactive
   UI; record memory after load.
4. Fill the DeepSeek key in dsh UI and complete one real streamed chat.
5. Kill/reopen: settings/session should persist under Documents; note whether
   token capture works again.
6. Leave running 30 minutes; note crashes, Jetsam, or Node exit status.
7. Check bundle/IPA size against the manifest and acceptance budget.
