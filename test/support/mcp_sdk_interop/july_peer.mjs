import assert from "node:assert/strict";
import { createServer } from "node:http";
import { createInterface } from "node:readline";
import { Client, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";
import { McpServer, createMcpHandler } from "@modelcontextprotocol/server";
import { toNodeHandler } from "@modelcontextprotocol/node";
import { z } from "zod";
import { ROOT_CONTEXT, createTraceState, defaultTextMapGetter, defaultTextMapSetter, trace } from "@opentelemetry/api";
import { W3CTraceContextPropagator } from "@opentelemetry/core";

const version = "2026-07-28";
const authorization = "Bearer local-fixture";
const rotated = "Bearer local-rotated";
const traceId = "4bf92f3577b34da6a3ce929d0e0e4736";
const spanId = "00f067aa0ba902b7";
const traceState = "vendor=official-peer";
const propagator = new W3CTraceContextPropagator();
const [role, location] = process.argv.slice(2);

if (role === "client") {
    const transport = new StreamableHTTPClientTransport(new URL(location), {
        requestInit: { headers: { authorization } },
    });
    const client = new Client(
        { name: "official-local-test", version: "1" },
        { versionNegotiation: { mode: { pin: version } } },
    );

    try {
        await client.connect(transport);
        assert.deepEqual(client.getDiscoverResult().supportedVersions, [version]);
        assert.equal(client.getServerVersion().name, "ExAgent");
        const list = await client.listTools();
        assert.deepEqual(list.tools.map(tool => tool.name), ["routed", "echo"]);

        const label = " café\n";
        const span = trace.setSpanContext(ROOT_CONTEXT, {
            traceId, spanId, traceFlags: 1, traceState: createTraceState(traceState),
        });
        const meta = { baggage: "credential=synthetic-peer-baggage" };
        propagator.inject(span, meta, defaultTextMapSetter);
        const result = await client.callTool({ name: "routed", arguments: { nested: { label } }, _meta: meta });
        assert.deepEqual(JSON.parse(result.content[0].text), { actor: "local-reader", label });
        const resource = await client.readResource({ uri: "memo:note" });
        assert.equal(resource.contents[0].text, "offline");
        const prompt = await client.getPrompt({ name: "visión" });
        assert.equal(prompt.messages[0].content.text, "Review.");
    } finally {
        await client.close();
    }
} else if (role === "server") {
    const handler = createMcpHandler(() => {
        const sdk = new McpServer({ name: "official-local-test", version: "1" });
        sdk.registerTool(
            "routed",
            {
                inputSchema: z.object({
                    nested: z.object({ label: z.string().meta({ "x-mcp-header": "Label" }) }),
                    enabled: z.boolean().meta({ "x-mcp-header": "Enabled" }),
                    number: z.int().meta({ "x-mcp-header": "Number" }),
                }),
            },
            ({ nested, enabled, number }, ctx) => {
                const meta = ctx.mcpReq._meta;
                assert.equal(meta?.tracestate, traceState);
                assert.equal(meta?.baggage, undefined);
                const remote = trace.getSpanContext(propagator.extract(ROOT_CONTEXT, meta, defaultTextMapGetter));
                assert.equal(remote?.traceId, traceId);
                const token = ctx.http?.req?.headers?.get("authorization");
                assert.ok([authorization, rotated].includes(token));
                const observation = [nested.label, enabled, number, remote.spanId, token === rotated];
                return { content: [{ type: "text", text: JSON.stringify(observation) }] };
            },
        );
        return sdk;
    }, { legacy: "reject", responseMode: location });
    const serve = toNodeHandler(handler);
    const http = createServer((req, res) => {
        if (![authorization, rotated].includes(req.headers.authorization)) {
            res.writeHead(401).end();
        } else if (req.method !== "POST" || req.headers["mcp-session-id"] !== undefined) {
            res.writeHead(405).end();
        } else {
            void serve(req, res);
        }
    });
    await new Promise(resolve => http.listen(0, "127.0.0.1", resolve));
    process.stdout.write("READY http://127.0.0.1:" + http.address().port + "/mcp\n");
    const input = createInterface({ input: process.stdin });
    await new Promise(resolve => {
        input.once("line", resolve);
        input.once("close", resolve);
    });
    input.close();
    await handler.close();
    http.closeAllConnections();
    await new Promise(resolve => http.close(resolve));
} else {
    throw new Error("Select client or server");
}
