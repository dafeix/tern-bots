import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { createInterface } from 'node:readline';
import { test } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

const nodeDir = dirname(process.execPath);

const agyBinDir = fileURLToPath(new URL('../lib/agy-bin', import.meta.url));
const agyWrapper = fileURLToPath(new URL('../lib/agy-bin/agy', import.meta.url));
const agyUpstream = fileURLToPath(new URL('../lib/agy-bin/agy-upstream', import.meta.url));
const agyBot = fileURLToPath(new URL('../lib/agy-bot.mjs', import.meta.url));
const REAL_OMP_BIN =
  process.env.TERN_BOT_AGY_OMP_BIN ||
  join(homedir(), '.local', 'share', 'tern-bots', 'agy-omp', 'dist', 'agy-omp-darwin-arm64');

function writeExecutable(filePath, content) {
  writeFileSync(filePath, content, 'utf8');
  chmodSync(filePath, 0o755);
}

function sha256File(filePath) {
  return createHash('sha256').update(readFileSync(filePath)).digest('hex');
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
  botIsolated: process.env.AGY_OMP_BOT_ISOLATED ?? null,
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
import { appendFileSync, readFileSync, existsSync, statSync } from 'node:fs';
import { join } from 'node:path';
const xdg = process.env.XDG_CONFIG_HOME ?? null;
if (process.argv.includes('--bot-isolated-check')) {
  process.stdout.write('AGY_OMP_BOT_ISOLATED=1\\n');
  process.exit(0);
}
const settingsPath = xdg ? join(xdg, 'agy-omp', 'settings.json') : null;
appendFileSync(process.env.TEST_LOG, JSON.stringify({
  who: 'fake-omp',
  argv: process.argv.slice(2),
  path: process.env.PATH,
  agyBin: process.env.AGY_BIN ?? null,
  xdg,
  xdgMode: xdg && existsSync(xdg) ? (statSync(xdg).mode & 0o777) : null,
  ompSettingsExists: settingsPath ? existsSync(settingsPath) : false,
  ompSettings: settingsPath && existsSync(settingsPath) ? readFileSync(settingsPath, 'utf8').trim() : null,
  origXdgSet: process.env.TERN_BOT_ORIG_XDG_SET ?? null,
  origXdgHome: process.env.TERN_BOT_ORIG_XDG_CONFIG_HOME ?? null,
  botIsolated: process.env.AGY_OMP_BOT_ISOLATED ?? null,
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

test('agy wrapper isolates temp XDG (0700) with cleanup, sets AGY_OMP_BOT_ISOLATED=1, ignores caller XDG override, and strips arbitrary symlink/empty PATH segments', t => {
  const fx = makeFixtureEnv(t);
  const arbitraryLink = join(fx.dir, 'my-shadow-bin');
  symlinkSync(agyBinDir, arbitraryLink);

  // Prepare a caller directory pointed to by legacy TERN_BOT_AGY_XDG_DIR: must NOT be chmodded or overwritten.
  const callerDir = join(fx.dir, 'caller-shared-dir');
  mkdirSync(join(callerDir, 'agy-omp'), { recursive: true, mode: 0o755 });
  chmodSync(callerDir, 0o755);
  const callerSettingsPath = join(callerDir, 'agy-omp', 'settings.json');
  const callerSettingsOrig = JSON.stringify({ keepMe: true, defaultMode: 'plan' });
  writeFileSync(callerSettingsPath, callerSettingsOrig);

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
      cwd: agyBinDir,
      env: {
        ...fx.baseEnv,
        // Leading empty segment refers to cwd (agyBinDir), plus arbitrary symlink name and trailing slash.
        PATH: `:${arbitraryLink}:${agyBinDir}/:${fx.bin}:${nodeDir}:/usr/bin:/bin`,
        TERN_BOT_HINDSIGHT_BANK: 'feige-demo',
        TERN_BOT_AGY_XDG_DIR: callerDir,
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
  assert.equal(ev.botIsolated, '1');
  const pathParts = ev.path.split(':');
  assert(!pathParts.includes(''), `empty PATH segment pointing to agy-bin leaked: ${ev.path}`);
  assert(!pathParts.includes(arbitraryLink), `arbitrary symlink leaked in PATH: ${ev.path}`);
  assert(!pathParts.some(p => p.startsWith(agyBinDir)), `agy-bin leaked in PATH: ${ev.path}`);

  // Temp XDG dir checks: distinct from origXdg & callerDir, mode 0700, `{}` settings, cleaned up on exit.
  assert.notEqual(ev.xdg, fx.origXdg);
  assert.notEqual(ev.xdg, callerDir);
  assert.equal(ev.xdgMode, 0o700);
  assert.equal(ev.ompSettingsExists, true);
  assert.equal(ev.ompSettings, '{}');
  assert.equal(existsSync(ev.xdg), false, `temp XDG dir should be cleaned up on exit: ${ev.xdg}`);
  assert.equal(ev.origXdgSet, '1');
  assert.equal(ev.origXdgHome, fx.origXdg);

  // Caller dir untouched (BLOCK 3 regression guard).
  assert.equal(statSync(callerDir).mode & 0o777, 0o755);
  assert.equal(readFileSync(callerSettingsPath, 'utf8'), callerSettingsOrig);
});

test('agy wrapper propagates SIGTERM and cleans up temp XDG dir', async t => {
  const fx = makeFixtureEnv(t, 'tern-agy-term-');
  const readyFile = join(fx.dir, 'ready');
  const xdgRecordFile = join(fx.dir, 'xdg-path');
  const sleepingOmp = join(fx.dir, 'sleeping-omp');
  writeExecutable(
    sleepingOmp,
    `#!/usr/bin/env node
import { writeFileSync } from 'node:fs';
if (process.argv.includes('--bot-isolated-check')) {
  process.stdout.write('AGY_OMP_BOT_ISOLATED=1\\n');
  process.exit(0);
}
writeFileSync(${JSON.stringify(xdgRecordFile)}, process.env.XDG_CONFIG_HOME ?? '');
writeFileSync(${JSON.stringify(readyFile)}, 'ok');
process.on('SIGTERM', () => process.exit(0));
setInterval(() => {}, 1000);
`,
  );

  const child = spawn(agyWrapper, ['acp', '--agent', 'tern-bot-term'], {
    env: {
      ...fx.baseEnv,
      TERN_BOT_HINDSIGHT_BANK: 'feige-term',
      TERN_BOT_AGY_OMP_BIN: sleepingOmp,
    },
    stdio: ['pipe', 'pipe', 'pipe'],
  });

  const deadline = Date.now() + 5000;
  while (!existsSync(readyFile) && Date.now() < deadline) {
    await new Promise(r => setTimeout(r, 20));
  }
  assert(existsSync(readyFile), 'proxy should have started');
  const tempXdg = readFileSync(xdgRecordFile, 'utf8');
  assert(tempXdg && existsSync(tempXdg), 'temp XDG dir should exist while running');

  child.kill('SIGTERM');
  const { code, signal } = await new Promise(resolve =>
    child.on('close', (c, s) => resolve({ code: c, signal: s })),
  );
  assert.equal(signal, 'SIGTERM', `expected SIGTERM propagation, got code=${code} signal=${signal}`);
  assert.equal(existsSync(tempXdg), false, 'temp XDG dir should be cleaned up on SIGTERM');
});

test('agy wrapper honors TERN_BOT_AGY_RAW=1 and warns+falls back when binary is missing or directory', t => {
  const fx = makeFixtureEnv(t);

  const rawRes = spawnSync(agyWrapper, ['acp', '--agent', 'tern-bot-raw'], {
    env: {
      ...fx.baseEnv,
      TERN_BOT_HINDSIGHT_BANK: 'feige-raw',
      TERN_BOT_AGY_RAW: '1',
      AGY_OMP_BOT_ISOLATED: '1',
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
    assert.equal(ev.botIsolated, null);
    assert.equal(ev.modelGuard, null);
    assert.equal(ev.bank, null);
    assert.equal(ev.xdg, fx.origXdg);
  }
});

test('agy wrapper warns and falls back to direct agy-bot.mjs when proxy lacks AGY_OMP_BOT_ISOLATED=1 capability check', t => {
  const fx = makeFixtureEnv(t, 'tern-agy-unpatched-');

  const cases = [
    {
      name: 'unpatched-silent',
      body: `#!/usr/bin/env node
import { appendFileSync } from 'node:fs';
appendFileSync(process.env.TEST_LOG, JSON.stringify({ who: 'unpatched-silent', argv: process.argv.slice(2), botIsolated: process.env.AGY_OMP_BOT_ISOLATED ?? null }) + '\\n');
`,
    },
    {
      name: 'non-exact-output',
      body: `#!/usr/bin/env node
import { appendFileSync } from 'node:fs';
if (process.argv.includes('--bot-isolated-check')) {
  process.stdout.write('AGY_OMP_BOT_ISOLATED=10\\n');
  process.exit(0);
}
appendFileSync(process.env.TEST_LOG, JSON.stringify({ who: 'non-exact-output', argv: process.argv.slice(2) }) + '\\n');
`,
    },
    {
      name: 'nonzero-exit',
      body: `#!/usr/bin/env node
import { appendFileSync } from 'node:fs';
if (process.argv.includes('--bot-isolated-check')) {
  process.stdout.write('AGY_OMP_BOT_ISOLATED=1\\n');
  process.exit(1);
}
appendFileSync(process.env.TEST_LOG, JSON.stringify({ who: 'nonzero-exit', argv: process.argv.slice(2) }) + '\\n');
`,
    },
  ];

  for (const c of cases) {
    const fakeBin = join(fx.dir, `omp-${c.name}`);
    writeExecutable(fakeBin, c.body);
    const res = spawnSync(agyWrapper, ['acp', '--agent', `tern-bot-${c.name}`], {
      env: {
        ...fx.baseEnv,
        TERN_BOT_HINDSIGHT_BANK: `feige-${c.name}`,
        TERN_BOT_AGY_OMP_BIN: fakeBin,
        AGY_OMP_BOT_ISOLATED: '1',
      },
      input: '',
      encoding: 'utf8',
      timeout: 5000,
    });
    assert.equal(res.status, 0, `${c.name}: ${res.stderr}`);
    assert.match(res.stderr, /AGY_OMP_BOT_ISOLATED=1/, `${c.name}: expected AGY_OMP_BOT_ISOLATED=1 warning, got: ${res.stderr}`);
    assert.match(res.stderr, /falling back/i, `${c.name}: expected fallback notice, got: ${res.stderr}`);
  }

  const events = fx.readEvents();
  const realAgyEvents = events.filter(e => e.who === 'real-agy');
  const proxyEvents = events.filter(e => e.who !== 'real-agy');
  assert.equal(realAgyEvents.length, cases.length);
  for (const ev of realAgyEvents) {
    assert.equal(ev.botIsolated, null);
    assert.equal(ev.bank, null);
    assert.equal(ev.xdg, fx.origXdg);
  }
  for (const ev of proxyEvents) {
    assert(ev.argv.includes('--bot-isolated-check'), `proxy must never be launched without capability probe passing: ${JSON.stringify(ev)}`);
  }
});

test('agy wrapper times out hanging isolation probe and falls back to direct agy-bot.mjs', t => {
  const fx = makeFixtureEnv(t, 'tern-agy-probe-timeout-');
  const hangingOmp = join(fx.dir, 'omp-hanging');
  writeExecutable(
    hangingOmp,
    `#!/usr/bin/env node
import { appendFileSync } from 'node:fs';
appendFileSync(process.env.TEST_LOG, JSON.stringify({ who: 'hanging-omp', argv: process.argv.slice(2) }) + '\\n');
setTimeout(() => {}, 10000);
`,
  );

  const startedAt = Date.now();
  const res = spawnSync(agyWrapper, ['acp', '--agent', 'tern-bot-timeout'], {
    env: {
      ...fx.baseEnv,
      TERN_BOT_HINDSIGHT_BANK: 'feige-timeout',
      TERN_BOT_AGY_OMP_BIN: hangingOmp,
      TERN_BOT_AGY_PROBE_TIMEOUT_MS: '300',
      AGY_OMP_BOT_ISOLATED: '1',
    },
    input: '',
    encoding: 'utf8',
    timeout: 3000,
  });
  const elapsedMs = Date.now() - startedAt;

  assert.equal(res.error, undefined, `wrapper hung instead of timing out probe: ${res.error}`);
  assert.equal(res.status, 0, res.stderr);
  assert(elapsedMs < 2500, `probe timeout took too long: ${elapsedMs}ms`);
  assert.match(res.stderr, /timed out/i, `expected timeout warning, got: ${res.stderr}`);
  assert.match(res.stderr, /falling back/i, `expected fallback notice, got: ${res.stderr}`);

  const events = fx.readEvents();
  const realAgyEvents = events.filter(e => e.who === 'real-agy');
  const proxyEvents = events.filter(e => e.who === 'hanging-omp');
  assert.equal(realAgyEvents.length, 1);
  assert.equal(realAgyEvents[0].botIsolated, null);
  assert.equal(realAgyEvents[0].bank, null);
  assert.equal(realAgyEvents[0].xdg, fx.origXdg);
  assert.equal(proxyEvents.length, 1);
  assert.deepEqual(proxyEvents[0].argv, ['--acp-proxy', '--bot-isolated-check']);
});

test(
  'real agy-omp binary treats only standalone --bot-isolated-check as probe, not -i --bot-isolated-check',
  { skip: !existsSync(REAL_OMP_BIN) },
  async t => {
    const fx = makeFixtureEnv(t, 'tern-agy-probe-strict-');
    const upstreamLog = join(fx.dir, 'upstream.jsonl');
    const fakeUpstream = join(fx.dir, 'fake-upstream');
    writeExecutable(
      fakeUpstream,
      createFakeAgyScript(upstreamLog).replace(
        'const send = ',
        "process.on('SIGTERM', () => process.exit(0));\nconst send = ",
      ),
    );

    const tempXdg = join(fx.dir, 'omp-xdg');
    mkdirSync(join(tempXdg, 'agy-omp'), { recursive: true, mode: 0o700 });
    writeFileSync(join(tempXdg, 'agy-omp', 'settings.json'), '{}\n');

    // Standalone --bot-isolated-check must still act as capability probe.
    const probeRes = spawnSync(REAL_OMP_BIN, ['--acp-proxy', '--bot-isolated-check'], {
      env: {
        HOME: fx.home,
        PATH: `${fx.bin}:${nodeDir}:/usr/bin:/bin`,
        XDG_CONFIG_HOME: tempXdg,
        AGY_BIN: '/usr/bin/false',
      },
      stdio: ['ignore', 'pipe', 'pipe'],
      encoding: 'utf8',
      timeout: 5000,
    });
    assert.equal(probeRes.status, 0, probeRes.stderr);
    assert.equal(probeRes.stdout, 'AGY_OMP_BOT_ISOLATED=1\n');
    assert.equal(existsSync(upstreamLog), false, 'probe must not spawn upstream agy');

    // Extra arg (-i --bot-isolated-check) must NOT trigger probe short-circuit.
    const child = spawn(REAL_OMP_BIN, ['--acp-proxy', '-i', '--bot-isolated-check'], {
      env: {
        HOME: fx.home,
        PATH: `${fx.bin}:${nodeDir}:/usr/bin:/bin`,
        XDG_CONFIG_HOME: tempXdg,
        AGY_BIN: fakeUpstream,
        AGY_OMP_BOT_ISOLATED: '1',
      },
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    let stderr = '';
    child.stderr.on('data', chunk => { stderr += chunk; });
    const rawLines = [];
    const pending = new Map();
    createInterface({ input: child.stdout }).on('line', line => {
      rawLines.push(line);
      if (!line.trim()) return;
      let msg;
      try {
        msg = JSON.parse(line);
      } catch {
        return;
      }
      if (msg && msg.id != null && pending.has(msg.id)) {
        pending.get(msg.id)(msg);
        pending.delete(msg.id);
      }
    });
    const rpc = (id, method, params) =>
      new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error(`timeout waiting for ${method} (stdout: ${rawLines.join('\\n')}, stderr: ${stderr})`)), 5000);
        pending.set(id, msg => {
          clearTimeout(timer);
          resolve(msg);
        });
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
      });

    const initRes = await rpc(1, 'initialize', { protocolVersion: 1, clientCapabilities: {} });
    assert(!initRes.error, JSON.stringify(initRes));
    const newRes = await rpc(2, 'session/new', { cwd: fx.dir, mcpServers: [] });
    assert(!newRes.error, JSON.stringify(newRes));
    assert.equal(newRes.result.sessionId, 'sess-e2e-1');

    child.stdin.end();
    const exitCode = await new Promise(resolve => child.on('close', resolve));
    assert.equal(exitCode, 0, stderr);
    assert(
      !rawLines.some(l => l.includes('AGY_OMP_BOT_ISOLATED=1')),
      `unexpected probe output in ACP stream: ${rawLines.join('\\n')}`,
    );

    const spawns = readFileSync(upstreamLog, 'utf8')
      .trim()
      .split('\n')
      .map(line => JSON.parse(line))
      .filter(e => e.kind === 'spawn');
    assert.equal(spawns.length, 1);
    assert(spawns[0].args.includes('-i'), `expected -i in upstream args: ${JSON.stringify(spawns[0].args)}`);
    assert(
      spawns[0].args.includes('--bot-isolated-check'),
      `expected --bot-isolated-check in upstream args: ${JSON.stringify(spawns[0].args)}`,
    );
  },
);

test('agy-bot passthrough branch (no context, no Hindsight) returns 0 on EOF+SIGTERM and preserves SIGTERM without EOF', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'tern-agy-bot-passthrough-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  const runCase = async (name, closeStdinFirst) => {
    const readyFile = join(dir, `${name}.ready`);
    const eofFile = join(dir, `${name}.eof`);
    const peer = `
import { writeFileSync } from 'node:fs';
process.stdin.resume();
process.stdin.on('end', () => {
  writeFileSync(${JSON.stringify(eofFile)}, 'eof');
  // Intentionally do not exit on EOF; wait for SIGTERM.
});
process.on('SIGTERM', () => {
  process.removeAllListeners('SIGTERM');
  process.kill(process.pid, 'SIGTERM');
});
writeFileSync(${JSON.stringify(readyFile)}, 'ready');
setInterval(() => {}, 1000);
`;
    const child = spawn(
      process.execPath,
      [agyBot, process.execPath, '--input-type=module', '-e', peer],
      {
        env: { HOME: dir },
        stdio: ['pipe', 'pipe', 'pipe'],
      },
    );
    let stderr = '';
    child.stderr.on('data', chunk => { stderr += chunk; });

    const waitForFile = async filePath => {
      const deadline = Date.now() + 5000;
      while (!existsSync(filePath) && Date.now() < deadline) {
        await new Promise(r => setTimeout(r, 15));
      }
      assert(existsSync(filePath), `timed out waiting for ${filePath} (stderr: ${stderr})`);
    };

    await waitForFile(readyFile);
    if (closeStdinFirst) {
      child.stdin.end();
      await waitForFile(eofFile);
    }
    child.kill('SIGTERM');
    const outcome = await new Promise(resolve =>
      child.on('close', (code, signal) => resolve({ code, signal })),
    );
    return { ...outcome, stderr, sawEof: existsSync(eofFile) };
  };

  const openRes = await runCase('open', false);
  assert.equal(openRes.sawEof, false);
  assert.notEqual(openRes.code, 0, `SIGTERM without EOF must not exit 0, got ${JSON.stringify(openRes)}`);
  assert.equal(openRes.signal, 'SIGTERM', `expected SIGTERM without EOF, got ${JSON.stringify(openRes)}`);

  const eofRes = await runCase('eof', true);
  assert.equal(eofRes.sawEof, true);
  assert.equal(eofRes.code, 0, `SIGTERM after stdin EOF must exit 0, got ${JSON.stringify(eofRes)}`);
});

test('agy-upstream restores XDG_CONFIG_HOME (set and unset), scrubs env for usage --json, and routes only acp to agy-bot', t => {
  const fx = makeFixtureEnv(t);
  const arbitraryLink = join(fx.dir, 'upstream-shadow');
  symlinkSync(agyBinDir, arbitraryLink);

  // 1. usage --json with orig XDG set -> direct real-agy, env scrubbed
  const usageRes = spawnSync(agyUpstream, ['usage', '--json'], {
    cwd: agyBinDir,
    env: {
      ...fx.baseEnv,
      PATH: `:${arbitraryLink}:${fx.bin}:${nodeDir}:/usr/bin:/bin`,
      XDG_CONFIG_HOME: join(fx.dir, 'isolated-xdg'),
      TERN_BOT_ORIG_XDG_SET: '1',
      TERN_BOT_ORIG_XDG_CONFIG_HOME: fx.origXdg,
      AGY_OMP_BOT_ISOLATED: '1',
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
      AGY_OMP_BOT_ISOLATED: '1',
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
  assert.equal(events[0].botIsolated, null);
  assert.equal(events[0].bank, null);
  assert.equal(events[0].ctx, null);
  assert.equal(events[0].modelGuard, null);
  assert(!events[0].path.split(':').includes(''));
  assert(!events[0].path.split(':').includes(arbitraryLink));

  assert.equal(events[1].who, 'real-agy');
  assert.deepEqual(events[1].argv, ['acp', '--process-per-session']);
  assert.equal(events[1].xdg, null);
  assert.equal(events[1].origXdgSet, null);
  assert.equal(events[1].botIsolated, null);
  assert.equal(events[1].bank, null);
  assert.equal(events[1].modelGuard, null);
});

test('agy-bot isolates malformed JSON frames, drains retains on external SIGTERM without returning 0, and returns 0 only on EOF+SIGTERM', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'tern-agy-bot-notes-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  // 1. Bad JSON frame on stdin and stdout does not terminate the session.
  const jsonPeer = `
import { createInterface } from 'node:readline';
const send = f => process.stdout.write(JSON.stringify(f) + '\\n');
for await (const line of createInterface({ input: process.stdin })) {
  const msg = JSON.parse(line);
  if (!msg || typeof msg !== 'object') continue;
  if (msg.method === 'session/new') {
    process.stdout.write('{not-valid-stdout-json\\n');
    send(null);
    send({ jsonrpc: '2.0', id: msg.id, result: { sessionId: 's1' } });
  } else if (msg.method === 'session/prompt') {
    send({ jsonrpc: '2.0', id: msg.id, result: { stopReason: 'end_turn', ok: true } });
  }
}`;
  const ctxFile = join(dir, 'ctx.md');
  writeFileSync(ctxFile, 'CTX');
  const jsonChild = spawn(
    process.execPath,
    [agyBot, process.execPath, '--input-type=module', '-e', jsonPeer],
    {
      env: { HOME: dir, TERN_BOT_AGY_CONTEXT: ctxFile, TERN_BOT_AGY_CWD: dir },
      stdio: ['pipe', 'pipe', 'pipe'],
    },
  );
  let jsonStderr = '';
  jsonChild.stderr.on('data', chunk => { jsonStderr += chunk; });
  const received = [];
  createInterface({ input: jsonChild.stdout }).on('line', line => received.push(line));
  jsonChild.stdin.write('{not-valid-stdin-json\n');
  jsonChild.stdin.write('null\n');
  jsonChild.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'session/new', params: { cwd: dir } }) + '\n');
  jsonChild.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'session/prompt', params: { sessionId: 's1', prompt: [{ type: 'text', text: 'hi' }] } }) + '\n');
  jsonChild.stdin.end();
  const jsonExit = await new Promise(resolve => jsonChild.on('close', resolve));
  assert.equal(jsonExit, 0, jsonStderr);
  assert.match(jsonStderr, /skipping invalid JSON frame/);
  const parsed = received.map(l => JSON.parse(l));
  assert(parsed.some(m => m && m.id === 2 && m.result?.ok === true), `expected prompt reply after bad JSON: ${received.join('\n')}`);

  // 2. External SIGTERM while stdin is still open drains retains and preserves SIGTERM (never reports 0).
  const hindsightLog = join(dir, 'retain.jsonl');
  const preload = join(dir, 'preload.mjs');
  writeFileSync(
    preload,
    `import { appendFileSync } from 'node:fs';
globalThis.fetch = async (url, init) => {
  const s = String(url);
  if (s.includes('/memories/recall')) return Response.json({ results: [] });
  await new Promise(r => setTimeout(r, 150));
  appendFileSync(${JSON.stringify(hindsightLog)}, JSON.stringify({ url: s, body: init?.body }) + '\\n');
  return Response.json({ success: true });
};
`,
  );
  const envFile = join(dir, 'hs.env');
  writeFileSync(envFile, 'HINDSIGHT_API_TENANT_API_KEY="tok"\n');
  const sigPeer = `
import { createInterface } from 'node:readline';
const send = f => process.stdout.write(JSON.stringify(f) + '\\n');
process.on('SIGTERM', () => {
  // Die by SIGTERM so parent sees signal termination.
  process.removeAllListeners('SIGTERM');
  process.kill(process.pid, 'SIGTERM');
});
for await (const line of createInterface({ input: process.stdin })) {
  const msg = JSON.parse(line);
  if (msg.method === 'session/prompt') {
    send({
      jsonrpc: '2.0',
      method: 'session/update',
      params: { sessionId: 's1', update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'done' } } },
    });
    send({ jsonrpc: '2.0', id: msg.id, result: { stopReason: 'end_turn' } });
  }
}`;

  const runSigCase = async (closeStdinFirst) => {
    rmSync(hindsightLog, { force: true });
    const child = spawn(
      process.execPath,
      ['--import', preload, agyBot, process.execPath, '--input-type=module', '-e', sigPeer],
      {
        env: { HOME: dir, TERN_BOT_HINDSIGHT_BANK: 'feige-sig', TERN_BOT_HINDSIGHT_ENV: envFile },
        stdio: ['pipe', 'pipe', 'pipe'],
      },
    );
    const rl = createInterface({ input: child.stdout });
    const donePromise = new Promise(resolve => {
      rl.on('line', line => {
        const m = JSON.parse(line);
        if (m.id === 1) resolve(m);
      });
    });
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'session/prompt', params: { sessionId: 's1', prompt: [{ type: 'text', text: 'save this turn' }] } }) + '\n');
    await donePromise;
    if (closeStdinFirst) {
      child.stdin.end();
      await new Promise(r => setTimeout(r, 30));
    }
    child.kill('SIGTERM');
    const outcome = await new Promise(resolve => child.on('close', (code, signal) => resolve({ code, signal })));
    assert(existsSync(hindsightLog), 'in-flight retain must finish draining even on SIGTERM');
    return outcome;
  };

  const openStdinRes = await runSigCase(false);
  assert.notEqual(openStdinRes.code, 0, 'SIGTERM while stdin is open must not report exit 0');
  assert.equal(openStdinRes.signal, 'SIGTERM');

  const eofStdinRes = await runSigCase(true);
  assert.equal(eofStdinRes.code, 0, `SIGTERM after confirmed stdin EOF should exit 0, got ${JSON.stringify(eofStdinRes)}`);
});

