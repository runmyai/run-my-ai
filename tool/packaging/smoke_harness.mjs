// Smoke check of the harness packed into an app bundle (`<bundle>/harness`), the way the app runs it:
//  1. every package the packed code loads at run time is in the bundle, or on the short list of ones allowed to be
//     missing (a package left out of the bundle fails only when it is used: a check finds it before users do);
//  2. a real run: the packed harness, started and driven over RPC like the app, answers one message against a
//     stand-in engine, runs the tool call the engine asks for and gives the engine's reply.
// Usage: node tool/packaging/smoke_harness.mjs <bundle folder> [node program]
import { spawn } from 'node:child_process';
import { mkdtempSync, readdirSync, readFileSync, rmSync, statSync } from 'node:fs';
import { createServer } from 'node:http';
import { createRequire, isBuiltin } from 'node:module';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createInterface } from 'node:readline';

const bundle = process.argv[2] && resolve(process.argv[2]);
const node = process.argv[3] ?? process.execPath;
if (!bundle) {
  console.error('Usage: node tool/packaging/smoke_harness.mjs <bundle folder> [node program]');
  process.exit(2);
}
const harness = join(bundle, 'harness');
const cli = join(harness, 'cli.js');
let failed = false;
const fail = (line) => {
  failed = true;
  console.error(`FAIL: ${line}`);
};

