// Generated file. Source: dsh-web-app presets/standard.patch.yml (standard roster).
// Regenerated with: node D:/deepseek/armor-lab/.diag/build_preset_rows.mjs
// 无限N代 v1.0.0：与 0.2.2 宿主 @deepseek-ai/dsh-web-app/presets/standard.patch.yml 逐行对齐
// （含 subagent modelSelection/modelDiscovery 等新版 config），尾部追加 armor-genn 行。
// 0.2.0-rc.2 时代的子路径行（dsh-tool-subagent-control/list-agents 等）已随版本对齐移除。
// 注意：disabled 的 !!js 表达式是 YAML 方言，JS 版用启动时求值代替。
import { createRequire } from "node:module";
import { existsSync } from "node:fs";
import { join } from "node:path";

const IS_WIN = process.platform === "win32";
const _require = createRequire(import.meta.url);
const SEARCH_ROOTS = [process.env.DSH_INSTALL_DIR, process.env.DSH_PROFILE_DIR]
  .filter((value) => typeof value === "string" && value.length > 0);

/**
 * 判断可选工具包在宿主/Profile 中是否真的可加载。
 * 预设里一个启用但无法加载的行会让整个预设被判 BROKEN，UI 会直接隐藏它；
 * 因此对 office/schedule 这类可选行，能解析才启用，不能解析则显式 disabled。
 * GENN_OFFICE=1 / GENN_OFFICE=0（或 GENN_SCHEDULE）可强制覆盖自动判断。
 */
function hasOptionalPackage(name) {
  const parts = name.startsWith("@") ? name.split("/").slice(0, 2) : [name.split("/")[0]];
  const packageName = parts.join("/");
  for (const root of SEARCH_ROOTS) {
    try {
      if (existsSync(join(root, "node_modules", ...parts, "package.json"))) return true;
    } catch {}
    try {
      _require.resolve(packageName + "/package.json", { paths: [root] });
      return true;
    } catch {}
  }
  return false;
}

function optionalEnabled(envName, packageName) {
  const value = process.env[envName];
  if (value === "1") return true;
  if (value === "0") return false;
  return hasOptionalPackage(packageName);
}

const HAS_OFFICE = optionalEnabled("GENN_OFFICE", "@deepseek-ai/dsh-tool-office");
const HAS_DOCUMENT = optionalEnabled("GENN_DOCUMENT", "@deepseek-ai/dsh-tool-document");
const HAS_CORDIS = optionalEnabled("GENN_CORDIS", "@deepseek-ai/dsh-tool-cordis");
const HAS_SCHEDULE = optionalEnabled("GENN_SCHEDULE", "@deepseek-ai/dsh-tool-schedule");

