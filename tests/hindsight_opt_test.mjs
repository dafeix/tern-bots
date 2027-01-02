import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  DEFAULT_MAX_TOKENS,
  DEFAULT_RECALL_TIMEOUT_MS,
  DEFAULT_SHORT_MAX_TOKENS,
  createMemory,
  resolveRecallMaxTokens,
  shouldRecall,
  shouldRetain,
} from '../lib/hindsight.mjs';

const bridge = fileURLToPath(new URL('../lib/agy-bot.mjs', import.meta.url));

async function startMockServer(t, handler) {
  const requests = [];
  const server = createServer((req, res) => {
    let raw = '';
    req.setEncoding('utf8');
    req.on('data', chunk => { raw += chunk; });
    req.on('end', () => {
      const body = raw ? JSON.parse(raw) : undefined;
      const entry = { method: req.method, url: req.url, headers: req.headers, body };
      requests.push(entry);
      handler(entry, res);
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  t.after(() => new Promise(resolve => {
    server.closeAllConnections?.();
    server.close(resolve);
  }));
  return { port, requests };
}

function withMockFetch(t, port, extraCheck) {
  const realFetch = globalThis.fetch;
  globalThis.fetch = (input, init) => {
    extraCheck?.(String(input), init);
    const rewritten = String(input).replace('http://127.0.0.1:8888', `http://127.0.0.1:${port}`);
    return realFetch(rewritten, init);
  };
  t.after(() => { globalThis.fetch = realFetch; });
}

function makeMemoryEnv(t, extra = {}) {
  const saved = {
    TERN_BOT_HINDSIGHT_BANK: process.env.TERN_BOT_HINDSIGHT_BANK,
    TERN_BOT_HINDSIGHT_MISSION: process.env.TERN_BOT_HINDSIGHT_MISSION,
    TERN_BOT_HINDSIGHT_ENV: process.env.TERN_BOT_HINDSIGHT_ENV,
    HINDSIGHT_API_TOKEN: process.env.HINDSIGHT_API_TOKEN,
  };
  t.after(() => {
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  });
  Object.assign(process.env, {
    TERN_BOT_HINDSIGHT_BANK: 'qa-opt',
    HINDSIGHT_API_TOKEN: 'secret-token-fixture',
    ...extra,
  });
}

test('shouldRecall skips empty, punctuation, pure numbers, and trivial confirmations', () => {
  const skipped = [
    '', '   ', '\n\t', '...', '???', '！。', '---', '👍', '👌',
    '0', '123', '42.5', '1,000', '-1', '(123)', '123。',
    '好', '好的', '好的！', '行', '行吧', '嗯', '嗯嗯', '哦', '收到', '收到~',
    '谢谢', '谢谢你', '继续', '开始', '没问题', '可以', '对', '是的', '修一下',
    '哈哈哈', '「好的」', '好，继续', '好，收到！',
    'ok', 'OK.', 'Okay!', 'yes', 'YES', 'no', 'y', 'n', 'done', 'thanks',
    'thanks!!', 'thx', 'thank you', 'go', 'go ahead', 'continue', 'lgtm',
    'sure', 'nice', 'cool', 'got it', 'ok, thanks!', 'ok go',
  ];
  for (const query of skipped) {
    assert.equal(shouldRecall(query), false, `expected skip for ${JSON.stringify(query)}`);
  }
  assert.equal(shouldRecall(null), false);
  assert.equal(shouldRecall(undefined), false);
});

test('shouldRecall keeps substantive short instructions, paths, symbols, and IDs', () => {
  const kept = [
    '查 nginx',
    '看 foo.ts',
    '修 B1',
    'git status',
    'B1',
    '#123',
    '123ms',
    'v2.0',
    '/api/v1/users',
    'ok.js',
    'go.mod',
    'ok, 查 nginx',
    '修一下 auth.ts',
    '继续修复 lib/hindsight.mjs',
    'error 500',
    'good-job',
    '100%',
    'hi foo.ts',
  ];
  for (const query of kept) {
    assert.equal(shouldRecall(query), true, `expected recall for ${JSON.stringify(query)}`);
  }
});

test('shouldRetain skips empty and mutually low-value turns while keeping normal turns', () => {
  assert.equal(shouldRetain('', '正常回复'), false);
  assert.equal(shouldRetain('正常问题', ''), false);
  assert.equal(shouldRetain('   ', '   '), false);
  assert.equal(shouldRetain(null, 'reply'), false);
  assert.equal(shouldRetain('好的', '收到！'), false);
  assert.equal(shouldRetain('ok', 'ok'), false);
  assert.equal(shouldRetain('谢谢', '不客气！'), false);
  assert.equal(shouldRetain('修一下', '好的'), false);
  assert.equal(shouldRetain('123', '456'), false);

  assert.equal(shouldRetain('好的', '已修复 lib/hindsight.mjs 的超时降级逻辑，测试通过。'), true);
  assert.equal(shouldRetain('查 nginx', '已确认运行正常'), true);
  assert.equal(shouldRetain('修一下 auth.ts', '已完成'), true);
  assert.equal(shouldRetain('为什么 502？', '上游连接超时。'), true);
});

test('resolveRecallMaxTokens scales budget dynamically and respects overrides', () => {
  assert.equal(DEFAULT_RECALL_TIMEOUT_MS, 4500);
  assert.equal(DEFAULT_SHORT_MAX_TOKENS, 512);
  assert.equal(DEFAULT_MAX_TOKENS, 1024);

  assert.equal(resolveRecallMaxTokens('查 nginx'), 512);
  assert.equal(resolveRecallMaxTokens('看 foo.ts'), 512);
  assert.equal(resolveRecallMaxTokens('修 B1'), 512);
  assert.equal(resolveRecallMaxTokens('git status'), 512);
  assert.equal(resolveRecallMaxTokens('帮我查一下 nginx 报错原因。'), 512);

  assert.equal(resolveRecallMaxTokens('修 B1\n顺便看 B2'), 1024);
  assert.equal(resolveRecallMaxTokens('先看日志。再查配置'), 1024);
  assert.equal(resolveRecallMaxTokens('上一次压测时 nginx 出现的 502 超时是什么原因，需要改哪些参数'), 1024);

  assert.equal(resolveRecallMaxTokens('查 nginx', { shortMaxTokens: 256, maxTokens: 768 }), 256);
  assert.equal(resolveRecallMaxTokens('修 B1\n顺便看 B2', { shortMaxTokens: 256, maxTokens: 768 }), 768);
  assert.equal(resolveRecallMaxTokens('查 nginx', { maxTokens: 300 }), 300);
});

test('createMemory skips trivial recall/retain, adjusts max_tokens, preserves scrub & redirect:error', async t => {
  const { port, requests } = await startMockServer(t, (req, res) => {
    res.setHeader('Content-Type', 'application/json');
    if (req.url.endsWith('/memories/recall')) {
      if (req.body.query.includes('redirect-test')) {
        res.statusCode = 302;
        res.setHeader('Location', 'http://127.0.0.1:9/evil');
        res.end('');
        return;
      }
      res.end(JSON.stringify({ results: [{ text: 'fact with api_key=leak-me AIza123456789' }] }));
      return;
    }
    if (req.url.endsWith('/memories')) {
      res.end(JSON.stringify({ success: true }));
      return;
    }
    res.statusCode = 404;
    res.end('{}');
  });

  const redirects = [];
  withMockFetch(t, port, (_url, init) => {
    redirects.push(init.redirect);
  });

  makeMemoryEnv(t, { TERN_BOT_HINDSIGHT_MISSION: 'test-mission' });
  const memory = createMemory();
  assert.ok(memory);
  assert.equal(process.env.TERN_BOT_HINDSIGHT_BANK, undefined);
  assert.equal(process.env.TERN_BOT_HINDSIGHT_MISSION, undefined);
  assert.equal(process.env.HINDSIGHT_API_TOKEN, undefined);

  // Short confirmation words must trigger 0 HTTP requests (not even bank init).
  assert.equal(await memory.recall('好的'), '');
  assert.equal(await memory.recall('OK!'), '');
  assert.equal(await memory.recall('123'), '');
  assert.equal(await memory.recall('...'), '');
  assert.equal(requests.length, 0);

  // Low-value turn must trigger 0 HTTP requests.
  await memory.retain({
    agent: 'agy', sessionId: 's1', turnId: 't0',
    user: '谢谢', assistant: '不客气！', timestamp: '2027-01-02T00:00:00.000Z',
  });
  assert.equal(requests.length, 0);

  // Clear mission for direct POST assertions below.
  makeMemoryEnv(t);
  const direct = createMemory();
  assert.ok(direct);

  const shortFact = await direct.recall('查 nginx');
  assert.match(shortFact, /\[redacted\]/);
  assert.doesNotMatch(shortFact, /leak-me|AIza123456789/);
  assert.equal(requests.at(-1).body.max_tokens, 512);
  assert.equal(requests.at(-1).headers.authorization, 'Bearer secret-token-fixture');

  await direct.recall('上一次压测时 nginx 出现的 502 超时是什么原因，需要改哪些参数');
  assert.equal(requests.at(-1).body.max_tokens, 1024);

  await direct.recall('查 nginx', { maxTokens: 320 });
  assert.equal(requests.at(-1).body.max_tokens, 320);

  // redirect: 'error' must remain enforced and degrade gracefully.
  assert.equal(await direct.recall('redirect-test'), '');

  await direct.retain({
    agent: 'agy',
    sessionId: 'sess-1',
    turnId: 'turn-1',
    user: '查 secret-token-fixture api_key=abc123 https://user:pass@example.com/path?token=xyz',
    assistant: '已处理 data:image/png;base64,iVBORw0KGgo= 完成',
    timestamp: '2027-01-02T00:00:00.000Z',
  });
  const retainReq = requests.at(-1);
  assert.equal(retainReq.url, '/v1/default/banks/qa-opt/memories');
  assert.equal(retainReq.body.async, true);
  assert.equal(retainReq.body.items[0].document_id, 'agy-sess-1-turn-1');
  const content = retainReq.body.items[0].content;
  assert.doesNotMatch(content, /secret-token-fixture|abc123|user:pass|token=xyz|iVBORw0KGgo/);
  assert.match(content, /\[redacted\]/);
  assert.match(content, /\[media\]/);
  assert.ok(redirects.length > 0 && redirects.every(r => r === 'error'));
});

test('createMemory recall timeout falls back quickly to empty string', async t => {
  const { port } = await startMockServer(t, (_req, res) => {
    setTimeout(() => {
      if (!res.destroyed) {
        res.setHeader('Content-Type', 'application/json');
        res.end(JSON.stringify({ results: [{ text: 'too late' }] }));
      }
    }, 1500).unref();
  });
  withMockFetch(t, port);
  makeMemoryEnv(t);
  const memory = createMemory({ recallTimeoutMs: 150 });
  const start = Date.now();
  const result = await memory.recall('查慢接口');
  const elapsed = Date.now() - start;
  assert.equal(result, '');
  assert.ok(elapsed < 800, `expected fast timeout fallback, took ${elapsed}ms`);
});

test('createMemory respects custom dynamic maxTokens options', async t => {
  const { port, requests } = await startMockServer(t, (_req, res) => {
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({ results: [] }));
  });
  withMockFetch(t, port);
  makeMemoryEnv(t);
  const memory = createMemory({ shortMaxTokens: 256, maxTokens: 768, shortQueryLength: 16 });
  await memory.recall('看 foo.ts');
  assert.equal(requests.at(-1).body.max_tokens, 256);
  await memory.recall('帮我分析一下这个模块的超时策略与重试边界');
  assert.equal(requests.at(-1).body.max_tokens, 768);
});

test('agy-bot does not block end_turn forwarding on slow retain and flushes before exit', async t => {
  let retainStartedAt = 0;
  let retainFinishedAt = 0;
  const { port, requests } = await startMockServer(t, (req, res) => {
    res.setHeader('Content-Type', 'application/json');
    if (req.url.endsWith('/memories/recall')) {
      res.end(JSON.stringify({ results: [] }));
      return;
    }
    if (req.url.endsWith('/memories')) {
      retainStartedAt = Date.now();
      setTimeout(() => {
        retainFinishedAt = Date.now();
        if (!res.destroyed) res.end(JSON.stringify({ success: true }));
      }, 600);
    }
  });

  const dir = mkdtempSync(join(tmpdir(), 'tern-agy-opt-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const preload = join(dir, 'preload.mjs');
  writeFileSync(preload, `
    const realFetch = globalThis.fetch;
    globalThis.fetch = (input, init) => {
      const rewritten = String(input).replace('http://127.0.0.1:8888', 'http://127.0.0.1:${port}');
      return realFetch(rewritten, init);
    };
  `);
  const peer = `
    import { createInterface } from 'node:readline';
    for await (const line of createInterface({ input: process.stdin })) {
      const { id, method, params } = JSON.parse(line);
      if (method === 'session/prompt') {
        console.log(JSON.stringify({ method: 'session/update', params: { sessionId: params.sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'fast reply' } } } }));
        console.log(JSON.stringify({ id, result: { stopReason: 'end_turn' } }));
      }
    }
  `;

  const child = spawn(process.execPath, ['--import', preload, bridge, process.execPath, '--input-type=module', '-e', peer], {
    env: { TERN_BOT_HINDSIGHT_BANK: 'qa-opt', HINDSIGHT_API_TOKEN: 'fixture-token' },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  let stderr = '';
  child.stderr.on('data', chunk => { stderr += chunk; });
  const rl = createInterface({ input: child.stdout });
  const iter = rl[Symbol.asyncIterator]();

  const sentAt = Date.now();
  child.stdin.write(JSON.stringify({
    method: 'session/prompt',
    id: 1,
    params: { sessionId: 's-fast', prompt: [{ type: 'text', text: '查 nginx 状态' }] },
  }) + '\n');

  const first = JSON.parse((await iter.next()).value);
  assert.equal(first.method, 'session/update');
  const endTurn = JSON.parse((await iter.next()).value);
  assert.equal(endTurn.result.stopReason, 'end_turn');
  const forwardElapsed = Date.now() - sentAt;
  assert.ok(forwardElapsed < 400, `end_turn blocked by slow retain: ${forwardElapsed}ms`);

  // Close stdin so child exits right away; agy-bot must wait for in-flight retain to finish.
  child.stdin.end();
  const code = await new Promise(resolve => child.on('close', resolve));
  assert.equal(code, 0, stderr);
  assert.ok(retainStartedAt > 0, 'retain request should have started');
  assert.ok(retainFinishedAt >= retainStartedAt + 550, 'agy-bot should wait for slow retain before exiting');
  assert.equal(requests.filter(r => r.url.endsWith('/memories')).length, 1);
});

test('agy-bot drain timeout prevents hanging forever on stalled retain and handles errors', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'tern-agy-drain-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const preload = join(dir, 'preload.mjs');
  writeFileSync(preload, `
    globalThis.fetch = async (url, init) => {
      if (String(url).endsWith('/memories/recall')) return Response.json({ results: [] });
      // Intentionally ignore AbortSignal to exercise agy-bot's RETAIN_DRAIN_TIMEOUT_MS race.
      return new Promise(() => {});
    };
  `);
  const peer = `
    import { createInterface } from 'node:readline';
    for await (const line of createInterface({ input: process.stdin })) {
      const { id, method, params } = JSON.parse(line);
      if (method === 'session/prompt') {
        console.log(JSON.stringify({ method: 'session/update', params: { sessionId: params.sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'done reply' } } } }));
        console.log(JSON.stringify({ id, result: { stopReason: 'end_turn' } }));
      }
    }
  `;

  const child = spawn(process.execPath, ['--import', preload, bridge, process.execPath, '--input-type=module', '-e', peer], {
    env: { TERN_BOT_HINDSIGHT_BANK: 'qa-opt', HINDSIGHT_API_TOKEN: 'fixture-token' },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  let stderr = '';
  child.stderr.on('data', chunk => { stderr += chunk; });
  const rl = createInterface({ input: child.stdout });
  const iter = rl[Symbol.asyncIterator]();

  child.stdin.write(JSON.stringify({
    method: 'session/prompt',
    id: 1,
    params: { sessionId: 's-hang', prompt: [{ type: 'text', text: '查 nginx 挂起场景' }] },
  }) + '\n');
  await iter.next(); // session/update
  const endTurn = JSON.parse((await iter.next()).value);
  assert.equal(endTurn.result.stopReason, 'end_turn');

  const exitStart = Date.now();
  child.stdin.end();
  const code = await new Promise(resolve => child.on('close', resolve));
  const drainElapsed = Date.now() - exitStart;
  assert.equal(code, 0, stderr);
  assert.ok(drainElapsed >= 3800 && drainElapsed < 6000, `expected ~4s drain timeout, took ${drainElapsed}ms`);
});

test('agy-bot swallows retain rejection without unhandledRejection crash', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'tern-agy-err-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const preload = join(dir, 'preload.mjs');
  writeFileSync(preload, `
    globalThis.fetch = async (url) => {
      if (String(url).endsWith('/memories/recall')) return Response.json({ results: [] });
      throw new Error('retain boom');
    };
  `);
  const peer = `
    import { createInterface } from 'node:readline';
    for await (const line of createInterface({ input: process.stdin })) {
      const { id, method, params } = JSON.parse(line);
      if (method === 'session/prompt') {
        console.log(JSON.stringify({ method: 'session/update', params: { sessionId: params.sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'reply ok' } } } }));
        console.log(JSON.stringify({ id, result: { stopReason: 'end_turn' } }));
      }
    }
  `;

  const child = spawn(process.execPath, ['--import', preload, bridge, process.execPath, '--input-type=module', '-e', peer], {
    env: { TERN_BOT_HINDSIGHT_BANK: 'qa-opt', HINDSIGHT_API_TOKEN: 'fixture-token' },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  let stderr = '';
  child.stderr.on('data', chunk => { stderr += chunk; });
  const rl = createInterface({ input: child.stdout });
  const iter = rl[Symbol.asyncIterator]();

  child.stdin.write(JSON.stringify({
    method: 'session/prompt',
    id: 1,
    params: { sessionId: 's-err', prompt: [{ type: 'text', text: '查 nginx 错误处理' }] },
  }) + '\n');
  await iter.next();
  const endTurn = JSON.parse((await iter.next()).value);
  assert.equal(endTurn.result.stopReason, 'end_turn');

  child.stdin.end();
  const code = await new Promise(resolve => child.on('close', resolve));
  assert.equal(code, 0, stderr);
  assert.match(stderr, /Hindsight retain not confirmed/);
  assert.doesNotMatch(stderr, /UnhandledPromiseRejection|unhandled/i);
});
