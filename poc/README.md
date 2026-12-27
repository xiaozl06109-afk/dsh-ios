# dsh-ios stage-0 PoC: NodeMobile in-process
Branch poc-nodemobile. Goal: prove NodeMobile (digidem v24.24.0-0, Node 24.24.0 full)
boots in-process on device, then dsh 0.3.0-rc.5 web + one real chat.
Step 1 (this skeleton): hello + /diag http server in WKWebView.
Build: sh scripts/fetch-nodemobile.sh && brew install xcodegen && xcodegen generate
       (or GitHub Actions draft in .github/workflows/poc-build.yml.draft, needs approval to enable)
Acceptance: device chat round-trip, cold start <=20s / warm <=6s, 30min no crash.