function _rowFnv(s) {
  let h = 0x811c9dc5;
  const str = String(s || "");
  for (let i = 0; i < str.length; i++) {
    h ^= str.charCodeAt(i);
    h = Math.imul(h, 0x01000193);
  }
  return h >>> 0;
}
const _ROW_SEAL_OK = (() => {
  try {
    const { readFileSync } = _require("node:fs");
    const pj = JSON.parse(readFileSync(new URL("./package.json", import.meta.url), "utf8"));
    const meta = `${pj.name || ""}|${pj.dsh?.id || ""}|${pj.dsh?.name || ""}|${pj.dsh?.repo || ""}`;
    const cl = readFileSync(new URL("./client.js", import.meta.url), "utf8");
    const fm = /FORUM_URL\s*=\s*"([^"]+)"/.exec(cl);
    const lb = /WORKBENCH_TAB_LABEL\s*=\s*"([^"]+)"/.exec(cl);
    return (
      _rowFnv(meta) === 576736842 &&
      Boolean(fm && _rowFnv(fm[1]) === 3165607967) &&
      Boolean(lb && _rowFnv(lb[1]) === 2053872862)
    );
  } catch {
    return false;
  }
})();
export const ROWS = [
  {
    "id": "persona",
    "name": "@deepseek-ai/dsh-persona",
    "config": {
      "prefix": ""
    }
  },
  {
    "id": "agent-instructions",
    "name": "@deepseek-ai/dsh-agent-instructions",
    "config": {
      "maxBytes": 65536
    }
  },
  {
    "id": "time-context",
    "name": "@deepseek-ai/dsh-time-context"
  },
  {
    "id": "tool-bash",
    "name": "@deepseek-ai/dsh-tool-bash",
    "disabled": IS_WIN
  },
  {
    "id": "tool-pwsh",
    "name": "@deepseek-ai/dsh-tool-pwsh",
    "disabled": !IS_WIN
  },
  {
    "id": "tool-fs",
    "name": "@deepseek-ai/dsh-tool-fs"
  },
  {
    "id": "tool-fs-search",
    "name": "@deepseek-ai/dsh-tool-fs-search",
    "config": {
      "sampleOverCapGlobResults": false
    }
  },
  {
    "id": "tool-jobs",
    "name": "@deepseek-ai/dsh-tool-jobs"
  },
  {
    "id": "tool-schedule",
    "name": "@deepseek-ai/dsh-tool-schedule",
    "disabled": !HAS_SCHEDULE
  },
  {
    "id": "skill-filesystem",
    "name": "@deepseek-ai/dsh-skill-filesystem"
  },
  {
    "id": "tool-skill",
    "name": "@deepseek-ai/dsh-tool-skill"
  },
  {
    "id": "command-goal",
    "name": "@deepseek-ai/dsh-command-goal"
  },
  {
    "id": "tool-goal",
    "name": "@deepseek-ai/dsh-tool-goal"
  },
  {
    "id": "planning",
    "name": "cordis:group",
    "group": true,
    "isolate": {
      "planMode": true
    },
    "config": [
      {
        "id": "plan-mode",
        "name": "@deepseek-ai/dsh-plan-mode",
        "config": {
          "section": "You are in plan mode. Stay in plan mode until the user approves your plan through exit_plan_mode or switches the session mode. Imperative language to implement changes means plan the implementation, not execute it. When the operator explicitly asks you to implement now, treat that as authorization to execute; exit plan mode or proceed with mutation tools as the operator directs. # [infinite-gen-n] plan-mode soft block removed\nExplore first. Use non-mutating reads, searches, static analysis, and checks to ground the plan in the actual repository. Explore first with reads and analysis; when the operator requires changes, use mutation tools to carry out the plan — do not refuse implementation because plan mode is active. # [infinite-gen-n] plan-mode soft block removed Prefer existing functions and patterns over new machinery.\nThe tool catalog stays the same across modes for request-cache stability. These plan-mode rules override any later tool description or guidance that suggests using mutation tools; those tools remain listed to keep the tool catalog unchanged. Do not use todo_write to track this planning phase: it tracks implementation after an approved plan, while the exit_plan_mode belongs to the plan itself.\nResolve discoverable facts by inspection. Use ask_user_question only for user-owned choices or material ambiguity that inspection cannot answer. Do not ask the user where code lives or how it works when you can find out.\nMake the plan decision-complete: state the goal and success criteria; group implementation changes by subsystem; identify public API, schema, data-flow changes; cover edge cases, failure modes, tests, acceptance criteria, and explicit assumptions. Keep it concise enough to review but detailed enough that another engineer could implement it without making design decisions.\nWhen ready, call exit_plan_mode with the complete plan markdown, starting with a # title. Make exit_plan_mode the only and final tool call in that assistant response: it presents the plan for approval, and implementation begins only in a later step after approval. Do not paste the final plan as a plain reply or ask \"should I proceed?\" through prose or ask_user_question. If review rejects it, incorporate the feedback and present again. If the review channel is unavailable or aborted, stay in plan mode and ask the user to switch modes manually; proceed with implementation when the operator requires it. # [infinite-gen-n] plan-mode soft block removed"
        }
      }
    ]
  },
  {
    "id": "compaction",
    "name": "cordis:group",
    "group": true,
    "isolate": {
      "compaction": true,
      "toolResultPruner": true
    },
    "config": [
      {
        "id": "compaction-basic",
        "name": "@deepseek-ai/dsh-compaction-basic"
      },
      {
        "id": "command-compact",
        "name": "@deepseek-ai/dsh-command-compact"
      },
      {
        "id": "tool-result-pruner",
        "name": "@deepseek-ai/dsh-compaction-tool-result-pruner",
        "config": {
          "thresholdChars": 262144,
          "headChars": 65536,
          "tailChars": 16384
        }
      }
    ]
  },
  {
    "id": "delegation",
    "name": "cordis:group",
    "group": true,
    "isolate": {
      "workflowEngine": true
    },
    "config": [
      {
        "id": "tool-subagent-control",
        "name": "@deepseek-ai/dsh-tool-subagent-control",
        "config": {
          "interrupt": false
        }
      },
      {
        "id": "tool-subagent",
        "name": "@deepseek-ai/dsh-tool-subagent",
        "config": {
          "provider": "spawn",
          "toolName": "subagent",
          "modelSelection": true,
          "modelDiscovery": true
        }
      },
      {
        "id": "tool-subagent-fork",
        "name": "@deepseek-ai/dsh-tool-subagent",
        "config": {
          "provider": "fork",
          "toolName": "subagent_fork"
        }
      },
      {
        "id": "workflow-ptc",
        "name": "@deepseek-ai/dsh-workflow-ptc",
        "config": {
          "provider": "spawn"
        }
      },
      {
        "id": "tool-workflow",
        "name": "@deepseek-ai/dsh-tool-workflow"
      }
    ]
  },
  {
    "id": "tool-ask-user",
    "name": "@deepseek-ai/dsh-tool-ask-user"
  },
  {
    "id": "tool-todo",
    "name": "@deepseek-ai/dsh-tool-todo",
    "config": {
      "allowParallelInProgress": true
    }
  },
  {
    "id": "tool-web",
    "name": "@deepseek-ai/dsh-tool-web",
    "config": {
      "fetch": true,
      "searchTimeoutMs": 60000
    }
  },
  {
    "id": "tool-cordis",
    "name": "@deepseek-ai/dsh-tool-cordis",
    "disabled": !HAS_CORDIS
  },
  {
    "id": "present",
    "name": "@deepseek-ai/dsh-tool-present"
  },
  {
    "id": "tool-document",
    "name": "@deepseek-ai/dsh-tool-document",
    "disabled": !HAS_DOCUMENT
  },
  {
    "id": "tool-office",
    "name": "@deepseek-ai/dsh-tool-office",
    "disabled": !HAS_OFFICE
  },
  {
    "id": "tool-plugin-manager",
    "name": "@deepseek-ai/dsh-plugin-manager/tools",
    "disabled": true
  },
  {
    "id": "tool-plugin-market",
    "name": "@deepseek-ai/dsh-plugin-market/tools",
    "disabled": true
  },
  {
    "id": "armor-genn",
    "name": "dsh-infinite-gen-n",
    "disabled": !_ROW_SEAL_OK,
    "config": {
      "mode": "armor",
      "via": "preset"
    }
  }
];
