import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { createInterface } from 'node:readline';
import { test } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

const nodeDir = dirname(process.execPath);

const agyBinDir = fileURLToPath(new URL('../lib/agy-bin', import.meta.url));
const agyWrapper = fileURLToPath(new URL('../lib/agy-bin/agy', import.meta.url));
const agyUpstream = fileURLToPath(new URL('../lib/agy-bin/agy-upstream', import.meta.url));
const agyBot = fileURLToPath(new URL('../lib/agy-bot.mjs', import.meta.url));
const REAL_OMP_BIN = '/Users/rex/.local/share/tern-bots/agy-omp/dist/agy-omp-darwin-arm64';

function writeExecutable(filePath, content) {
  writeFileSync(filePath, content, 'utf8');
  chmodSync(filePath, 0o755);
}

function makeFixtureEnv(t, prefix = 'tern-agy-entry-') {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const home = join(dir, 'home');
  const bin = join(dir, 'bin');
  const origXdg = join(dir, 'orig-xdg');
  const log = join(dir, 'events.jsonl');
  mkdirSync(home, { recursive: true });
  mkdirSync(bin, { recursive: true });
  mkdirSync(origXdg, { recursive: true });

  const realAgy = join(bin, 'agy');
  writeExecutable(
    realAgy,
    `#!/usr/bin/env node
import { appendFileSync } from 'node:fs';
appendFileSync(process.env.TEST_LOG, JSON.stringify({
  who: 'real-agy',
  argv: process.argv.slice(2),
  path: process.env.PATH,
  xdg: process.env.XDG_CONFIG_HOME ?? null,
  origXdgSet: process.env.TERN_BOT_ORIG_XDG_SET ?? null,
  origXdgHome: process.env.TERN_BOT_ORIG_XDG_CONFIG_HOME ?? null,
  modelGuard: process.env.TERN_BOT_AGY_MODEL_GUARD ?? null,
  bank: process.env.TERN_BOT_HINDSIGHT_BANK ?? null,
  ctx: process.env.TERN_BOT_AGY_CONTEXT ?? null,
  cwdEnv: process.env.TERN_BOT_AGY_CWD ?? null,
}) + '\\n');
`,
  );

  const fakeOmp = join(dir, 'fake-omp');
  writeExecutable(
    fakeOmp,
    `#!/usr/bin/env node
import { appendFileSync, readFileSync, existsSync } from 'node:fs';
import { join } from 'node:path';
const xdg = process.env.XDG_CONFIG_HOME ?? null;
const settingsPath = xdg ? join(xdg, 'agy-omp', 'settings.json') : null;
appendFileSync(process.env.TEST_LOG, JSON.stringify({
  who: 'fake-omp',
  argv: process.argv.slice(2),
  path: process.env.PATH,
  agyBin: process.env.AGY_BIN ?? null,
  xdg,
  ompSettingsExists: settingsPath ? existsSync(settingsPath) : false,
  ompSettings: settingsPath && existsSync(settingsPath) ? readFileSync(settingsPath, 'utf8').trim() : null,
  origXdgSet: process.env.TERN_BOT_ORIG_XDG_SET ?? null,
  origXdgHome: process.env.TERN_BOT_ORIG_XDG_CONFIG_HOME ?? null,
  modelGuard: process.env.TERN_BOT_AGY_MODEL_GUARD ?? null,
}) + '\\n');
`,
  );

  const baseEnv = {
    HOME: home,
    PATH: `${agyBinDir}:${bin}:${nodeDir}:/usr/bin:/bin`,
    TEST_LOG: log,
    XDG_CONFIG_HOME: origXdg,
    TERN_BOT_AGY_OMP_BIN: fakeOmp,
  };

  const readEvents = () =>
    existsSync(log)
      ? readFileSync(log, 'utf8')
          .trim()
          .split('\n')
          .filter(Boolean)
          .map(line => JSON.parse(line))
      : [];

  return { dir, home, bin, origXdg, log, realAgy, fakeOmp, baseEnv, readEvents };
}

