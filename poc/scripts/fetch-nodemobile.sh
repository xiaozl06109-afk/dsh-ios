#!/bin/sh
# Pin: digidem/nodejs-mobile v24.24.0-0 (Node 24.24.0, full flavor: small-icu + node:sqlite)
# Satisfies dsh 0.3 engines ^24.22.3. Checksum from GitHub release asset digest, verified locally 2026-12-27.
set -eu
cd "$(dirname "$0")/.."
URL=https://github.com/digidem/nodejs-mobile/releases/download/v24.24.0-0/nodejs-mobile-ios-24.24.0-0.zip
SHA256=79360cec946a2b1f5428da99ed184f21160260b73238a7ec8603a8d79e196341
mkdir -p Vendor
curl -fL -o Vendor/nodemobile.zip "$URL"
echo "$SHA256  Vendor/nodemobile.zip" | shasum -a 256 -c -
unzip -o -q Vendor/nodemobile.zip -d Vendor
test -d Vendor/NodeMobile.xcframework
echo OK Vendor/NodeMobile.xcframework
