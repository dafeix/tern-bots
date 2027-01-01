import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const bridge = fileURLToPath(new URL('../lib/agy-bot.mjs', import.meta.url));
test('invalid bank warns without passing credentials or bank details to the ACP peer', () => {
  const check = `
    for (const key of ['TERN_BOT_HINDSIGHT_ENV', 'TERN_BOT_HINDSIGHT_BANK', 'TERN_BOT_HINDSIGHT_MISSION', 'HINDSIGHT_API_TOKEN']) {
      if (key in process.env) process.exit(1);
    }
    console.log('chat available');`;
  const run = spawnSync(process.execPath, [bridge, process.execPath, '-e', check], {
    env: { TERN_BOT_HINDSIGHT_BANK: 'private/bank', TERN_BOT_HINDSIGHT_ENV: 'private/path',
      HINDSIGHT_API_TOKEN: 'private-token', TERN_BOT_HINDSIGHT_MISSION: 'private-mission' },
    input: '', timeout: 5000, encoding: 'utf8',
  });
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stdout, /chat available/);
  assert.match(run.stderr, /invalid Hindsight bank/);
  assert.doesNotMatch(run.stderr, /private/);
});

const fixture = `
import { appendFileSync } from 'node:fs';
globalThis.fetch = async (url, init) => {
  const body = JSON.parse(init.body);
  if (!url.includes('/banks/qa-%E6%B5%8B%E8%AF%95/') || init.headers.Authorization !== 'Bearer fixture-only') throw Error();
  appendFileSync(process.env.LOG, JSON.stringify(body) + '\\n');
  if (body.query?.includes('offline')) throw Error('fixture-only');
  return Response.json(body.query ? { results: [{ text: 'historical fact' }] } : { success: true });
};`;
const peer = `
import { createInterface } from 'node:readline';
import assert from 'node:assert/strict';
assert(!process.env.TERN_BOT_HINDSIGHT_ENV && !process.env.TERN_BOT_HINDSIGHT_BANK && !process.env.HINDSIGHT_API_TOKEN);
const send = frame => console.log(JSON.stringify(frame));
const chunk = (sessionId, text, sessionUpdate = 'agent_message_chunk') => send({ method: 'session/update', params: { sessionId, update: { sessionUpdate, content: { type: 'text', text } } } });
const done = id => send({ id, result: { stopReason: 'end_turn' } });
for await (const line of createInterface({ input: process.stdin })) {
  const {id,method,params} = JSON.parse(line);
  if (method === 'session/load') { chunk('a', 'old history');send({id,result:{}});continue; }
  if (method === 'session/cancel') { chunk('d', 'cancelled');done(4);continue; }
  const text = params.prompt.map(p=>p.text).join('');
  assert.equal(text.includes('historical fact'), id !== 5);
  if (id === 2) {
    chunk('a', 'private', 'agent_thought_chunk');chunk('a', 'alpha');chunk('b', 'beta');
    send({method:'session/request_permission',id:1,params:{sessionId:'a'}});
    done(2);chunk('a', ' answer');done(1);
  } else if (id === 3) { chunk('c', 'incomplete');send({id,error:{code:-1}}); }
  else if (id === 5) { chunk('e', 'normal response');done(5); }
}`;

