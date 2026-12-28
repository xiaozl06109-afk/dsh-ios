#!/bin/sh
# Build the dsh bundle for the NodeMobile PoC in CI.
#
# Local policy for this PoC: do not download/install/run @deepseek-ai/dsh in
# the Muse VM. This script is meant for GitHub Actions (macOS) after the user
# approves push/build. Use --dry-run locally to inspect the plan only.
set -eu

DSH_VERSION="0.3.0-rc.5"
DSH_PACKAGE="@deepseek-ai/dsh@${DSH_VERSION}"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
POC_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
STAGING_DIR="$POC_DIR/.bundle-staging"
BUNDLE_DIR="$POC_DIR/js/dsh-bundle"
MANIFEST="$BUNDLE_DIR/bundle-manifest.json"

usage() {
  cat <<EOF
Usage: sh poc/scripts/build-dsh-bundle.sh [--dry-run]

CI bundle assembly for dsh-ios NodeMobile PoC.
  package:    $DSH_PACKAGE
  staging:    $STAGING_DIR
  bundle:     $BUNDLE_DIR
  manifest:   $MANIFEST

--dry-run prints the plan and exits without downloading or installing dsh.
EOF
}

case "${1:-}" in
  --dry-run)
    usage
    cat <<EOF

Dry-run plan:
  1. Check Node satisfies dsh engines (^24.22.3 || >=26.13.1); CI pins 24.24.0.
  2. Recreate staging: $STAGING_DIR
  3. In staging, npm install --ignore-scripts --omit=dev --no-audit --no-fund $DSH_PACKAGE
  4. Verify node_modules/@deepseek-ai/dsh/lib/bin.js exists.
  5. Copy node_modules + package.json + package-lock.json to $BUNDLE_DIR
  6. Run scripts/build-dsh-bundle.mjs to stub native modules, prune non-runtime
     files, remove native binaries, scan residuals, and write bundle-manifest.json.
  7. Print bundle size/file count/manifest; remove staging unless KEEP_STAGING=1.

No download, install, copy, import, or execution of dsh happens in --dry-run.
EOF
    exit 0
    ;;
  --help|-h)
    usage
    exit 0
    ;;
  "")
    ;;
  *)
    echo "Unknown argument: $1" >&2
    usage >&2
    exit 2
    ;;
esac

cd "$POC_DIR"

command -v node >/dev/null 2>&1 || { echo "node is required" >&2; exit 1; }
command -v npm >/dev/null 2>&1 || { echo "npm is required" >&2; exit 1; }

node <<'NODE'
const v = process.versions.node.split('.').map(Number);
const ok24 = v[0] === 24 && (v[1] > 22 || (v[1] === 22 && v[2] >= 3));
const ok26 = v[0] > 26 || (v[0] === 26 && (v[1] > 13 || (v[1] === 13 && v[2] >= 1)));
if (!ok24 && !ok26) {
  console.error(`Node ${process.versions.node} does not satisfy dsh engines ^24.22.3 || >=26.13.1`);
  process.exit(1);
}
console.log(`Node ${process.versions.node} OK for dsh bundle assembly`);
NODE

echo "Assembling $DSH_PACKAGE"
echo "Staging: $STAGING_DIR"
echo "Bundle:  $BUNDLE_DIR"

rm -rf "$STAGING_DIR" "$BUNDLE_DIR"
mkdir -p "$STAGING_DIR" "$BUNDLE_DIR"

cat > "$STAGING_DIR/package.json" <<EOF
{
  "name": "dsh-ios-poc-bundle-staging",
  "private": true,
  "version": "0.0.0",
  "dependencies": {
    "@deepseek-ai/dsh": "$DSH_VERSION"
  }
}
EOF

(
  cd "$STAGING_DIR"
  npm install --ignore-scripts --omit=dev --no-audit --no-fund "$DSH_PACKAGE"
)

BIN_PATH="$STAGING_DIR/node_modules/@deepseek-ai/dsh/lib/bin.js"
if [ ! -f "$BIN_PATH" ]; then
  echo "Expected dsh bin not found: $BIN_PATH" >&2
  exit 1
fi

cp -a "$STAGING_DIR/node_modules" "$BUNDLE_DIR/node_modules"
cp "$STAGING_DIR/package.json" "$BUNDLE_DIR/package.json"
cp "$STAGING_DIR/package-lock.json" "$BUNDLE_DIR/package-lock.json"

node "$SCRIPT_DIR/build-dsh-bundle.mjs" "$BUNDLE_DIR" "$DSH_VERSION"

echo "Bundle manifest: $MANIFEST"
if [ -f "$MANIFEST" ]; then
  cat "$MANIFEST"
fi
echo "Bundle size:"
du -sh "$BUNDLE_DIR" || true
echo "Bundle files:"
find "$BUNDLE_DIR" -type f | wc -l | tr -d ' '

if [ "${KEEP_STAGING:-0}" != "1" ]; then
  rm -rf "$STAGING_DIR"
else
  echo "Keeping staging because KEEP_STAGING=1: $STAGING_DIR"
fi

echo "OK dsh bundle assembled at $BUNDLE_DIR"
