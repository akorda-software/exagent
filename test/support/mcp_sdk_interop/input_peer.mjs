import assert from "node:assert/strict";
import { createServer } from "node:http";
import { createInterface } from "node:readline";
import { Client, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";
import { McpServer, createMcpHandler, inputRequired } from "@modelcontextprotocol/server";
import { toNodeHandler } from "@modelcontextprotocol/node";
import { z } from "zod";

const [role, url] = process.argv.slice(2);
const form = z.object({ approve: z.boolean() });
const token = "opaque +/ café\n==";

if (role === "client") {
    const client = new Client({ name: "sdk-input-client", version: "1" }, {
        capabilities: { elicitation: { form: {} } },
        versionNegotiation: { mode: "auto" },
    });
    let prompts = 0;
    client.setRequestHandler("elicitation/create", request => {
        assert.equal(request.params.mode, "form");
        assert.match(request.params.message, /review/);
        prompts++;
        return { action: "accept", content: { approve: true } };
    });
    await client.connect(new StreamableHTTPClientTransport(new URL(url)));
    try {
        const result = await client.callTool({ name: "review", arguments: { value: "review" } });
        assert.deepEqual(result.content, [{ type: "text", text: "approved by SDK" }]);
        assert.equal(prompts, 1);
    } finally {
        await client.close();
    }
} else if (role === "server") {
    let effects = 0;
    const handler = createMcpHandler(() => {
        const server = new McpServer({ name: "sdk-input-server", version: "1" });
        server.registerTool("review", { inputSchema: z.object({ value: z.string() }) }, ({ value }, ctx) => {
            assert.equal(value, "review");
            if (!ctx.mcpReq.inputResponses) {
                assert.equal(ctx.mcpReq.requestState(), undefined);
                return inputRequired({
                    requestState: token,
                    inputRequests: {
                        review: inputRequired.elicit({ message: "Confirm the SDK review", requestedSchema: form }),
                    },
                });
            }
            assert.equal(ctx.mcpReq.requestState(), token);
            assert.deepEqual(ctx.mcpReq.inputResponses, { review: { action: "accept", content: { approve: true } } });
            assert.equal(++effects, 1);
            return { content: [{ type: "text", text: "approved on SDK" }] };
        });
        return server;
    }, { legacy: "reject", responseMode: "json" });
    const http = createServer(toNodeHandler(handler));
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
    assert.equal(effects, 1);
} else {
    throw new Error("Select client or server");
}
