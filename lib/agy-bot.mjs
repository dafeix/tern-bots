import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { pipeline } from 'node:stream/promises';

const [, , command, ...args] = process.argv;
const { TERN_BOT_AGY_CONTEXT: contextFile, ...env } = process.env;
const context = contextFile && readFileSync(contextFile, 'utf8');
const child = spawn(command, args, { env, stdio: [context ? 'pipe' : 'inherit', 'inherit', 'inherit'] });
child.on('exit', (code) => process.exit(code ?? 1));
child.on('error', (error) => {
  console.error(`AGY: ${error.message}`);
  process.exit(1);
});
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => child.kill(signal));

if (context) {
  // ACP has no system-prompt field. Give each session its context on the first
  // real turn, without sending a synthetic prompt when the composer opens.
  const initialized = new Set();
  await pipeline(process.stdin, async function* (input) {
    for await (const line of createInterface({ input, crlfDelay: Infinity })) {
      const request = JSON.parse(line);
      if (request.method === 'session/prompt' && !initialized.has(request.params.sessionId)) {
        initialized.add(request.params.sessionId);
        request.params.prompt.unshift({ type: 'text', text: context });
        yield JSON.stringify(request) + '\n';
      } else {
        yield line + '\n';
      }
    }
  }, child.stdin).catch((error) => {
    if (!['EPIPE', 'ERR_STREAM_PREMATURE_CLOSE'].includes(error.code)) {
      console.error(`AGY ACP: ${error.message}`);
      child.kill();
    }
  });
}
