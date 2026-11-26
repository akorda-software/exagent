import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";

const source = await readFile(process.argv[2]);
const {default: hook} = await import("data:text/javascript;base64," + source.toString("base64"));

const storage = new Map();
globalThis.sessionStorage = {
  getItem: key => storage.get(key) ?? null,
  setItem: (key, value) => storage.set(key, value),
  removeItem: key => storage.delete(key),
};
globalThis.FormData = class {
  get(name) {
    assert.equal(name, "prompt");
    return "Process once";
  }
};

function browser(pushEvent) {
  const events = new Map();
  const listeners = new Map();
  const controller = {
    ...hook,
    el: {
      dataset: {conversation: "chat-a"},
      addEventListener: (event, listener) => listeners.set(event, listener),
      removeEventListener: event => listeners.delete(event),
      querySelector: () => ({disabled: false}),
    },
    pushEvent,
    handleEvent: (event, listener) => events.set(event, listener),
  };

  return {
    controller,
    submit() {
      let prevented = false;
      const promise = listeners.get("submit")({preventDefault: () => { prevented = true; }});
      assert.ok(prevented);
      return promise;
    },
    settle: admission => events.get("admission-settled")(admission),
  };
}

const admission = {unconfirmed: "abcdefghijklmnopqrstuv", expires: "1800000900000"};
const storageKey = "exagent:admission:chat-a";
const encoded = JSON.stringify([admission.unconfirmed, admission.expires]);
let dispatched;
const awaitingAck = new Promise(resolve => { dispatched = resolve; });
const initialEvents = [];

const original = browser(async (event, payload) => {
  initialEvents.push([event, payload]);
  if (event === "prepare-admission") return {admission};
  if (event === "send") {
    dispatched(storage.get(storageKey));
    return new Promise(() => {});
  }
});

await original.controller.mounted();
void original.submit();
assert.equal(await awaitingAck, encoded);
await original.submit();
assert.deepEqual(initialEvents, [
  ["restore-admission", {}],
  ["prepare-admission", {}],
  ["send", {...admission, prompt: "Process once"}],
]);
original.controller.disconnected();
original.controller.destroyed();

const recovered = [];
const remount = browser(async (event, payload) => {
  assert.equal(event, "restore-admission");
  recovered.push(payload);
});
await remount.controller.mounted();
await remount.submit();
assert.deepEqual(recovered, [admission, admission]);
remount.settle({...admission, expires: "1800000900001"});
assert.equal(storage.get(storageKey), encoded);
remount.settle(admission);
assert.equal(storage.has(storageKey), false);
await remount.controller.reconnected();
assert.deepEqual(recovered, [admission, admission, {}]);

sessionStorage.setItem = () => { throw new Error("storage unavailable"); };
const failures = [];
const denied = browser(async (event, payload) => {
  if (event === "prepare-admission") return {admission};
  assert.equal(event, "restore-admission");
  failures.push(payload);
});
await denied.controller.mounted();
await denied.submit();
assert.deepEqual(failures, [{}, {unavailable: true}]);
assert.equal(storage.has(storageKey), false);

console.log("Admission hook passed storage, lost ACK, remount, precise settlement and storage refusal.");