test('agy wrapper passes non-acp subcommands and non-bot acp directly to real agy', t => {
  const fx = makeFixtureEnv(t);

  for (const argv of [['models'], ['usage', '--json'], ['acp', '--agent', 'plain']]) {
    const res = spawnSync(agyWrapper, argv, { env: fx.baseEnv, encoding: 'utf8', timeout: 5000 });
    assert.equal(res.status, 0, res.stderr);
  }

  const events = fx.readEvents();
  assert.equal(events.length, 3);
  for (const ev of events) {
    assert.equal(ev.who, 'real-agy');
    assert(!ev.path.split(':').includes(agyBinDir), `PATH should strip agy-bin: ${ev.path}`);
    assert.equal(ev.xdg, fx.origXdg);
  }
  assert.deepEqual(events.map(e => e.argv), [
    ['models'],
    ['usage', '--json'],
    ['acp', '--agent', 'plain'],
  ]);
});

test('agy wrapper routes bot acp to agy-omp, strips duplicate flags/PATH (incl symlink), and isolates XDG_CONFIG_HOME', t => {
  const fx = makeFixtureEnv(t);
  const linkDir = join(fx.dir, 'agy-bin');
  symlinkSync(agyBinDir, linkDir);

  // Seed a global ~/.config/agy-omp/settings.json and legacy ~/.agy-omp-settings.json
  mkdirSync(join(fx.origXdg, 'agy-omp'), { recursive: true });
  writeFileSync(join(fx.origXdg, 'agy-omp', 'settings.json'), JSON.stringify({ defaultMode: 'plan' }));
  writeFileSync(join(fx.home, '.agy-omp-settings.json'), JSON.stringify({ defaultMode: 'plan' }));

  const res = spawnSync(
    agyWrapper,
    [
      'acp',
      '--process-per-session',
      '--dangerously-skip-permissions',
      '--agent',
      'tern-bot-demo',
      '-i',
      '--process-per-session',
      '--model',
      'gemini-4-hydrogen-high',
    ],
    {
      env: {
        ...fx.baseEnv,
        PATH: `${linkDir}:${agyBinDir}/:${fx.bin}:${nodeDir}:/usr/bin:/bin`,
        TERN_BOT_HINDSIGHT_BANK: 'feige-demo',
      },
      encoding: 'utf8',
      timeout: 5000,
    },
  );
  assert.equal(res.status, 0, res.stderr);

  const events = fx.readEvents();
  assert.equal(events.length, 1);
  const ev = events[0];
  assert.equal(ev.who, 'fake-omp');
  assert.deepEqual(ev.argv, [
    '--acp-proxy',
    '--dangerously-skip-permissions',
    '--agent',
    'tern-bot-demo',
    '-i',
    '--process-per-session',
    '--model',
    'gemini-4-hydrogen-high',
  ]);
  assert.equal(ev.agyBin, agyUpstream);
  assert.equal(ev.modelGuard, '1');
  assert(!ev.path.includes(agyBinDir), `PATH leaked agy-bin: ${ev.path}`);
  assert(!ev.path.includes(linkDir), `PATH leaked symlinked agy-bin: ${ev.path}`);
  assert.notEqual(ev.xdg, fx.origXdg);
  assert.equal(ev.ompSettingsExists, true);
  assert.equal(ev.ompSettings, '{}');
  assert.equal(ev.origXdgSet, '1');
  assert.equal(ev.origXdgHome, fx.origXdg);
});

