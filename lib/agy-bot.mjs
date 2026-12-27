import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { pipeline } from 'node:stream/promises';
import { createMemory } from './hindsight.mjs';

const [, , command, ...args] = process.argv;
const memory = createMemory();
const { TERN_BOT_AGY_CONTEXT: contextFile, ...env } = process.env;
const context = contextFile && readFileSync(contextFile, 'utf8');
const child = spawn(command, args, { env, stdio: [context || memory ? 'pipe' : 'inherit', memory ? 'pipe' : 'inherit', 'inherit'] });
child.on('error', () => console.error('AGY: failed to launch ACP'));
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => child.kill(signal));
const initialized = new Set();
const loads = new Map();
const replaying = new Set();
const requests = new Map();
const sessions = new Map();

async function incoming(frame) {
  const { method, params, id } = frame;
  const sid = params?.sessionId;
  // A pipelined prompt can arrive before the peer has finished replaying session/load.
  if (memory && method === 'session/load' && sid && id != null) {
    loads.set(id, sid);
    replaying.add(sid);
  }
  if (method === 'session/cancel') {
    const turn = sessions.get(sid);
    if (turn) turn.cancelled = true;
  }
  if (method !== 'session/prompt' || !Array.isArray(params?.prompt)) return false;
  const prefix = [];
  if (context && !initialized.has(sid)) {
    initialized.add(sid);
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
      await memory.retain({ ...turn, timestamp: new Date().toISOString() });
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
  process.exit(code ?? 1);
});
