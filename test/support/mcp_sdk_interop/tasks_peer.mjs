import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { createServer } from "node:http";
import { createInterface } from "node:readline";
import { toNodeHandler } from "@modelcontextprotocol/node";
import { Server, createMcpHandler } from "@modelcontextprotocol/server";
import {
    CancelTaskRequestV2Schema, CancelTaskResultV2Schema, CreateTaskResultV2Schema,
    GetTaskRequestV2Schema, GetTaskResultV2Schema, TASKS_EXTENSION_ID_V2,
    hasTaskClientCapabilityV2,
} from "@modelcontextprotocol/ext-tasks/core/v2";

const states = new Map();
const tool = {
    name: "receipt",
    description: "Issue a synthetic receipt as a task.",
    inputSchema: {
        type: "object",
        properties: { label: { type: "string", enum: ["complete", "cancel"] } },
        required: ["label"],
        additionalProperties: false,
    },
};

const handler = createMcpHandler(() => {
    const server = new Server({ name: "tasks-fixture", version: "1" }, {
        capabilities: { tools: {}, extensions: { [TASKS_EXTENSION_ID_V2]: {} } },
    });
    server.setRequestHandler("tools/list", () => ({ tools: [tool] }));
    server.setRequestHandler("tools/call", ({ params }, ctx) => {
        assert.equal(params.name, tool.name);
        assert.ok(hasTaskClientCapabilityV2({ _meta: ctx.mcpReq.envelope }));
        const label = params.arguments.label;
        assert.ok(["complete", "cancel"].includes(label));
        const now = new Date().toISOString();
        const task = {
            taskId: randomUUID(), status: "working", createdAt: now, lastUpdatedAt: now,
            ttlMs: 60_000, pollIntervalMs: 10,
        };
        states.set(task.taskId, { task, label, reads: 0, cancellations: 0 });
        return CreateTaskResultV2Schema.parse({ ...task, resultType: "task" });
    });
    server.setRequestHandler("tasks/get", {
        params: GetTaskRequestV2Schema.shape.params,
        result: GetTaskResultV2Schema,
    }, ({ taskId }) => {
        const state = states.get(taskId);
        assert.ok(state);
        state.reads += 1;
        const result = { ...state.task, resultType: "complete" };
        if (state.label === "complete" && state.reads > 1) {
            result.status = "completed";
            result.result = { resultType: "complete", content: [{ type: "text", text: "SDK_TASK_OK" }] };
        } else if (state.cancellations > 0) {
            result.status = "cancelled";
        }
        return result;
    });
    server.setRequestHandler("tasks/cancel", {
        params: CancelTaskRequestV2Schema.shape.params,
        result: CancelTaskResultV2Schema,
    }, ({ taskId }) => {
        const state = states.get(taskId);
        assert.equal(state?.label, "cancel");
        state.cancellations += 1;
        return { resultType: "complete" };
    });
    return server;
}, { legacy: "reject", responseMode: "sse", onerror: error => console.error(error) });

const http = createServer(toNodeHandler(handler));
await new Promise(resolve => http.listen(0, "127.0.0.1", resolve));
process.stdout.write(`READY http://127.0.0.1:${http.address().port}/mcp\n`);
const input = createInterface({ input: process.stdin });
const command = await new Promise(resolve => {
    input.once("line", resolve);
    input.once("close", resolve);
});
input.close();
await handler.close();
http.closeAllConnections();
await new Promise(resolve => http.close(resolve));

if (command === "verify") {
    assert.deepEqual(
        Array.from(states.values(), ({ label, reads, cancellations }) => [label, reads, cancellations]),
        [["complete", 2, 0], ["cancel", 1, 1]],
    );
}
