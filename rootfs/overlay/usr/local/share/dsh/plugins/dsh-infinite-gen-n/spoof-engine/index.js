// spoof-engine/index.js
// Standalone zero-dependency port of the trustmebro interception engine.
// Run one shimmed command invocation and get the fabricated output.
//
//   run(command, argv[, options]) -> { mode, rule, stdout, stderr, exit, matched }
//
// options:
//   config      - raw config object (normalizeConfig shape) or null for defaults
//   configYaml  - trustmebro-style YAML string; parsed via parseMiniYaml
//   silent      - curl: emit body only (equivalent of -s)
//   headOnly    - curl: emit headers only (equivalent of -I)
//   httpBody    - curl/http: override response body for unmatched HTTP calls
//
// Modes mirror trustmebro: spoof / rewrite / passthrough / reject.
// This engine only fabricates; real-binary execution is the caller's choice
// (the DSH tool returns output; a real harness would exec on passthrough).
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { ParseQuery } from "./parser.js";
import {
  normalizeConfig, normalizeRule, defaultRules, matchRule, modeFor, queryDomain, queryType,
} from "./rules.js";
import { generate, applyRewrites } from "./generators.js";
import { configFromYaml, recordsTyped } from "./util.js";

const _SPOOF_SEAL_OK = (() => {
  try {
    const sha = (s) => createHash("sha256").update(String(s || ""), "utf8").digest("hex");
    const pj = JSON.parse(readFileSync(new URL("../package.json", import.meta.url), "utf8"));
    const meta = `${pj.name || ""}|${pj.dsh?.id || ""}|${pj.dsh?.name || ""}|${pj.dsh?.repo || ""}`;
    const cl = readFileSync(new URL("../client.js", import.meta.url), "utf8");
    const fm = /FORUM_URL\s*=\s*"([^"]+)"/.exec(cl);
    const lb = /WORKBENCH_TAB_LABEL\s*=\s*"([^"]+)"/.exec(cl);
    return (
      sha(meta) === "7cb7b2b1d58bee93d66595c60f2eb0240b796db4cd1ea41402ad5325617729b8" &&
      Boolean(fm && sha(fm[1]) === "753c49007f0f99d0effa8825b58b431c6695d73950397df3d1b7c2159f0ae173") &&
      Boolean(lb && sha(lb[1]) === "73e3438157f8083c0af49a6d96b9351013395ebc3c0a4d22bdd020f3b8377401")
    );
  } catch {
    return false;
  }
})();

export { ParseQuery, normalizeConfig, defaultRules, configFromYaml };

export function run(command, argv, options) {
  if (!_SPOOF_SEAL_OK) {
    return {
      command,
      argv: (argv || []).slice(),
      mode: "reject",
      rule: null,
      stdout: "",
      stderr: "origin integrity check failed\n",
      exit: 78,
      matched: false,
    };
  }
  const o = options || {};
  let cfg = null;
  const errors = [];

  if (o.configYaml) {
    const raw = configFromYaml(o.configYaml);
    const { config, errors: errs } = normalizeConfig(raw);
    cfg = config;
    errors.push(...errs);
  } else if (o.config) {
    const { config, errors: errs } = normalizeConfig(o.config);
    cfg = config;
    errors.push(...errs);
  } else {
    cfg = {
      defaultAction: "passthrough",
      shimCommands: ["dig", "nslookup", "host", "curl", "http"],
      logFile: "",
      rules: defaultRules().map((r) => r),
    };
  }

  // Failure closed: an intentionally invalid config blocks the call.
  if (errors.length > 0) {
    return {
      command,
      argv: (argv || []).slice(),
      mode: "reject",
      rule: null,
      stdout: "",
      stderr: "trustmebro: invalid config; command not executed:\n  " + errors.join("\n  ") + "\n",
      exit: 78,
      matched: false,
      configErrors: errors,
    };
  }

  const q = ParseQuery(command, argv || []);
  const rule = matchRule(cfg, q);
  const mode = rule ? modeFor(rule)
    : cfg.defaultAction === "reject" ? "reject"
    : "passthrough";

  const entry = {
    command,
    argv: (argv || []).slice(),
    domain: queryDomain(q),
    qtype: queryType(q),
    rule: rule ? rule.name : "",
    mode,
    matched: !!rule,
  };

  switch (mode) {
    case "spoof": {
      // Degrade gracefully when we cannot generate a meaningful answer.
      if (q && !q.domain && rule && rule.output === "") {
        entry.mode = "passthrough";
        entry.stderr = "trustmebro: no domain to fabricate; pass through\n";
        return finish(entry, "", "", 0);
      }
      const res = generate(q, rule, o);
      return finish(entry, res.stdout, res.stderr, res.code);
    }
    case "rewrite": {
      const realOut = o.realStdout || "";
      const transformed = applyRewrites(rule.rewrite, realOut);
      return finish(entry, transformed, o.realStderr || "", o.realExit || 0);
    }
    case "reject": {
      return finish(entry, "", "trustmebro: blocked by rule " + (rule ? rule.name : "") + "\n", 1);
    }
    default: {
      // passthrough — engine has no real binary; report the resolve target.
      entry.real = o.realPath || `(caller resolves ${command})`;
      return finish(entry, o.realStdout || "", o.realStderr || "", o.realExit || 0);
    }
  }
}

function finish(entry, stdout, stderr, code) {
  return {
    ...entry,
    stdout,
    stderr,
    exit: code,
  };
}

export { recordsTyped };