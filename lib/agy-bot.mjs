import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { pipeline } from 'node:stream/promises';
import { createMemory } from './hindsight.mjs';

const DROP_FRAME = Symbol('drop-frame');
const MODEL_GUARD_WINDOW_MS = 5000;
const EFFORT_NAME_RE = /\((none|low|medium|high|xhigh|extra|max)\)\s*$/i;
const EFFORT_ID_RE = /-(none|low|medium|high|xhigh|extra|max)$/i;

function parseExplicitModel(argv) {
  let afterDd = false;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (afterDd) break;
    if (arg === '--') {
      afterDd = true;
      continue;
    }
    if (arg === '--model' && i + 1 < argv.length) {
      const val = argv[i + 1]?.trim();
      return val || null;
    }
    if (arg.startsWith('--model=')) {
      const val = arg.slice('--model='.length).trim();
      return val || null;
    }
    if (['-i', '--prompt', '--agent', '--conversation', '--add-dir', '--mode', '--cwd', '--resume', '-r'].includes(arg)) {
      i++;
    }
  }
  return null;
}

function flattenSelectOptions(options) {
  const out = [];
  for (const entry of options ?? []) {
    if (Array.isArray(entry?.options)) out.push(...entry.options);
    else if (entry && typeof entry.value === 'string') out.push(entry);
  }
  return out;
}

function readAgySavedModel() {
  try {
    const settingsPath = join(homedir(), '.gemini', 'antigravity-cli', 'settings.json');
    const parsed = JSON.parse(readFileSync(settingsPath, 'utf8'));
    return typeof parsed?.model === 'string' && parsed.model.trim() ? parsed.model.trim() : null;
  } catch {
    return null;
  }
}

function computeExpectedAutoOverride(savedModel, configOptions, legacyModels) {
  if (!savedModel) return null;
  const low = savedModel.toLowerCase();
  const modelOpt =
    configOptions.find(o => o?.category === 'model') ??
    configOptions.find(o => /model/i.test(o?.id ?? '') && o?.type === 'select');
  const effortOpt =
    configOptions.find(o => o?.category === 'thought_level') ??
    configOptions.find(o => /(effort|thought|reason)/i.test(o?.id ?? '') && o?.type === 'select');
  const flatModels = flattenSelectOptions(modelOpt?.options);
  const flatEfforts = flattenSelectOptions(effortOpt?.options);

  let modelValue;
  let thoughtLevel;
  const exactCfg = flatModels.find(
    o => String(o.value ?? '').toLowerCase() === low || String(o.name ?? '').toLowerCase() === low,
  );
  if (exactCfg) {
    modelValue = exactCfg.value;
  } else {
    const legacyMatch = Array.isArray(legacyModels)
      ? legacyModels.find(
          m =>
            String(m?.name ?? '').toLowerCase() === low ||
            String(m?.modelId ?? '').toLowerCase() === low,
        )
      : undefined;
    const nameToParse = legacyMatch?.name ?? savedModel;
    const idToParse = legacyMatch?.modelId ?? savedModel;
    const rawEffort = (EFFORT_NAME_RE.exec(nameToParse)?.[1] ?? EFFORT_ID_RE.exec(idToParse)?.[1])?.toLowerCase();
    const normalizedEffort = rawEffort === 'extra' ? 'xhigh' : rawEffort;
    const baseName = nameToParse.replace(EFFORT_NAME_RE, '').trim().toLowerCase();
    const baseId = idToParse.replace(EFFORT_ID_RE, '').trim().toLowerCase();
    const matchedCfg = flatModels.find(
      o => String(o.value ?? '').toLowerCase() === baseId || String(o.name ?? '').toLowerCase() === baseName,
    );
    if (matchedCfg) modelValue = matchedCfg.value;
    if (normalizedEffort) {
      thoughtLevel =
        flatEfforts.find(
          e =>
            String(e.value ?? '').toLowerCase() === normalizedEffort ||
            String(e.name ?? '').toLowerCase() === normalizedEffort,
        )?.value ?? normalizedEffort;
    }
  }

  const needsModel = Boolean(modelValue && modelValue !== String(modelOpt?.currentValue ?? ''));
  const needsEffort = Boolean(
    thoughtLevel && effortOpt && thoughtLevel !== String(effortOpt.currentValue ?? ''),
  );
  if (!needsModel && !needsEffort) return null;
  return {
    modelConfigId: modelOpt?.id ?? 'model',
    effortConfigId: effortOpt?.id ?? 'thought_level',
    expectedModelValue: needsModel ? modelValue : null,
    expectedEffortValue: needsEffort ? thoughtLevel : null,
  };
}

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
const {
  TERN_BOT_AGY_CONTEXT: contextFile,
  TERN_BOT_AGY_CWD: rawTargetCwd,
  TERN_BOT_AGY_MODEL_GUARD: rawModelGuard,
  TERN_BOT_AGY_MODEL: rawExplicitModel,
  TERN_BOT_AGY_OMP_BIN: _ompBin,
  TERN_BOT_AGY_RAW: _agyRaw,
  TERN_BOT_AGY_XDG_DIR: _ompXdg,
  TERN_BOT_ORIG_XDG_SET: _origXdgSet,
  TERN_BOT_ORIG_XDG_CONFIG_HOME: _origXdgHome,
  ...env
} = process.env;
const context = contextFile && readFileSync(contextFile, 'utf8');
// Fail closed: session context is injected only when bound to a verified target cwd via session/new.
const targetCwd = context ? normalizeCwd(rawTargetCwd) : null;
const trackContext = Boolean(context && targetCwd);
const explicitModel = rawExplicitModel?.trim() || parseExplicitModel(args);
const modelGuardEnabled = rawModelGuard === '1' && Boolean(explicitModel);
const intercept = Boolean(trackContext || memory || modelGuardEnabled);
const child = spawn(command, args, {
  env,
  stdio: [intercept ? 'pipe' : 'inherit', intercept ? 'pipe' : 'inherit', 'inherit'],
});
child.on('error', () => console.error('AGY: failed to launch ACP'));
let shutdownSignal = null;
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => {
  shutdownSignal = signal;
  child.kill(signal);
});
const pendingSessions = new Map();
const eligibleContextSessions = new Set();
const loadedSessions = new Set();
const loads = new Map();
const replaying = new Set();
const requests = new Map();
const sessions = new Map();
const modelGuards = new Map();
const manuallyModifiedSessions = new Set();
const inFlightRetains = new Set();
const RETAIN_DRAIN_TIMEOUT_MS = 4000;