function createFakeAgyScript(upstreamLog) {
  return `#!/usr/bin/env node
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
  hasIsolatedEnv: 'AGY_OMP_BOT_ISOLATED' in process.env,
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
      { value: 'gemini-pro-orchestrator', name: 'Orchestrator (Carbon)' },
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
const sessionPayload = sid => ({
  sessionId: sid,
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
      { modelId: 'gemini-4-hydrogen-high', name: 'Gemini 4 Hydrogen (High)' },
      { modelId: 'gemini-pro-orchestrator-neon', name: 'Orchestrator (Neon)' },
      { modelId: 'gemini-pro-orchestrator', name: 'Orchestrator (Carbon)' },
    ],
  },
});
const send = msg => process.stdout.write(JSON.stringify(msg) + '\\n');

for await (const line of createInterface({ input: process.stdin })) {
  const msg = JSON.parse(line);
  appendFileSync(${JSON.stringify(upstreamLog)}, JSON.stringify({ kind: 'rpc', method: msg.method, params: msg.params }) + '\\n');
  if (msg.method === 'initialize') {
    send({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: 1, agentCapabilities: {} } });
  } else if (msg.method === 'session/new') {
    send({ jsonrpc: '2.0', id: msg.id, result: sessionPayload('sess-e2e-1') });
  } else if (msg.method === 'session/load') {
    send({ jsonrpc: '2.0', id: msg.id, result: sessionPayload(msg.params.sessionId) });
  } else if (msg.method === 'session/close') {
    send({ jsonrpc: '2.0', id: msg.id, result: {} });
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
`;
}

