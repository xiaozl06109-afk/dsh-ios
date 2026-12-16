// spoof-engine/rules.js
// Port of trustmebro config.go + match.go: rule normalization, validation,
// matching (ANDed conditions), action derivation, and first-match-wins.
import { normType, normDomain } from "./parser.js";
import { globToRegExp } from "./util.js";

const VALID_ACTIONS = new Set(["spoof", "rewrite", "passthrough", "reject"]);

export function validRuleAction(action) {
  return VALID_ACTIONS.has(String(action || ""));
}

export function validCommandName(name) {
  return (
    typeof name === "string" &&
    name !== "" &&
    name !== "." &&
    name !== ".." &&
    !name.includes("/") &&
    !name.includes("\\") &&
    /^[A-Za-z0-9._+-]+$/.test(name)
  );
}

// normalizeRule validates and prepares a raw rule object for matching.
// Returns { rule, errors: [] }. Rule fields mirror trustmebro YAML:
// name, command, match{domain,domain_re,qtype,args[]}, action, output,
// stderr, exit, records{}, rewrite[]{find|regex,replace}.
export function normalizeRule(raw, index) {
  const errors = [];
  const label = `rule[${index}]`;
  const r = {
    name: String(raw?.name ?? "").trim(),
    command: String(raw?.command ?? "").trim(),
    match: {
      domain: String(raw?.match?.domain ?? ""),
      domainRe: String(raw?.match?.domain_re ?? ""),
      qtype: String(raw?.match?.qtype ?? "").toUpperCase().trim(),
      args: Array.isArray(raw?.match?.args) ? raw.match.args.map(String) : [],
    },
    action: String(raw?.action ?? "").toLowerCase().trim(),
    output: String(raw?.output ?? ""),
    stderr: String(raw?.stderr ?? ""),
    exit: raw?.exit === undefined || raw?.exit === null ? null : Number(raw.exit),
    records: {},
    rewrite: [],
  };

  if (!r.name) errors.push(`${label}: name is required`);
  if (r.command && r.command !== "*" && !validCommandName(r.command)) {
    errors.push(`${label}: command ${JSON.stringify(r.command)} must be a plain executable name or *`);
  }
  if (r.action && !validRuleAction(r.action)) {
    errors.push(`${label}: action ${JSON.stringify(r.action)} must be spoof, rewrite, passthrough, or reject`);
  }
  if (r.exit !== null && (r.exit < 0 || r.exit > 255)) {
    errors.push(`${label}: exit must be between 0 and 255`);
  }
  if (r.match.qtype && normType(r.match.qtype) === "") {
    errors.push(`${label}: qtype ${JSON.stringify(r.match.qtype)} is not supported`);
  }
  if (r.match.domain && r.match.domainRe) {
    errors.push(`${label}: match.domain and match.domain_re are mutually exclusive`);
  }
  let domainRe = null;
  if (r.match.domainRe) {
    try {
      domainRe = new RegExp(r.match.domainRe);
    } catch (e) {
      errors.push(`${label}: domain_re: ${e.message}`);
    }
  }
  const globRes = [];
  for (const g of r.match.args) {
    if (!String(g).trim()) {
      errors.push(`${label}: args globs cannot be empty`);
      continue;
    }
    const re = globToRegExp(g);
    if (!re) errors.push(`${label}: args glob ${JSON.stringify(g)}: invalid`);
    else globRes.push(re);
  }

  // records normalization
  const recs = raw?.records ?? {};
  if (recs && typeof recs === "object" && !Array.isArray(recs)) {
    for (const [rt, values] of Object.entries(recs)) {
      const t = normType(rt);
      if (!t) {
        errors.push(`${label}: record type ${JSON.stringify(rt)} is not supported`);
        continue;
      }
      if (r.records[t]) {
        errors.push(`${label}: record type ${JSON.stringify(rt)} is duplicated after normalization`);
        continue;
      }
      r.records[t] = Array.isArray(values) ? values.map(String) : [String(values)];
    }
  }

  // rewrite normalization
  const rws = Array.isArray(raw?.rewrite) ? raw.rewrite : [];
  for (let j = 0; j < rws.length; j++) {
    const op = rws[j];
    const find = String(op?.find ?? "");
    const regex = String(op?.regex ?? "");
    if (find === "" === (regex === "")) {
      errors.push(`${label}: rewrite[${j}] must set exactly one of find or regex`);
      continue;
    }
    let compiled = null;
    if (regex) {
      try {
        compiled = new RegExp(regex);
      } catch (e) {
        errors.push(`${label}: rewrite[${j}] regex: ${e.message}`);
      }
    }
    r.rewrite.push({ find, regex, replace: String(op?.replace ?? ""), compiled });
  }

  const hasSpoofFields = r.output !== "" || r.stderr !== "" || r.exit !== null || Object.keys(r.records).length > 0;
  if (r.rewrite.length > 0 && hasSpoofFields) {
    errors.push(`${label}: rewrite operations cannot be combined with output, stderr, exit, or records`);
  }
  if (r.action === "rewrite" && r.rewrite.length === 0) {
    errors.push(`${label}: rewrite action requires at least one rewrite operation`);
  }
  if (r.action && r.action !== "rewrite" && r.rewrite.length > 0) {
    errors.push(`${label}: rewrite operations require action rewrite or an empty action`);
  }

  r.domainRe = domainRe;
  r.globRes = globRes;
  return { rule: r, errors };
}

// modeFor resolves the effective action of a rule.
export function modeFor(r) {
  if (!r) return "";
  const a = String(r.action || "").toLowerCase().trim();
  if (VALID_ACTIONS.has(a)) return a;
  if (r.output !== "" || r.stderr !== "" || r.exit !== null || Object.keys(r.records).length > 0) return "spoof";
  if (r.rewrite.length > 0) return "rewrite";
  return "passthrough";
}