function writeClientFrame(frame) {
  process.stdout.write(JSON.stringify(frame) + '\n');
}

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
  if (
    (trackContext && method === 'session/new' && id != null) ||
    (modelGuardEnabled && (method === 'session/new' || method === 'session/load' || method === 'session/resume') && id != null)
  ) {
    pendingSessions.set(id, { method, reqCwd: normalizeCwd(params?.cwd), reqSessionId: sid });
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
  if (method === 'session/close' && sid) {
    modelGuards.delete(sid);
  }
  if (modelGuardEnabled && method === 'session/set_config_option' && sid && id != null) {
    const guard = modelGuards.get(sid);
    const configId = params?.configId;
    const value = String(params?.value ?? '');
    if (guard) {
      const isExpired = Date.now() > guard.expiresAt;
      const matchesAutoModel =
        !isExpired &&
        !guard.blockedConfigIds.has(configId) &&
        configId === guard.modelConfigId &&
        Boolean(guard.expectedModelValue) &&
        value === guard.expectedModelValue;
      const matchesAutoEffort =
        !isExpired &&
        !guard.blockedConfigIds.has(configId) &&
        configId === guard.effortConfigId &&
        Boolean(guard.expectedEffortValue) &&
        value === guard.expectedEffortValue;
      if (matchesAutoModel || matchesAutoEffort) {
        guard.blockedConfigIds.add(configId);
        const remainingModel = guard.expectedModelValue && !guard.blockedConfigIds.has(guard.modelConfigId);
        const remainingEffort = guard.expectedEffortValue && !guard.blockedConfigIds.has(guard.effortConfigId);
        if (!remainingModel && !remainingEffort) modelGuards.delete(sid);
        writeClientFrame({ jsonrpc: '2.0', id, result: { configOptions: guard.configOptions } });
        return DROP_FRAME;
      }
      if (configId === guard.modelConfigId || configId === guard.effortConfigId) {
        modelGuards.delete(sid);
        manuallyModifiedSessions.add(sid);
      }
    } else if (/(model|effort|thought|reason)/i.test(String(configId ?? ''))) {
      manuallyModifiedSessions.add(sid);
    }
  }
  if (method === 'session/cancel') {
    const turn = sessions.get(sid);
    if (turn) turn.cancelled = true;
  }
  if (method !== 'session/prompt' || !Array.isArray(params?.prompt)) return false;
  if (sid) modelGuards.delete(sid);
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
  if (!frame.method && pendingSessions.has(frame.id)) {
    const pending = pendingSessions.get(frame.id);
    pendingSessions.delete(frame.id);
    const result = frame.result;
    const newSid = result?.sessionId ?? pending.reqSessionId;
    if (trackContext && pending.method === 'session/new' && !frame.error && newSid && pending.reqCwd && pending.reqCwd === targetCwd && !loadedSessions.has(newSid)) {
      eligibleContextSessions.add(newSid);
    }
    if (
      modelGuardEnabled &&
      !frame.error &&
      newSid &&
      !manuallyModifiedSessions.has(newSid) &&
      Array.isArray(result?.configOptions) &&
      result.configOptions.length > 0
    ) {
      const plan = computeExpectedAutoOverride(
        readAgySavedModel(),
        result.configOptions,
        result.models?.availableModels,
      );
      if (plan) {
        modelGuards.set(newSid, {
          ...plan,
          configOptions: structuredClone(result.configOptions),
          blockedConfigIds: new Set(),
          expiresAt: Date.now() + MODEL_GUARD_WINDOW_MS,
        });
      } else {
        modelGuards.delete(newSid);
      }
    }
  }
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
      const result = await handle(frame);
      if (result === DROP_FRAME) continue;
      yield (result ? JSON.stringify(frame) : line) + '\n';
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
child.on('close', async (code, signal) => {
  await flushed;
  await drainRetains(RETAIN_DRAIN_TIMEOUT_MS);
  // agy-acp-omp sends SIGTERM during normal stdin EOF cleanup; report 0 only for that graceful exit.
  const exitCode = code ?? (shutdownSignal === 'SIGTERM' && signal === 'SIGTERM' ? 0 : 1);
  process.exit(exitCode);
});