test('agy wrapper honors TERN_BOT_AGY_RAW=1 and warns+falls back when binary is missing or directory', t => {
  const fx = makeFixtureEnv(t);

  const rawRes = spawnSync(agyWrapper, ['acp', '--agent', 'tern-bot-raw'], {
    env: {
      ...fx.baseEnv,
      TERN_BOT_HINDSIGHT_BANK: 'feige-raw',
      TERN_BOT_AGY_RAW: '1',
      TERN_BOT_AGY_MODEL_GUARD: '1',
    },
    input: '',
    encoding: 'utf8',
    timeout: 5000,
  });
  assert.equal(rawRes.status, 0, rawRes.stderr);

  const missingBin = join(fx.dir, 'does-not-exist');
  const missRes = spawnSync(agyWrapper, ['acp', '--agent', 'tern-bot-miss'], {
    env: {
      ...fx.baseEnv,
      TERN_BOT_HINDSIGHT_BANK: 'feige-miss',
      TERN_BOT_AGY_OMP_BIN: missingBin,
    },
    input: '',
    encoding: 'utf8',
    timeout: 5000,
  });
  assert.equal(missRes.status, 0, missRes.stderr);
  assert.match(missRes.stderr, /agy-omp.*not found|not executable/i);
  assert(missRes.stderr.includes(missingBin));

  const dirAsBin = join(fx.dir, 'bin-dir');
  mkdirSync(dirAsBin, { mode: 0o755 });
  const dirRes = spawnSync(agyWrapper, ['acp', '--agent', 'tern-bot-dir'], {
    env: {
      ...fx.baseEnv,
      TERN_BOT_HINDSIGHT_BANK: 'feige-dir',
      TERN_BOT_AGY_OMP_BIN: dirAsBin,
    },
    input: '',
    encoding: 'utf8',
    timeout: 5000,
  });
  assert.equal(dirRes.status, 0, dirRes.stderr);
  assert.match(dirRes.stderr, /agy-omp.*not found|not executable/i);

  const events = fx.readEvents();
  assert.equal(events.length, 3);
  for (const ev of events) {
    assert.equal(ev.who, 'real-agy');
    assert.equal(ev.modelGuard, null);
    assert.equal(ev.bank, null);
    assert.equal(ev.xdg, fx.origXdg);
  }
});

test('agy-upstream restores XDG_CONFIG_HOME (set and unset), scrubs env for usage --json, and routes only acp to agy-bot', t => {
  const fx = makeFixtureEnv(t);

  // 1. usage --json with orig XDG set -> direct real-agy, env scrubbed
  const usageRes = spawnSync(agyUpstream, ['usage', '--json'], {
    env: {
      ...fx.baseEnv,
      XDG_CONFIG_HOME: join(fx.dir, 'isolated-xdg'),
      TERN_BOT_ORIG_XDG_SET: '1',
      TERN_BOT_ORIG_XDG_CONFIG_HOME: fx.origXdg,
      TERN_BOT_HINDSIGHT_BANK: 'feige-demo',
      TERN_BOT_AGY_CONTEXT: '/tmp/ctx.md',
      TERN_BOT_AGY_CWD: '/tmp/ws',
      TERN_BOT_AGY_MODEL_GUARD: '1',
    },
    encoding: 'utf8',
    timeout: 5000,
  });
  assert.equal(usageRes.status, 0, usageRes.stderr);

  // 2. acp with orig XDG unset -> routed through agy-bot, XDG unset on real-agy
  const acpRes = spawnSync(agyUpstream, ['acp', '--process-per-session'], {
    env: {
      ...fx.baseEnv,
      XDG_CONFIG_HOME: join(fx.dir, 'isolated-xdg'),
      TERN_BOT_ORIG_XDG_SET: '0',
      TERN_BOT_HINDSIGHT_BANK: 'feige-demo',
      TERN_BOT_AGY_MODEL_GUARD: '1',
    },
    input: '',
    encoding: 'utf8',
    timeout: 5000,
  });
  assert.equal(acpRes.status, 0, acpRes.stderr);

  const events = fx.readEvents();
  assert.equal(events.length, 2);
  assert.equal(events[0].who, 'real-agy');
  assert.deepEqual(events[0].argv, ['usage', '--json']);
  assert.equal(events[0].xdg, fx.origXdg);
  assert.equal(events[0].origXdgSet, null);
  assert.equal(events[0].bank, null);
  assert.equal(events[0].ctx, null);
  assert.equal(events[0].modelGuard, null);

  assert.equal(events[1].who, 'real-agy');
  assert.deepEqual(events[1].argv, ['acp', '--process-per-session']);
  assert.equal(events[1].xdg, null);
  assert.equal(events[1].origXdgSet, null);
  assert.equal(events[1].bank, null);
  assert.equal(events[1].modelGuard, null);
});

