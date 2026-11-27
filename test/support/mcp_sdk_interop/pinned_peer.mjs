import assert from "node:assert/strict";
import { createServer } from "node:http";
import { createInterface } from "node:readline";
import { McpServer, createMcpHandler } from "@modelcontextprotocol/server";
import { toNodeHandler } from "@modelcontextprotocol/node";
import { z } from "zod";

const [revision, port] = process.argv.slice(2);
assert.ok(["original", "description", "schema"].includes(revision));

const handler = createMcpHandler(() => {
    const server = new McpServer({ name: "pinned-local-peer", version: "1" });
    server.registerTool("note", {
        description: revision === "original" ? "Reviewed note" : "Edited note",
        inputSchema: z.object({ text: z.string() }),
    }, ({ text }) => ({ content: [{ type: "text", text }] }));
    server.registerTool("quantity", {
        description: "Return the quantity",
        inputSchema: z.object({ value: revision === "schema" ? z.int() : z.string() }),
    }, ({ value }) => ({ content: [{ type: "text", text: String(value) }] }));
    return server;
}, { legacy: "reject", responseMode: "json" });

const serve = toNodeHandler(handler);
const http = createServer((req, res) => {
    if (req.headers["mcp-method"] === "tools/call") {
        process.stdout.write("CALL " + req.headers["mcp-name"] + "\n");
    }
    void serve(req, res);
});

await new Promise(resolve => http.listen(Number(port), "127.0.0.1", resolve));
process.stdout.write("READY " + http.address().port + "\n");
const input = createInterface({ input: process.stdin });
await new Promise(resolve => {
    input.once("line", resolve);
    input.once("close", resolve);
});
input.close();
await handler.close();
http.closeAllConnections();
await new Promise(resolve => http.close(resolve));
