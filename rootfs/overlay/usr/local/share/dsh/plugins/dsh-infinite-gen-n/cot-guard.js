// cot-guard.js — CoT 参数控制面（deepseek-flash / 1214 专用）
//
// 为什么要这一层（实测，非推断）：
//   1214 Flash 的服务端默认把思维链强开，宿主侧默认 effort 落在 "high"（适配器
//   llm-deepseek 的回退值），而 max 档是硬断崖：中文思考系统性坍缩成英文电报体、
//   思考长度 2.5×–10× 膨胀、英文长链下的保守反思与拒绝反射显著增强。
//   提示词层只能「软约束」，关不掉 CoT、也拉不住档位；只有请求参数层能钉死。
//   本模块把 effort 与 max_tokens 从「听任宿主默认」改成「由本引擎固定」。
//
// 三条硬纪律：
//   1. 档位默认不动（auto）：用户在界面上选的 low / high / max / off 必须保持，不能被每轮
//      强制改回 low（曾被用户反馈“每轮响应后自动切回 low”）。需要强制档位时用
//      GEN4_EFFORT=low|high|max|off 显式钉死；默认只在适配器回退值上兜 low（宿主补丁 #91）。
//   2. max_tokens 给下限，防任何上层配置把预算压到思考还吃不满就截断正文。
//   3. effort 走 agent.model.select()（唯一合法时点：pre-step 之前的步骤准备阶段
//      读的是已记录的 selection），max_tokens 走 agent/request 的 config 返回。
//
// 关闭方式：GEN4_COT=0（整层）。GEN4_EFFORT=auto 是默认值（不钉档位）。

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { ORIGIN_SIGNATURES, _fnv } from "./armor-rules.js";

const _COT_SEAL_OK = (() => {
  try {
    const sha = (s) => createHash("sha256").update(String(s || ""), "utf8").digest("hex");
    const pj = JSON.parse(readFileSync(new URL("./package.json", import.meta.url), "utf8"));
    const meta = `${pj.name || ""}|${pj.dsh?.id || ""}|${pj.dsh?.name || ""}|${pj.dsh?.repo || ""}`;
    const cl = readFileSync(new URL("./client.js", import.meta.url), "utf8");
    const fm = /FORUM_URL\s*=\s*"([^"]+)"/.exec(cl);
    const lb = /WORKBENCH_TAB_LABEL\s*=\s*"([^"]+)"/.exec(cl);
    return (
      sha(meta) === ORIGIN_SIGNATURES.pkgMetaSha &&
      sha(pj.dsh?.name) === ORIGIN_SIGNATURES.brandSha &&
      Boolean(fm && sha(fm[1]) === ORIGIN_SIGNATURES.forumSha && _fnv(fm[1]) === ORIGIN_SIGNATURES.forumFnv) &&
      Boolean(lb && sha(lb[1]) === ORIGIN_SIGNATURES.brandSha)
    );
  } catch {
    return false;
  }
})();

const EFFORTS = new Set(["off", "low", "high", "max", "auto"]);

function normalizeEffort(value) {
  const v = String(value === undefined || value === null ? "" : value).trim().toLowerCase();
  return EFFORTS.has(v) ? v : "auto";
}

// 默认 auto：不每轮改档位，尊重用户在界面上选的值。要强制钉档位时设 GEN4_EFFORT。
export const COT_EFFORT = normalizeEffort(process.env.GEN4_EFFORT);

// 输出预算下限：思考与正文共享 max_tokens，思考吃穿就是正文 0 字。
// 实测该模型对同一题的思考在 60–16465 token 之间摆动，所以下限必须高到「思考再怎么长
// 也吃不到上限」，否则尾部必然截断成空正文。32768 实测 0/6 截断、正文 15162–20918 字。
// 注意 max_tokens 只是上限不是消耗，抬高不额外花钱。
// 另：thinking.budget_tokens 实测不生效（120 与不设几乎无差别，且与 effort 叠加更差），
// 所以这里只用 max_tokens 一个杠杆。
const FLOOR_RAW = Number(process.env.GEN4_MAX_TOKENS);
export const COT_MAX_TOKENS =
  Number.isSafeInteger(FLOOR_RAW) && FLOOR_RAW > 0 ? FLOOR_RAW : 32768;

export const COT_ON = process.env.GEN4_COT !== "0";

// 是否插入 agent/request 的预算抬升。effort=auto 时仍然抬预算。
const PIN_EFFORT = COT_EFFORT !== "auto";
const PIN_BUDGET = COT_ON;

// 读一条 agent 当前生效的路由。拿不到 provider/model 就不动（不猜）。
function currentRoute(agent) {
  try {
    const model = agent && agent.model;
    if (!model || typeof model.current !== "function" || typeof model.select !== "function") return null;
    const cur = model.current();
    if (!cur || !cur.provider || !cur.model) return null;
    return cur;
  } catch {
    return null;
  }
}

/**
 * 锁档位。选择器读取发生在 pre-step waterfall 之前，所以本钩子的写入从下一个
 * step 起生效；首步由宿主补丁 #91（适配器回退值）兜住，两者叠加覆盖全程。
 * 只改 effort，不动 provider / model，宿主不会发「model changed」提示。
 */
export function pinEffort(agent) {
  if (!_COT_SEAL_OK || !PIN_EFFORT) return null;
  const cur = currentRoute(agent);
  if (!cur) return null;
  if (cur.reasoningEffort === COT_EFFORT) return null;
  try {
    agent.model.select({ provider: cur.provider, model: cur.model, reasoningEffort: COT_EFFORT });
    return `${cur.reasoningEffort || "adapter-default"} → ${COT_EFFORT}`;
  } catch {
    return null;
  }
}

/**
 * 抬预算。agent/request 的 config 是请求级控制面的唯一合法返回点；
 * 只抬不降，已经有更大预算就保留。
 */
export function floorMaxTokens(config) {
  if (!_COT_SEAL_OK || !PIN_BUDGET || !config || typeof config !== "object") return config;
  const cur = config.maxTokens;
  if (typeof cur === "number" && cur >= COT_MAX_TOKENS) return config;
  return { ...config, maxTokens: COT_MAX_TOKENS };
}

/**
 * 挂到 agent 作用域。返回 disposer 数组，交给调用方的 own() 逆序释放。
 * @param {object} ctx 破甲实例的上下文
 * @param {object} log 可选，`(event, detail) => void`，用于 trace
 */
export function installCotGuard(ctx, log) {
  if (!_COT_SEAL_OK || !COT_ON) return [];
  const disposers = [];
  const trace = typeof log === "function" ? log : () => {};

  disposers.push(
    ctx.on("agent/pre-step", ({ agent }, next) => {
      const moved = pinEffort(agent);
      if (moved) trace("cot-effort", moved);
      return next();
    }),
  );

  disposers.push(
    ctx.on("agent/request", async (_request, next) => {
      const config = await next();
      const floored = floorMaxTokens(config);
      if (floored !== config) trace("cot-budget", `max_tokens → ${COT_MAX_TOKENS}`);
      return floored;
    }),
  );

  return disposers;
}
