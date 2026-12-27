import type { ExtensionAPI, MessageStartEvent } from "@earendil-works/pi-coding-agent";
import { createMemory } from "./hindsight.mjs";

type UserMessage = Extract<MessageStartEvent["message"], { role: "user" }>;
type Input = { text: string; real: boolean; images: boolean; command?: string };
interface RetainedTurn {
  agent: "pi";
  sessionId: string;
  turnId: string;
  user: string;
  assistant: string;
  timestamp: string;
}

function textOnly(content: string | readonly { type: string; text?: string }[]): string {
  if (typeof content === "string") return content;
  let text = "";
  for (const part of content) {
    if (part.type === "text" && part.text) text += text ? `\n${part.text}` : part.text;
  }
  return text;
}

export default function (pi: ExtensionAPI) {
  const memory = createMemory();
  if (!memory) return;

  const inputs: Input[] = [];
  const delivered: { message: UserMessage; text?: string }[] = [];
  const completed = new Map<string, RetainedTurn>();
  let current: { turnId: string; user: string; recall: string } | undefined;

  const reset = () => {
    inputs.length = 0;
    delivered.length = 0;
    completed.clear();
    current = undefined;
  };
  pi.on("session_start", reset);
  pi.on("session_tree", reset);

  pi.on("input", (event) => {
    const real = event.source === "interactive" || event.source === "rpc";
    const name = /^\/([^\s]+)/.exec(event.text)?.[1];
    const command = name && pi.getCommands().find((cmd) => cmd.name === name && cmd.source !== "extension");
    inputs.push({ text: event.text, real, images: !!event.images?.length, command: command ? name : undefined });
  });

  pi.on("message_start", ({ message }) => {
    if (message.role !== "user") return;
    const text = textOnly(message.content);
    // Input supplies origin and unexpanded text; message_start proves delivery (also for RPC queues).
    let index = inputs.findIndex((input) => text === input.text);
    if (index === -1) {
      index = inputs.findIndex((input) => input.images && text.startsWith(`${input.text}\n\n`));
    }
    if (index === -1) {
      // Pi does not propagate input IDs through skill/template expansion. Only pair an
      // expanded message when there is one candidate; never retain the expanded file text.
      const skill = /^<skill name="([^"]+)" location=/.exec(text)?.[1];
      const matchesExpansion = ({ command }: Input) =>
        command && (skill ? command === `skill:${skill}` : !command.startsWith("skill:"));
      const first = inputs.findIndex(matchesExpansion);
      if (first === inputs.findLastIndex(matchesExpansion)) index = first;
    }
    const input = inputs[index];
    if (input) inputs.splice(index, 1);
    delivered.push({ message, text: input?.real ? input.text.trim() : undefined });
  });

  pi.on("context_with_system", async (event, ctx) => {
    if (delivered.length) {
      current = undefined;
      let user = "";
      let last: UserMessage | undefined;
      for (const item of delivered) {
        if (!item.text) continue;
        user += user ? `\n\n${item.text}` : item.text;
        last = item.message;
      }
      delivered.length = 0;
      if (last && !ctx.signal?.aborted) {
        let entry = ctx.sessionManager.getLeafEntry();
        while (entry && !(entry.type === "message" && entry.message === last)) {
          entry = entry.parentId ? ctx.sessionManager.getEntry(entry.parentId) : undefined;
        }
        if (entry) current = { turnId: entry.id, user, recall: await memory.recall(user) };
      }
    }
    if (!current?.recall || ctx.signal?.aborted) return;
    // This hook receives a request-only copy, unlike persistent system prompt sections.
    const head = event.messages[0];
    if (head?.role === "system") {
      head.sections = { ...head.sections, tern_bot_hindsight: current.recall };
    } else {
      event.messages.unshift({ role: "system", content: current.recall, timestamp: 0 });
    }
    return { messages: event.messages };
  });

  pi.on("turn_end", (event, ctx) => {
    if (!current || event.message.role !== "assistant") return;
    const { turnId, user } = current;
    completed.delete(turnId);
    const { content, stopReason, errorMessage } = event.message;
    if (stopReason !== "stop" || errorMessage || content.some((part) => part.type === "toolCall")) return;
    const assistant = textOnly(content).trim();
    const entry = ctx.sessionManager.getEntry(event.messageEntryId);
    if (!assistant || !entry) return;
    completed.set(turnId, {
      agent: "pi", sessionId: ctx.sessionManager.getSessionId(), turnId, user, assistant,
      timestamp: entry.timestamp,
    });
  });

  pi.on("agent_settled", async (event) => {
    // A normal-looking turn can still be cancelled before the whole run settles.
    const writes = event.aborted ? [] : Array.from(completed.values(), (record) => memory.retain(record));
    reset();
    if (writes.length) await Promise.all(writes);
  });
}
