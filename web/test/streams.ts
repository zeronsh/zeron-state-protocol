import assert from "node:assert/strict";
import * as codec from "../src/codec.ts";
import { CallFault, Client, columns, type Call, type Fault } from "../src/client.ts";

if (process.env.ZSP_FAIL) throw new Error("failing, as ZSP_FAIL asks");

const ROSTER = 2, CALL = 15, FLOW = 16;
const F_DATA = 0, F_END = 1, F_FAULT = 2, F_CANCEL = 3, F_CREDIT = 4;
const WINDOW = 262144;
const DEVICE = "d".repeat(64);
const tick = () => new Promise((done) => setImmediate(done));
const bytes = (s: string) => new TextEncoder().encode(s);
const text = (b: Uint8Array) => new TextDecoder().decode(b);

interface Flow {
  id: number;
  side: number;
  kind: number;
  payload: Uint8Array;
}

async function harness() {
  const said: { kind: number; body: Uint8Array }[] = [];
  let receive!: (data: Uint8Array) => void;
  const client = new Client({
    connect: (r) => {
      receive = r;
      return {
        send: (data) => {
          const r = codec.reader(data);
          while (r.pos < r.len) {
            const body = codec.bytes(r);
            said.push({ kind: body[0], body: body.slice(1) });
          }
        },
        close: () => {},
      };
    },
  });
  const tell = (kind: number, body: Uint8Array) => {
    const w = codec.writer();
    const framed = new Uint8Array(1 + body.length);
    framed[0] = kind;
    framed.set(body, 1);
    codec.putBytes(w, framed);
    receive(codec.written(w).slice());
  };
  tell(ROSTER, Uint8Array.from([...new Uint8Array(8), 1, 7, ...new Uint8Array(32)]));
  await tick();
  assert.ok(client.ready);
  const calls = () =>
    said.filter((s) => s.kind === CALL).map((s) => {
      const r = codec.reader(s.body);
      const id = codec.varint(r);
      const device = codec.hex(codec.take(r, 32));
      const scope = codec.varint(r);
      const method = text(codec.bytes(r));
      const forWhom = text(codec.bytes(r));
      const urgency = codec.u8(r);
      return { id, device, scope, method, forWhom, urgency, first: codec.rest(r).slice() };
    });
  const flows = (): Flow[] =>
    said.filter((s) => s.kind === FLOW).map((s) => {
      const r = codec.reader(s.body);
      const tag = codec.varint(r);
      return { id: Math.floor(tag / 2), side: tag % 2, kind: codec.u8(r), payload: codec.rest(r).slice() };
    });
  const flow = async (id: number, side: number, kind: number, payload: Uint8Array = new Uint8Array()) => {
    const w = codec.writer();
    codec.putVarint(w, id * 2 + side);
    codec.putU8(w, kind);
    codec.put(w, payload);
    tell(FLOW, codec.written(w).slice());
    await tick();
  };
  const answer = (id: number, kind: number, payload?: Uint8Array) => flow(id, 1, kind, payload);
  const caller = (id: number, kind: number, payload?: Uint8Array) => flow(id, 0, kind, payload);
  const incoming = async (id: number, scope: number, method: string, subject: string, first: Uint8Array) => {
    const w = codec.writer();
    codec.putVarint(w, id);
    codec.put(w, codec.unhex(DEVICE));
    codec.putVarint(w, scope);
    codec.putBytes(w, bytes(method));
    codec.putBytes(w, bytes(subject));
    codec.put(w, first);
    tell(CALL, codec.written(w).slice());
    await tick();
  };
  const credit = (n: number) => {
    const w = codec.writer();
    codec.putVarint(w, n);
    return codec.written(w).slice();
  };
  const of = (id: number, side = 0) => flows().filter((f) => f.id === id && f.side === side);
  const credited = (id: number, side = 0) => of(id, side).filter((f) => f.kind === F_CREDIT).reduce((n, f) => n + codec.varint(codec.reader(f.payload)), 0);
  const sent = (id: number, side = 0) => of(id, side).filter((f) => f.kind === F_DATA);
  return { client, said, calls, flows, of, answer, caller, incoming, credit, credited, sent };
}