test('AGY routes by session and request, scrubs secrets, ignores history, thought, errors and cancellations', t => {
  const dir = mkdtempSync(join(tmpdir(), 'tern-agy-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const LOG = join(dir, 'requests');
  const file = join(dir, 'config');
  const preload = join(dir, 'preload.mjs');
  writeFileSync(preload, fixture);
  writeFileSync(file, 'HINDSIGHT_API_TENANT_API_KEY="fixture-only"\n');
  const prompt = (id, sessionId, text) => ({ method: 'session/prompt', id, params: { sessionId, prompt: [{ type: 'text', text }] } });
  const input = [{ method: 'session/load', id: 0, params: { sessionId: 'a' } },
    prompt(1, 'a', 'first fixture-only api_key=never-store AIza123456789 gsk_123456789'), prompt(2, 'b', 'second'),
    prompt(3, 'c', 'failed'), prompt(4, 'd', 'cancel'), { method: 'session/cancel', params: { sessionId: 'd' } },
    prompt(5, 'e', 'offline')].map(frame => JSON.stringify(frame)).join('\n') + '\n';
  const run = spawnSync(process.execPath, ['--import', preload, bridge, process.execPath, '--input-type=module', '-e', peer], {
    env: { LOG, TERN_BOT_HINDSIGHT_BANK: 'qa-测试', TERN_BOT_HINDSIGHT_ENV: file }, input, timeout: 5000, encoding: 'utf8',
  });
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stdout, /normal response/);
  const log = readFileSync(LOG, 'utf8');
  assert.doesNotMatch(log + run.stderr, /fixture-only|never-store|AIza123456789|gsk_123456789|historical fact|private|incomplete|cancelled|old history/);
  const writes = log.trim().split('\n').map(JSON.parse).flatMap(body => body.items ?? []);
  assert.deepEqual(writes.map(item => item.metadata.session_id), ['b', 'a', 'e']);
  assert.match(writes[0].content, /second[\s\S]*beta/);
  assert.match(writes[1].content, /first[\s\S]*alpha answer/);
});

test('AGY binds session context only to verified session/new cwd, once, and skips mismatch/load/unknown (B5)', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'tern-agy-ctx-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const ctxFile = join(dir, 'context.md');
  writeFileSync(ctxFile, 'SESSION_ALPHA_CONTEXT');

  const ctxPeer = `
import { createInterface } from 'node:readline';
import assert from 'node:assert/strict';
assert(!process.env.TERN_BOT_AGY_CONTEXT && !process.env.TERN_BOT_AGY_CWD);
const send = frame => console.log(JSON.stringify(frame));
for await (const line of createInterface({ input: process.stdin })) {
  const { id, method, params } = JSON.parse(line);
  if (method === 'session/new') {
    const sid = params.cwd.includes('alpha') ? 's-alpha' : 's-beta';
    send({ id, result: { sessionId: sid } });
    continue;
  }
  if (method === 'session/load') {
    send({ id, result: {} });
    continue;
  }
  if (method === 'session/prompt') {
    const text = params.prompt.map(p => p.text).join('\\n');
    send({ id, result: { stopReason: 'end_turn', sid: params.sessionId, hasCtx: text.includes('SESSION_ALPHA_CONTEXT') } });
  }
}`;

  async function runSession(env, sequence) {
    const child = spawn(process.execPath, [bridge, process.execPath, '--input-type=module', '-e', ctxPeer], {
      env, stdio: ['pipe', 'pipe', 'pipe'],
    });
    let stderr = '';
    child.stderr.on('data', chunk => { stderr += chunk; });
    const rl = createInterface({ input: child.stdout });
    const iter = rl[Symbol.asyncIterator]();
    const responses = [];
    for (const frame of sequence) {
      child.stdin.write(JSON.stringify(frame) + '\n');
      const { value, done } = await iter.next();
      assert(!done, `unexpected EOF: ${stderr}`);
      responses.push(JSON.parse(value));
    }
    child.stdin.end();
    const code = await new Promise(resolve => child.on('close', resolve));
    assert.equal(code, 0, stderr);
    return responses;
  }

  const res = await runSession(
    { TERN_BOT_AGY_CONTEXT: ctxFile, TERN_BOT_AGY_CWD: '/Users/rex/dev/alpha' },
    [
      { method: 'session/new', id: 1, params: { cwd: '/Users/rex/dev/alpha/' } },
      { method: 'session/new', id: 2, params: { cwd: '/Users/rex/dev/beta' } },
      { method: 'session/load', id: 3, params: { sessionId: 's-loaded' } },
      { method: 'session/prompt', id: 10, params: { sessionId: 's-alpha', prompt: [{ type: 'text', text: 'p1' }] } },
      { method: 'session/prompt', id: 11, params: { sessionId: 's-alpha', prompt: [{ type: 'text', text: 'p2' }] } },
      { method: 'session/prompt', id: 12, params: { sessionId: 's-beta', prompt: [{ type: 'text', text: 'p3' }] } },
      { method: 'session/prompt', id: 13, params: { sessionId: 's-loaded', prompt: [{ type: 'text', text: 'p4' }] } },
      { method: 'session/prompt', id: 14, params: { sessionId: 's-unknown', prompt: [{ type: 'text', text: 'p5' }] } },
    ]
  );
  const promptResults = res.slice(3).map(r => ({ id: r.id, sid: r.result.sid, hasCtx: r.result.hasCtx }));
  assert.deepEqual(promptResults, [
    { id: 10, sid: 's-alpha', hasCtx: true },
    { id: 11, sid: 's-alpha', hasCtx: false },
    { id: 12, sid: 's-beta', hasCtx: false },
    { id: 13, sid: 's-loaded', hasCtx: false },
    { id: 14, sid: 's-unknown', hasCtx: false },
  ]);

  // Fail closed when TERN_BOT_AGY_CWD is missing.
  const fcRes = await runSession(
    { TERN_BOT_AGY_CONTEXT: ctxFile },
    [
      { method: 'session/new', id: 1, params: { cwd: '/Users/rex/dev/alpha' } },
      { method: 'session/prompt', id: 2, params: { sessionId: 's-alpha', prompt: [{ type: 'text', text: 'p1' }] } },
    ]
  );
  assert.deepEqual(fcRes.slice(1).map(r => ({ id: r.id, sid: r.result.sid, hasCtx: r.result.hasCtx })), [
    { id: 2, sid: 's-alpha', hasCtx: false },
  ]);
});
