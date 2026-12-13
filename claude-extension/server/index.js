#!/usr/bin/env node
/**
 * Senapso for Claude: a local MCP server for the Claude desktop app (Dec 11 2026).
 *
 * Claude starts it with the library folder the person picked at install
 * (SENAPSO_LIBRARY), and talks to it over stdin/stdout: one JSON-RPC message per line,
 * as MCP's stdio transport says. It reads the folder on this computer and sends
 * nothing anywhere else. Logs go to stderr (Claude keeps them in its MCP log).
 *
 * Run by hand:  SENAPSO_LIBRARY="/path/to/Senapso Library" node claude-extension/server/index.js
 */
import { createInterface } from 'node:readline';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { openLibrary } from './library.js';
import { TOOLS, callTool } from './tools.js';
import { GUIDE } from './guide.js';

const PROTOCOLS = ['2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05'];
const SERVER = { name: 'senapso', title: 'Senapso', version: '0.1.0' };

/** The folder: the setting, else the usual iCloud Drive place on a Mac. */
function libraryRoot() {
  const set = String(process.env.SENAPSO_LIBRARY || '').trim();
  if (set && !set.includes('${')) return set.replace(/^~(?=$|\/)/, os.homedir());
  return path.join(os.homedir(), 'Library', 'Mobile Documents', 'com~apple~CloudDocs', 'Senapso Library');
}

const lib = openLibrary(libraryRoot());
const log = (...a) => process.stderr.write(`[senapso] ${a.join(' ')}\n`);

const result = (id, r) => ({ jsonrpc: '2.0', id, result: r });
const error = (id, code, message) => ({ jsonrpc: '2.0', id, error: { code, message } });

export async function handle(msg) {
  const { id, method, params } = msg || {};
  const isNote = id === undefined || id === null;
  switch (method) {
    case 'initialize': {
      const asked = params && params.protocolVersion;
      // Read the library in the background so the first question is quick.
      lib.load().then((d) => log(`library read: ${d.items.length} saves, ${d.canvases.length} canvases`), (e) => log(e.message));
      return result(id, {
        protocolVersion: PROTOCOLS.includes(asked) ? asked : PROTOCOLS[0],
        capabilities: { tools: { listChanged: false } },
        serverInfo: SERVER,
        instructions: GUIDE,
      });
    }
    case 'ping':
      return result(id, {});
    case 'tools/list':
      return result(id, { tools: TOOLS });
    case 'tools/call': {
      const name = params && params.name;
      try {
        const out = await callTool(lib, name, (params && params.arguments) || {});
        return out ? result(id, out) : error(id, -32602, `Unknown tool: ${name}`);
      } catch (e) {
        log(`tool ${name} failed: ${e && e.stack ? e.stack : e}`);
        return result(id, { content: [{ type: 'text', text: `Senapso couldn't do that: ${e.message || e}` }], isError: true });
      }
    }
    default:
      if (isNote) return null; // notifications/initialized, cancelled, …
      return error(id, -32601, `Method not found: ${method}`);
  }
}

function send(obj) { process.stdout.write(JSON.stringify(obj) + '\n'); }

const isMain = process.argv[1] && path.resolve(process.argv[1]) === path.resolve(fileURLToPath(import.meta.url));
if (isMain || process.env.SENAPSO_MCP_MAIN === '1') {
  log(`folder: ${lib.root}`);
  const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
  const pending = new Set();
  rl.on('line', (line) => {
    if (!line.trim()) return;
    let msg;
    try { msg = JSON.parse(line); } catch { send(error(null, -32700, 'Parse error')); return; }
    const batch = Array.isArray(msg) ? msg : [msg];
    const job = (async () => {
      for (const m of batch) {
        const out = await handle(m);
        if (out) send(out);
      }
    })();
    pending.add(job);
    job.finally(() => pending.delete(job));
  });
  // Claude closed the pipe: answer what was asked, then stop.
  rl.on('close', () => Promise.allSettled([...pending]).then(() => process.exit(0)));
}
