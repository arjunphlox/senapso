/**
 * Builds the Senapso extension for the Claude desktop app (dist-claude/senapso.mcpb) and the
 * same server as a Claude plugin with skills (dist-claude/senapso-plugin.zip).
 *
 *   node scripts/build-claude-extension.mjs
 *
 * The server and the shared folder code it imports (src/lib) are bundled into one file,
 * so the .mcpb needs nothing installed beyond the Node.js Claude ships with. A .mcpb is a
 * zip of manifest.json, icon.png and server/.
 */
import { build } from 'esbuild';
import fs from 'node:fs/promises';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const src = path.join(root, 'claude-extension');
const out = path.join(root, 'dist-claude');
const stage = path.join(out, 'senapso');

await fs.rm(out, { recursive: true, force: true });
await fs.mkdir(path.join(stage, 'server'), { recursive: true });
await build({
  entryPoints: [path.join(src, 'server', 'index.js')],
  outfile: path.join(stage, 'server', 'index.js'),
  bundle: true, platform: 'node', format: 'esm', target: 'node18',
  legalComments: 'none', logLevel: 'warning',
});
await fs.copyFile(path.join(src, 'manifest.json'), path.join(stage, 'manifest.json'));
await fs.copyFile(path.join(root, 'icons', 'app', 'icon-512.png'), path.join(stage, 'icon.png'));
await fs.writeFile(path.join(stage, 'server', 'package.json'), '{ "type": "module" }\n');

// The same server as a Claude plugin (with skills), zipped for Customize › Plugins › Upload.
const plugin = path.join(out, 'senapso-plugin');
await fs.cp(path.join(src, 'plugin'), plugin, { recursive: true });
await fs.cp(path.join(stage, 'server'), path.join(plugin, 'server'), { recursive: true });
await fs.copyFile(path.join(src, 'README.md'), path.join(plugin, 'README.md'));
execFileSync('zip', ['-qrX', path.join(out, 'senapso-plugin.zip'), '.'], { cwd: plugin });

const file = path.join(out, 'senapso.mcpb');
execFileSync('zip', ['-qrX', file, '.'], { cwd: stage });
const { size } = await fs.stat(file);
console.log(`built ${path.relative(root, file)} (${Math.round(size / 1024)} KB)`);