{
  const h = await harness();
  const call = h.client.call(DEVICE, 1, "m", "x");
  const kept: number[] = [];
  call.ondata = (d) => {
    kept.push(d.length);
    return false;
  };
  await tick();
  const id = h.calls()[0].id;
  await h.answer(id, F_DATA, new Uint8Array(1000));
  await h.answer(id, F_DATA, new Uint8Array(2000));
  assert.equal(h.credited(id), 0, "nothing is credited that is kept");
  call.consumed(1000);
  await tick();
  assert.equal(h.credited(id), 1000, "and what is consumed is");
  call.ondata = () => {};
  await h.answer(id, F_DATA, new Uint8Array(500));
  assert.equal(h.credited(id), 1500, "what is taken at once is credited at once");
  call.consumed(2000);
  for (let i = 0; i < 4; i++) await h.answer(id, F_DATA, new Uint8Array(65536));
  assert.equal(h.credited(id), 3500 + 4 * 65536 + WINDOW, "a reader that keeps up has a longer window");
  assert.equal(call.room, WINDOW - 1);
  call.send(new Uint8Array(WINDOW - 1));
  assert.equal(call.room, 0);
  call.send(new Uint8Array(10));
  await tick();
  assert.equal(h.sent(id).length, 1, "what there is no room for waits");
  let roomy = 0;
  call.onroom = () => roomy++;
  await h.answer(id, F_CREDIT, h.credit(5));
  assert.equal(roomy, 0, "not room enough for what waits");
  await h.answer(id, F_CREDIT, h.credit(100));
  assert.equal(h.sent(id).length, 2, "and it goes once there is");
  assert.equal(roomy, 1, "then onroom says so");
  assert.equal(call.room, 95);
}

{
  const h = await harness();
  const plain = h.client.call(DEVICE, 1, "plain", "");
  const call = h.client.call(DEVICE, 1, "copy", "first", { urgency: 6 });
  await tick();
  const [p, c] = h.calls();
  assert.deepEqual([p.method, p.urgency, p.scope, p.device, p.forWhom], ["plain", 3, 1, DEVICE, ""]);
  assert.deepEqual([c.method, c.urgency, text(c.first)], ["copy", 6, "first"]);
  assert.equal(plain.room, WINDOW);
  assert.equal(call.room, WINDOW - 5, "the first message is sent from the window too");
  call.send(new Uint8Array(200000).fill(1));
  call.send(new Uint8Array(100000).fill(2));
  call.send("third");
  call.finish();
  call.send("too late");
  await tick();
  assert.deepEqual(h.sent(c.id).map((f) => f.payload.length), [200000], "as much as there is room for");
  assert.ok(!h.of(c.id).some((f) => f.kind === F_END), "and its end waits for what waits before it");
  let roomy = 0;
  call.onroom = () => roomy++;
  await h.answer(c.id, F_CREDIT, h.credit(30000));
  assert.equal(h.sent(c.id).length, 1, "a message goes whole or not at all");
  await h.answer(c.id, F_CREDIT, h.credit(30000));
  const said = h.of(c.id).map((f) => (f.kind === F_DATA ? text(f.payload).slice(0, 5) : f.kind));
  assert.deepEqual(said, ["\x01".repeat(5), "\x02".repeat(5), "third", F_END], "in order, and then its end, and nothing sent after it");
  assert.equal(roomy, 1);
  const heard: string[] = [];
  let ended = 0;
  call.ondata = (d) => void heard.push(text(d));
  call.onend = () => ended++;
  await h.answer(c.id, F_DATA, bytes("done"));
  await h.answer(c.id, F_END);
  assert.deepEqual([heard, ended], [["done"], 1]);
  await h.answer(c.id, F_DATA, bytes("stray"));
  assert.deepEqual(heard, ["done"], "a call both sides have ended is over");
  assert.equal(call.room, 0);
  assert.equal(h.credited(c.id), 4, "and what came before was credited");
  plain.onend = () => ended++;
  await h.answer(p.id, F_END);
  assert.equal(ended, 2);
  plain.send("after their end");
  plain.finish();
  await tick();
  assert.deepEqual(h.of(p.id).map((f) => f.kind), [F_DATA, F_END]);
}