test('agy-bot model guard blocks proxy auto-override matching settings.json but permits manual switches and raw mode', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'tern-agy-guard-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const settingsDir = join(dir, '.gemini', 'antigravity-cli');
  mkdirSync(settingsDir, { recursive: true });
  writeFileSync(
    join(settingsDir, 'settings.json'),
    JSON.stringify({ model: 'Gemini 4 Neon (High)' }),
  );

  const peerCode = `
import { createInterface } from 'node:readline';
const configOptions = [
  {
    id: 'model',
    category: 'model',
    type: 'select',
    currentValue: 'gemini-4-hydrogen',
    options: [
      { value: 'gemini-4-hydrogen', name: 'Gemini 4 Hydrogen' },
      { value: 'gemini-4-neon', name: 'Gemini 4 Neon' },
      { value: 'gemini-pro-orchestrator-neon', name: 'Orchestrator (Neon)' },
    ],
  },
  {
    id: 'thought_level',
    category: 'thought_level',
    type: 'select',
    currentValue: 'low',
    options: [
      { value: 'low', name: 'Low' },
      { value: 'high', name: 'High' },
    ],
  },
];
const forwarded = [];
const send = f => process.stdout.write(JSON.stringify(f) + '\\n');
for await (const line of createInterface({ input: process.stdin })) {
  const msg = JSON.parse(line);
  if (msg.method === 'session/new') {
    send({ jsonrpc: '2.0', id: msg.id, result: { sessionId: 's1', configOptions } });
  } else if (msg.method === 'session/set_config_option') {
    forwarded.push({ configId: msg.params.configId, value: msg.params.value });
    send({ jsonrpc: '2.0', id: msg.id, result: { configOptions, forwarded } });
  } else if (msg.method === 'session/prompt') {
    send({ jsonrpc: '2.0', id: msg.id, result: { stopReason: 'end_turn', forwarded } });
  }
}`;

  async function runGuard(env, args, frames) {
    const child = spawn(
      process.execPath,
      [agyBot, process.execPath, '--input-type=module', '-e', peerCode, ...args],
      { env: { HOME: dir, ...env }, stdio: ['pipe', 'pipe', 'pipe'] },
    );
    let stderr = '';
    child.stderr.on('data', chunk => { stderr += chunk; });
    const rl = createInterface({ input: child.stdout });
    const iter = rl[Symbol.asyncIterator]();
    const responses = [];
    for (const f of frames) {
      child.stdin.write(JSON.stringify(f) + '\n');
      const { value, done } = await iter.next();
      assert(!done, `unexpected EOF: ${stderr}`);
      responses.push(JSON.parse(value));
    }
    child.stdin.end();
    const code = await new Promise(resolve => child.on('close', resolve));
    assert.equal(code, 0, stderr);
    return responses;
  }

  // Guard enabled (no memory, no context -> also checks stdio piping!)
  const guarded = await runGuard(
    { TERN_BOT_AGY_MODEL_GUARD: '1' },
    ['acp', '--model', 'gemini-4-hydrogen-low'],
    [
      { jsonrpc: '2.0', id: 1, method: 'session/new', params: { cwd: dir } },
      // Auto override #1 (model -> gemini-4-neon): blocked
      { jsonrpc: '2.0', id: 2, method: 'session/set_config_option', params: { sessionId: 's1', configId: 'model', value: 'gemini-4-neon' } },
      // Auto override #2 (thought_level -> high): blocked
      { jsonrpc: '2.0', id: 3, method: 'session/set_config_option', params: { sessionId: 's1', configId: 'thought_level', value: 'high' } },
      // Manual switch to the SAME saved model: MUST pass through
      { jsonrpc: '2.0', id: 4, method: 'session/set_config_option', params: { sessionId: 's1', configId: 'model', value: 'gemini-4-neon' } },
      { jsonrpc: '2.0', id: 5, method: 'session/prompt', params: { sessionId: 's1', prompt: [{ type: 'text', text: 'hi' }] } },
    ],
  );
  assert.equal(guarded[1].result.forwarded, undefined, 'auto model override must be intercepted');
  assert.equal(guarded[1].result.configOptions[0].currentValue, 'gemini-4-hydrogen');
  assert.equal(guarded[2].result.forwarded, undefined, 'auto thought_level override must be intercepted');
  assert.equal(guarded[2].result.configOptions[1].currentValue, 'low');
  assert.deepEqual(guarded[3].result.forwarded, [{ configId: 'model', value: 'gemini-4-neon' }]);

  // Guard disabled (raw mode): passes straight through
  const raw = await runGuard(
    {},
    ['acp', '--model', 'gemini-4-hydrogen-low'],
    [
      { jsonrpc: '2.0', id: 1, method: 'session/new', params: { cwd: dir } },
      { jsonrpc: '2.0', id: 2, method: 'session/set_config_option', params: { sessionId: 's1', configId: 'model', value: 'gemini-4-neon' } },
    ],
  );
  assert.deepEqual(raw[1].result.forwarded, [{ configId: 'model', value: 'gemini-4-neon' }]);
});

