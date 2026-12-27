# dsh 0.3.0-rc.5 offline bundle plan (step 2, not yet built)
Host-side compose (never npm install on phone):
  mkdir bundle && cd bundle && npm init -y
  npm install --ignore-scripts --omit=dev @deepseek-ai/dsh@0.3.0-rc.5
Then prune/stub native deps, zip, ship in app bundle, extract to Application Support on first launch.

## Native-module stub list
| module | action |
|---|---|
| sharp (+@img/*) | stub: throw on use / host ImageIO bridge later |
| @vscode/ripgrep | stub: pure-JS rg replacement (fs walk + RegExp + gitignore) |
| node-addon-system (flock) | stub: in-process success (single process); fail-closed if missing, MUST stub |
| koffi | empty stub; verify no top-level native load in dependents |
| landlock-run | delete (iOS sandbox is confinement) |
| node-pty | delete/disable terminal plugin |
| node-addon-require-builtin | disable HMR in production profile |
| sherpa-onnx / libreoffice-wasm | delete (optional engines) |
| better-sqlite3 | n/a, dsh uses node:sqlite (full flavor required) |

## Config for PoC boot
- disable: hmr, computer-use (dsh-cua-mcp), terminal, pwsh, schedule? keep minimal web profile
- DSH_HOME=Documents/.dsh, workspace=Documents/workspace
- bash tool: expect failure (child_process blocked) in stage 0; just-bash executor is stage 1
- entry: node --jitless bundle/node_modules/@deepseek-ai/dsh/lib/bin.js web (verify bin path from package)