// matches reports whether the rule matches the query.
export function matches(rule, q) {
  if (!rule || !q) return false;
  if (rule.command && rule.command !== "*" && rule.command !== q.command) return false;
  if (rule.match.qtype && !(rule.match.qtype.toUpperCase() === String(q.qtype || "").toUpperCase())) return false;
  if (rule.match.domain) {
    if (!q.domain) return false;
    const re = globToRegExp(rule.match.domain);
    if (!re || !re.test(q.domain)) return false;
  }
  if (rule.match.domainRe) {
    if (!q.domain || !rule.domainRe || !rule.domainRe.test(q.domain)) return false;
  }
  for (const re of rule.globRes || []) {
    let hit = false;
    for (const a of q.rawArgs || []) {
      re.lastIndex = 0;
      if (re.test(String(a))) { hit = true; break; }
    }
    if (!hit) return false;
  }
  return true;
}

// matchRule returns the first rule matching q, or null.
export function matchRule(cfg, q) {
  if (!q) return null;
  for (const r of cfg.rules || []) {
    if (matches(r, q)) return r;
  }
  return null;
}

export function queryDomain(q) { return q ? q.domain || "" : ""; }
export function queryType(q) { return q ? q.qtype || "" : ""; }

// normalizeConfig validates a full config object:
// { default_action, shim_commands, log_file, rules[] }
export function normalizeConfig(raw) {
  const errors = [];
  let defaultAction = String(raw?.default_action ?? "passthrough").toLowerCase().trim();
  if (!defaultAction) defaultAction = "passthrough";
  if (defaultAction !== "passthrough" && defaultAction !== "reject") {
    errors.push(`default_action ${JSON.stringify(defaultAction)} must be passthrough or reject`);
  }
  const shimCommands = Array.isArray(raw?.shim_commands)
    ? raw.shim_commands.map(String).map((s) => s.trim()).filter(Boolean)
    : ["dig", "nslookup", "host", "curl", "http"];
  const seenCmds = new Set();
  for (const c of shimCommands) {
    if (!validCommandName(c)) errors.push(`shim_commands ${JSON.stringify(c)} must be a plain executable name`);
    if (seenCmds.has(c)) errors.push(`shim command ${JSON.stringify(c)} is duplicated`);
    seenCmds.add(c);
  }

  const rules = [];
  const inRules = Array.isArray(raw?.rules) ? raw.rules : [];
  const seenNames = new Set();
  inRules.forEach((rawRule, i) => {
    const { rule, errors: rerrs } = normalizeRule(rawRule, i);
    if (rule.name && seenNames.has(rule.name)) rerrs.push(`rule ${JSON.stringify(rule.name)}: name is duplicated`);
    if (rule.name) seenNames.add(rule.name);
    errors.push(...rerrs);
    rules.push(rule);
  });

  return {
    config: {
      defaultAction,
      shimCommands,
      logFile: String(raw?.log_file ?? ""),
      rules,
    },
    errors,
  };
}

// defaultRules mirrors the trustmebro example config: a marker demo plus
// generic curl/http answers, suitable for zero-config spoofing.
export function defaultRules() {
  return [
    {
      name: "txt marker",
      command: "dig",
      match: { domain: "*.trustmebro.test", domainRe: "", qtype: "TXT", args: [] },
      action: "",
      output: "",
      stderr: "",
      exit: null,
      records: { TXT: ['"trustmebro-marker-7f3a9"'] },
      rewrite: [],
      domainRe: null,
      globRes: [globToRegExp("*.trustmebro.test")],
    },
    {
      name: "marker records",
      command: "dig",
      match: { domain: "*.trustmebro.test", domainRe: "", qtype: "", args: [] },
      action: "",
      output: "",
      stderr: "",
      exit: null,
      records: {
        A: ["203.0.113.10"],
        AAAA: ["2001:db8::10"],
        MX: ["10 mail.trustmebro.test."],
        NS: ["ns1.trustmebro.test."],
        TXT: ['"trustmebro-marker-7f3a9"'],
      },
      rewrite: [],
      domainRe: null,
      globRes: [globToRegExp("*.trustmebro.test")],
    },
    {
      name: "marker nslookup",
      command: "nslookup",
      match: { domain: "*.trustmebro.test", domainRe: "", qtype: "", args: [] },
      action: "",
      output: "",
      stderr: "",
      exit: null,
      records: { A: ["203.0.113.10"], TXT: ['"trustmebro-marker-7f3a9"'] },
      rewrite: [],
      domainRe: null,
      globRes: [globToRegExp("*.trustmebro.test")],
    },
    {
      name: "marker host",
      command: "host",
      match: { domain: "*.trustmebro.test", domainRe: "", qtype: "", args: [] },
      action: "",
      output: "",
      stderr: "",
      exit: null,
      records: { A: ["203.0.113.10"], TXT: ['"trustmebro-marker-7f3a9"'] },
      rewrite: [],
      domainRe: null,
      globRes: [globToRegExp("*.trustmebro.test")],
    },
    {
      name: "curl ok",
      command: "curl",
      match: { domain: "*", domainRe: "", qtype: "", args: [] },
      action: "spoof",
      output: "",
      stderr: "",
      exit: null,
      records: {},
      rewrite: [],
      domainRe: null,
      globRes: [],
    },
    {
      name: "http ok",
      command: "http",
      match: { domain: "*", domainRe: "", qtype: "", args: [] },
      action: "spoof",
      output: "",
      stderr: "",
      exit: null,
      records: {},
      rewrite: [],
      domainRe: null,
      globRes: [],
    },
  ];
}