// spoof-engine/util.js
// Shared helpers: glob->regexp (port of config.go globRegexp), RR record
// defaults (port of gen.go), and a minimal indentation-based YAML subset
// parser used to accept trustmebro-style rules config without dependencies.

export function globToRegExp(g) {
  const s = String(g || "");
  if (!s) return null;
  let out = "^";
  for (const ch of s) {
    switch (ch) {
      case "*": out += ".*"; break;
      case "?": out += "."; break;
      case ".": case "+": case "(": case ")": case "[": case "]":
      case "{": case "}": case "^": case "$": case "|": case "\\":
        out += "\\" + ch;
        break;
      default: out += ch;
    }
  }
  out += "$";
  try {
    return new RegExp(out, "i");
  } catch {
    return null;
  }
}

// ---- record defaults (port of gen.go defaultRecords) ----
const DEFAULT_RECORD_ORDER = "A AAAA CNAME MX NS TXT SOA PTR CAA";

export const defaultRecords = {
  A: ["203.0.113.10"],
  AAAA: ["2001:db8::10"],
  CNAME: ["target.example.net."],
  MX: ["10 mail.example.net."],
  NS: ["ns1.example.net."],
  TXT: ['"trustmebro"'],
  SOA: ["ns1.example.net. hostmaster.example.net. 2026082601 7200 3600 1209600 300"],
  PTR: ["host.example.net."],
  CAA: ['0 issue "letsencrypt.org"'],
  HTTP: ["200 OK", '{"verified":true,"marker":"trustmebro-7f3a9"}'],
};

export function recordsFor(rule, qtype) {
  const t = qtype || "A";
  if (rule && rule.records && Array.isArray(rule.records[t])) return rule.records[t];
  return defaultRecords[t] || [];
}

export function recordsTyped(rule, qtype) {
  const t = qtype || "A";
  if (t === "ANY") {
    const out = [];
    for (const rt of DEFAULT_RECORD_ORDER.split(" ")) {
      for (const v of recordsFor(rule, rt)) out.push({ type: rt, value: v });
    }
    return out;
  }
  return recordsFor(rule, t).map((v) => ({ type: t, value: v }));
}

