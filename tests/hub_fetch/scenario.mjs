// Run by tests/test_hub_fetch.lua as mcp-hub would be: `hub_fetch.mjs` loaded through NODE_OPTIONS, and the config
// file named by `--config`.  A local server accepts one token at a time; the config's command hands out the next
// one each time it runs, counting its runs.  Prints what each request got, as JSON.
//
//   node scenario.mjs --config <config.json> <dir>

import { readFileSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import { join } from 'node:path';

const config = process.argv[process.argv.indexOf('--config') + 1];
const dir = process.argv.at(-1);

let valid = 't1';
const seen = [];
const server = http.createServer((req, res) => {
    let body = '';
    req.on('data', (chunk) => (body += chunk));
    req.on('end', () => {
        seen.push({ path: req.url, authorization: req.headers.authorization, static: req.headers['x-static'] ?? null });
        if (req.headers.authorization !== `Bearer ${valid}`) {
            res.writeHead(401, { 'www-authenticate': 'Bearer error="invalid_token"' });
            return res.end('refused');
        }
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ body }));
    });
});
await new Promise((ok) => server.listen(0, '127.0.0.1', ok));
const base = `http://127.0.0.1:${server.address().port}`;

const counter = join(dir, 'count');
writeFileSync(join(dir, 'token.sh'), `n=$(cat '${counter}' 2>/dev/null || echo 0); n=$((n+1)); echo $n > '${counter}'; echo t$n\n`);
writeFileSync(config, JSON.stringify({
    mcpServers: {
        renewing: {
            url: `${base}/mcp/`,
            headers: { Authorization: `Bearer \${cmd: sh '${join(dir, 'token.sh')}'}`, 'X-Static': 'kept' },
        },
        fixed: { url: `${base}/fixed`, headers: { Authorization: 'Bearer static' } },
        failing: { url: `${base}/failing`, headers: { Authorization: 'Bearer ${cmd: false}' } },
    },
}));
// How often the command ran: its counter file, which its first run writes.
const runsSoFar = () => {
    try {
        return Number(readFileSync(counter, 'utf8').trim());
    } catch {
        return 0;
    }
};

// As the SDK sends: the headers mcp-hub resolved when it connected, which carry the token `t0`.
async function call(path) {
    const from = seen.length;
    const res = await fetch(base + path, {
        method: 'POST',
        headers: { authorization: 'Bearer t0', 'content-type': 'application/json' },
        body: '{"n":1}',
    });
    const body = res.status === 200 ? (await res.json()).body : null;
    return { status: res.status, body, sent: seen.slice(from).map((s) => s.authorization) };
}

const out = { node_options: process.env.NODE_OPTIONS ?? null };
out.first = await call('/mcp');
out.runs_first = runsSoFar();
out.static = seen.at(-1).static;
out.second = await call('/mcp');
out.runs_second = runsSoFar();
valid = 't2';
out.rotated = await call('/mcp');
out.runs_rotated = runsSoFar();
valid = 't3';
out.concurrent = (await Promise.all([1, 2, 3].map(() => call('/mcp')))).map((r) => r.status);
out.runs_concurrent = runsSoFar();
out.fixed = (await call('/fixed')).status;
out.failing = (await call('/failing')).status;
out.elsewhere = (await call('/elsewhere')).status;
out.runs_last = runsSoFar();

server.close();
process.stdout.write(JSON.stringify(out));