function createFakeHindsightPreload(hindsightLog) {
  return `import { appendFileSync } from 'node:fs';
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
`;
}

function spawnE2eProxy(fx, ctxFile, ws, envFile, preload) {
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
  return { child, rpc, updates, getStderr: () => stderr };
}

test(
  'E2E smoke: isolated agy-omp proxy preserves --model and global settings.json, allows manual & /orch switches, and expands /skill: to SKILL.md path',
  { skip: !existsSync(REAL_OMP_BIN) },
  async t => {
    const fx = makeFixtureEnv(t, 'tern-agy-e2e-');
    const ws = join(fx.dir, 'workspace');
    const skillMdPath = join(ws, '.agents', 'skills', 'demo-skill', 'SKILL.md');
    mkdirSync(dirname(skillMdPath), { recursive: true });
    writeFileSync(
      skillMdPath,
      '---\nname: demo-skill\ndescription: E2E demo skill\n---\n\nDEMO_SKILL_BODY_MARKER\n',
    );
    const ctxFile = join(fx.dir, 'context.md');
    writeFileSync(ctxFile, 'BOT_SESSION_CTX_MARKER');

    // Global settings trying to force Orchestrator (Neon) and plan mode
    const globalSettingsPath = join(fx.home, '.gemini', 'antigravity-cli', 'settings.json');
    const globalOmpSettingsPath = join(fx.origXdg, 'agy-omp', 'settings.json');
    const legacyOmpSettingsPath = join(fx.home, '.agy-omp-settings.json');
    mkdirSync(dirname(globalSettingsPath), { recursive: true });
    writeFileSync(globalSettingsPath, JSON.stringify({ model: 'Orchestrator (Neon)' }));
    mkdirSync(dirname(globalOmpSettingsPath), { recursive: true });
    writeFileSync(globalOmpSettingsPath, JSON.stringify({ defaultMode: 'plan' }));
    writeFileSync(legacyOmpSettingsPath, JSON.stringify({ defaultMode: 'plan' }));

    const globalSettingsShaBefore = sha256File(globalSettingsPath);
    const globalOmpSettingsShaBefore = sha256File(globalOmpSettingsPath);
    const legacyOmpSettingsShaBefore = sha256File(legacyOmpSettingsPath);

    const hindsightLog = join(fx.dir, 'hindsight.jsonl');
    const preload = join(fx.dir, 'hindsight-preload.mjs');
    writeFileSync(preload, createFakeHindsightPreload(hindsightLog));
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

    const upstreamLog = join(fx.dir, 'upstream.jsonl');
    writeExecutable(fx.realAgy, createFakeAgyScript(upstreamLog));

    const { child, rpc, updates, getStderr } = spawnE2eProxy(fx, ctxFile, ws, envFile, preload);

    // 1. initialize
    const initRes = await rpc(1, 'initialize', { protocolVersion: 1, clientCapabilities: {} });
    assert(!initRes.error, JSON.stringify(initRes));

    // 2. session/new -> must preserve gemini-4-hydrogen and default mode (NOT Orchestrator (Neon) / plan)
    const newRes = await rpc(2, 'session/new', { cwd: ws, mcpServers: [] });
    assert(!newRes.error, JSON.stringify(newRes));
    assert.equal(newRes.result.configOptions.find(o => o.id === 'model').currentValue, 'gemini-4-hydrogen');
    assert.equal(newRes.result.configOptions.find(o => o.id === 'mode').currentValue, 'default');

    // 3. Local commands -> zero Hindsight calls
    for (const [id, cmd, check] of [
      [3, '/usage', text => assert.match(text, /85%/)],
      [31, '/orch status', text => assert.match(text, /Orchestrator Configuration/)],
      [32, '/skills', text => assert.match(text, /demo-skill/)],
      [33, '/yolo status', text => assert.match(text, /saved default: `none`/)],
    ]) {
      updates.length = 0;
      const localRes = await rpc(id, 'session/prompt', {
        sessionId: 'sess-e2e-1',
        prompt: [{ type: 'text', text: cmd }],
      });
      assert.equal(localRes.result.stopReason, 'end_turn', cmd);
      const reply = updates.filter(u => u.sessionUpdate === 'agent_message_chunk').map(u => u.content?.text ?? '').join('');
      check(reply);
      assert.equal(readHindsightCalls().length, 0, `${cmd} must not trigger Hindsight recall or retain`);
    }

    // 3b. Mutating /orch commands & orchestrator_* configOptions refuse global settings writes in isolated mode
    for (const [id, cmd] of [
      [34, '/orch planner neon high'],
      [35, '/orch preset neon-hydrogen'],
    ]) {
      updates.length = 0;
      const res = await rpc(id, 'session/prompt', {
        sessionId: 'sess-e2e-1',
        prompt: [{ type: 'text', text: cmd }],
      });
      assert.equal(res.result.stopReason, 'end_turn', cmd);
      const reply = updates.filter(u => u.sessionUpdate === 'agent_message_chunk').map(u => u.content?.text ?? '').join('');
      assert.match(reply, /isolated/i, `expected isolation notice for ${cmd}: ${reply}`);
    }

    // Switch to Orchestrator (Neon) first (same model as global settings.json -> MUST NOT be blocked!)
    const switchNeonRes = await rpc(36, 'session/set_config_option', {
      sessionId: 'sess-e2e-1',
      configId: 'model',
      value: 'gemini-pro-orchestrator-neon',
    });
    assert(!switchNeonRes.error, JSON.stringify(switchNeonRes));
    assert.equal(
      switchNeonRes.result.configOptions.find(o => o.id === 'model').currentValue,
      'gemini-pro-orchestrator-neon',
    );

    for (const [id, configId, value] of [
      [37, 'orchestrator_planner', 'Gemini 4 Hydrogen (High)'],
      [38, 'orchestrator_executor', 'Gemini 4 Hydrogen (High)'],
      [39, 'orchestrator_preset', 'neon-hydrogen'],
    ]) {
      const errRes = await rpc(id, 'session/set_config_option', {
        sessionId: 'sess-e2e-1',
        configId,
        value,
      });
      assert(errRes.error, `expected error for ${configId} in isolated mode`);
      assert.match(errRes.error.message, /isolated/i);
    }

    // /orch reload must succeed without overwriting model or mode
    updates.length = 0;
    const reloadRes = await rpc(391, 'session/prompt', {
      sessionId: 'sess-e2e-1',
      prompt: [{ type: 'text', text: '/orch reload' }],
    });
    assert.equal(reloadRes.result.stopReason, 'end_turn');
    assert.match(
      updates.filter(u => u.sessionUpdate === 'agent_message_chunk').map(u => u.content?.text ?? '').join(''),
      /Reloaded ACP worker/,
    );

    // /orch carbon must switch model cleanly without mutating global settings.json
    updates.length = 0;
    const orchCarbonRes = await rpc(392, 'session/prompt', {
      sessionId: 'sess-e2e-1',
      prompt: [{ type: 'text', text: '/orch carbon' }],
    });
    assert.equal(orchCarbonRes.result.stopReason, 'end_turn');
    assert.match(
      updates.filter(u => u.sessionUpdate === 'agent_message_chunk').map(u => u.content?.text ?? '').join(''),
      /Orchestrator \(Carbon\)/,
    );

    // Switching mode must not persist to caller's global agy-omp settings.json
    const modeRes = await rpc(393, 'session/set_config_option', {
      sessionId: 'sess-e2e-1',
      configId: 'mode',
      value: 'auto',
    });
    assert(!modeRes.error, JSON.stringify(modeRes));
    assert.equal(modeRes.result.configOptions.find(o => o.id === 'mode').currentValue, 'auto');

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

    // 4b. /skill:<name> after scanLocalSkills settled strictly expands to SKILL.md path instruction (not body)
    updates.length = 0;
    const skillRes = await rpc(41, 'session/prompt', {
      sessionId: 'sess-e2e-1',
      prompt: [{ type: 'text', text: '/skill:demo-skill run it' }],
    });
    assert.equal(skillRes.result.stopReason, 'end_turn');

    child.stdin.end();
    const exitCode = await new Promise(resolve => child.on('close', resolve));
    assert.equal(exitCode, 0, getStderr());

    // Verify ZERO mutation of any global settings files.
    assert.equal(sha256File(globalSettingsPath), globalSettingsShaBefore, 'global ~/.gemini/antigravity-cli/settings.json must NOT be modified');
    assert.equal(sha256File(globalOmpSettingsPath), globalOmpSettingsShaBefore, 'global XDG agy-omp/settings.json must NOT be modified');
    assert.equal(sha256File(legacyOmpSettingsPath), legacyOmpSettingsShaBefore, 'legacy ~/.agy-omp-settings.json must NOT be modified');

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
    for (const s of [acpSpawn, usageSpawn]) {
      assert.equal(s.hasCtxEnv, false);
      assert.equal(s.hasBankEnv, false);
      assert.equal(s.hasGuardEnv, false);
      assert.equal(s.hasIsolatedEnv, false);
    }
    assert.equal(acpSpawn.args.filter(a => a === '--process-per-session').length, 1);
    assert(acpSpawn.args.includes('--agent') && acpSpawn.args.includes('tern-bot-e2e'));

    const setModelRpcs = upstreamEvents.filter(
      e => e.kind === 'rpc' && e.method === 'session/set_config_option' && e.params?.configId === 'model',
    );
    assert.deepEqual(
      setModelRpcs.map(e => e.params.value),
      ['gemini-pro-orchestrator-neon', 'gemini-pro-orchestrator'],
      'only explicit user switch and /orch carbon should set model upstream (zero auto-override)',
    );

    // Strict assertion matching upstream CommandRegistry.resolveSubmission behavior (passes SKILL.md path, not body).
    const skillPromptRpc = upstreamEvents.find(
      e => e.kind === 'rpc' && e.method === 'session/prompt' && e.params?.prompt?.some(p => (p.text ?? '').includes('run it')),
    );
    assert(skillPromptRpc, 'expected /skill:demo-skill prompt to reach upstream agy');
    const skillText = skillPromptRpc.params.prompt.map(p => p.text ?? '').join('\n');
    const expectedExpanded = `Use the "demo-skill" skill by reading and following \`${skillMdPath}\`.\n\nUser request:\nrun it`;
    assert(!skillText.includes('BOT_SESSION_CTX_MARKER'), 'one-shot context must not repeat on later turn');
    assert(!skillText.includes('DEMO_SKILL_BODY_MARKER'), 'upstream agy-omp passes SKILL.md path rather than inlining body');
    assert(skillText.includes(expectedExpanded), `expected exact skill path expansion, got:\n${skillText}`);
  },
);