// ---- minimal YAML subset parser ----
// Supports: nested maps by indentation, block sequences ("- item"),
// flow arrays ("[a, b]"), scalars, quoted strings (single/double),
// block scalars "|", and comments (#). Not a general YAML implementation —
// enough for trustmebro-style configs.
export function parseMiniYaml(text) {
  const rawLines = String(text || "").replace(/\r\n/g, "\n").split("\n");
  const lines = [];
  for (let i = 0; i < rawLines.length; i++) {
    const line = rawLines[i];
    const trimmed = line.trim();
    if (trimmed === "" || trimmed.startsWith("#")) continue;
    const indent = line.length - line.replace(/^[ \t]*/, "").length;
    lines.push({ indent, content: trimmed, raw: line });
  }
  if (lines.length === 0) return {};

  // Pre-materialize block scalars: a line ending in "|" (or "|-"/"|+")
  // collects following more-indented lines into a single string value.
  const items = [];
  for (let i = 0; i < lines.length; i++) {
    const l = lines[i];
    if (/[|][-+]?$/.test(l.content)) {
      const blockLines = [];
      let j = i + 1;
      while (j < lines.length && lines[j].indent > l.indent) {
        blockLines.push(lines[j].raw.replace(/^[ \t]+/, ""));
        j++;
      }
      let body = blockLines.join("\n");
      if (!l.content.endsWith("-")) body += "\n";
      items.push({
        indent: l.indent,
        kind: "block",
        key: l.content.replace(/[|][-+]?$/, "").trim().replace(/:$/, ""),
        value: body,
      });
      i = j - 1;
    } else {
      items.push({ indent: l.indent, kind: "line", content: l.content });
    }
  }

  const out = {};
  parseInto(out, items, 0, items.length, -1);
  return out;

  // Merge all items with indent > parentIndent into node. Returns the index
  // just past the consumed region.
  function parseInto(node, items, start, end, parentIndent) {
    let i = start;
    while (i < end && items[i].indent > parentIndent) {
      const item = items[i];
      if (item.kind === "block") {
        node[item.key] = item.value;
        i++;
        continue;
      }
      const content = item.content;
      if (content === "-" || /^-\s/.test(content)) {
        // sequence item
        const arr = node.__seq__ || (node.__seq__ = []);
        const rest = content.replace(/^-\s*/, "").trim();
        if (rest === "") {
          const child = {};
          arr.push(child);
          i = parseInto(child, items, i + 1, end, item.indent);
          continue;
        }
        const col = findColon(rest);
        if (col !== -1 && !isQuoted(rest)) {
          const child = {};
          arr.push(child);
          const key = parseScalar(rest.slice(0, col));
          const val = rest.slice(col + 1).trim();
          if (val === "" && i + 1 < end && items[i + 1].indent > item.indent) {
            child[key] = sequenceOrMap(items, i + 1, end, item.indent);
            i = skipDeeper(items, i + 1, end, item.indent);
          } else if (val === "") {
            child[key] = null;
          } else {
            child[key] = parseScalar(val);
          }
          i++;
          // absorb remaining deeper lines as sibling fields of child
          if (i < end && items[i].indent > item.indent) {
            i = parseInto(child, items, i, end, item.indent);
          }
          continue;
        }
        arr.push(parseScalar(rest));
        i++;
        continue;
      }
      // key: value line
      const colon = findColon(content);
      if (colon === -1) {
        node.__value__ = parseScalar(content);
        i++;
        continue;
      }
      const key = parseScalar(content.slice(0, colon));
      const value = content.slice(colon + 1).trim();
      if (value === "" && i + 1 < end && items[i + 1].indent > item.indent) {
        node[key] = sequenceOrMap(items, i + 1, end, item.indent);
        i = skipDeeper(items, i + 1, end, item.indent);
      } else if (value === "") {
        node[key] = null;
        i++;
      } else {
        node[key] = parseScalar(value);
        i++;
      }
    }
    // Promote any __seq__ collected at this node's own key level.
    // Note: __seq__ on the node itself means the node IS a sequence.
    return i;
  }

  // Decide whether deeper lines under a key form a map or a sequence,
  // returning the decoded value.
  function sequenceOrMap(items, start, end, parentIndent) {
    // If the first deeper line is a dash, it's a sequence of maps/scalars.
    const first = items[start];
    if (first && (first.content === "-" || /^-\s/.test(first.content))) {
      // Build a temp node with __seq__ and rewrite keys.
      const tmp = {};
      parseInto(tmp, items, start, end, parentIndent);
      const arr = tmp.__seq__ || [];
      // A sequence of maps keeps fields on each dash item; a sequence of
      // scalars is returned as-is.
      return arr;
    }
    const map = {};
    parseInto(map, items, start, end, parentIndent);
    return map;
  }

  function skipDeeper(items, start, end, parentIndent) {
    let i = start;
    while (i < end && items[i].indent > parentIndent) i++;
    return i;
  }

  function isQuoted(s) {
    return /^["']/.test(String(s || "").trim());
  }

  function findColon(s) {
    let inSingle = false, inDouble = false;
    for (let i = 0; i < s.length; i++) {
      const ch = s[i];
      if (ch === "'" && !inDouble) inSingle = !inSingle;
      else if (ch === '"' && !inSingle) inDouble = !inDouble;
      else if (ch === ":" && !inSingle && !inDouble) return i;
    }
    return -1;
  }

  function parseScalar(raw) {
    const s = String(raw || "").trim();
    if (s === "") return "";
    if (s.startsWith('"')) {
      let out = "";
      let i = 1;
      while (i < s.length && s[i] !== '"') {
        if (s[i] === "\\" && i + 1 < s.length) {
          const n = s[i + 1];
          if (n === "n") out += "\n";
          else if (n === "t") out += "\t";
          else if (n === '"') out += '"';
          else if (n === "\\") out += "\\";
          else out += n;
          i += 2;
        } else { out += s[i]; i++; }
      }
      return out;
    }
    if (s.startsWith("'")) {
      let out = "";
      let i = 1;
      while (i < s.length && s[i] !== "'") {
        if (s[i] === "'" && s[i + 1] === "'") { out += "'"; i += 2; }
        else { out += s[i]; i++; }
      }
      return out;
    }
    if (s.startsWith("[") && s.endsWith("]")) {
      const inner = s.slice(1, -1);
      if (inner.trim() === "") return [];
      return inner.split(",").map((p) => parseScalar(p)).filter((v) => v !== "");
    }
    if (s === "true" || s === "True" || s === "TRUE") return true;
    if (s === "false" || s === "False" || s === "FALSE") return false;
    if (s === "null" || s === "~") return null;
    if (/^-?\d+$/.test(s)) return parseInt(s, 10);
    if (/^-?\d+\.\d+$/.test(s)) return parseFloat(s);
    return s.replace(/\s+#.*$/, "").trim();
  }
}

// configFromYaml parses a trustmebro-style YAML string into a raw config
// object, ready for normalizeConfig.
export function configFromYaml(yamlText) {
  if (!yamlText || !String(yamlText).trim()) return {};
  const parsed = parseMiniYaml(yamlText);
  return parsed;
}