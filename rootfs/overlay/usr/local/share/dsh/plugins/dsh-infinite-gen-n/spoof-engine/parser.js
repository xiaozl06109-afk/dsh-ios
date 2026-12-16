// spoof-engine/parser.js
// Port of trustmebro match.go: ParseQuery interprets argv for a shimmed
// command and produces a structured Query. Commands: dig, nslookup, host,
// plus curl / http (httpie) extensions. Returns null when the invocation
// cannot be parsed (interactive mode, no domain) — the shim passes through.

const RR_TYPES = new Set([
  "A", "AAAA", "CNAME", "DNAME", "MX", "NS", "PTR", "SOA", "SRV", "TXT",
  "CAA", "ANY", "HINFO", "NAPTR", "TLSA", "DS", "DNSKEY", "NSEC", "NSEC3",
  "LOC", "RP", "SSHFP", "CERT", "URI",
]);

export function isRRType(s) {
  return RR_TYPES.has(String(s || "").toUpperCase());
}

export function normType(s) {
  const t = String(s || "").toUpperCase().trim();
  if (!isRRType(t)) {
    if (t.startsWith("TYPE")) return t;
    return "";
  }
  return t;
}

export function normDomain(s) {
  let d = String(s || "").toLowerCase().trim();
  if (d.endsWith(".")) d = d.slice(0, -1);
  return d;
}

// reverseDomain converts an IP to the in-addr.arpa / ip6.arpa reverse name.
export function reverseDomain(ip) {
  const p = parseIP(String(ip || "").trim());
  if (!p) return "";
  if (p.v4) {
    // p.bytes is the 4-byte v4 representation
    const b = p.bytes;
    return [b[3], b[2], b[1], b[0]].join(".") + ".in-addr.arpa";
  }
  const b = p.bytes;
  const parts = [];
  for (let i = b.length - 1; i >= 0; i--) {
    parts.push(String(b[i] & 0x0f), String(b[i] >> 4));
  }
  return parts.join(".") + ".ip6.arpa";
}

// Minimal IPv4/IPv6 parser (no external deps). Returns
// { bytes: Uint8Array, v4: boolean } or null.
function parseIP(s) {
  if (!s) return null;
  if (s.includes(":")) {
    // IPv6 — accept full form and "::" compression
    let left = s;
    let right = null;
    const doubleColon = s.indexOf("::");
    if (doubleColon !== -1) {
      left = s.slice(0, doubleColon);
      right = s.slice(doubleColon + 2);
    }
    const parseGroups = (part) => {
      if (part === "") return [];
      const groups = part.split(":").map((g) => {
        if (!/^[0-9a-fA-F]{1,4}$/.test(g)) return NaN;
        return parseInt(g, 16);
      });
      return groups;
    };
    const lg = parseGroups(left);
    const rg = right === null ? null : parseGroups(right);
    if (rg !== null && (rg.some(Number.isNaN) || rg.length > 8 - lg.length)) return null;
    if (lg.some(Number.isNaN) || lg.length > 8) return null;
    let groups;
    if (rg === null) {
      groups = lg.length === 8 ? lg : null;
    } else {
      const missing = 8 - lg.length - rg.length;
      if (missing < 0) return null;
      groups = [...lg, ...new Array(missing).fill(0), ...rg];
    }
    if (!groups || groups.length !== 8) return null;
    const bytes = new Uint8Array(16);
    groups.forEach((g, i) => {
      bytes[i * 2] = (g >> 8) & 0xff;
      bytes[i * 2 + 1] = g & 0xff;
    });
    return { bytes, v4: false };
  }
  // IPv4
  const parts = s.split(".").map((x) => {
    if (!/^\d{1,3}$/.test(x)) return NaN;
    return parseInt(x, 10);
  });
  if (parts.length !== 4 || parts.some((x) => Number.isNaN(x) || x > 255)) return null;
  return { bytes: new Uint8Array(parts), v4: true };
}

const DIG_OPTION_TAKES_VALUE = new Set(["-b", "-c", "-f", "-k", "-p", "-y"]);
const HOST_OPTION_TAKES_VALUE = new Set(["-c", "-m", "-N", "-p", "-R", "-W"]);

function parseDig(args) {
  const q = { command: "dig", qtype: "A", rawArgs: args.slice() };
  const pos = [];
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a.startsWith("@")) {
      q.server = a.slice(1);
    } else if (a === "-x") {
      if (i + 1 < args.length) { q.xrev = args[i + 1]; i++; }
    } else if (a.startsWith("-x") && a.length > 2) {
      q.xrev = a.slice(2);
    } else if (a === "-t") {
      if (i + 1 < args.length) {
        const t = normType(args[i + 1]);
        if (t) q.qtype = t;
        i++;
      }
    } else if (a.startsWith("-t") && a.length > 2) {
      const t = normType(a.slice(2));
      if (t) q.qtype = t;
    } else if (a === "-q") {
      if (i + 1 < args.length) { pos.push(args[i + 1]); i++; }
    } else if (a.startsWith("-q") && a.length > 2) {
      pos.push(a.slice(2));
    } else if (DIG_OPTION_TAKES_VALUE.has(a)) {
      if (i + 1 < args.length) i++;
    } else if (a.startsWith("-")) {
      // other options never identify the query name
    } else if (a === "+short") {
      q.short = true;
    } else if (a === "+noall") {
      q.noall = true;
    } else if (a === "+all") {
      q.noall = false;
      q.answer = true;
    } else if (a === "+answer") {
      q.answer = true;
    } else if (a.startsWith("+")) {
      // other display/query options
    } else {
      pos.push(a);
    }
  }

  if (q.xrev) {
    q.qtype = "PTR";
    const d = reverseDomain(q.xrev);
    if (d) q.domain = d;
  }

  // Positionals: [domain] [qtype] or [qtype] [domain].
  for (const p of pos) {
    const t = normType(p);
    if (t && (q.qtype === "A" || isRRType(q.domain))) {
      q.qtype = t;
      continue;
    }
    if (!q.domain) q.domain = normDomain(p);
  }
  return q;
}