test(
  'E2E new-session first message /skill: preserves one-shot context and documents async scanLocalSkills timing',
  { skip: !existsSync(REAL_OMP_BIN) },
  async t => {
    const fx = makeFixtureEnv(t, 'tern-agy-skill-first-');
    const ws = join(fx.dir, 'workspace');
    const skillMdPath = join(ws, '.agents', 'skills', 'demo-skill', 'SKILL.md');
    mkdirSync(dirname(skillMdPath), { recursive: true });
    writeFileSync(
      skillMdPath,
      '---\nname: demo-skill\ndescription: First-turn demo skill\n---\n\nDEMO_SKILL_BODY_MARKER\n',
    );
    const ctxFile = join(fx.dir, 'context.md');
    writeFileSync(ctxFile, 'BOT_SESSION_CTX_MARKER');

    const hindsightLog = join(fx.dir, 'hindsight.jsonl');
    const preload = join(fx.dir, 'hindsight-preload.mjs');
    writeFileSync(preload, createFakeHindsightPreload(hindsightLog));
    const envFile = join(fx.dir, 'hindsight.env');
    writeFileSync(envFile, 'HINDSIGHT_API_TENANT_API_KEY="e2e-token"\n');
    const upstreamLog = join(fx.dir, 'upstream.jsonl');
    writeExecutable(fx.realAgy, createFakeAgyScript(upstreamLog));

    const { child, rpc, updates, getStderr } = spawnE2eProxy(fx, ctxFile, ws, envFile, preload);
    await rpc(1, 'initialize', { protocolVersion: 1, clientCapabilities: {} });
    await rpc(2, 'session/new', { cwd: ws, mcpServers: [] });

    // Send /skill:demo-skill immediately on turn 1 (zero delay after session/new).
    updates.length = 0;
    const firstRes = await rpc(3, 'session/prompt', {
      sessionId: 'sess-e2e-1',
      prompt: [{ type: 'text', text: '/skill:demo-skill run it' }],
    });
    assert.equal(firstRes.result.stopReason, 'end_turn');
    const firstReply = updates.filter(u => u.sessionUpdate === 'agent_message_chunk').map(u => u.content?.text ?? '').join('');
    assert.equal(firstReply, 'REPLY_OK hasCtx=true hasRecall=true');

    // Wait briefly for upstream async scanLocalSkills(cwd), then send turn 2 and require strict expansion.
    await new Promise(r => setTimeout(r, 200));
    updates.length = 0;
    const secondRes = await rpc(4, 'session/prompt', {
      sessionId: 'sess-e2e-1',
      prompt: [{ type: 'text', text: '/skill:demo-skill run it' }],
    });
    assert.equal(secondRes.result.stopReason, 'end_turn');
    const secondReply = updates.filter(u => u.sessionUpdate === 'agent_message_chunk').map(u => u.content?.text ?? '').join('');
    assert.equal(secondReply, 'REPLY_OK hasCtx=false hasRecall=true');

    child.stdin.end();
    const exitCode = await new Promise(resolve => child.on('close', resolve));
    assert.equal(exitCode, 0, getStderr());

    const promptRpcs = readFileSync(upstreamLog, 'utf8')
      .trim()
      .split('\n')
      .map(line => JSON.parse(line))
      .filter(e => e.kind === 'rpc' && e.method === 'session/prompt');
    assert.equal(promptRpcs.length, 2);

    const expectedExpanded = `Use the "demo-skill" skill by reading and following \`${skillMdPath}\`.\n\nUser request:\nrun it`;
    const firstPrompt = promptRpcs[0].params.prompt;
    assert(firstPrompt.some(p => (p.text ?? '').includes('BOT_SESSION_CTX_MARKER')));
    const firstUserText = firstPrompt[firstPrompt.length - 1]?.text ?? '';
    // Upstream agy-omp runs scanLocalSkills(cwd) asynchronously without awaiting on session/new,
    // so turn 1 arrives either raw (before scan finishes) or path-expanded (if scan won the race).
    assert(
      firstUserText === '/skill:demo-skill run it' || firstUserText === expectedExpanded,
      `unexpected first-turn /skill: payload: ${JSON.stringify(firstUserText)}`,
    );

    const secondPrompt = promptRpcs[1].params.prompt;
    const secondText = secondPrompt.map(p => p.text ?? '').join('\n');
    assert(!secondText.includes('BOT_SESSION_CTX_MARKER'));
    assert(!secondText.includes('DEMO_SKILL_BODY_MARKER'));
    assert(secondText.includes(expectedExpanded), `expected strict expansion on turn 2, got:\n${secondText}`);
  },
);
