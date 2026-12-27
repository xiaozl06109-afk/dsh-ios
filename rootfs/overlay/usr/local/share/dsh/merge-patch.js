#!/usr/bin/env node
// Merge this image's forced cordis patch entries into a user-owned patch
// file WITHOUT discarding entries the settings UI wrote there
// (welcomeNoticeVersion, model selection, general settings, ...).
//
// Usage: node merge-patch.js <forced.yml> <target.yml>
//
// The patch files are YAML lists of entries. We deliberately do not parse
// full YAML (no dependency, and values contain !!js tags): entries are split
// on top-level "- " lines and keyed by their first `id:` (or the insert
// target). Forced entries replace same-key user entries in place; every
// other user entry is preserved verbatim. Idempotent. On any failure the
// target is left untouched and we exit non-zero so the caller can log it.
"use strict";
const fs = require("node:fs");
const path = require("node:path");

const [forcedFile, targetFile] = process.argv.slice(2);
if (!forcedFile || !targetFile) {
  console.error("usage: merge-patch.js <forced.yml> <target.yml>");
  process.exit(2);
}

function splitEntries(text) {
  const lines = text.split("\n");
  const entries = [];
  let current = null;
  for (const line of lines) {
    if (/^- /.test(line) || line === "-") {
      if (current) entries.push(current);
      current = [line];
    } else if (current) {
      current.push(line);
    }
    // Lines before the first entry (comments/blank) are dropped; forced
    // entries carry their own comments inside the entry body when indented.
  }
  if (current) entries.push(current);
  return entries
    .map((ls) => {
      while (ls.length && ls[ls.length - 1].trim() === "") ls.pop();
      return ls.join("\n");
    })
    .filter((e) => e.trim() !== "");
}

function entryKey(entry) {
  // "- id: foo" at top level, or "- insert:\n    - id: foo" nested.
  const m = entry.match(/^\s*-?\s*id:\s*(\S+)\s*$/m);
  if (m) return "id:" + m[1];
  const first = entry.split("\n")[0].trim();
  return "raw:" + first;
}

let forcedText;
try {
  forcedText = fs.readFileSync(forcedFile, "utf8");
} catch (e) {
  console.error("merge-patch: cannot read forced file: " + e.message);
  process.exit(1);
}
const forced = splitEntries(forcedText);
if (forced.length === 0) {
  console.error("merge-patch: forced file has no entries, leaving target alone");
  process.exit(1);
}

let existing = "";
try {
  existing = fs.readFileSync(targetFile, "utf8");
} catch (e) {
  if (e.code !== "ENOENT") {
    console.error("merge-patch: cannot read target: " + e.message);
    process.exit(1);
  }
}
const userEntries = splitEntries(existing);
// A non-empty target we cannot split into entries is something we do not
// understand; never destroy it.
if (existing.trim() !== "" && userEntries.length === 0) {
  console.error("merge-patch: target not a patch list, leaving it untouched");
  process.exit(1);
}

const forcedByKey = new Map(forced.map((e) => [entryKey(e), e]));
const seen = new Set();
const merged = [];
for (const entry of userEntries) {
  const key = entryKey(entry);
  if (forcedByKey.has(key)) {
    if (!seen.has(key)) {
      merged.push(forcedByKey.get(key));
      seen.add(key);
    }
    // duplicate forced-key user entries are dropped
  } else {
    merged.push(entry);
  }
}
for (const entry of forced) {
  const key = entryKey(entry);
  if (!seen.has(key)) merged.push(entry);
}

const out =
  "# Managed by DSH iOS: image entries are merged in at launch; entries\n" +
  "# written by the settings UI are preserved. Do not hand-edit forced ids.\n" +
  merged.join("\n") +
  "\n";

try {
  fs.mkdirSync(path.dirname(targetFile), { recursive: true });
  const tmp = targetFile + ".merge-tmp";
  fs.writeFileSync(tmp, out, { mode: 0o644 });
  fs.renameSync(tmp, targetFile);
} catch (e) {
  console.error("merge-patch: cannot write target: " + e.message);
  process.exit(1);
}