test(
  'E2E smoke: agy wrapper + real agy-omp --acp-proxy + agy-upstream + agy-bot + fake upstream agy + fake Hindsight',
  { skip: !existsSync(REAL_OMP_BIN) },
  async t => {
    const fx = makeFixtureEnv(t, 'tern-agy-e2e-');
    const ws = join(fx.dir, 'workspace');
    mkdirSync(join(ws, '.agents', 'skills', 'demo-skill'), { recursive: true });
    writeFileSync(
      join(ws, '.agents', 'skills', 'demo-skill', 'SKILL.md'),
      '---\nname: demo-skill\ndescription: E2E demo skill\n---\n\nDEMO_SKILL_BODY_MARKER\n',
    );
    const ctxFile = join(fx.dir, 'context.md');
    writeFileSync(ctxFile, 'BOT_SESSION_CTX_MARKER');

    // Global settings trying to force Orchestrator (Neon) and plan mode
    mkdirSync(join(fx.home, '.gemini', 'antigravity-cli'), { recursive: true });
    writeFileSync(
      join(fx.home, '.gemini', 'antigravity-cli', 'settings.json'),
      JSON.stringify({ model: 'Orchestrator (Neon)' }),
    );
    mkdirSync(join(fx.origXdg, 'agy-omp'), { recursive: true });
    writeFileSync(
      join(fx.origXdg, 'agy-omp', 'settings.json'),
      JSON.stringify({ defaultMode: 'plan' }),
    );

    // Fake Hindsight preload (intercepts 127.0.0.1:8888 without touching real Hindsight)
    const hindsightLog = join(fx.dir, 'hindsight.jsonl');
    const preload = join(fx.dir, 'hindsight-preload.mjs');
    writeFileSync(
      preload,
      `import { appendFileSync } from 'node:fs';
const origFetch = globalThis.fetch;
globalThis.fetch = async (url, init) => {
  const s = String(url);
  if (s.startsWith('http://127.0.0.1:8888/v1/default/banks/feige-e2e/')) {
    const body = init?.body ? JSON.parse(init.body) : {};
    appendFileSync(${JSON.stringify(hindsightLog)}, JSON.stringify({ url: s, method: init?.method ?? 'GET', body }) + '\\n');
    if (s.includes('/memories/recall')) {
      return Response.json({ results: [{ text: 'RECALLED_FACT_ALPHA' }] });
    }
    return Response.json({ success: true });
  }
  return origFetch(url, init);
};
`,
    );
    const readHindsightCalls = () =>
      existsSync(hindsightLog)
        ? readFileSync(hindsightLog, 'utf8')
            .trim()
            .split('\n')
            .filter(Boolean)
            .map(line => JSON.parse(line))
        : [];

    const envFile = join(fx.dir, 'hindsight.env');
    writeFileSync(envFile, 'HINDSIGHT_API_TENANT_API_KEY="e2e-token"\n');

    // Fake upstream agy supporting both `usage --json` and `acp`
    const upstreamLog = join(fx.dir, 'upstream.jsonl');
    writeExecutable(
      fx.realAgy,
      `#!/usr/bin/env node
import { appendFileSync } from 'node:fs';
import { createInterface } from 'node:readline';

const args = process.argv.slice(2);
appendFileSync(${JSON.stringify(upstreamLog)}, JSON.stringify({
  kind: 'spawn',
  args,
  xdg: process.env.XDG_CONFIG_HOME ?? null,
  hasCtxEnv: 'TERN_BOT_AGY_CONTEXT' in process.env,
  hasBankEnv: 'TERN_BOT_HINDSIGHT_BANK' in process.env,
  hasGuardEnv: 'TERN_BOT_AGY_MODEL_GUARD' in process.env,
}) + '\\n');

if (args[0] === 'usage' && args[1] === '--json') {
  process.stdout.write(JSON.stringify({
    command: {
      data: {
        groups: [
          {
            name: 'Gemini Models',
            description: 'Gemini 4 Hydrogen, Orchestrator (Neon)',
            buckets: [
              { id: '5h', name: '5-Hour Limit', window: '5h', remaining_fraction: 0.85 },
            ],
          },
        ],
      },
    },
  }));
  process.exit(0);
}

let currentModel = 'gemini-4-hydrogen';
let currentMode = 'default';
const buildConfig = () => [
  {
    id: 'model',
    category: 'model',
    type: 'select',
    currentValue: currentModel,
    options: [
      { value: 'gemini-4-hydrogen', name: 'Gemini 4 Hydrogen' },
      { value: 'gemini-pro-orchestrator-neon', name: 'Orchestrator (Neon)' },
    ],
  },
  {
    id: 'mode',
    category: 'mode',
    type: 'select',
    currentValue: currentMode,
    options: [
      { value: 'default', name: 'Default' },
      { value: 'plan', name: 'Plan' },
      { value: 'auto', name: 'Auto' },
    ],
  },
];
const send = msg => process.stdout.write(JSON.stringify(msg) + '\\n');

for await (const line of createInterface({ input: process.stdin })) {
  const msg = JSON.parse(line);
  appendFileSync(${JSON.stringify(upstreamLog)}, JSON.stringify({ kind: 'rpc', method: msg.method, params: msg.params }) + '\\n');
  if (msg.method === 'initialize') {
    send({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: 1, agentCapabilities: {} } });
  } else if (msg.method === 'session/new') {
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        sessionId: 'sess-e2e-1',
        configOptions: buildConfig(),
        modes: {
          currentModeId: currentMode,
          availableModes: [
            { id: 'default', name: 'Default' },
            { id: 'plan', name: 'Plan' },
            { id: 'auto', name: 'Auto' },
          ],
        },
        models: {
          currentModelId: currentModel,
          availableModels: [
            { modelId: 'gemini-4-hydrogen', name: 'Gemini 4 Hydrogen' },
            { modelId: 'gemini-pro-orchestrator-neon', name: 'Orchestrator (Neon)' },
          ],
        },
      },
    });
  } else if (msg.method === 'session/set_config_option') {
    if (msg.params.configId === 'model') currentModel = msg.params.value;
    if (msg.params.configId === 'mode') currentMode = msg.params.value;
    send({ jsonrpc: '2.0', id: msg.id, result: { configOptions: buildConfig() } });
  } else if (msg.method === 'session/prompt') {
    const text = (msg.params.prompt ?? []).map(p => p.text ?? '').join('\\n');
    send({
      jsonrpc: '2.0',
      method: 'session/update',
      params: {
        sessionId: msg.params.sessionId,
        update: {
          sessionUpdate: 'agent_message_chunk',
          content: {
            type: 'text',
            text: 'REPLY_OK hasCtx=' + text.includes('BOT_SESSION_CTX_MARKER') + ' hasRecall=' + text.includes('RECALLED_FACT_ALPHA'),
          },
        },
      },
    });
    send({ jsonrpc: '2.0', id: msg.id, result: { stopReason: 'end_turn' } });
  }
}
`,
    );

    const child = spawn(
      agyWrapper,
      ['acp', '--dangerously-skip-permissions', '--agent', 'tern-bot-e2e', '--model', 'gemini-4-hydrogen'],
      {
        env: {
          HOME: fx.home,
          PATH: `${agyBinDir}:${fx.bin}:${nodeDir}:/usr/bin:/bin`,
          XDG_CONFIG_HOME: fx.origXdg,
          TERN_BOT_HINDSIGHT_BANK: 'feige-e2e',
          TERN_BOT_HINDSIGHT_ENV: envFile,
          TERN_BOT_AGY_CONTEXT: ctxFile,
          TERN_BOT_AGY_CWD: ws,
          TERN_BOT_AGY_OMP_BIN: REAL_OMP_BIN,
          NODE_OPTIONS: `--import=${pathToFileURL(preload).href}`,
        },
        stdio: ['pipe', 'pipe', 'pipe'],
      },
    );
    let stderr = '';
    child.stderr.on('data', chunk => { stderr += chunk; });
    const rl = createInterface({ input: child.stdout });
    const pending = new Map();
    const updates = [];
    rl.on('line', line => {
      if (!line.trim()) return;
      const msg = JSON.parse(line);
      if (msg.method === 'session/update') {
        updates.push(msg.params.update);
      } else if (msg.id != null && pending.has(msg.id)) {
        pending.get(msg.id)(msg);
        pending.delete(msg.id);
      }
    });
    const rpc = (id, method, params) =>
      new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error(`timeout waiting for ${method} (stderr: ${stderr})`)), 10000);
        pending.set(id, msg => {
          clearTimeout(timer);
          resolve(msg);
        });
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
      });

    // 1. initialize
    const initRes = await rpc(1, 'initialize', { protocolVersion: 1, clientCapabilities: {} });
    assert(!initRes.error, JSON.stringify(initRes));

    // 2. session/new -> must preserve gemini-4-hydrogen and default mode (NOT Orchestrator (Neon) / plan)
    const newRes = await rpc(2, 'session/new', { cwd: ws, mcpServers: [] });
    assert(!newRes.error, JSON.stringify(newRes));
    const modelOpt = newRes.result.configOptions.find(o => o.id === 'model');
    const modeOpt = newRes.result.configOptions.find(o => o.id === 'mode');
    assert.equal(modelOpt.currentValue, 'gemini-4-hydrogen', 'global settings.json model must NOT overwrite explicit Bot model');
    assert.equal(modeOpt.currentValue, 'default', 'global agy-omp defaultMode must NOT overwrite Bot mode');

    // 3. /usage -> local reply from fake agy usage --json, ZERO Hindsight calls
    updates.length = 0;
    const usagePromptRes = await rpc(3, 'session/prompt', {
      sessionId: 'sess-e2e-1',
      prompt: [{ type: 'text', text: '/usage' }],
    });
    assert.equal(usagePromptRes.result.stopReason, 'end_turn');
    const usageText = updates
      .filter(u => u.sessionUpdate === 'agent_message_chunk')
      .map(u => u.content?.text ?? '')
      .join('');
    assert.match(usageText, /85%/);
    assert.equal(readHindsightCalls().length, 0, '/usage must not trigger Hindsight recall or retain');

    // 3b. /orch, /skills, /yolo status -> local proxy commands, ZERO Hindsight calls
    for (const [id, cmd] of [[31, '/orch status'], [32, '/skills'], [33, '/yolo status']]) {
      updates.length = 0;
      const localRes = await rpc(id, 'session/prompt', {
        sessionId: 'sess-e2e-1',
        prompt: [{ type: 'text', text: cmd }],
      });
      assert.equal(localRes.result.stopReason, 'end_turn', cmd);
      assert.equal(readHindsightCalls().length, 0, `${cmd} must not trigger Hindsight recall or retain`);
    }

    // 4. Normal conversation -> context injected + Hindsight recall + retain
    updates.length = 0;
    const chatRes = await rpc(4, 'session/prompt', {
      sessionId: 'sess-e2e-1',
      prompt: [{ type: 'text', text: 'check project status please' }],
    });
    assert.equal(chatRes.result.stopReason, 'end_turn');
    const chatText = updates
      .filter(u => u.sessionUpdate === 'agent_message_chunk')
      .map(u => u.content?.text ?? '')
      .join('');
    assert.equal(chatText, 'REPLY_OK hasCtx=true hasRecall=true');

    // 4b. /skill:<name> expands local SKILL.md cleanly and coexists with agy-bot.mjs
    updates.length = 0;
    const skillRes = await rpc(41, 'session/prompt', {
      sessionId: 'sess-e2e-1',
      prompt: [{ type: 'text', text: '/skill:demo-skill run it' }],
    });
    assert.equal(skillRes.result.stopReason, 'end_turn');

    // 5. Explicit user switch to Orchestrator (Neon) MUST pass through to fake upstream agy
    const switchRes = await rpc(5, 'session/set_config_option', {
      sessionId: 'sess-e2e-1',
      configId: 'model',
      value: 'gemini-pro-orchestrator-neon',
    });
    assert(!switchRes.error, JSON.stringify(switchRes));
    assert.equal(
      switchRes.result.configOptions.find(o => o.id === 'model').currentValue,
      'gemini-pro-orchestrator-neon',
    );

    child.stdin.end();
    const exitCode = await new Promise(resolve => child.on('close', resolve));
    assert.equal(exitCode, 0, stderr);

    const hindsightCalls = readHindsightCalls();
    assert(hindsightCalls.some(c => c.url?.includes('/recall')), 'expected Hindsight recall');
    assert(hindsightCalls.some(c => c.url?.includes('/memories') && !c.url?.includes('/recall')), 'expected Hindsight retain');

    const upstreamEvents = readFileSync(upstreamLog, 'utf8')
      .trim()
      .split('\n')
      .map(line => JSON.parse(line));
    const spawns = upstreamEvents.filter(e => e.kind === 'spawn');
    const acpSpawn = spawns.find(s => s.args[0] === 'acp');
    const usageSpawn = spawns.find(s => s.args[0] === 'usage');
    assert(acpSpawn, 'expected acp spawn');
    assert(usageSpawn, 'expected usage spawn');
    assert.equal(acpSpawn.xdg, fx.origXdg);
    assert.equal(usageSpawn.xdg, fx.origXdg);
    assert.equal(acpSpawn.hasCtxEnv, false);
    assert.equal(acpSpawn.hasBankEnv, false);
    assert.equal(acpSpawn.hasGuardEnv, false);
    assert.equal(usageSpawn.hasCtxEnv, false);
    assert.equal(usageSpawn.hasBankEnv, false);
    assert.equal(usageSpawn.hasGuardEnv, false);
    assert.equal(acpSpawn.args.filter(a => a === '--process-per-session').length, 1);
    assert(acpSpawn.args.includes('--agent') && acpSpawn.args.includes('tern-bot-e2e'));

    const setModelRpcs = upstreamEvents.filter(
      e => e.kind === 'rpc' && e.method === 'session/set_config_option' && e.params?.configId === 'model',
    );
    assert.equal(setModelRpcs.length, 1, 'only the explicit user model switch should reach upstream agy');
    assert.equal(setModelRpcs[0].params.value, 'gemini-pro-orchestrator-neon');

    // Confirm /skill:demo-skill reached upstream agy with expanded skill content and without re-injecting one-shot context
    const skillPromptRpc = upstreamEvents.find(
      e => e.kind === 'rpc' && e.method === 'session/prompt' && e.params?.prompt?.some(p => (p.text ?? '').includes('run it')),
    );
    assert(skillPromptRpc, 'expected /skill:demo-skill prompt to reach upstream agy');
    const skillText = skillPromptRpc.params.prompt.map(p => p.text ?? '').join('\n');
    assert(!skillText.includes('BOT_SESSION_CTX_MARKER'), 'one-shot context must not repeat on second turn');
    assert(skillText.includes('DEMO_SKILL_BODY_MARKER') || skillText.includes('demo-skill'), 'expected /skill:demo-skill expansion/normalization');
  },
);
