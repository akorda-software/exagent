import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { AbstractChat, DefaultChatTransport, validateUIMessages } from "ai";

class ChatState {
  status = "ready";
  error;
  messages = [];

  pushMessage(message) {
    this.messages.push(message);
  }

  popMessage() {
    this.messages.pop();
  }

  replaceMessage(index, message) {
    this.messages[index] = message;
  }

  snapshot(message) {
    return structuredClone(message);
  }
}

const directory = process.argv[2];
assert(directory, "Pass the fixture directory.");

async function read(name, { replay = false, previousMessages } = {}) {
  const body = await readFile(join(directory, `${name}.sse`));
  assert(body.toString().endsWith("data: [DONE]\n\n"), name);
  const state = new ChatState();
  if (previousMessages) state.messages = structuredClone(previousMessages);
  const data = [];
  const calls = [];
  const errors = [];
  const outcomes = [];
  const transport = new DefaultChatTransport({
    api: "http://localhost/chat",
    fetch: async () => {
      let offset = 0;
      const stream = new ReadableStream({
        pull(controller) {
          if (offset === body.length) return controller.close();
          const next = Math.min(offset + 17, body.length);
          controller.enqueue(body.subarray(offset, next));
          offset = next;
        },
      });

      return new Response(stream, {
        headers: {
          "content-type": "text/event-stream",
          "x-vercel-ai-ui-message-stream": "v1",
        },
      });
    },
  });

  const chat = new AbstractChat({
    state,
    transport,
    onData: part => data.push(part),
    onToolCall: ({ toolCall }) => calls.push(toolCall),
    onError: error => errors.push(error.message),
    onFinish: outcome => outcomes.push(outcome),
  });

  if (previousMessages) {
    await chat.resumeStream();
  } else {
    await chat.sendMessage({ text: "Prompt" });
  }
  if (replay) await chat.resumeStream();

  assert.equal(outcomes.length, replay ? 2 : 1, name);
  const [message, ...extra] = state.messages.filter(item => item.role === "assistant");
  assert(message, name);
  assert.deepEqual(extra, [], name);
  await validateUIMessages({ messages: JSON.parse(JSON.stringify([message])) });

  if (name !== "failed") {
    assert.deepEqual(errors, [], name);
    assert.equal(state.status, "ready", name);
    assert.equal(outcomes.at(-1).isError, false, name);
  }

  const text = message.parts.filter(part => part.type === "text").map(part => part.text);
  const tools = Object.fromEntries(
    message.parts.filter(part => part.type === "dynamic-tool").map(part => [part.toolName, part]),
  );

  return { state, message, text, tools, data, calls, errors, outcome: outcomes.at(-1) };
}

const plain = await read("plain", { replay: true });
assert.equal(plain.message.id, "turn");
assert.deepEqual(plain.text, ["Accepted"]);
assert.deepEqual(plain.data.map(part => part.id), ["owner:2", "owner:2"]);
assert.equal(plain.outcome.finishReason, "stop");

const guarded = await read("guarded");
assert.deepEqual(guarded.text, ['{"value":7}']);
assert.deepEqual(guarded.data, []);

const tools = await read("tools");
assert.deepEqual(tools.text, ["Accepted ✓"]);
assert.deepEqual(tools.message.parts.filter(part => part.type === "reasoning").map(part => part.text), ["Reviewed reasoning"]);
assert.deepEqual(tools.tools.stock.input, { sku: "A" });
assert.deepEqual(tools.tools.stock.output, { count: 7 });
assert.equal(tools.tools.guarded.output, null);
assert.equal(tools.tools.guarded.toolMetadata.exagent.contentWithheld, true);
assert.equal(tools.tools.denied.state, "output-error");
assert.equal(tools.tools.denied.toolMetadata.exagent.status, "denied");
assert.equal(tools.tools.failed.state, "output-error");
assert.equal(tools.tools.failed.toolMetadata.exagent.status, "unknown");
assert.equal(tools.message.parts.filter(part => part.type === "dynamic-tool").length, 4);
assert.deepEqual(tools.message.metadata.exagent, {
  run_id: "turn",
  status: "succeeded",
  request_count: 2,
  tool_calls: 4,
  usage_status: "unknown",
  cost_status: "unknown",
});

const failed = await read("failed");
assert.equal(failed.state.status, "error");
assert.equal(failed.outcome.isError, true);
assert.equal(failed.outcome.finishReason, "error");
assert.equal(failed.message.metadata.exagent.status, "failed");
assert.deepEqual(failed.text, []);
assert.deepEqual(failed.errors, ["The run did not return an accepted answer."]);

const cancelled = await read("cancelled");
assert.equal(cancelled.message.metadata.exagent.status, "cancelled_before_start");
assert.equal(cancelled.data[0].data.status, "cancelled_before_start");
assert.equal(cancelled.outcome.isAbort, false);

