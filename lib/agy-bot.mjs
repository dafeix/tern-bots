import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { pipeline } from 'node:stream/promises';
import { createMemory } from './hindsight.mjs';

function normalizeCwd(raw) {
  if (typeof raw !== 'string' || !raw.startsWith('/') || /[\0\r\n]/.test(raw)) return null;
  const collapsed = raw.replace(/\/+/g, '/');
  const trimmed = collapsed.length > 1 && collapsed.endsWith('/') ? collapsed.slice(0, -1) : collapsed;
  if (trimmed === '/') return '/';
  const segments = trimmed.slice(1).split('/');
  if (segments.some(seg => !seg || seg === '.' || seg === '..')) return null;
  return trimmed;
}

const [, , command, ...args] = process.argv;
const memory = createMemory();
const { TERN_BOT_AGY_CONTEXT: contextFile, TERN_BOT_AGY_CWD: rawTargetCwd, ...env } = process.env;
const context = contextFile && readFileSync(contextFile, 'utf8');
// Fail closed: session context is injected only when bound to a verified target cwd via session/new.
const targetCwd = context ? normalizeCwd(rawTargetCwd) : null;
const trackContext = Boolean(context && targetCwd);
const child = spawn(command, args, {
  env,
  stdio: [trackContext || memory ? 'pipe' : 'inherit', trackContext || memory ? 'pipe' : 'inherit', 'inherit'],
});
child.on('error', () => console.error('AGY: failed to launch ACP'));
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => child.kill(signal));
const pendingNew = new Map();
const eligibleContextSessions = new Set();
const loadedSessions = new Set();
const loads = new Map();
const replaying = new Set();
const requests = new Map();
const sessions = new Map();
const inFlightRetains = new Set();
const RETAIN_DRAIN_TIMEOUT_MS = 4000;

async function drainRetains(timeoutMs) {
  if (!inFlightRetains.size) return;
  let timer;
  try {
    await Promise.race([
      Promise.allSettled(inFlightRetains),
      new Promise(resolve => {
        timer = setTimeout(resolve, timeoutMs);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

async function incoming(frame) {
  const { method, params, id } = frame;
  const sid = params?.sessionId;
  if (trackContext && method === 'session/new' && id != null) {
    pendingNew.set(id, normalizeCwd(params?.cwd));
  }
  if (method === 'session/load' && sid) {
    // Resumed sessions must never receive one-shot new-session context.
    loadedSessions.add(sid);
    eligibleContextSessions.delete(sid);
    // A pipelined prompt can arrive before the peer has finished replaying session/load.
    if (memory && id != null) {
      loads.set(id, sid);
      replaying.add(sid);
    }
  }
  if (method === 'session/cancel') {
    const turn = sessions.get(sid);
    if (turn) turn.cancelled = true;
  }
  if (method !== 'session/prompt' || !Array.isArray(params?.prompt)) return false;
  const prefix = [];
  if (trackContext && sid && eligibleContextSessions.has(sid)) {
    eligibleContextSessions.delete(sid);
    prefix.push({ type: 'text', text: context });
  }
  if (memory && sid && id != null) {
    const user = params.prompt.filter(part => part.type === 'text').map(part => part.text).join('\n').trim();
    if (user) {
      const turn = { agent: 'agy', sessionId: sid, turnId: randomUUID(), user, assistant: '' };
      const previous = sessions.get(sid);
      // ACP chunks carry only the session ID. Never guess attribution on overlapping requests.
      if (previous) previous.cancelled = turn.cancelled = true;
      sessions.set(sid, turn);
      requests.set(id, turn);
      const facts = await memory.recall(user);
      if (facts) prefix.push({ type: 'text', text: facts + '\n\n本轮用户消息：\n' });
    }
  }
  params.prompt.unshift(...prefix);
  return prefix.length > 0;
}

async function outgoing(frame) {
  if (frame.method === 'session/update') {
    const { sessionId, update } = frame.params;
    if (replaying.has(sessionId)) return;
    const turn = sessions.get(sessionId);
    if (turn && !turn.cancelled && update.sessionUpdate === 'agent_message_chunk' && update.content?.type === 'text') {
      turn.assistant += update.content.text;
    }
  } else if (!frame.method && pendingNew.has(frame.id)) {
    const reqCwd = pendingNew.get(frame.id);
    pendingNew.delete(frame.id);
    const newSid = frame.result?.sessionId;
    if (!frame.error && newSid && reqCwd && reqCwd === targetCwd && !loadedSessions.has(newSid)) {
      eligibleContextSessions.add(newSid);
    }
  } else if (!frame.method && loads.has(frame.id)) {
    const sid = loads.get(frame.id);
    loads.delete(frame.id);
    replaying.delete(sid);
    if (frame.error && sessions.has(sid)) sessions.get(sid).cancelled = true;
  } else if (!frame.method && requests.has(frame.id)) {
    const turn = requests.get(frame.id);
    requests.delete(frame.id);
    if (sessions.get(turn.sessionId) === turn) sessions.delete(turn.sessionId);
    if (!turn.cancelled && frame.result?.stopReason === 'end_turn' && turn.assistant.trim()) {
      const record = { ...turn, timestamp: new Date().toISOString() };
      const task = Promise.resolve()
        .then(() => memory.retain(record))
        .catch(() => console.error('tern-bots: Hindsight retain not confirmed'))
        .finally(() => inFlightRetains.delete(task));
      inFlightRetains.add(task);
    }
  }
}

function forward(source, destination, handle) {
  return pipeline(source, async function* (input) {
    for await (const line of createInterface({ input, crlfDelay: Infinity })) {
      if (!line.trim()) continue;
      const frame = JSON.parse(line);
      yield (await handle(frame) ? JSON.stringify(frame) : line) + '\n';
    }
  }, destination).catch(error => {
    if (!['EPIPE', 'ERR_STREAM_PREMATURE_CLOSE'].includes(error.code)) {
      console.error('AGY: invalid ACP stream');
      child.kill();
    }
  });
}
if (child.stdin) void forward(process.stdin, child.stdin, incoming);
const flushed = child.stdout && forward(child.stdout, process.stdout, outgoing);
child.on('close', async code => {
  await flushed;
  await drainRetains(RETAIN_DRAIN_TIMEOUT_MS);
  process.exit(code ?? 1);
});