{
  const h = await harness();
  const faults: [number, Fault][] = [[1, "denied"], [2, "unreachable"], [3, "unserved"], [4, "lost"], [5, "overrun"], [6, "busy"], [0, "cancelled"]];
  for (const [code, fault] of faults) {
    const call = h.client.call(DEVICE, 1, "m", "");
    const told: Fault[] = [];
    call.onfault = (f) => void told.push(f);
    call.send(new Uint8Array(WINDOW));
    call.send("waits");
    await tick();
    const id = h.calls().at(-1)!.id;
    await h.answer(id, F_FAULT, Uint8Array.of(code));
    assert.deepEqual(told, [fault], `fault ${code}`);
    assert.equal(call.room, 0);
    await h.answer(id, F_CREDIT, h.credit(WINDOW));
    call.send("more");
    call.finish();
    await tick();
    assert.deepEqual(h.of(id).map((f) => f.kind), [F_DATA], "nothing more goes of a call that is over");
  }
  const asked = h.client.request(DEVICE, 1, "m", "q", { urgency: 2 });
  await tick();
  const id = h.calls().at(-1)!.id;
  assert.equal(h.calls().at(-1)!.urgency, 2, "a request says its urgency as a call does");
  assert.ok(h.of(id).some((f) => f.kind === F_END), "a request's end goes at once");
  const rejected = assert.rejects(asked, (e: unknown) => e instanceof CallFault && e.fault === "cancelled");
  await h.answer(id, F_CANCEL);
  await rejected;
  const answered = h.client.request(DEVICE, 1, "m", "q");
  await tick();
  const next = h.calls().at(-1)!.id;
  await h.answer(next, F_DATA, bytes("an "));
  await h.answer(next, F_DATA, bytes("answer"));
  await h.answer(next, F_END);
  assert.equal(text(await answered), "an answer");
}

{
  const h = await harness();
  const call = h.client.call(DEVICE, 1, "m", "");
  const heard: string[] = [];
  call.ondata = (d) => void heard.push(text(d));
  call.onfault = () => heard.push("fault");
  call.send(new Uint8Array(WINDOW));
  call.send("waits");
  await tick();
  const id = h.calls()[0].id;
  call.cancel();
  await tick();
  assert.deepEqual(h.of(id).map((f) => f.kind), [F_DATA, F_CANCEL]);
  call.send("more");
  call.finish();
  call.consumed(100);
  call.cancel();
  await h.answer(id, F_CREDIT, h.credit(WINDOW));
  await h.answer(id, F_DATA, bytes("late"));
  await h.answer(id, F_END);
  assert.deepEqual(h.of(id).map((f) => f.kind), [F_DATA, F_CANCEL], "nothing more is said of it");
  assert.deepEqual(heard, [], "nor heard");
}

{
  const h = await harness();
  let served!: Call;
  let first = "";
  const stop = h.client.serve(1, "work", (call, data) => {
    served = call;
    first = text(data);
  });
  await tick();
  const big = new Uint8Array(1000).fill(65);
  await h.incoming(5, 1, "work", "zoe", big);
  assert.equal(first.length, 1000);
  assert.deepEqual([served.device, served.method, served.subject], [DEVICE, "work", "zoe"]);
  assert.equal(h.credited(5, 1), 1000, "the first message is always taken");
  served.ondata = () => false;
  await h.caller(5, F_DATA, new Uint8Array(3000));
  assert.equal(h.credited(5, 1), 1000, "what the answerer keeps is not credited");
  served.consumed(3000);
  await tick();
  assert.equal(h.credited(5, 1), 4000, "until it is consumed");
  assert.equal(served.room, WINDOW);
  served.send(new Uint8Array(WINDOW));
  served.send("rest");
  served.finish();
  await tick();
  assert.deepEqual(h.of(5, 1).filter((f) => f.kind !== F_CREDIT).map((f) => f.kind), [F_DATA], "the rest waits, and its end with it");
  await h.caller(5, F_CREDIT, h.credit(4));
  assert.deepEqual(h.of(5, 1).filter((f) => f.kind !== F_CREDIT).map((f) => [f.kind, f.payload.length]), [[F_DATA, WINDOW], [F_DATA, 4], [F_END, 0]]);
  let ended = false;
  served.onend = () => (ended = true);
  await h.caller(5, F_END);
  assert.ok(ended, "and once the caller ends too, it is over");
  assert.equal((served as Call).room, 0, "and has no room");
  let fault: Fault | undefined;
  await h.incoming(6, 1, "work", "", new Uint8Array());
  served.onfault = (f) => (fault = f);
  await h.caller(6, F_CANCEL);
  assert.equal(fault, "cancelled");
  await h.incoming(7, 2, "work", "", new Uint8Array());
  await h.incoming(8, 1, "play", "", new Uint8Array());
  stop();
  await tick();
  await h.incoming(9, 1, "work", "", new Uint8Array());
  for (const id of [7, 8, 9]) assert.deepEqual(h.of(id, 1).map((f) => [f.kind, ...f.payload]), [[F_FAULT, 3]], `call ${id} is unserved`);
}


