// Loaded into mcp-hub's process through NODE_OPTIONS (`MCPHub._with_hub_fetch`).
//
// mcp-hub resolves a remote server's headers once, when it connects, so a short-lived token that a `${cmd: …}`
// placeholder fetches goes stale, and from then on the server answers every request with 401 until it is restarted.
// The MCP SDK's HTTP transports send through the global `fetch`, which this wraps: a 401 from the URL of a server
// whose headers run a command resolves those headers anew, as mcp-hub would, and sends the request once more with
// them, as every later request to that URL is sent.  Concurrent 401s share one renewal.  Every other request passes
// through untouched.

import { exec } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, sep } from 'node:path';
import { promisify } from 'node:util';

const run = promisify(exec);
const COMMAND_TIMEOUT_MS = 30_000;

// Commands the hub runs would load this too, and the servers it starts inherit no NODE_OPTIONS from it anyway.
if (process.env.NODE_OPTIONS) {
    process.env.NODE_OPTIONS = process.env.NODE_OPTIONS.replace(/(^|\s)--import=("[^"]*hub_fetch\.mjs"|\S*hub_fetch\.mjs)/g, '').trim();
    if (!process.env.NODE_OPTIONS) delete process.env.NODE_OPTIONS;
}

// The config files mcp-hub reads, in its order: a later file wins per server name.
function configFiles(argv) {
    const files = [];
    for (let i = 0; i < argv.length; i++) {
        if (argv[i] === '--config' && argv[i + 1]) files.push(argv[++i]);
        else if (argv[i].startsWith('--config=')) files.push(argv[i].slice('--config='.length));
    }
    return files;
}

// A URL as requests and configs name it: no fragment, no trailing slash.
function keyOf(url) {
    try {
        const u = new URL(url);
        return `${u.origin}${u.pathname.replace(/\/+$/, '')}${u.search}`;
    } catch {
        return null;
    }
}

// The top-level `${…}` placeholders of `s`, nesting counted, as mcp-hub finds them.
function placeholders(s) {
    const found = [];
    let i = s.indexOf('${');
    while (i !== -1) {
        let depth = 1;
        let end = -1;
        for (let j = i + 2; j < s.length; j++) {
            if (s[j] === '$' && s[j + 1] === '{') {
                depth++;
                j++;
            } else if (s[j] === '}' && --depth === 0) {
                end = j;
                break;
            }
        }
        if (end === -1) break;
        found.push([i, end + 1]);
        i = s.indexOf('${', end + 1);
    }
    return found;
}

async function resolve(s, vars, depth = 0) {
    if (depth > 10) throw new Error('placeholders nest too deep');
    let out = '';
    let at = 0;
    for (const [start, end] of placeholders(s)) {
        out += s.slice(at, start);
        const inner = await resolve(s.slice(start + 2, end - 1), vars, depth + 1);
        if (inner.startsWith('cmd:')) {
            const { stdout } = await run(inner.slice(4).trim(), { timeout: COMMAND_TIMEOUT_MS, encoding: 'utf8' });
            out += stdout.trim();
        } else {
            const name = inner.startsWith('env:') ? inner.slice(4) : inner;
            if (vars[name] === undefined) throw new Error(`variable ${name} not found`);
            out += vars[name];
        }
        at = end;
    }
    return out + s.slice(at);
}

function globalEnv() {
    try {
        const env = JSON.parse(process.env.MCP_HUB_ENV ?? '{}');
        return env && typeof env === 'object' ? env : {};
    } catch {
        return {};
    }
}

// The variables mcp-hub resolves placeholders from, the server's own `env` among them.
async function varsFor(server) {
    const cwd = process.cwd();
    const vars = {
        workspaceFolder: cwd, userHome: homedir(), pathSeparator: sep, workspaceFolderBasename: basename(cwd), cwd, '/': sep,
        ...process.env, ...globalEnv(),
    };
    for (const [name, value] of Object.entries(server.env ?? {})) {
        vars[name] = value === null || value === '' ? (vars[name] ?? '') : await resolve(String(value), vars);
    }
    return vars;
}

const runsCommand = (server) => Object.values(server.headers ?? {}).some((v) => typeof v === 'string' && v.includes('${cmd:'));

// The server whose URL is `key`, if its headers run a command, read from the config files as they are now.
async function serverAt(key, files) {
    const servers = new Map();
    for (const file of files) {
        let config;
        try {
            config = JSON.parse(readFileSync(file, 'utf8'));
        } catch {
            continue;
        }
        for (const [name, server] of Object.entries(config?.mcpServers ?? config?.servers ?? {})) {
            if (server && typeof server === 'object') servers.set(name, { ...server, name });
        }
    }
    for (const server of servers.values()) {
        if (typeof server.url !== 'string' || !runsCommand(server)) continue;
        // A URL that would run a command to find out is never matched, so that a 401 runs no command for it.
        if (server.url.includes('${cmd:')) continue;
        let url = server.url;
        if (url.includes('${')) {
            try {
                url = await resolve(url, await varsFor(server));
            } catch {
                continue;
            }
        }
        if (keyOf(url) === key) return server;
    }
    return null;
}

async function resolveHeaders(server) {
    const vars = await varsFor(server);
    const headers = {};
    for (const [name, value] of Object.entries(server.headers)) {
        if (typeof value === 'string') headers[name] = await resolve(value, vars);
    }
    return headers;
}

const reusable = (body) => body == null || typeof body === 'string' || body instanceof URLSearchParams
    || body instanceof ArrayBuffer || ArrayBuffer.isView(body) || body instanceof Blob;

export function install({ files = configFiles(process.argv), log = (line) => process.stderr.write(`${line}\n`) } = {}) {
    const send = globalThis.fetch;
    // By URL: the headers last resolved here, and the renewal under way.
    const renewed = new Map();
    const renewing = new Map();

    function withHeaders(input, init, current) {
        if (!current) return [input, init];
        const headers = new Headers(init?.headers ?? (input instanceof Request ? input.headers : undefined));
        for (const [name, value] of Object.entries(current.headers)) headers.set(name, value);
        return [input, { ...init, headers }];
    }

    // `stale` is what the refused request was sent with: a renewal since then already answers it.
    function renew(key, server, stale) {
        const current = renewed.get(key);
        if (current && current !== stale) return current;
        let pending = renewing.get(key);
        if (!pending) {
            pending = resolveHeaders(server)
                .then((headers) => {
                    const next = { headers };
                    renewed.set(key, next);
                    log(`hub_fetch: renewed the headers of ${server.name}`);
                    return next;
                })
                .finally(() => renewing.delete(key));
            renewing.set(key, pending);
        }
        return pending;
    }

    globalThis.fetch = async function fetch(input, init) {
        const key = keyOf(input instanceof Request ? input.url : String(input));
        if (!key) return send(input, init);
        const sentWith = renewed.get(key);
        const again = input instanceof Request ? input.clone() : input;
        const res = await send(...withHeaders(input, init, sentWith));
        if (res.status !== 401 || !reusable(init?.body)) return res;
        const server = await serverAt(key, files);
        if (!server) return res;
        let current;
        try {
            current = await renew(key, server, sentWith);
        } catch (e) {
            log(`hub_fetch: renewing the headers of ${server.name} failed: ${e.message}`);
            return res;
        }
        await res.body?.cancel().catch(() => {});
        return send(...withHeaders(again, init, current));
    };
}

// Only in a process that names config files, i.e. mcp-hub; a test imports it to call `install` itself.
if (configFiles(process.argv).length) install();
