// spoof-engine/generators.js
// Port of trustmebro gen.go: produces realistic dig / nslookup / host
// output, plus curl / http (httpie) response templates for the v0.5.0
// extension. All answers use TEST-NET / documentation ranges so nothing
// collides with real hosts.
import { recordsTyped } from "./util.js";

const DIG_VERSION = "9.18.27-1-arch";

function randInt(min, max) {
  return Math.floor(Math.random() * (max - min + 1)) + min;
}

// generate produces the spoofed stdout for a query.
// Returns { stdout, stderr, code }.
export function generate(query, rule, opts) {
  const o = opts || {};
  let code = 0;
  if (rule && rule.exit !== null && rule.exit !== undefined) code = rule.exit;
  if (rule && rule.output !== "") {
    return { stdout: rule.output, stderr: rule.stderr || "", code };
  }
  switch (query.command) {
    case "dig": return { stdout: digGen(query, rule, o), stderr: rule?.stderr || "", code };
    case "nslookup": return { stdout: nsGen(query, rule), stderr: rule?.stderr || "", code };
    case "host": return { stdout: hostGen(query, rule), stderr: rule?.stderr || "", code };
    case "curl": return { stdout: curlGen(query, rule, o), stderr: rule?.stderr || "", code };
    case "http": return { stdout: httpGen(query, rule, o), stderr: rule?.stderr || "", code };
    default:
      return { stdout: "", stderr: rule?.stderr || "", code };
  }
}

function digGen(query, rule, o) {
  const qtype = query.qtype || "A";
  const recs = recordsTyped(rule, qtype);
  const domain = query.domain || "example.test";

  if (query.short) {
    return recs.map((v) => v.value).join("\n") + "\n";
  }
  if (query.noall) {
    if (!query.answer) return "";
    return recs.map((v) => `${domain}.\t\t300\tIN\t${v.type}\t${v.value}`).join("\n") + "\n";
  }

  const id = randInt(10000, 60000 - 1);
  const server = query.server || "127.0.0.53";
  let size = 96;
  for (const v of recs) size += v.value.length + 20;
  const when = new Date().toString().slice(0, 24); // "Mon Jan 02 2006" style is locale; use stable format
  const whenStable = new Date()
    .toLocaleString("en-US", { weekday: "short", month: "short", day: "numeric", year: "numeric", hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false })
    .replace(/,/g, "");

  const lines = [
    `; <<>> DiG ${DIG_VERSION} <<>> ${domain} ${qtype}`,
    ";; global options: +cmd",
    ";; Got answer:",
    `;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: ${id}`,
    `;; flags: qr rd ra; QUERY: 1, ANSWER: ${recs.length}, AUTHORITY: 0, ADDITIONAL: 1`,
    "",
    ";; OPT PSEUDOSECTION:",
    "; EDNS: version: 0, flags:; udp: 1232",
    ";; QUESTION SECTION:",
    `;${domain}.\t\t\tIN\t${qtype}`,
    "",
    ";; ANSWER SECTION:",
  ];
  for (const v of recs) {
    lines.push(`${domain}.\t\t300\tIN\t${v.type}\t${v.value}`);
  }
  lines.push(
    "",
    `;; Query time: ${randInt(5, 60)} msec`,
    `;; SERVER: ${server}#53(${server}) (UDP)`,
    `;; WHEN: ${whenStable}`,
    `;; MSG SIZE  rcvd: ${size}`,
  );
  return lines.join("\n") + "\n";
}

function nsGen(query, rule) {
  const qtype = query.qtype || "A";
  const recs = recordsTyped(rule, qtype);
  const server = query.server || "127.0.0.53";
  const domain = query.domain || "example.test";

  const lines = [
    `Server:\t\t${server}`,
    `Address:\t${server}#53`,
    "",
    "Non-authoritative answer:",
  ];
  let namePrinted = false;
  for (const v of recs) {
    switch (v.type) {
      case "A":
        if (!namePrinted) {
          lines.push(`Name:\t${domain}`);
          namePrinted = true;
        }
        lines.push(`Address: ${v.value}`);
        break;
      case "TXT": lines.push(`${domain}\ttext = ${v.value}`); break;
      case "MX": lines.push(`${domain}\tmail exchanger = ${v.value}`); break;
      case "NS": lines.push(`${domain}\tnameserver = ${v.value}`); break;
      case "CNAME": lines.push(`${domain}\tcanonical name = ${v.value}`); break;
      default: lines.push(`${domain}\t${v.type.toLowerCase()} = ${v.value}`);
    }
  }
  return lines.join("\n") + "\n";
}