{
  const h = await harness();
  const thrown: unknown[] = [];
  const hear = (e: unknown) => void thrown.push(e);
  process.on("uncaughtException", hear);
  h.client.serve(1, "fails", () => {
    throw new Error("the handler's own");
  });
  await tick();
  await h.incoming(3, 1, "fails", "", new Uint8Array());
  await tick();
  process.off("uncaughtException", hear);
  assert.deepEqual(h.of(3, 1).filter((f) => f.kind !== F_CREDIT).map((f) => f.kind), [F_CANCEL], "the call a throwing handler answers is left open");
  assert.equal(thrown.length, 1, "what the handler threw was not thrown");
}

{
  const h = await harness();
  const stops: (() => void)[] = [];
  for (let i = 0; i < 256; i++) stops.push(h.client.serve(1, `m${i}`, () => {}));
  assert.throws(() => h.client.serve(1, "one too many", () => {}), /256 methods at most/);
  h.client.serve(1, "m0", () => {});
  stops[1]();
  h.client.serve(1, "in its place", () => {});
}

{
  const h = await harness();
  const call = h.client.call(DEVICE, 1, "m", "x");
  let ends = 0;
  call.onend = () => void ends++;
  await tick();
  const id = h.calls()[0].id;
  await h.answer(id, F_END);
  await h.answer(id, F_END);
  assert.equal(ends, 1, `onend fired ${ends} times`);
}

{
  const h = await harness();
  const call = h.client.call(DEVICE, 1, "m", "x");
  await tick();
  assert(call.room > 0);
  call.finish();
  assert.equal(call.room, 0, "a finished call has room");
  for (const n of [-1, 1.5, Number.NaN]) assert.throws(() => call.consumed(n), RangeError, `consumed(${n}) was taken`);
}

{
  const h = await harness();
  const answer = h.client.request(DEVICE, 1, "m", "question");
  void h.client.write(1, (change) => void change.insert({ title: columns.string(18) }, "a", 1, { title: "to deliver" }));
  await tick();
  const id = h.calls()[0].id;
  void h.client.close();
  await tick();
  assert.throws(() => h.client.call(DEVICE, 1, "m", "x"), /closed/);
  assert.throws(() => h.client.serve(1, "late", () => {}), /closed/);
  await h.answer(id, F_DATA, bytes("an answer"));
  await h.answer(id, F_END);
  assert.equal(text(await answer), "an answer");
  await h.incoming(11, 1, "anything", "", new Uint8Array());
  assert.deepEqual(h.of(11, 1).map((f) => [f.kind, ...f.payload]), [[F_FAULT, 3]], "a call to a client closing was not refused");
}

{
  const h = await harness();
  const quit = new AbortController();
  const answer = h.client.request(DEVICE, 1, "m", "question", { signal: quit.signal });
  await tick();
  const id = h.calls()[0].id;
  quit.abort(new Error("no longer wanted"));
  await assert.rejects(answer, /no longer wanted/);
  await tick();
  assert(h.of(id, 0).some((f) => f.kind === F_CANCEL), "the call given up on was not cancelled");
}

{
  const h = await harness();
  let open!: () => void;
  const gate = new Promise<void>((done) => (open = done));
  const got: string[] = [];
  let ended = false;
  h.client.serve(1, "gated", async (call, first) => {
    got.push(text(first));
    await gate;
    call.ondata = (d) => void got.push(text(d));
    call.onend = () => ((ended = true), call.finish());
  });
  await tick();
  await h.incoming(7, 1, "gated", "", bytes("first"));
  const credited = h.credited(7, 1);
  await h.caller(7, F_DATA, bytes("second"));
  await h.caller(7, F_END);
  assert.equal(h.credited(7, 1), credited, "what was held was credited");
  assert.deepEqual([got, ended], [["first"], false], "what came before the handler set what hears it was heard by nothing");
  open();
  await tick();
  await tick();
  assert.deepEqual(got, ["first", "second"], "what was held was not delivered");
  assert.ok(ended, "the End held was not heard");
  assert.equal(h.credited(7, 1), credited + "second".length, "what was heard was not credited");
  assert.ok(h.of(7, 1).some((f) => f.kind === F_END), "the handler's own End was not said");
}

{
  const h = await harness();
  const got: string[] = [];
  let open!: () => void;
  const gate = new Promise<void>((done) => (open = done));
  h.client.serve(1, "half", async (call) => {
    await gate;
    call.ondata = (d) => void got.push(text(d));
  });
  await tick();
  await h.incoming(8, 1, "half", "", new Uint8Array());
  await h.caller(8, F_DATA, bytes("a"));
  await h.caller(8, F_DATA, bytes("b"));
  assert.equal(got.length, 0, "heard before the handler was done or had set both");
  open();
  await tick();
  await tick();
  assert.deepEqual(got, ["a", "b"]);
}

console.log("ok");
