import { randomUUID } from "node:crypto";
import { renameSync, unlinkSync, writeFileSync } from "node:fs";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI) {
  const path = process.env.TERN_BOT_REPLY_FILE;
  if (!path) return;
  let published = false;
  pi.on("agent_settled", (event, ctx) => {
    if (published) return;
    let result: { reply?: string; error?: string } = { error: "Pi did not return a text reply" };
    if (event.aborted) {
      result = { error: "Pi turn was aborted" };
    } else {
      const entries = ctx.sessionManager.getBranch();
      for (let i = entries.length - 1; i >= 0; i--) {
        const entry = entries[i];
        if (entry.type !== "message") continue;
        const message = entry.message;
        if (message.role === "user") break;
        if (message.role !== "assistant") continue;
        if (message.errorMessage) {
          result = { error: message.errorMessage };
          break;
        }
        const reply = message.content.flatMap((part) => part.type === "text" ? [part.text] : []).join("\n").trim();
        if (reply) result = { reply };
        break;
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
