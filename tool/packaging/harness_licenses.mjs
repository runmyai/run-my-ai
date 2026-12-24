// Writes assets/licenses/LICENSE-harness: the licence of every package the packed harness carries (the coding agent's
// production dependencies, bundled into it, and the packages add_harness.sh copies beside it), one after another with
// its name and version. Run again whenever the harness's dependencies change:
//   node tool/packaging/harness_licenses.mjs
import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const harness = join(repo, 'harness');
const listed = execFileSync('npm', ['ls', '--omit=dev', '--all', '--parseable', '-w', 'packages/coding-agent'], {
  cwd: harness,
  encoding: 'utf8',
});
const folders = new Set(
  listed
    .split('\n')
    .map((l) => l.trim())
    .filter((l) => l.includes(`${join('node_modules')}`)),
);
// copied beside the bundle by add_harness.sh
for (const pkg of ['@silvia-odwyer/photon-node', 'quickjs-wasi']) folders.add(join(harness, 'node_modules', pkg));

// Pi itself: the harness's own workspace packages (@earendil-works/*) are under its top-level licence.
const out = [
  `${'='.repeat(78)}\nPi (the @earendil-works packages: the coding agent, its AI, agent, TUI, MCP and code-mode parts)\n${'='.repeat(78)}\n\n${readFileSync(join(harness, 'LICENSE'), 'utf8').trim()}\n`,
];
const missing = [];
for (const folder of [...folders].sort((a, b) => relative(harness, a).localeCompare(relative(harness, b)))) {
  const manifest = JSON.parse(readFileSync(join(folder, 'package.json'), 'utf8'));
  if (manifest.name.startsWith('@earendil-works/')) continue;
  const file = readdirSync(folder).find((f) => /^(licen[cs]e|copying)(-mit)?(\.(md|txt))?$/i.test(f));
  if (!file) {
    missing.push(`${manifest.name} (${manifest.license ?? 'no licence named'})`);
    continue;
  }
  out.push(`${'='.repeat(78)}\n${manifest.name} ${manifest.version}\n${'='.repeat(78)}\n\n${readFileSync(join(folder, file), 'utf8').trim()}\n`);
}
const target = join(repo, 'assets', 'licenses', 'LICENSE-harness');
writeFileSync(target, `${out.join('\n')}`);
console.log(`wrote ${out.length} licences to ${relative(repo, target)}`);
if (missing.length) {
  console.error(`no licence file in: ${missing.join(', ')}`);
  process.exitCode = existsSync(target) ? 1 : 2;
}
