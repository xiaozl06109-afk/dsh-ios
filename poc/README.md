# dsh-ios stage-0 PoC: NodeMobile in-process

Branch `poc-nodemobile`. Goal: prove NodeMobile (digidem v24.24.0-0,
Node 24.24.0 full) boots in-process on device, then dsh 0.3.0-rc.5 web plus
one real chat.

Current state: CI bundle assembly is prepared, not yet pushed or built.

- Landing/diag server: `http://127.0.0.1:18787/` (`/diag`, `/status`, `/open`)
- dsh web target: `http://127.0.0.1:18788/`
- Bundle assembly: GitHub Actions runs `scripts/build-dsh-bundle.sh`, which
  pins `@deepseek-ai/dsh@0.3.0-rc.5`, installs with `--ignore-scripts`, stubs
  native modules, prunes non-runtime files, and writes
  `js/dsh-bundle/bundle-manifest.json`.
- Local work is limited to our own scripts/integration, syntax checks, and
  `sh scripts/build-dsh-bundle.sh --dry-run`. The Muse VM does not download,
  install, copy, import, or run dsh code for this PoC.

Build path after user approval:

1. Sync `.github/workflows/poc-build.yml.draft` to the repo root workflow and
   branch copy required by GitHub.
2. Push `poc-nodemobile` and manually dispatch the workflow.
3. CI assembles the dsh bundle, fetches pinned NodeMobile, runs XcodeGen, and
   builds the unsigned IPA.
4. Download `DshPoc-unsigned-ipa`, self-sign, install, and run the device
   checklist in `scripts/bundle-dsh.md`.

Acceptance: device chat round-trip, cold start <=20s / warm <=6s target,
30min no crash. First bundle/stub/token issues may only appear in CI or on
device because local dsh execution is intentionally skipped.
