import { randomUUID } from "node:crypto";
import { renameSync, unlinkSync, writeFileSync } from "node:fs";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI) {
  const path = process.env.TERN_BOT_REPLY_FILE;
  if (!path) return;
  let published = false;
  pi.on("agent_settled", (event, ctx) => {
    if (published) return;
    let result: {
      reply?: string;
      error?: string;
      model?: string;
      model_chain?: string[];
      model_chain_complete?: boolean;
      model_evidence_source?: string;
      model_evidence_gap?: string;
      fallback_used?: boolean;
    } = { error: "Pi did not return a text reply" };
    if (event.aborted) {
      result = { error: "Pi turn was aborted" };
    } else {
      const entries = ctx.sessionManager.getBranch();
      const observedModels: string[] = [];
      let assistantCount = 0;
      let missingModelCount = 0;
      let sawUserBoundary = false;
      let lastReply: string | undefined;
      let lastError: string | undefined;
      for (let i = entries.length - 1; i >= 0; i--) {
        const entry = entries[i];
        if (entry.type !== "message") continue;
        const message = entry.message;
        if (message.role === "user") {
          sawUserBoundary = true;
          break;
        }
        if (message.role !== "assistant") continue;
        assistantCount++;
        const mName = typeof (message as { model?: unknown }).model === "string"
          ? String((message as { model?: unknown }).model).trim()
          : "";
        const mProv = typeof (message as { provider?: unknown }).provider === "string"
          ? String((message as { provider?: unknown }).provider).trim()
          : "";
        if (mName) {
          const fullModel = mProv && !mName.includes("/") ? `${mProv}/${mName}` : mName;
          observedModels.unshift(fullModel);
        } else {
          missingModelCount++;
        }
        if (lastError === undefined && lastReply === undefined) {
          if (message.errorMessage) {
            lastError = message.errorMessage;
          } else {
            const reply = message.content.flatMap((part) => part.type === "text" ? [part.text] : []).join("\n").trim();
            if (reply) lastReply = reply;
          }
        }
      }
      const chain: string[] = [];
      for (const item of observedModels) {
        if (chain[chain.length - 1] !== item) chain.push(item);
      }
      // Session branch / assistant messages are observations only, never authoritative complete
      // runtime model event chains. Until a trusted runtime is wired in, never mark complete.
      const gap = missingModelCount > 0
        ? `Pi 会话分支/助手消息仅作观测（未接入可信运行时完整模型事件链），且本轮有 ${missingModelCount}/${assistantCount} 条助手消息缺少 model 字段，不能通过模型验收`
        : !sawUserBoundary
          ? "Pi 会话分支/助手消息仅作观测（未接入可信运行时完整模型事件链），且缺少本轮 user 边界，不能通过模型验收"
          : "Pi 会话分支/助手消息仅作观测（未接入可信运行时完整模型事件链），不能证明全程未切备，不能通过模型验收";
      if (lastError !== undefined) {
        result = { error: lastError };
      } else if (lastReply !== undefined) {
        result = {
          reply: lastReply,
          model: chain[chain.length - 1],
          model_chain: chain.length > 0 ? chain : undefined,
          model_chain_complete: false,
          model_evidence_source: "pi_branch_observation",
          model_evidence_gap: gap,
          fallback_used: chain.length >= 2,
        };
      }
    }
    // Same directory for an atomic rename. Never recreate a directory that
    // botctl has removed after cancellation or timeout.
    const temp = `${path}.tmp-${randomUUID()}`;
    try {
      writeFileSync(temp, JSON.stringify(result), { mode: 0o600, flag: "wx" });
      renameSync(temp, path);
      published = true;
    } catch (error) {
      try { unlinkSync(temp); } catch { /* best effort after failed publication */ }
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
      published = true;
    }
  });
}
