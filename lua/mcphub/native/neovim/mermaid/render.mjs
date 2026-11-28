// Renders Mermaid diagrams as text with beautiful-mermaid, for the `render_mermaid` tool.
//
// stdin:  { "module": "<path of beautiful-mermaid's dist/index.js>", "jobs": [{ "source": "...", "options": {...} }] }
// stdout: { "results": [{ "lines": ["..."] } | { "error": "..." }] }, one result per job, in order
import { pathToFileURL } from "node:url";

const chunks = [];
for await (const chunk of process.stdin) {
    chunks.push(chunk);
}
const { module, jobs } = JSON.parse(Buffer.concat(chunks).toString("utf8"));
const { renderMermaidASCII } = await import(pathToFileURL(module).href);

const results = jobs.map(({ source, options }) => {
    try {
        return { lines: renderMermaidASCII(source, { ...options, colorMode: "none" }).split("\n") };
    } catch (err) {
        return { error: err instanceof Error ? err.message : String(err) };
    }
});
process.stdout.write(JSON.stringify({ results }));