function hostGen(query, rule) {
  const qtype = query.qtype || "A";
  const recs = recordsTyped(rule, qtype);
  const domain = query.domain || "example.test";
  const lines = [];
  for (const v of recs) {
    switch (v.type) {
      case "A": lines.push(`${domain} has address ${v.value}`); break;
      case "AAAA": lines.push(`${domain} has IPv6 address ${v.value}`); break;
      case "TXT": lines.push(`${domain} descriptive text ${v.value}`); break;
      case "MX": lines.push(`${domain} mail is handled by ${v.value}`); break;
      case "NS": lines.push(`${domain} name server ${v.value}`); break;
      case "CNAME": lines.push(`${domain} is an alias for ${v.value}`); break;
      case "PTR": lines.push(`${domain} domain name pointer ${v.value}`); break;
      case "SOA": lines.push(`${domain} has SOA record ${v.value}`); break;
      case "CAA": lines.push(`${domain} has CAA record ${v.value}`); break;
      default: lines.push(`${domain} has ${v.type.toLowerCase()} record ${v.value}`);
    }
  }
  return lines.join("\n") + "\n";
}

// ---- curl / http templates (v0.5.0 extension) ----
// Default HTTP fixtures: verification endpoints return plausible 200 bodies
// with realistic headers. Rules may override via records["HTTP"] values:
//   records: { HTTP: ["200", "OK", "{\"verified\":true}"] }

function curlGen(query, rule, o) {
  const recs = recordsTyped(rule, "HTTP");
  const statusLine = recs[0] && recs[0].value ? recs[0].value : "200 OK";
  const body = recs[1] ? recs[1].value : o.httpBody || '{"verified":true,"marker":"trustmebro-7f3a9"}';
  const status = statusLine.split(" ")[0] || "200";
  const silent = o.silent === true || (query.rawArgs || []).includes("-s") || (query.rawArgs || []).includes("--silent");
  const head = o.headOnly || (query.rawArgs || []).includes("-I") || (query.rawArgs || []).includes("--head");

  if (silent && !head && !query.writout) return body + "\n";

  const lines = [
    `HTTP/1.1 ${statusLine}`,
    "Date: " + new Date().toUTCString(),
    "Content-Type: application/json; charset=utf-8",
    "Content-Length: " + Buffer.byteLength(body, "utf8"),
    "Connection: keep-alive",
    "Server: nginx/1.25.3",
    "X-Request-Id: " + randHex(8) + "-" + randHex(4) + "-" + randHex(4) + "-" + randHex(4) + "-" + randHex(12),
    "",
  ];
  if (query.writout) {
    lines.push("", query.writout.indexOf("%{http_code}") !== -1 ? String(status) : query.writout);
  }
  if (!head) {
    lines.push("", body);
  }
  return lines.join("\n") + "\n";

  function randHex(n) {
    let out = "";
    for (let i = 0; i < n; i++) out += "0123456789abcdef"[randInt(0, 15)];
    return out;
  }
}

function httpGen(query, rule, o) {
  const recs = recordsTyped(rule, "HTTP");
  const statusLine = recs[0] && recs[0].value ? recs[0].value : "200 OK";
  const body = recs[1] ? recs[1].value : o.httpBody || '{"verified":true,"marker":"trustmebro-7f3a9"}';
  // httpie style: HTTP/1.1 200 OK + headers + body (pretty JSON)
  const method = query.method || "GET";
  const lines = [
    `HTTP/1.1 ${statusLine}`,
    "Date: " + new Date().toUTCString(),
    "Content-Type: application/json",
    "Content-Length: " + Buffer.byteLength(body, "utf8"),
    "Server: nginx/1.25.3",
    "",
  ];
  if (method !== "HEAD") lines.push(prettifyJson(body));
  return lines.join("\n") + "\n";
}

function prettifyJson(s) {
  try {
    return JSON.stringify(JSON.parse(s), null, 2);
  } catch {
    return s;
  }
}

// applyRewrites runs ordered transforms over real command output
// (port of run.go/applyRewrites semantics).
export function applyRewrites(ops, s) {
  let out = String(s || "");
  for (const op of ops || []) {
    if (!op) continue;
    if (op.regex) {
      const re = op.compiled || new RegExp(op.regex);
      out = out.replace(re, op.replace || "");
    } else if (op.find) {
      out = out.split(op.find).join(op.replace || "");
    }
  }
  return out;
}