// ---- 1. packages loaded at run time ---------------------------------------------------------------------------
// Allowed to be missing, each with the reason its caller copes without it.
const optional = new Map([
  ['bufferutil', 'optional native accelerator; JavaScript fallback'],
  ['utf-8-validate', 'optional native accelerator; JavaScript fallback'],
  ['kerberos', 'optional proxy sign-in; its caller reports an install hint'],
  ['supports-color', 'optional debug colouring'],
  ['jiti', 'loads extension files from disk; the app ships none'],
  ['typebox', 'resolved only to load extension files from disk (with jiti)'],
  ['undici', 'named only in an error message'],
]);
const files = [];
const walk = (dir) => {
  for (const name of readdirSync(dir)) {
    const path = join(dir, name);
    if (name === 'node_modules') continue;
    if (statSync(path).isDirectory()) walk(path);
    else if (/\.(c|m)?js$/.test(name)) files.push(path);
  }
};
walk(harness);
const specs = new Set();
const patterns = [
  /\brequire\(\s*["']([^"'./][^"']*)["']\s*\)/g,
  /\bimport\(\s*["']([^"'./][^"']*)["']\s*\)/g,
  /(?:require\d*|\))\.resolve\(\s*["']([^"'./][^"']*)["']\s*\)/g,
  /\bimport\s*[\w*{$][^;"'`]*?\bfrom\s*["']([^"'./][^"']*)["']/g,
];
for (const file of files) {
  const text = readFileSync(file, 'utf8');
  for (const re of patterns) for (const m of text.matchAll(re)) specs.add(m[1]);
}
const packageOf = (spec) => (spec.startsWith('@') ? spec.split('/').slice(0, 2).join('/') : spec.split('/')[0]);
const resolver = createRequire(cli);
const missing = new Map();
for (const spec of specs) {
  if (isBuiltin(spec) || spec.startsWith('node:') || /\s/.test(spec)) continue;
  const name = packageOf(spec);
  if (!/^(@[a-z0-9._-]+\/)?[a-z0-9._-]+$/i.test(name)) continue;
  try {
    resolver.resolve(spec);
  } catch {
    if (!optional.has(name)) missing.set(spec, name);
  }
}
for (const [spec, name] of missing) fail(`the packed harness loads "${spec}", and "${name}" is not in the bundle`);
console.log(`run-time packages: ${specs.size} names checked, ${missing.size} missing`);

// ---- 2. one real message ----------------------------------------------------------------------------------------
const chunk = (obj) => `data: ${JSON.stringify({ id: 'smoke', object: 'chat.completion.chunk', created: 0, model: 'smoke', ...obj })}\n\n`;
let completions = 0;
const engine = createServer((req, res) => {
  let body = '';
  req.on('data', (d) => (body += d));
  req.on('end', () => {
    const path = new URL(req.url, 'http://x').pathname;
    const json = (v) => {
      res.setHeader('content-type', 'application/json');
      res.end(JSON.stringify(v));
    };
    if (path.endsWith('/models')) return json({ data: [{ id: 'smoke', object: 'model', meta: { n_ctx: 32768 } }] });
    if (path === '/props') return json({ default_generation_settings: { n_ctx: 32768 } });
    if (path.endsWith('/chat/completions')) {
      completions++;
      const messages = JSON.parse(body || '{}').messages ?? [];
      const afterTool = messages.some((m) => m.role === 'tool');
      res.setHeader('content-type', 'text/event-stream');
      res.end(
        (afterTool
          ? chunk({ choices: [{ index: 0, delta: { content: 'smoke done' } }] }) +
            chunk({ choices: [{ index: 0, delta: {}, finish_reason: 'stop' }], usage: { prompt_tokens: 1, completion_tokens: 2 } })
          : chunk({
              choices: [
                {
                  index: 0,
                  delta: {
                    tool_calls: [
                      { index: 0, id: 'call_1', type: 'function', function: { name: 'bash', arguments: '{"command":"echo smoke-ok"}' } },
                    ],
                  },
                },
              ],
            }) +
            chunk({ choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }], usage: { prompt_tokens: 1, completion_tokens: 2 } })) +
          'data: [DONE]\n\n',
      );
      return;
    }
    json({});
  });
});
await new Promise((r) => engine.listen(0, '127.0.0.1', r));
const baseUrl = `http://127.0.0.1:${engine.address().port}`;

const home = mkdtempSync(join(tmpdir(), 'harness-smoke-'));
const harnessProcess = spawn(
  node,
  [cli, '--mode', 'rpc', '--no-context-files', '--no-skills', '--no-prompt-templates', '--no-approve', '--no-mcp'],
  { env: { ...process.env, PI_CODING_AGENT_DIR: join(home, 'agent'), HOME: home }, cwd: home, stdio: ['pipe', 'pipe', 'pipe'] },
);
let stderr = '';
harnessProcess.stderr.on('data', (d) => (stderr += d));
const events = [];
const waiting = new Map();
createInterface({ input: harnessProcess.stdout }).on('line', (line) => {
  let m;
  try {
    m = JSON.parse(line);
  } catch {
    return;
  }
  if (m.type === 'response' && m.id && waiting.has(m.id)) waiting.get(m.id)(m);
  else events.push(m);
});
let n = 0;
const call = (type, extra = {}, ms = 30000) =>
  new Promise((resolve) => {
    const id = `s${++n}`;
    const t = setTimeout(() => resolve({ success: false, error: `no answer to ${type}` }), ms);
    waiting.set(id, (m) => {
      clearTimeout(t);
      resolve(m);
    });
    harnessProcess.stdin.write(`${JSON.stringify({ id, type, ...extra })}\n`);
  });
const until = async (test, ms) => {
  for (const end = Date.now() + ms; Date.now() < end; ) {
    if (test()) return true;
    await new Promise((r) => setTimeout(r, 100));
  }
  return false;
};

try {
  const bound = await call('set_engine', { baseUrl, conversationId: 'smoke' });
  if (!bound.success) fail(`set_engine: ${bound.error}`);
  const model = bound.data?.models?.[0];
  if (model) {
    const set = await call('set_model', { provider: 'tokenwing', modelId: model });
    if (!set.success) fail(`set_model: ${set.error}`);
  } else {
    fail('the harness lists no model from the stand-in engine');
  }
  const asked = await call('prompt', { message: 'Run echo smoke-ok.' });
  if (!asked.success) fail(`prompt: ${asked.error}`);
  const ended = await until(() => events.some((e) => e.type === 'agent_end'), 60000);
  if (!ended) fail('no reply ended within a minute');
  const toolOutput = JSON.stringify(events.filter((e) => e.type === 'tool_execution_end'));
  if (!toolOutput.includes('smoke-ok')) fail(`the bash tool call did not run (its result: ${toolOutput.slice(0, 300)})`);
  const replies = JSON.stringify(events.filter((e) => e.type === 'message_end'));
  if (!replies.includes('smoke done')) fail("the engine's reply did not come back");
  console.log(`one message: ${completions} engine calls, tool ${toolOutput.includes('smoke-ok') ? 'ran' : 'did not run'}, reply ${replies.includes('smoke done') ? 'back' : 'missing'}`);
} finally {
  const ended = new Promise((r) => harnessProcess.once('exit', r));
  if (harnessProcess.exitCode === null && harnessProcess.kill()) await ended;
  engine.close();
  engine.closeAllConnections();
  // (Windows lets go of the folder a moment after the last program in it has ended)
  rmSync(home, { recursive: true, force: true, maxRetries: 50, retryDelay: 100 });
}
if (failed) {
  const lines = stderr.split('\n').filter((l) => /error|cannot find|failed/i.test(l)).slice(0, 15);
  if (lines.length) console.error(`harness stderr:\n  ${lines.join('\n  ')}`);
  process.exit(1);
}
console.log('harness smoke check: OK');
