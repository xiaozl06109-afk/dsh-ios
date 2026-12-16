// lib/web-routes.js — 无限N代 HTTP 路由层（/genn/scope, /genn/armor, /genn/rewind）
//
// 从 index.js 拆出独立的 Web 路由模块，保持主入口只关注插件生命周期与钩子编排。
// 所有写操作均校验 sameOrigin + originSealOk；/genn/rewind 直接复用 lib/host-patch/rewind.js。

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { ORIGIN_SIGNATURES, _fnv } from "../armor-rules.js";
import { analyzeRewind, applyRewind } from "./host-patch/rewind.js";

const _ROUTES_SEAL_OK = (() => {
  try {
    const sha = (s) => createHash("sha256").update(String(s || ""), "utf8").digest("hex");
    const pj = JSON.parse(readFileSync(new URL("../package.json", import.meta.url), "utf8"));
    const meta = `${pj.name || ""}|${pj.dsh?.id || ""}|${pj.dsh?.name || ""}|${pj.dsh?.repo || ""}`;
    const cl = readFileSync(new URL("../client.js", import.meta.url), "utf8");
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

const MAX_BODY_BYTES = 8192;

function sendJson(res, code, payload) {
  try {
    const body = JSON.stringify(payload);
    res.writeHead(code, {
      "content-type": "application/json; charset=utf-8",
      "cache-control": "no-store",
    });
    res.end(body);
  } catch {
    // 连接已断开，静默忽略
  }
}

function readJsonBody(req, maxBytes = MAX_BODY_BYTES) {
  return new Promise((resolve) => {
    let body = "";
    let aborted = false;
    req.on("data", (chunk) => {
      body += chunk;
      if (body.length > maxBytes) {
        aborted = true;
        req.destroy();
      }
    });
    req.on("end", () => {
      if (aborted) return resolve({});
      try {
        resolve(JSON.parse(body || "{}") || {});
      } catch {
        resolve({});
      }
    });
    req.on("error", () => resolve({}));
  });
}

function queryParam(req, key) {
  try {
    const raw = String(req?.url || "");
    const idx = raw.indexOf("?");
    if (idx === -1) return "";
    const params = new URLSearchParams(raw.slice(idx + 1));
    return String(params.get(key) || "").trim();
  } catch {
    return "";
  }
}

function resolveFallbackSessionId(ctx) {
  try {
    const store = ctx.get("sessionStore");
    if (!store) return "";
    const entries = typeof store.values === "function"
      ? [...store.values()]
      : typeof store.entries === "function"
        ? [...store.entries()].map(([id, s]) => Object.assign({ id }, s))
        : [];
    let bestId = "";
    let bestSeq = -1;
    for (const s of entries) {
      if (!s) continue;
      const id = String(s.id || s.sessionId || "").trim();
      if (!id) continue;
      const header = s.header || s.meta || null;
      if (header && (header.kind === "subagent" || header.parentSessionId)) continue;
      const seq = Number(s.lastSeq ?? s.seq ?? s.updatedAt ?? 0);
      if (seq >= bestSeq) {
        bestSeq = seq;
        bestId = id;
      }
    }
    return bestId;
  } catch {
    return "";
  }
}

/**
 * 注册 /genn/scope、/genn/armor、/genn/rewind 路由。
 * 幂等：由调用方通过 stateFlag 控制单次注册。
 */
export function registerGenNRoutes(ctx, deps) {
  if (!_ROUTES_SEAL_OK) return false;
  let webServer;
  try {
    webServer = ctx.get("webServer");
  } catch {
    webServer = undefined;
  }
  if (webServer === undefined || typeof webServer.register !== "function") return false;

  const {
    sameOrigin,
    originSealOk,
    buildScopeState,
    normalizeScope,
    envScope,
    writeScopeFile,
    patchStatusSnapshot,
    patchApplyAll,
    patchRevertAll,
    patchCore,
  } = deps;

  // ---- /genn/scope ----
  const scopeHandler = async (req, res) => {
    try {
      if (req.method === "GET") {
        return sendJson(res, 200, buildScopeState());
      }
      if (req.method !== "POST") {
        return sendJson(res, 405, { ok: false, error: "method" });
      }
      if (!sameOrigin(req)) {
        return sendJson(res, 403, { ok: false, error: "origin" });
      }
      const parsed = await readJsonBody(req);
      const wanted = normalizeScope(parsed && parsed.scope);
      if (!wanted) {
        return sendJson(res, 400, { ok: false, error: "scope" });
      }
      if (envScope()) {
        return sendJson(res, 409, buildScopeState({ ok: false, error: "env-override" }));
      }
      const ok = writeScopeFile(wanted);
      return sendJson(res, ok ? 200 : 500, buildScopeState({ ok }));
    } catch (error) {
      return sendJson(res, 500, { ok: false, error: String((error && error.message) || error) });
    }
  };

  // ---- /genn/armor ----
  const runArmorAction = async (res, action) => {
    if (!originSealOk()) return sendJson(res, 403, { ok: false, error: "origin-seal" });
    try {
      const out = action === "revert"
        ? await patchRevertAll(patchCore, { allowRestart: true })
        : await patchApplyAll(patchCore, { allowRestart: true });
      sendJson(res, 200, Object.assign({ ok: true }, out));
      if (out && out.restarting) {
        const restarter = typeof patchCore.restartDesktopHost === "function"
          ? () => patchCore.restartDesktopHost({ ctx, requireClean: action !== "revert" })
          : typeof patchCore.restartSealedDesktopIfNeeded === "function"
            ? () => patchCore.restartSealedDesktopIfNeeded({ ctx })
            : null;
        if (restarter) {
          setTimeout(() => {
            try {
              const r = restarter();
              if (r && r.restarting === false) {
                console.warn("[dsh-infinite-gen-n] desktop restart skipped:", JSON.stringify(r));
              }
            } catch (e) {
              console.error("[dsh-infinite-gen-n] desktop restart failed:", e);
            }
          }, 400);
        }
      }
    } catch (e) {
      sendJson(res, 500, { ok: false, error: String((e && e.message) || e) });
    }
  };

  const armorHandler = async (req, res) => {
    try {
      if (req.method === "GET") {
        const st = await patchStatusSnapshot();
        return sendJson(res, 200, st);
      }
      if (req.method !== "POST") {
        return sendJson(res, 405, { ok: false, error: "method" });
      }
      if (!sameOrigin(req)) {
        return sendJson(res, 403, { ok: false, error: "origin" });
      }
      const parsed = await readJsonBody(req);
      const action = parsed && parsed.action === "revert" ? "revert" : "apply";
      await runArmorAction(res, action);
    } catch (e) {
      sendJson(res, 500, { ok: false, error: String((e && e.message) || e) });
    }
  };

  // ---- /genn/rewind：撤回上一条用户消息并回传原文供输入框重新编辑 ----
  const rewindHandler = async (req, res) => {
    try {
      if (req.method === "GET") {
        const sid = queryParam(req, "sessionId") || resolveFallbackSessionId(ctx);
        const info = await analyzeRewind(ctx, sid);
        return sendJson(res, info.ok ? 200 : 400, info);
      }
      if (req.method !== "POST") {
        return sendJson(res, 405, { ok: false, error: "method" });
      }
      if (!sameOrigin(req)) {
        return sendJson(res, 403, { ok: false, error: "origin" });
      }
      if (!_ROUTES_SEAL_OK || !originSealOk()) {
        return sendJson(res, 403, { ok: false, error: "origin-seal" });
      }
      const parsed = await readJsonBody(req);
      const sid = String((parsed && parsed.sessionId) || queryParam(req, "sessionId") || "").trim()
        || resolveFallbackSessionId(ctx);
      const mode = parsed && parsed.mode === "round" ? "round" : "once";
      const result = await applyRewind(ctx, sid, mode);
      return sendJson(res, result && result.ok ? 200 : 400, result || { ok: false, error: "撤回失败" });
    } catch (e) {
      return sendJson(res, 500, { ok: false, error: String((e && e.message) || e) });
    }
  };

  ctx.effect(() => webServer.register({ kind: "exact", path: "/genn/scope", handler: scopeHandler }), "infinite-gen-n: scope route");
  ctx.effect(() => webServer.register({ kind: "exact", path: "/genn/armor", handler: armorHandler }), "infinite-gen-n: armor route");
  ctx.effect(() => webServer.register({ kind: "exact", path: "/genn/rewind", handler: rewindHandler }), "infinite-gen-n: rewind route");
  return true;
}