const paused = await read("c7_paused");
const approval = paused.tools.review.approval;
assert(approval.id);
assert.equal(paused.tools.review.state, "approval-requested");
assert.equal(paused.tools.review.toolMetadata.exagent.inputWithheld, true);
assert.deepEqual(paused.calls, []);
assert.equal(paused.outcome.finishReason, "tool-calls");
assert.equal(paused.message.metadata.exagent.status, "paused");

const approved = await read("c7_approved", { previousMessages: paused.state.messages });
assert.equal(approved.message.id, paused.message.id);
assert.equal(approved.tools.review.toolCallId, paused.tools.review.toolCallId);
assert.equal(approved.tools.review.approval.id, approval.id);
assert.equal(approved.tools.review.approval.approved, true);
assert.deepEqual(approved.tools.review.output, { accepted: true });
assert.deepEqual(approved.tools.review.input, { value: "review" });
assert.deepEqual(approved.text, ["done"]);

const edited = await read("c7_edited");
assert.equal(edited.tools.review.approval.approved, true);
assert.deepEqual(edited.tools.review.input, { value: "edited" });
assert.equal(edited.data[0].data.action, "edit");
assert.deepEqual(edited.text, ["done"]);

const denied = await read("c7_denied");
assert.equal(denied.tools.review.approval.approved, false);
assert.equal(denied.tools.review.state, "output-denied");
assert.deepEqual(denied.text, ["done"]);

const historyPaused = await read("c7_history_paused");
assert.equal(historyPaused.tools.lookup.state, "output-available");
assert.equal(historyPaused.tools.review.state, "approval-requested");

const historyPausedAgain = await read("c7_history_paused_again", {
  previousMessages: historyPaused.state.messages,
});
const historyResumed = await read("c7_history_resumed", {
  previousMessages: historyPausedAgain.state.messages,
  replay: true,
});

for (const step of [historyPausedAgain, historyResumed]) {
  assert.equal(step.message.id, historyPaused.message.id);
  const parts = step.message.parts.filter(part => part.type === "dynamic-tool");
  assert.deepEqual(parts.map(part => part.toolName), ["lookup", "review", "publish"]);
  assert.equal(parts.length, step.message.metadata.exagent.tool_calls);
  assert.equal(step.tools.lookup.toolCallId, historyPaused.tools.lookup.toolCallId);
  assert.equal(step.tools.lookup.state, "output-available");
  assert.deepEqual(step.tools.lookup.input, { value: "lookup" });
  assert.deepEqual(step.tools.lookup.output, { found: 7 });
  assert.equal(step.tools.review.toolCallId, historyPaused.tools.review.toolCallId);
  assert.equal(step.tools.review.approval.id, historyPaused.tools.review.approval.id);
  assert.equal(step.tools.review.approval.approved, true);
  assert.equal(step.tools.review.state, "output-available");
  assert.deepEqual(step.tools.review.input, { value: "edited" });
  assert.deepEqual(step.tools.review.output, { accepted: true });
}

assert.equal(historyPausedAgain.tools.publish.state, "approval-requested");
assert.equal(historyPausedAgain.outcome.finishReason, "tool-calls");
assert.equal(historyPausedAgain.message.metadata.exagent.status, "paused");
const requested = historyPausedAgain.data.filter(part => part.data.status === "approval_requested");
assert.equal(requested.length, 1);
assert.deepEqual(requested[0].data.pending.map(item => item.call_ref), [
  historyPausedAgain.tools.publish.toolCallId,
]);
assert(!historyPausedAgain.calls.some(call => call.toolName === "lookup"));

assert.equal(historyResumed.tools.publish.toolCallId, historyPausedAgain.tools.publish.toolCallId);
assert.equal(historyResumed.tools.publish.approval.id, historyPausedAgain.tools.publish.approval.id);
assert.equal(historyResumed.tools.publish.approval.approved, true);
assert.equal(historyResumed.tools.publish.state, "output-available");
assert.deepEqual(historyResumed.tools.publish.output, { published: true });
assert.equal(historyResumed.message.metadata.exagent.status, "succeeded");
assert.deepEqual(historyResumed.text, ["done"]);
assert(!historyResumed.data.some(part => part.data.status === "approval_requested"));
assert(!historyResumed.calls.some(call => ["lookup", "review"].includes(call.toolName)));

const deferred = await read("deferral_paused");
assert.equal(deferred.outcome.finishReason, "interrupted");
assert.equal(deferred.tools.wait.approval, undefined);
assert.equal(deferred.data[0].data.pending[0].wake_at, 42);

const supplied = await read("deferral_resumed", { previousMessages: deferred.state.messages });
assert.equal(supplied.tools.wait.toolCallId, deferred.tools.wait.toolCallId);
assert.equal(supplied.tools.wait.output, "Ready");
assert.deepEqual(supplied.tools.wait.input, {});
assert.equal(supplied.tools.wait.toolMetadata.exagent.inputWithheld, false);
assert.deepEqual(supplied.text, ["Accepted"]);

console.log("AI SDK 7.0.183 parsed 14 fixtures, including replay through successive C7 pauses.");