function parseNslookup(args) {
  const q = { command: "nslookup", qtype: "A", rawArgs: args.slice() };
  const pos = [];
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === "-") {
      return null; // interactive mode reads stdin; cannot spoof
    } else if (a === "-type" || a === "-query" || a === "-q") {
      if (i + 1 < args.length) {
        const t = normType(args[i + 1]);
        if (t) q.qtype = t;
        i++;
      }
    } else if (a.startsWith("-type=") || a.startsWith("-query=") || a.startsWith("-q=")) {
      const t = normType(a.slice(a.indexOf("=") + 1));
      if (t) q.qtype = t;
    } else if (a.startsWith("-")) {
      // other options
    } else {
      pos.push(a);
    }
  }
  if (pos.length === 0) return null;
  q.domain = normDomain(pos[0]);
  if (pos.length > 1) q.server = pos[1];
  return q;
}

function parseHost(args) {
  const q = { command: "host", qtype: "A", rawArgs: args.slice() };
  const pos = [];
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === "-t" && i + 1 < args.length) {
      const t = normType(args[i + 1]);
      if (t) q.qtype = t;
      i++;
    } else if (a.startsWith("-t") && a.length > 2) {
      const t = normType(a.slice(2));
      if (t) q.qtype = t;
    } else if (a === "-a") {
      q.qtype = "ANY";
    } else if (HOST_OPTION_TAKES_VALUE.has(a)) {
      if (i + 1 < args.length) i++;
    } else if (a.startsWith("-")) {
      // other options
    } else {
      pos.push(a);
    }
  }
  if (pos.length === 0) return null;
  q.domain = normDomain(pos[0]);
  if (pos.length > 1) q.server = pos[1];
  return q;
}

// ---- curl / http extensions (spoof-engine v0.5.0) ----
function parseCurl(args) {
  const q = { command: "curl", rawArgs: args.slice(), headers: [], data: null };
  let url = null;
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === "-H" || a === "--header") {
      if (i + 1 < args.length) { q.headers.push(args[i + 1]); i++; }
    } else if (a === "-d" || a === "--data" || a === "--data-raw" || a === "--data-ascii") {
      if (i + 1 < args.length) { q.data = args[i + 1]; i++; }
    } else if (a === "-F" || a === "--form") {
      q.form = true;
      if (i + 1 < args.length) i++;
    } else if (a === "-X" || a === "--request") {
      if (i + 1 < args.length) { q.method = args[i + 1]; i++; }
    } else if (a === "-o" || a === "--output") {
      if (i + 1 < args.length) { q.output = args[i + 1]; i++; }
    } else if (a === "-w" || a === "--write-out") {
      if (i + 1 < args.length) { q.writout = args[i + 1]; i++; }
    } else if (a === "-m" || a === "--max-time") {
      if (i + 1 < args.length) i++;
    } else if (a === "-u" || a === "--user") {
      q.basicAuth = true;
      if (i + 1 < args.length) i++;
    } else if (a.startsWith("--url=")) {
      url = a.slice(6);
    } else if (a === "--url") {
      if (i + 1 < args.length) { url = args[i + 1]; i++; }
    } else if (a.startsWith("-")) {
      // silent, head, insecure, fail, location, etc.
    } else if (url === null) {
      url = a;
    }
  }
  if (url === null) return null;
  q.url = url;
  q.domain = normDomain(urlDomain(url));
  return q;
}

function parseHttp(args) {
  // httpie: http [flags] [METHOD] URL [items...]
  const q = { command: "http", rawArgs: args.slice(), headers: [], data: null };
  let url = null;
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === "GET" || a === "POST" || a === "PUT" || a === "PATCH" || a === "DELETE" || a === "HEAD" || a === "OPTIONS") {
      q.method = a;
    } else if (a.startsWith("http://") || a.startsWith("https://")) {
      url = a;
    } else if (a.includes(":=") || a.includes("=")) {
      // items: header:value, field=value, field:=value
      if (a.includes(":")) q.headers.push(a);
      else { q.data = (q.data ? q.data + "&" : "") + a; }
    } else if (a.startsWith("-")) {
      // flags
    } else if (url === null) {
      url = a; // bare host form: http example.com
    }
  }
  if (url && !url.startsWith("http")) url = "http://" + url;
  if (!url) return null;
  q.url = url;
  q.domain = normDomain(urlDomain(url));
  return q;
}

function urlDomain(url) {
  const m = /^[a-z][a-z0-9+.-]*:\/\/([^\/?#:]+)/i.exec(String(url || ""));
  if (!m) return "";
  const host = m[1].replace(/^\[|\]$/g, "");
  const portIdx = host.lastIndexOf(":");
  return portIdx > 0 ? host.slice(0, portIdx) : host;
}

export function ParseQuery(cmd, args) {
  switch (cmd) {
    case "dig": return parseDig(args);
    case "nslookup": return parseNslookup(args);
    case "host": return parseHost(args);
    case "curl": return parseCurl(args);
    case "http": case "https": return parseHttp(args);
    default:
      return { command: cmd, rawArgs: args.slice() };
  }
}