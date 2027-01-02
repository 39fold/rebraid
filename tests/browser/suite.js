import { createEngine, toBase64, fromBase64 } from "../engine.js";
import { endpoint, check, generate, embedPage } from "../provider.js";
import { createRequests, createSearch } from "../requests.js";
import { DB_NAME } from "../storage.js";
import { inspectDatabase, isDatabase } from "../database.js";
import { createDraftSaver } from "../draft-save.js";

function stable(value) {
  if (value instanceof Map) return [...value].sort(([a],[b]) => a.localeCompare(b)).map(([k,v]) => [k,stable(v)]);
  if (ArrayBuffer.isView(value)) return Array.from(value);
  if (Array.isArray(value)) return value.map(stable);
  if (value && typeof value === "object") return Object.fromEntries(Object.keys(value).sort().map(key => [key,stable(value[key])]));
  return value;
}
const assert = {
  ok(value,message="Expected a true condition") { if (!value) throw Error(message); },
  equal(a,b,message="Values differ") { if (!Object.is(a,b)) throw Error(message+`: ${String(a)} / ${String(b)}`); },
  deepEqual(a,b,message="Structures differ") { if (JSON.stringify(stable(a)) !== JSON.stringify(stable(b))) throw Error(message); },
  throws(action,pattern) { let caught;try { action(); } catch(error) { caught=error; } if (!caught || pattern && !pattern.test(caught.message)) throw Error("Expected refusal: "+pattern); },
  async rejects(promise,pattern) { let caught;try { await promise; } catch(error) { caught=error; } if (!caught || pattern && !pattern.test(caught.message)) throw Error("Expected rejection: "+pattern); },
};
const cases=[];
const test=(name,run)=>cases.push({name,run});
test("search collapses bursts, limits in-flight reads and yields to navigation", async () => {
  const timers = new Map(), calls = [];
  let query, release, sequence = 0;
  const search = createSearch(async () => {
    calls.push(query);
    await new Promise(resolve => { release = resolve; });
  }, error => { throw error; }, fn => { timers.set(++sequence, fn); return sequence; }, id => timers.delete(id));
  const fire = () => {
    assert.equal(timers.size, 1);
    const fn = timers.get(sequence); timers.delete(sequence); return fn();
  };
  for (query of ["a", "ab", "abc"]) search.changed();
  const first = fire();
  for (query of ["abcd", "abcde"]) { search.changed(); await fire(); }
  assert.deepEqual(calls, ["abc"]);
  release(); await Promise.resolve(); await Promise.resolve();
  assert.deepEqual(calls, ["abc", "abcde"]);
  search.changed(); await fire(); search.cancel(); release(); await first;
  assert.equal(calls.length, 2);
  search.changed(); search.cancel(); assert.equal(timers.size, 0);
});
test("continuous typing keeps the original two-second autosave deadline", async () => {
  const timers = new Map(), writes = [];
  let value = "";
  const saver = createDraftSaver({
    read: () => value, write: text => writes.push(text),
    schedule: (run, delay) => { const id = {}; timers.set(id, { run, delay }); return id; },
    unschedule: id => timers.delete(id),
  });
  saver.changed();
  const deadline = [...timers.keys()].find(id => timers.get(id).delay === 2000);
  for (value of ["a", "ab", "abc"]) saver.changed();
  assert.equal(timers.size, 2);
  assert.ok(timers.has(deadline));
  timers.get(deadline).run();
  saver.autosave();
  await saver.flush();
  assert.deepEqual(writes, ["abc"]);
  assert.equal(timers.size, 0);
});
test("review autosave serializes edits, drains latest input and preserves failed or uncertain saves", async () => {
  const calls=[],states=[],timers=new Map();let value="first",sequence=0;
  const saver=createDraftSaver({read:()=>value,write:snapshot=>new Promise((resolve,reject)=>calls.push({snapshot,resolve,reject})),onState:state=>states.push({...state}),schedule:callback=>{timers.set(++sequence,callback);return sequence;},unschedule:id=>timers.delete(id)});
  const until=async predicate=>{for(let i=0;i<30&&!predicate();i++)await Promise.resolve();assert.ok(predicate(),"Autosave continuation did not finish");};
  saver.changed();const first=saver.flush();await until(()=>calls.length===1);
  value="newer";saver.changed();const second=saver.flush();assert.equal(calls.length,1);
  calls[0].resolve({version:2});await until(()=>calls.length===2);
  assert.equal(calls[1].snapshot,"newer");assert.ok(saver.state().dirty,"Old acknowledgement must not mark new edits saved");
  calls[1].resolve({version:3});await Promise.all([first,second]);assert.equal(saver.state().dirty,false);
  value="keep after failure";saver.changed();const failed=saver.flush();await until(()=>calls.length===3);
  calls[2].reject(Error("Synthetic conflict"));await assert.rejects(failed,/conflict/);
  assert.ok(saver.state().dirty);assert.equal(timers.size,0,"Conflicts must not trigger blind retry loops");assert.equal(value,"keep after failure");
  value="still retained";saver.changed();assert.equal(timers.size,0,"Typing must not clear a conflict and blindly resubmit");assert.ok(saver.state().error);
  saver.autosave();assert.ok(saver.state().error,"Hiding the tab must not retry a conflict");
  const retry=saver.flush();await until(()=>calls.length===4);calls[3].resolve({version:4});await retry;
  value="uncertain";saver.changed();const uncertain=saver.flush();await until(()=>calls.length===5);
  value="after uncertain";saver.changed();assert.equal(calls.length,5,"No new write while original outcome is pending");
  calls[4].resolve({version:5});await until(()=>calls.length===6);assert.equal(calls[5].snapshot,"after uncertain");
  calls[5].resolve({version:6});await uncertain;assert.equal(saver.state().dirty,false);
  value="explicit recovery";saver.changed();saver.acceptSaved();assert.equal(saver.state().dirty,false);assert.equal(timers.size,0);
  value="discard explicitly";saver.changed();saver.dispose();assert.equal(timers.size,0);
  assert.equal(calls.length,6);assert.ok(states.some(state=>state.error));
});
const wasmReady = async () => {
  await import("../odin.js");
  const response = await fetch("../rebraid.wasm");
  if (!response.ok) throw Error("Build the browser artifact first");
  return new Uint8Array(await response.arrayBuffer());
};

test("retained files reopen at the size limit and invalid Base64 is refused", async () => {
  for (const invalid of ["AA", "A===", "====", "A=A=", "A A=", "AAAA\nAAA", "AAAAAA-="])
    assert.throws(() => fromBase64(invalid), /encoding/);
  const engine = await createEngine(await wasmReady()), id = crypto.randomUUID();
  engine.command({ op: "init", vaultId: crypto.randomUUID(), id, now: "2026-12-20T12:00:00Z" });
  engine.command({ op: "commit", id, revision: 1 });
  const files = engine.files(), path = "legacy/raw/retained.bin";
  for (const size of [4 << 20, 25 << 20]) {
    const bytes = new Uint8Array(size);
    bytes[0] = 255; bytes[size - 1] = 42;
    const encoded = toBase64(bytes);
    files.set(path, encoded);
    engine.load(files, 2);
    assert.equal(engine.files().get(path), encoded);
  }
  assert.throws(() => fromBase64(toBase64(new Uint8Array((25 << 20) + 1))), /bounds/);
});

test("large portable sources retain BOM, escaped text and distant UTF-16 passages", async () => {
  const engine = await createEngine(await wasmReady()), vaultId = crypto.randomUUID();
  const now = "2026-12-20T12:00:00Z", id = crypto.randomUUID(), encoder = new TextEncoder();
  engine.command({ op: "init", vaultId, now, id });
  engine.command({ op: "commit", id, revision: 1 });
  const initial = engine.files(), tail = "😀 Evidence.";
  for (const [size, fill] of [[20 << 20, "a"], [9 << 20, '"']]) {
    const body = "\ufeff" + fill.repeat(size - 3 - encoder.encode(tail).length) + tail;
    const bytes = encoder.encode(body), files = new Map(initial);
    const hash = [...new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))].map(b => b.toString(16).padStart(2, "0")).join("");
    files.set(`sources/${hash}/source.txt`, bytes);
    files.set(`sources/${hash}/meta.json`, encoder.encode(JSON.stringify({ hash, title: "Large", createdAt: now, labels: [], originals: [] })));
    engine.load(files, 2);
    engine.importArchive(engine.exportArchive(), 3);
    const item = engine.command({ op: "item", kind: "source", itemId: hash }).result;
    assert.ok(item.body === body, "Restored text must be identical");
    const change = engine.command({ op: "excerpt", id: crypto.randomUUID(), now, vaultId, sourceHash: hash,
      title: "Tail", start: body.length - tail.length, end: body.length });
    engine.command({ op: "commit", id: change.id, revision: 4 });
    const review = engine.command({ op: "review", reviewId: change.result.id }).result;
    assert.equal(review.changes[0].page.citations[0].quote, tail);
  }
});

test("source leads are symmetric and restore checks empty proof and unlisted originals", async () => {
  const wasm = await wasmReady(), engine = await createEngine(wasm), preview = await createEngine(wasm);
  const vaultId = crypto.randomUUID(), encoder = new TextEncoder();
  const mutate = (op, args = {}) => {
    const id = crypto.randomUUID();
    const output = engine.command({ op, id, vaultId, now: "2026-12-20T12:00:00Z", ...args });
    engine.command({ op: "commit", id, revision: output.baseRevision + 1 });
    return output.result;
  };
  mutate("init");
  const add = (title, body) => mutate("intake", { title, fileName: "source.txt", original: toBase64(encoder.encode(body)) }).id;
  const prefix = "Introduction 😀\n".repeat(100);
  const a = add("First", prefix + "Redwood forests store carbon.");
  const b = add("Second", "Redwood forests reduce erosion.");
  const suggest = itemId => engine.command({ op: "suggestions", kind: "source", itemId }).result;
  const [forward] = suggest(a), [reverse] = suggest(b);
  assert.equal(forward.a.start, prefix.length);
  assert.deepEqual(forward.a, reverse.b); assert.deepEqual(forward.b, reverse.a);
  assert.equal(forward.reason, reverse.reason);
  const empty = { ...forward.a, start: 0, end: 0, quote: "" };
  assert.throws(() => mutate("keep-lead", { a: empty, b: forward.b }), /passage/);
  const lead = mutate("keep-lead", { a: forward.a, b: forward.b });
  assert.equal(suggest(a).length, 0); assert.equal(suggest(b).length, 0);
  const files = engine.files(), corrupt = new Map(files);
  corrupt.set("connection-leads.json", encoder.encode(JSON.stringify({ formatVersion: 1, leads: [{ ...lead, a: empty }] })));
  assert.throws(() => preview.load(corrupt), /passage/);
  const extra = encoder.encode("Unlisted original");
  const hash = [...new Uint8Array(await crypto.subtle.digest("SHA-256", extra))].map(byte => byte.toString(16).padStart(2, "0")).join("");
  const path = `sources/${a}/originals/${hash}.bin`;
  files.set(path, extra);
  preview.load(files);
  const archive = preview.exportArchive();
  preview.importArchive(archive);
  assert.equal(preview.files().get(path), toBase64(extra));
  const index = archive.findIndex((byte, i) => byte === extra[0] && extra.every((value, j) => archive[i+j] === value));
  assert.ok(index >= 0);
  archive[index] ^= 1;
  assert.throws(() => preview.importArchive(archive), /original failed verification/);
  assert.equal(engine.command({ op: "connections" }).result.leads.length, 1);
});

test("equal-version restored drafts must match the exact review inspected", async () => {
  const engine = await createEngine(await wasmReady()), vaultId = crypto.randomUUID();
  const mutate = (op, fields = {}) => {
    const id = crypto.randomUUID();
    const output = engine.command({ op, vaultId, id, now: "2026-12-20T12:00:00Z", ...fields });
    engine.command({ op: "commit", id, revision: output.baseRevision + 1 });
    return output.result;
  };
  mutate("init");
  const quote = "Test evidence.";
  const source = mutate("intake", { title: "Source", fileName: "source.txt", original: toBase64(new TextEncoder().encode(quote)) });
  const review = mutate("excerpt", { sourceHash: source.id, title: "Page", start: 0, end: quote.length });
  const reviewId = review.id, original = engine.exportArchive();
  const preview = await createEngine(await wasmReady());
  const files = engine.files(), path = `reviews/${reviewId}.json`;
  const raw = new TextDecoder().decode(fromBase64(files.get(path)));
  const altered = raw.replace(/("quote"\s*:\s*")Test evidence\./, '$1Fake evidence.');
  assert.ok(raw !== altered);
  const archive = new TextDecoder().decode(original), offset = archive.indexOf(raw);
  assert.ok(offset >= 0);
  const damaged = original.slice();
  damaged.set(new TextEncoder().encode(altered), new TextEncoder().encode(archive.slice(0, offset)).length);
  assert.throws(() => preview.importArchive(damaged), /immutable source passage/);
  for (const corrupt of [
    record => record.sourceHashes[0] = "0".repeat(64),
    record => record.changes[0].page.citations[0].end++,
  ]) {
    const record = JSON.parse(raw); corrupt(record);
    files.set(path, new TextEncoder().encode(JSON.stringify(record)));
    assert.throws(() => preview.load(files), /missing|immutable source passage/);
  }
  assert.equal(engine.command({ op: "review", reviewId }).result.reviewHash, review.reviewHash);
  const bulk = JSON.parse(raw), body = quote + " " + "x".repeat(18000 - quote.length - 1);
  bulk.changes = Array.from({ length: 12 }, (_, i) => ({
    ...bulk.changes[0], page: { ...bulk.changes[0].page, title: `Page ${i}`, body },
  }));
  bulk.draft = bulk.changes.map(() => ({ decision: "pending", body }));
  files.set(path, new TextEncoder().encode(JSON.stringify(bulk)));
  preview.load(files, 4);
  const reviewHash = preview.command({ op: "review", reviewId }).result.reviewHash;
  const largeSave = preview.command({ op: "draft", id: crypto.randomUUID(), now: "2026-12-20T12:00:00Z",
    vaultId, reviewId, version: 1, reviewHash, draft: bulk.draft.map(item => ({ ...item, decision: "include" })) });
  assert.ok(JSON.stringify(largeSave.result).length < 200);
  preview.command({ op: "commit", id: largeSave.id, revision: 5 });
  const persisted = preview.command({ op: "review", reviewId }).result;
  assert.equal(persisted.reviewHash, largeSave.result.reviewHash);
  assert.equal(persisted.draft[11].body, body); assert.equal(persisted.draft[11].decision, "include");
  const edit = body => mutate("draft", { reviewId, version: 1, reviewHash: review.reviewHash, draft: [{ decision: "include", body: quote + body }] });
  const displayed = edit(" First draft.");
  const displayedDraft = engine.command({ op: "review", reviewId }).result.draft;
  assert.equal(displayedDraft[0].body, quote + " First draft.");
  assert.deepEqual(Object.keys(displayed).sort(), ["id", "reviewHash", "version"]);
  engine.importArchive(original, 5);
  const replacement = edit(" Restored draft.");
  assert.equal(displayed.version, replacement.version);
  assert.ok(displayed.reviewHash !== replacement.reviewHash);
  const stale = { reviewId, version: displayed.version, reviewHash: displayed.reviewHash };
  const before = engine.files();
  assert.ok(!Object.hasOwn(JSON.parse(new TextDecoder().decode(fromBase64(before.get(`reviews/${reviewId}.json`)))), "reviewHash"));
  assert.throws(() => mutate("approve", { ...stale, confirmation: "APPLY 1 CHANGES" }), /changed/);
  assert.throws(() => mutate("reject", { ...stale, confirmation: "REJECT 1 REVIEW" }), /changed/);
  assert.throws(() => mutate("draft", { ...stale, draft: displayedDraft }), /changed/);
  assert.throws(() => mutate("draft", { ...stale, reviewHash: undefined, draft: displayedDraft }), /changed/);
  assert.deepEqual(engine.files(), before);
  const inspected = engine.command({ op: "review", reviewId }).result;
  assert.equal(inspected.reviewHash, replacement.reviewHash);
  mutate("approve", { ...stale, reviewHash: inspected.reviewHash, confirmation: "APPLY 1 CHANGES" });
});

test("Wasm grouping corrects unchanged batches and preserves evidence on refusal, publication and backup", async () => {
  const wasm = await wasmReady();
  for (const scenario of ["refuse", "normal", "long"]) {
    const refuse = scenario === "refuse", long = scenario === "long";
    const engine = await createEngine(wasm), vaultId = crypto.randomUUID(); let revision = 0;
    const query = (op, args = {}) => engine.command({ op, ...args }).result;
    const commit = output => { assert.ok(output.writes); engine.command({ op: "commit", id: output.id, revision: ++revision }); return output.result; };
    const mutate = (op, args = {}) => commit(engine.command({ op, id: crypto.randomUUID(), now: "2026-12-10T12:00:00Z", vaultId, ...args }));
    mutate("init");
    const quotes = Array.from({ length: 12 }, (_, index) => `Evidence ${String(index).padStart(2, "0")} 😀 remains scoped.`);
    const original = quotes.map(quote => quote + "\n" + "Context retains the practical qualifications. ".repeat(6)).join("\n\n");
    const source = mutate("intake", { title: "Synthetic grouping", fileName: "grouping.txt", original: toBase64(new TextEncoder().encode(original)) });
    const before = engine.files(), request = { op: "compile", id: crypto.randomUUID(), now: "2026-12-10T12:00:00Z", vaultId, sourceHash: source.id, expectedRevision: revision, inputBudget: 4438, responses: [] };
    let previousInput, corrections = 0, reviewId, stopped = false, topics = false, compactRewrite = false;
    for (let turn = 0; turn <= 128; turn++) {
      let output;
      try { output = engine.command(request); }
      catch (error) { if (!refuse) throw error; assert.ok(/one grouping correction was unsuccessful/.test(error.message)); stopped = true; break; }
      if (!output.request) { assert.ok(!refuse, "Repeated invalid grouping must not create a review"); reviewId = commit(output).id; break; }
      assert.deepEqual(engine.files(), before, "Model requests must not change retained files");
      request.capture = output.capture;
      const { role, system, input } = output.request, context = JSON.parse(input); let reply;
      assert.ok(new TextEncoder().encode(system + input).length <= request.inputBudget);
      if (role === "extract") {
        const found = quotes.filter(quote => context.source.includes(quote)); assert.ok(found.length <= 8);
        reply = { claims: found.map(quote => ({ claim: long ? quote + " A qualified result 😀.".repeat(50) : quote, quote })) };
      } else if (role === "consolidate") {
        if (system.includes("Compare topic labels only")) topics = true;
        assert.ok(Number.isInteger(context.maxGroups) && context.maxGroups >= 1 && context.maxGroups <= 8);
        const correcting = system.includes("previous grouping was rejected");
        if (correcting) { corrections++; assert.equal(input, previousInput, "Grouping correction must use the complete same batch"); }
        else previousInput = input;
        const groups = context.candidates.map(group => ({ title: `Evidence group ${group.claimIds[0]}`, type: "concept", tags: [], claimIds: [...group.claimIds] }));
        if (refuse) groups[0].type = "invalid";
        else if (correcting) {
          while (groups.length > context.maxGroups) {
            const at = groups.findIndex((group, index) => index + 1 < groups.length && group.claimIds.length + groups[index + 1].claimIds.length <= 4);
            assert.ok(at >= 0, "Synthetic related findings must fit the unchanged evidence bound");
            groups[at].claimIds.push(...groups[at + 1].claimIds); groups.splice(at + 1, 1);
          }
        }
        reply = { groups };
      } else if (role === "integrate") reply = { decisions: context.groups.map((_, group) => ({ group, action: "new", pageId: null })) };
      else {
        assert.equal(role, "rewrite");
        if (context.evidence.some(item => !item.claim)) compactRewrite = true;
        reply = { paragraphs: context.evidence.map(item => ({ text: long ? item.quote : item.claim, evidenceIds: [item.id], operation: "append" })), links: [] };
      }
      request.responses.push({ ...output.request, reply: JSON.stringify(reply) });
    }
    assert.ok(corrections > 0);
    if (long) assert.ok(topics && compactRewrite, "Long findings must use bounded comparisons and exact quotes");
    if (refuse) { assert.ok(stopped); assert.deepEqual(engine.files(), before); assert.equal(query("status").pending, 0); continue; }
    assert.ok(reviewId); const review = query("review", { reviewId });
    assert.equal(review.compilation.extracted, 12); assert.equal(review.compilation.selected, 12);
    assert.ok(review.changes.length <= 8); assert.equal(query("library", { kind: "page" }).items.length, 0);
    const draft = mutate("draft", { reviewId, version: review.version, reviewHash: review.reviewHash, draft: review.draft.map(item => ({ ...item, decision: "include" })) });
    mutate("approve", { reviewId, version: draft.version, reviewHash: draft.reviewHash, confirmation: `APPLY ${review.changes.length} CHANGES` });
    const restored = await createEngine(wasm); restored.importArchive(engine.exportArchive());
    const citations = query("library", { kind: "page" }).items.flatMap(page => {
      const originalPage = query("item", { kind: "page", itemId: page.id });
      assert.deepEqual(restored.command({ op: "item", kind: "page", itemId: page.id }).result.citations, originalPage.citations);
      return originalPage.citations;
    });
    assert.deepEqual(citations.map(citation => citation.quote).sort(), [...quotes].sort());
    for (const citation of citations) { assert.equal(citation.sourceHash, source.id); assert.equal(original.slice(citation.start, citation.end), citation.quote); }
    for (const [path, bytes] of before) if (path.startsWith(`sources/${source.id}/`)) assert.equal(restored.files().get(path), bytes);
  }
});

test("Wiki connections emerge from independent cited passages without publishing links", async () => {
  const engine=await createEngine(await wasmReady()),files=new Map();let revision=0;
  const vaultId=crypto.randomUUID();
  const query=(op,args={})=>engine.command({op,...args}).result;
  const mutate=(op,args={})=>{
    const output=engine.command({op,id:crypto.randomUUID(),now:"2026-12-09T12:00:00.000Z",vaultId,...args});
    if(output.writes){for(const write of output.writes){assert.equal(files.get(write.path)??null,write.before);if(write.after===null)files.delete(write.path);else files.set(write.path,write.after);}engine.command({op:"commit",id:output.id,revision:++revision});}
    return output.result;
  };
  mutate("init",{title:"Synthetic connections"});
  for(const [title,body] of [["Forest carbon","Forest carbon storage improves soil resilience 😀."],["Recovering soil","Soil resilience supports carbon storage in forests."],["Beverages","Carbonated drinks appear in storageware catalogs."]]){
    const source=mutate("intake",{title,fileName:"evidence.txt",original:toBase64(new TextEncoder().encode(body))});
    const review=mutate("excerpt",{sourceHash:source.id,title,start:0,end:body.length});
    const draft=mutate("draft",{reviewId:review.id,version:1,reviewHash:review.reviewHash,draft:[{decision:"include",body}]});
    mutate("approve",{reviewId:review.id,version:draft.version,reviewHash:draft.reviewHash,confirmation:"APPLY 1 CHANGES"});
  }
  const before=new Map(files),connections=query("connections");
  assert.equal(connections.edges.length,0);assert.equal(connections.suggestions.length,1);assert.deepEqual(files,before);
  const lead=connections.suggestions[0];assert.equal(lead.a.kind,"page");assert.equal(lead.b.kind,"page");
  assert.ok(lead.a.sourceHash!==lead.b.sourceHash);assert.ok(!lead.reason.includes("carbonated"));
  const shown=query("suggestions",{kind:"page",itemId:lead.a.id});assert.equal(shown.length,1);
  assert.equal(shown[0].a.id,lead.a.id);
  mutate("keep-lead",{a:lead.a,b:lead.b});
  const kept=query("connections");assert.equal(kept.suggestions.length,0);assert.equal(kept.leads.length,1);assert.equal(kept.edges.length,0);
  const preview=await createEngine(await wasmReady());preview.importArchive(engine.exportArchive());
  assert.equal(preview.command({op:"connections"}).result.leads.length,1);
  const page=query("item",{kind:"page",itemId:lead.a.id});
  const edit=mutate("edit-page",{itemId:page.id,revision:page.revision,body:page.body+"\n\n## Evidence"});
  const review=query("review",{reviewId:edit.id});
  const draft=mutate("draft",{reviewId:edit.id,version:review.version,reviewHash:review.reviewHash,draft:review.draft.map(item=>({...item,decision:"include"}))});
  mutate("approve",{reviewId:edit.id,version:draft.version,reviewHash:draft.reviewHash,confirmation:"APPLY 1 CHANGES"});
  assert.ok(query("connections").leads[0].stale);
});

test("Ask resolves short evidence references, bounds correction and preserves legacy proof on save and restore", async () => {
  const engine = await createEngine(await wasmReady()), vaultId = crypto.randomUUID();
  let revision = 0;
  const command = (op, args = {}) => ({ op, vaultId, id: crypto.randomUUID(), now: "2026-12-11T12:00:00.000Z", ...args });
  const mutate = (op, args) => {
    const output = engine.command(command(op, args));
    if (output.writes) engine.command({ op: "commit", id: output.id, revision: ++revision });
    return output.result;
  };
  mutate("init", { title: "Synthetic citation correction" });
  const quote = "Delayed feedback 😀 can destabilise a system.";
  const source = mutate("intake", { title: "Feedback", fileName: "feedback.txt", original: toBase64(new TextEncoder().encode(quote)) });
  const review = mutate("excerpt", { sourceHash: source.id, title: "Feedback", start: 0, end: quote.length });
  const draft = mutate("draft", { reviewId: review.id, version: 1, reviewHash: review.reviewHash, draft: [{ decision: "include", body: quote }] });
  mutate("approve", { reviewId: review.id, version: draft.version, reviewHash: draft.reviewHash, confirmation: "APPLY 1 CHANGES" });
  const page = engine.command({ op: "library", kind: "page" }).result.items[0];
  const detail = engine.command({ op: "item", kind: "page", itemId: page.id }).result;
  const reply = (claim = quote, citation = {}) => JSON.stringify({ text: quote, citations: [{ pageId: page.id, pageHash: detail.revision, claim, quote, ...citation }] });
  const request = command("ask", { question: "How does feedback affect stability?", inputBudget: 4438, expectedRevision: revision });
  const initial = engine.command(request), before = engine.files();
  const evidence = JSON.parse(initial.request.input).evidence;
  assert.deepEqual(evidence, [{ id: "E1", title: "Feedback", text: quote, legacyArchiveOnly: false }]);
  assert.ok(!initial.request.input.includes(detail.revision) && !initial.request.input.includes(page.id), "The model must not copy page metadata");
  const prose = "Feedback can have destabilising effects 😀.";
  const selected = JSON.stringify({ paragraphs: [{ text: prose, evidenceIds: ["E1"] }] });
  const direct = engine.command({ ...request, capture: initial.capture, response: selected });
  assert.ok(!direct.request, "A referenced paragraph needs no citation-copy correction");
  assert.equal(direct.result.text, prose); assert.equal(direct.result.citations[0].claim, prose);
  assert.equal(direct.result.citations[0].pageId, page.id); assert.equal(direct.result.citations[0].pageHash, detail.revision);
  assert.equal(direct.result.citations[0].sourceCitations[0].quote, quote);
  const unknown = { ...request, capture: initial.capture, response: JSON.stringify({ paragraphs: [{ text: prose, evidenceIds: ["E99"] }] }) };
  const unknownCorrection = engine.command(unknown);
  assert.equal(unknownCorrection.answerCorrection, true); assert.equal(unknownCorrection.request.input, initial.request.input);
  assert.throws(() => engine.command({ ...unknown, answerCorrection: true }), /correction.*unsuccessful/i);
  assert.throws(() => engine.command({ ...unknown, op: "save-answer" }), /evidence reference absent/i);
  assert.throws(() => engine.command({ ...unknown, op: "save-brief", title: "Unknown evidence" }), /evidence reference absent/i);
  assert.throws(() => engine.command({ ...unknown, capture: "a".repeat(64), response: selected }), /changed/i);
  assert.throws(() => engine.command({ ...request, vaultId: crypto.randomUUID(), response: selected }), /different.*library/i);
  assert.throws(() => engine.command({ ...request, response: JSON.stringify({ paragraphs: [{ text: prose, evidenceIds: ["E1"], quote: "Invented" }] }) }), /paragraph fields/i);
  const invalid = { ...request, capture: initial.capture, response: reply("An absent paraphrase.") };
  const correction = engine.command(invalid);
  assert.equal(correction.answerCorrection, true);
  assert.equal(correction.request.role, "ask");
  assert.equal(correction.request.input, initial.request.input, "Correction must retain the complete same evidence");
  assert.ok(correction.request.system.includes("previous answer was rejected"));
  assert.ok(new TextEncoder().encode(correction.request.system + correction.request.input).length <= request.inputBudget);
  assert.deepEqual(engine.files(), before, "Rejected answers cannot change library files");
  assert.throws(() => engine.command({ ...invalid, answerCorrection: true }), /correction.*unsuccessful/i);
  assert.throws(() => engine.command({ ...invalid, response: "{}" }), /text.*missing/i);
  // These were immediate refusals. They remain invalid answers, but may use the
  // same single regeneration allowance as an absent answer claim.
  for (const citation of [{ quote: "Invented quote" }, { quote: "feedback" }, { pageHash: "a".repeat(64) }, { pageId: crypto.randomUUID() }]) {
    const mismatched = { ...invalid, response: reply(quote, citation) }, retry = engine.command(mismatched);
    assert.equal(retry.answerCorrection, true);
    assert.equal(retry.request.input, initial.request.input);
    assert.equal(retry.request.system, correction.request.system, "Every mismatch shares the same reserved correction prompt");
    assert.equal(retry.result, null, "A mismatched citation cannot become an answer");
    assert.throws(() => engine.command({ ...mismatched, answerCorrection: true }), /correction.*unsuccessful/i);
    assert.throws(() => engine.command({ ...mismatched, op: "save-answer" }), /exact supplied/i);
    assert.throws(() => engine.command({ ...mismatched, op: "save-brief", title: "Invalid brief" }), /exact supplied/i);
    assert.equal(engine.command({ ...mismatched, answerCorrection: true, response: reply() }).result.citations[0].sourceCitations[0].quote, quote);
    assert.deepEqual(engine.files(), before);
  }
  assert.throws(() => engine.command({ ...invalid, response: reply(quote, { unexpected: true }) }), /fields.*invalid/i);
  assert.throws(() => engine.command({ ...invalid, answerCorrection: "true" }), /correction.*flag/i);
  assert.throws(() => engine.command({ ...request, answerCorrection: true }), /correction.*response/i);
  assert.throws(() => engine.command({ ...invalid, capture: "a".repeat(64) }), /changed/i);
  assert.throws(() => engine.command({ ...invalid, op: "save-answer" }), /absent.*findings/i);
  assert.deepEqual(engine.files(), before);
  const corrected = { ...unknown, answerCorrection: true, response: selected };
  const answer = engine.command(corrected).result;
  assert.equal(answer.citations[0].sourceCitations[0].quote, quote);
  const finding = mutate("save-answer", { ...corrected, op: "save-answer", model: "synthetic:local", endpoint: "http://127.0.0.1:11434", modelDigest: "a".repeat(64), context: 8192, taskId: crypto.randomUUID() });
  const digest = async value => [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)))].map(byte => byte.toString(16).padStart(2, "0")).join("");
  assert.equal(finding.requestHash, await digest(correction.request.system + correction.request.input), "Finding must identify the actual corrected prompt");
  const brief = mutate("save-brief", { ...corrected, op: "save-brief", id: crypto.randomUUID(), title: "Feedback brief" });
  assert.equal(engine.command({ op: "review", reviewId: brief.id }).result.kind, "brief");
  const fromFinding = mutate("brief-from-finding", { answerId: finding.id, title: "Restored format brief" });
  assert.equal(engine.command({ op: "review", reviewId: fromFinding.id }).result.kind, "brief", "Canonical finding citations still support the legacy brief reconstruction");
  const briefDraft = mutate("draft", { reviewId: brief.id, version: 1, reviewHash: brief.reviewHash, draft: [{ decision: "include", body: prose }] });
  mutate("approve", { reviewId: brief.id, version: briefDraft.version, reviewHash: briefDraft.reviewHash, confirmation: "APPLY 1 CHANGES" });
  const restored = await createEngine(await wasmReady()); restored.importArchive(engine.exportArchive());
  const saved = restored.command({ op: "item", kind: "answer", itemId: finding.id }).result;
  assert.equal(saved.requestHash, finding.requestHash);
  assert.equal(saved.citations[0].sourceCitations[0].quote, quote);
  assert.equal(saved.citations[0].claim, prose);
  assert.ok(!Object.hasOwn(saved, "answerCorrection"), "Correction is ephemeral; portable finding format stays unchanged");
  assert.ok(!JSON.stringify(saved).includes('"evidenceIds"'), "Ephemeral references must resolve before portable saving");
  const published = restored.command({ op: "library", kind: "page" }).result.items.find(item => item.title === "Feedback brief");
  assert.equal(restored.command({ op: "item", kind: "page", itemId: published.id }).result.citations[0].quote, quote);
});

test("Odin/Wasm intake, compilation, research, citations, drafts, publication, leads, tar and undo", async () => {
const wasm=await wasmReady();
const engine = await createEngine(wasm), files = new Map(); let revision = 0;
const command = (op, args = {}) => ({ op, id: crypto.randomUUID(), now: "2026-12-04T12:00:00.000Z", vaultId, ...args });
function mutate(op, args) {
  const input = command(op, args), output = engine.command(input);
  if (output.writes) {
    assert.equal(output.baseRevision, revision);
    for (const write of output.writes) { assert.equal(files.get(write.path) ?? null, write.before); if (write.after === null) files.delete(write.path); else files.set(write.path, write.after); }
    engine.command({ op: "commit", id: output.id, revision: ++revision });
  }
  return output.result;
}
const query = (op, args = {}) => engine.command({ op, ...args }).result;
const vaultId = crypto.randomUUID();
mutate("init", { vaultId, title: "Synthetic browser library" });
assert.equal(query("status").total, 0);
const original = "\ufeffResearch 😀 matters.\r\n\r\nEvidence connects research to useful knowledge.\r\n";
const source = mutate("intake", { title: "Evidence and research", fileName: "research.md", original: toBase64(new TextEncoder().encode(original)) });
assert.equal(query("item", { kind: "source", itemId: source.id }).body, "Research 😀 matters.\n\nEvidence connects research to useful knowledge.");
const beforeDuplicate = new Map(files), duplicateRevision = revision;
mutate("intake", { title: source.title, fileName: "research.md", original: toBase64(new TextEncoder().encode(original)) });
assert.deepEqual(files, beforeDuplicate); assert.equal(revision, duplicateRevision);
assert.throws(() => query("excerpt", command("excerpt", { sourceHash: source.id, title: "Bad surrogate", start: 10, end: 11 })), /passage|citation|Unicode/i);
const quote = "Research 😀 matters.";
const review = mutate("excerpt", { sourceHash: source.id, title: "Research knowledge", start: 0, end: quote.length });
let saved = query("review", { reviewId: review.id });
assert.throws(() => mutate("approve", { reviewId: review.id, version: 1, reviewHash: review.reviewHash, confirmation: "APPLY 1 CHANGES" }), /choices|publishing/);
saved = mutate("draft", { reviewId: review.id, version: saved.version, reviewHash: saved.reviewHash, draft: [{ decision: "include", body: quote }] });
assert.throws(() => mutate("draft", { reviewId: review.id, version: 1, reviewHash: review.reviewHash, draft: [{ decision: "include", body: quote }] }), /changed/);
assert.throws(() => mutate("approve", { reviewId: review.id, version: saved.version, reviewHash: saved.reviewHash, confirmation: "APPLY 2 CHANGES" }), /exact/);
const publication = mutate("approve", { reviewId: review.id, version: saved.version, reviewHash: saved.reviewHash, confirmation: "APPLY 1 CHANGES" });
assert.equal(query("status").pending, 0);
const wiki = query("library", { kind: "page" }).items[0]; assert.equal(wiki.title, "Research knowledge");
const markdown = new TextDecoder().decode(engine.exportArchive(true));
assert.ok(markdown.includes(`Wiki/Research-knowledge-${wiki.id}.md`) && markdown.includes(quote));
assert.ok(!markdown.includes("vault.json") && !markdown.includes("reviews/") && !markdown.includes("sources/"));
const page = query("item", { kind: "page", itemId: wiki.id }); assert.equal(page.citations[0].quote, quote);
const other = mutate("intake", { title: "Research evidence", fileName: "other.txt", original: toBase64(new TextEncoder().encode("Research connects evidence and knowledge. Useful research matters.")) });
const compile = command("compile", { sourceHash: other.id, expectedRevision: revision, inputBudget: 24000, responses: [] });
const roles = [];
for (let turn = 0; turn < 8; turn++) {
  const output = engine.command(compile);
  if (!output.request) {
    assert.ok(output.writes, "Compilation should create a pending review");
    for (const write of output.writes) { assert.equal(files.get(write.path) ?? null, write.before); files.set(write.path, write.after); }
    engine.command({ op: "commit", id: output.id, revision: ++revision });
    assert.equal(query("review", { reviewId: output.result.id }).status, "pending"); break;
  }
  compile.capture = output.capture; const { role } = output.request; roles.push(role);
  const input = JSON.parse(output.request.input);
  const reply = role === "extract" ? { claims: [{ claim: "Research connects knowledge.", quote: "Research connects evidence and knowledge." }] } : role === "consolidate" ? { groups: [{ title: "Connected research", type: "concept", tags: [], claimIds: [0] }] } : role === "integrate" ? { decisions: [{ group: 0, action: "new", pageId: null }] } : { paragraphs: [{ text: "Research connects knowledge.", evidenceIds: [0], operation: "append" }], links: [] };
  assert.ok(input && typeof input === "object");
  compile.responses.push({ ...output.request, reply: JSON.stringify(reply) });
}
assert.deepEqual(roles, ["extract", "consolidate", "integrate", "rewrite"]);
const reusedCompilation = query("compile", { ...compile, capture: undefined, expectedRevision: revision }); assert.equal(reusedCompilation.reused, true);
const suggestions = query("suggestions", { kind: "source", itemId: source.id }); assert.ok(suggestions.length > 0);
const chosen = suggestions[0]; const lead = mutate("keep-lead", { a: chosen.a, b: chosen.b });
assert.equal(query("connections").leads.length, 1); assert.equal(query("connections").leads[0].status, "tentative");
const leadRevision = revision; mutate("keep-lead", { a: chosen.a, b: chosen.b }); assert.equal(revision, leadRevision);
const changeNote = (expectedNote, note) => mutate("edit-lead-note", { leadId: lead.id, expectedNote, note });
const fullNote = "😀".repeat(2000);
assert.equal(changeNote("", fullNote).note, fullNote);
assert.throws(() => changeNote(fullNote, fullNote + "!"), /8000/);
assert.throws(() => changeNote("", "Stale edit"), /changed/);
assert.throws(() => mutate("keep-lead", { a: chosen.b, b: chosen.a, note: "Different" }), /already saved/);
assert.throws(() => mutate("edit-lead-note", { leadId: crypto.randomUUID(), expectedNote: "", note: "Missing" }), /no longer saved/);
const savedNote = "Two sources.\nOne question.";
assert.deepEqual(changeNote(fullNote, savedNote), { ...lead, note: savedNote });
assert.equal(query("connections").leads.length, 1);
assert.ok(query("connections").nodes.some(node => node.id === wiki.id));
const question = "What does research say about knowledge?";
const askCommand = command("ask", { question, inputBudget: 24000, expectedRevision: revision });
const prepared = engine.command(askCommand); assert.equal(prepared.request.role, "ask");
const response = JSON.stringify({ text: quote, citations: [{ pageId: wiki.id, pageHash: page.revision, claim: quote, quote }] });
const answerCommand = { ...askCommand, capture: prepared.capture, response };
const answer = engine.command(answerCommand).result; assert.equal(answer.citations[0].sourceCitations[0].sourceHash, source.id);
const profile = { model: "synthetic:local", endpoint: "http://127.0.0.1:11434", modelDigest: "a".repeat(64), context: 32768, taskId: crypto.randomUUID() };
const finding = mutate("save-answer", { ...answerCommand, ...profile, op: "save-answer", id: crypto.randomUUID() });
assert.equal(query("library", { kind: "answer" }).items.length, 1);
assert.equal(query("item", { kind: "answer", itemId: finding.id }).text, quote);
const savedBrief = mutate("brief-from-finding", { answerId: finding.id, title: "Saved research brief" });
assert.equal(query("review", { reviewId: savedBrief.id }).kind, "brief");
const brief = mutate("save-brief", { ...answerCommand, op: "save-brief", id: crypto.randomUUID(), title: "Research findings" });
assert.equal(query("review", { reviewId: brief.id }).kind, "brief");
const badProof = { ...chosen.a, quote: "Invented passage" };
assert.throws(() => mutate("keep-lead", { a: badProof, b: chosen.b }), /passage|changed|evidence/i);
assert.throws(() => mutate("intake", { vaultId: crypto.randomUUID(), title: "Wrong library", fileName: "wrong.txt", original: toBase64(new TextEncoder().encode("Private material for another library")) }), /library changed/);
const backup = engine.exportArchive(); assert.ok(backup.length > 1024);
assert.throws(() => engine.command({ op: "intake", injected: true }), /unsupported|unknown/i);
const incomplete = await createEngine(wasm); assert.throws(() => incomplete.importArchive(backup.slice(0, 800)), /complete|damaged|backup/i);
const restored = await createEngine(wasm); assert.equal(restored.importArchive(backup).id, vaultId); assert.deepEqual(restored.files(), files);
assert.equal(restored.command({ op: "connections" }).result.leads[0].note, savedNote);
const restarted = await createEngine(wasm); restarted.load(files, revision); assert.equal(restarted.command({ op: "status" }).result.total, query("status").total);
const corrupt = new Map(files); const sourcePath = `sources/${source.id}/source.txt`; corrupt.set(sourcePath, toBase64(new TextEncoder().encode("Altered evidence")));
assert.throws(() => restarted.load(corrupt, revision), /integrity/); restarted.load(files, revision);
const corruptHistory = new Map(files); corruptHistory.set(`history/${publication.operationId}.json`, toBase64(new TextEncoder().encode('{"writes":false}')));
assert.throws(() => restarted.load(corruptHistory, revision), /history/);
const edit = mutate("edit-page", { itemId: wiki.id, revision: page.revision, body: quote + "\n\nA personal observation." });
let editReview = query("review", { reviewId: edit.id });
editReview = mutate("draft", { reviewId: edit.id, version: editReview.version, reviewHash: editReview.reviewHash, draft: [{ decision: "include", body: quote + "\n\nA personal observation." }] });
const edited = mutate("approve", { reviewId: edit.id, version: editReview.version, reviewHash: editReview.reviewHash, confirmation: "APPLY 1 CHANGES" });
assert.throws(() => mutate("save-answer", { ...answerCommand, ...profile, op: "save-answer", id: crypto.randomUUID(), taskId: crypto.randomUUID() }), /changed/);
assert.throws(() => mutate("brief-from-finding", { answerId: finding.id, title: "Stale brief" }), /changed/);
const briefReview = query("review", { reviewId: savedBrief.id });
const selectedBrief = mutate("draft", { reviewId: savedBrief.id, version: briefReview.version, reviewHash: briefReview.reviewHash, draft: briefReview.draft.map(item => ({ ...item, decision: "include" })) });
assert.throws(() => mutate("approve", { reviewId: savedBrief.id, version: selectedBrief.version, reviewHash: selectedBrief.reviewHash, confirmation: "APPLY 1 CHANGES" }), /cited page changed/);
assert.throws(() => mutate("undo", { operationId: publication.operationId, confirmation: "UNDO 1 OPERATION" }), /conflict/);
mutate("undo", { operationId: edited.operationId, confirmation: "UNDO 1 OPERATION" }); assert.equal(query("item", { kind: "page", itemId: wiki.id }).body, quote);
assert.throws(() => mutate("undo", { operationId: edited.operationId, confirmation: "UNDO 1 OPERATION" }), /conflict/);
const briefPublication = mutate("approve", { reviewId: savedBrief.id, version: selectedBrief.version, reviewHash: selectedBrief.reviewHash, confirmation: "APPLY 1 CHANGES" });
const briefPage = query("library", { kind: "page" }).items.find(item => item.title === "Saved research brief"); assert.ok(briefPage);
assert.equal(query("item", { kind: "page", itemId: briefPage.id }).citations[0].sourceHash, source.id);
mutate("undo", { operationId: briefPublication.operationId, confirmation: "UNDO 1 OPERATION" });
assert.equal(endpoint("http://127.0.0.1:11434"), "http://127.0.0.1:11434");
assert.equal(endpoint("http://localhost:11434"), "http://127.0.0.1:11434");
for (const invalid of ["https://cloud.example", "http://127.0.0.1:11434/private", "http://user:secret@127.0.0.1:11434"]) assert.throws(() => endpoint(invalid));
const calls = [], mock = async (url, options) => {
  const path = new URL(url).pathname; calls.push({ path, options });
  const value = path === "/api/version" ? { version: "0.12.6" } : path === "/api/tags" ? { models: [{ name: profile.model, digest: profile.modelDigest, size: 1024 }] } : path === "/api/show" ? { capabilities: ["completion"], model_info: { "general.architecture": "test", "test.context_length": 32768 } } : { model: profile.model, done: true, done_reason: "stop", message: { role: "assistant", content: response } };
  return new Response(JSON.stringify(value));
};
await check(profile, undefined, mock); await generate(profile, prepared.request, undefined, mock);
const chat = JSON.parse(calls.find(item => item.path === "/api/chat").options.body); assert.equal(chat.truncate, false); assert.equal(chat.shift, false); assert.equal(chat.stream, false);
assert.equal(chat.format, "json");
for (const { claimIds, maxGroups, allowed } of [
  { claimIds: [[0]], maxGroups: 1, allowed: [0] },
  { claimIds: [[5, 9], [12, 5], [17, 31]], maxGroups: 2, allowed: [5, 9, 12, 17, 31] },
]) {
  const input = JSON.stringify({ candidates: claimIds.map(ids => ({ claimIds: ids })), maxGroups });
  for (const system of ["Group the findings.", "The previous grouping was rejected."]) {
    await generate(profile, { role: "consolidate", system, input }, undefined, mock);
    const request = JSON.parse(calls.at(-1).options.body);
    assert.equal(request.messages[1].content, input);
    const { format } = request, groups = format.properties.groups;
    assert.deepEqual(format.required, ["groups"]);
    assert.equal(groups.minItems, 1); assert.equal(groups.maxItems, maxGroups);
    assert.ok(groups.items.required.includes("claimIds"));
    const refs = groups.items.properties.claimIds;
    assert.equal(refs.minItems, 1); assert.equal(refs.maxItems, Math.min(4, allowed.length));
    assert.deepEqual(refs.items, { type: "integer", enum: allowed });
  }
}
const oldServer = async () => new Response('{"version":"0.12.5"}'); await assert.rejects(check(profile, undefined, oldServer), /0.12.6/);
const changed = async (url, options) => new URL(url).pathname === "/api/tags" ? new Response(JSON.stringify({ models: [{ name: profile.model, digest: "b".repeat(64), size: 1 }] })) : mock(url, options);
await assert.rejects(generate(profile, prepared.request, undefined, changed), /changed/);
const beforeGuard = calls.length;
await assert.rejects(generate(profile, prepared.request, undefined, mock, async () => { throw Error("Library replaced"); }), /Library replaced/);
assert.deepEqual(calls.slice(beforeGuard).map(call => call.path), ["/api/version", "/api/tags", "/api/show"]);

});

const captionsFixture = "\ufeffWEBVTT\r\nLanguage: en\r\n\r\none\r\n00:00:01.125 --> 00:00:04.500\r\n<v Anna>Alpha <00:00:02.375>😀.</v>\r\n\r\ntwo\r\n00:00:02.500 --> 00:00:05.000\r\nAlpha 😀.\r\n";
test("Wasm caption originals, precise cue citations, separate attributions and tar readback", async () => {
  const engine = await createEngine(await wasmReady()), files = new Map(), vaultId = crypto.randomUUID(); let revision=0;
  const mutate=(op,args={})=>{
    const output=engine.command({op,id:crypto.randomUUID(),now:"2026-12-05T12:00:00.000Z",vaultId,...args});
    if(output.writes){for(const write of output.writes){assert.equal(files.get(write.path)??null,write.before);files.set(write.path,write.after);}engine.command({op:"commit",id:output.id,revision:++revision});}
    return output.result;
  };
  mutate("init",{title:"Captions"});
  const input={title:"Timed evidence",fileName:"talk.vtt",original:toBase64(new TextEncoder().encode(captionsFixture)),sourceUrl:"https://youtu.be/dQw4w9WgXcQ"};
  const preview=engine.command({op:"inspect-intake",...input}).result;
  assert.equal(preview.body,"Alpha 😀.\n\nAlpha 😀.");assert.equal(preview.cueCount,2);assert.equal(files.size,2);
  const saved=mutate("intake",input), before=new Map(files), savedRevision=revision;
  mutate("intake",input);assert.deepEqual(files,before);assert.equal(revision,savedRevision);
  const item=()=>engine.command({op:"item",kind:"source",itemId:saved.id}).result;
  let transcript=item().transcripts[0];
  const query={op:"transcript",sourceHash:saved.id,transcriptId:transcript.id,start:0,end:20,vaultId};
  let timing=engine.command(query).result;
  assert.equal(timing.total,2);assert.equal(timing.cues[0].startMs,1125);assert.equal(timing.cues[0].endMs,4500);
  assert.equal(timing.cues[0].startLabel,"00:00:01.125");assert.deepEqual(timing.cues[0].speakers,["Anna"]);
  assert.deepEqual(timing.cues[0].marks,[{timeMs:2375,offset:6,label:"00:00:02.375"}]);
  assert.equal(timing.cues[0].seekUrl,"https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=1");
  const precise=engine.command({...query,start:8,end:9}).result.cues[0];assert.equal(precise.seekMs,2375);assert.equal(precise.seekLabel,"00:00:02.375");assert.ok(precise.seekUrl.endsWith("&t=2"));
  assert.throws(()=>engine.command({...query,start:7,end:8}),/passage/);
  assert.throws(()=>engine.command({...query,vaultId:crypto.randomUUID()}),/library changed/);
  const review=mutate("excerpt",{sourceHash:saved.id,title:"Timed knowledge",start:0,end:20});
  const draft=mutate("draft",{reviewId:review.id,version:1,reviewHash:review.reviewHash,draft:[{decision:"include",body:preview.body}]});
  mutate("approve",{reviewId:review.id,version:draft.version,reviewHash:draft.reviewHash,confirmation:"APPLY 1 CHANGES"});
  const page=engine.command({op:"library",kind:"page"}).result.items[0];
  assert.equal(engine.command({op:"item",kind:"page",itemId:page.id}).result.citations[0].quote,preview.body);
  mutate("intake",{...input,language:"fr"});assert.equal(item().transcripts.length,2);
  const rawPath=[...files.keys()].find(name=>name.startsWith(`sources/${saved.id}/originals/`));
  assert.deepEqual(fromBase64(files.get(rawPath)),new TextEncoder().encode(captionsFixture));
  const restored=await createEngine(await wasmReady());restored.importArchive(engine.exportArchive());
  assert.deepEqual(restored.files(),files);assert.deepEqual(restored.command(query).result,timing);
  const corrupt=new Map(files), metadataPath=`sources/${saved.id}/meta.json`, metadata=JSON.parse(new TextDecoder().decode(fromBase64(corrupt.get(metadataPath))));
  metadata.transcripts[0].formatVersion=99;corrupt.set(metadataPath,toBase64(new TextEncoder().encode(JSON.stringify(metadata))));
  assert.throws(()=>restored.load(corrupt,revision),/transcript extraction version/);
  const beforeFailure=new Map(files);
  assert.throws(()=>mutate("intake",{...input,original:toBase64(new TextEncoder().encode("WEBVTT\n\n00:bad --> 00:02.000\nBad"))}),/Caption line/);
  assert.deepEqual(files,beforeFailure);
  mutate("intake",{title:"Long Markdown extension",fileName:"notes.markdown",original:toBase64(new TextEncoder().encode("# Notes\n\nEvidence."))});
  const srt=mutate("intake",{title:"SRT",fileName:"clip.srt",original:toBase64(new TextEncoder().encode("1\n00:01:02,123 --> 00:01:03,456\nOther evidence."))});
  transcript=engine.command({op:"item",kind:"source",itemId:srt.id}).result.transcripts[0];
  timing=engine.command({op:"transcript",sourceHash:srt.id,transcriptId:transcript.id}).result;
  assert.equal(timing.cues[0].startMs,62123);assert.equal(timing.cues[0].startLabel,"00:01:02,123");
});

function fixture() {
  const sent = [], timers = new Set(); let paused, failed;
  const client = createRequests({ postMessage: value => sent.push(value) }, {
    onUncertain: entries => { paused = entries; }, onFailure: value => { failed = value; },
    schedule: callback => { timers.add(callback); return callback; }, unschedule: callback => timers.delete(callback),
  });
  return { client, sent, timers, paused: (index = 0) => paused[index], failed: () => failed };
}
test("outcome timeout rejects the original uncertain save and every pending read", async () => {
  const f = fixture(), save = f.client.send({ op: "excerpt", id: "original-save" });
  const saveRejected = assert.rejects(save, /stopped responding/);
  f.client.receive({ requestId: f.sent[0].requestId, code: "UNCERTAIN", error: "Cannot check", operationId: "original-save" });
  assert.equal(f.paused().command.id, "original-save"); assert.equal(f.timers.size, 0);
  const lookup = f.client.send({ op: "outcome", operationId: "original-save" });
  const lookupRejected = assert.rejects(lookup, /stopped responding/);
  const read = f.client.send({ op: "library" }), readRejected = assert.rejects(read, /stopped responding/);
  [...f.timers][0]();
  await Promise.all([saveRejected, lookupRejected, readRejected]);
  assert.ok(f.failed()); assert.equal(f.timers.size, 0);
  const before = f.sent.length; await assert.rejects(f.client.send({ op: "excerpt", id: "new-save" }), /stopped responding/); assert.equal(f.sent.length, before);
});
test("saved receipt resumes the original continuation exactly once", async () => {
  const f = fixture(), command = { op: "excerpt", id: "stable", now: "fixed" }; let completions = 0;
  const save = f.client.send(command).then(result => { completions++; return result; });
  f.client.receive({ requestId: f.sent[0].requestId, code: "UNCERTAIN", error: "Cannot check", operationId: "stable" });
  assert.equal(completions, 0); assert.equal(f.paused().command, command);
  const original = f.paused();
  original.request.resolve({ id: "saved-review" });
  original.request.resolve({ id: "duplicate" });
  assert.deepEqual(await save, { id: "saved-review" }); assert.equal(completions, 1); assert.equal(f.sent.length, 1);
  f.client.terminal(Error("Later failure")); assert.equal(completions, 1);
});
test("uncertain operations recover in order, including duplicate waiters and late replies", async () => {
  const f = fixture(), completed = [];
  const saves = ["one", "two", "one"].map(id => f.client.send({ op: "draft", id }).then(value => {
    completed.push(id); return value;
  }));
  for (const { requestId, command } of f.sent)
    f.client.receive({ requestId, code: "UNCERTAIN", operationId: command.id });
  const first = f.paused();
  assert.equal(first.operationId, "one");
  await assert.rejects(f.client.send({ op: "draft", id: "three" }), /previous save/);
  first.request.resolve("first receipt");
  const second = f.paused();
  assert.equal(second.operationId, "two");
  first.request.resolve("late");
  await assert.rejects(f.client.send({ op: "restore" }), /previous save/);
  await assert.rejects(f.client.send({ op: "compile" }), /previous save/);
  assert.deepEqual(completed, ["one", "one"]);
  const lookup = f.client.send({ op: "outcome", operationId: "two" });
  f.client.receive({ requestId: f.sent[3].requestId, result: { saved: true, result: "second receipt" } });
  second.request.resolve((await lookup).result);
  assert.deepEqual(await Promise.all(saves), ["first receipt", "second receipt", "first receipt"]);
  const next = f.client.send({ op: "draft", id: "three" });
  f.client.receive({ requestId: f.sent[4].requestId, result: "new" });
  assert.equal(await next, "new"); assert.equal(f.timers.size, 0);
});
test("missing receipt allows independent recovery and explicit read-only exit", async () => {
  const f = fixture();
  const first = f.client.send({ op: "intake", id: "one", title: "Keep me" });
  const second = f.client.send({ op: "draft", id: "two" });
  const duplicate = f.client.send({ op: "intake", id: "one", title: "Keep me" });
  for (const { requestId, command } of f.sent)
    f.client.receive({ requestId, code: "UNCERTAIN", operationId: command.id });
  const missing = f.paused(), other = f.paused(1);
  const lookup = f.client.send({ op: "outcome", operationId: missing.operationId });
  f.client.receive({ requestId: f.sent[3].requestId, error: "No receipt is available" });
  await assert.rejects(lookup, /No receipt/);
  other.request.resolve("confirmed");
  assert.equal(await second, "confirmed"); assert.equal(f.paused().command.title, "Keep me");
  await assert.rejects(f.client.send({ op: "draft", id: "fresh" }), /previous save/);
  const stopped = [first, duplicate].map(promise => assert.rejects(promise, /outcome unknown/));
  missing.request.stop(); missing.request.resolve("late"); await Promise.all(stopped);
  assert.ok(f.client.readOnly);
  for (const command of [{ op: "draft", id: "fresh" }, { op: "restore" }, { op: "compile" }, { op: "brief" }])
    await assert.rejects(f.client.send(command), /reload/);
  const read = f.client.send({ op: "library" });
  assert.equal(f.sent.length, 5);
  f.client.receive({ requestId: f.sent[4].requestId, result: "available" });
  assert.equal(await read, "available");
});
test("terminal failure rejects every queued recovery", async () => {
  const f = fixture();
  const rejected = ["one", "two"].map(id => assert.rejects(f.client.send({ op: "draft", id }), /offline/));
  for (const { requestId, command } of f.sent)
    f.client.receive({ requestId, code: "UNCERTAIN", operationId: command.id });
  f.client.terminal(Error("offline")); f.paused().request.resolve("late");
  await Promise.all(rejected); assert.equal(f.timers.size, 0);
});
test("progress and late replies cannot settle a different request", async () => {
  const f = fixture(), stages = [], first = f.client.send({ op: "ask" }, value => stages.push(value.stage));
  f.client.receive({ requestId: f.sent[0].requestId, progress: { stage: "ask" } });
  f.client.receive({ requestId: f.sent[0].requestId, result: "first" }); assert.equal(await first, "first");
  const second = f.client.send({ op: "library" });
  f.client.receive({ requestId: f.sent[0].requestId, result: "late" });
  f.client.receive({ requestId: f.sent[1].requestId, result: "second" });
  assert.equal(await second, "second"); assert.deepEqual(stages, ["ask"]); assert.equal(f.timers.size, 0);
});

test("embedding batches verify the digest, input order, size and finite vector values", async () => {
  const profile = { endpoint: "http://127.0.0.1:11434", model: "local:embed", modelDigest: "a".repeat(64), dimensions: 2 };
  const texts = ["One", "Two", "Three", "Four", "Five 😀"];
  let digest = profile.modelDigest, invalid, swap = false;
  const sent = [];
  const fetcher = async (url, options) => {
    if (url.endsWith("/api/tags")) return Response.json({ models: [{ name: profile.model, size: 1, digest }] });
    assert.ok(url.endsWith("/api/embed"));
    const { input, truncate } = JSON.parse(options.body);
    assert.equal(truncate, false);
    assert.ok(input.length <= 4);
    sent.push(...input);
    if (swap) digest = "b".repeat(64);
    return Response.json({ model: profile.model, embeddings: input.map(t => invalid ?? [1, texts.indexOf(t)]) });
  };
  const run = () => embedPage(profile, texts, new AbortController().signal, () => {}, fetcher);
  const { vectors, chunks } = await run();
  assert.deepEqual(sent, texts); assert.equal(chunks, 5);
  assert.equal(new DataView(vectors.buffer).getFloat32(36, true), 4);
  for (invalid of [[0,0], [1], [null,1], [1,1e100]]) await assert.rejects(run(), /invalid embedding/);
  invalid = undefined; swap = true;
  await assert.rejects(run(), /changed/);
});

// OPFS sync handles are worker-only. Keep every store in its own worker
// so concurrent checks exercise the same exclusive handles as separate tabs.
async function openStore(name = DB_NAME) {
  const base = new URL("../", import.meta.url).href;
  const source = `
    import { openStore } from "${base}storage.js";
    import { createEngine, toBase64 } from "${base}engine.js";
    import { sqlite, exportDatabase } from "${base}database.js";
    globalThis.window = globalThis;
    const name = ${JSON.stringify(name)};
    const store = openStore(name);
    let wasm;
    async function changeFixture(method) {
      if (!/^rebraid-(settings|reopen)-[0-9a-f-]{36}$/.test(name)) throw Error("Unsafe fixture");
      const sql = await sqlite(), pool = await sql.installOpfsSAHPoolVfs({ name, directory: name });
      await pool.unpauseVfs();
      try {
        if (method === "shrinkPool") {
          await pool.reduceCapacity(2);
          return pool.getCapacity();
        }
        const db = new pool.OpfsSAHPoolDb("/rebraid.sqlite3", "w");
        try {
          if (method === "changePage") db.exec("UPDATE pages SET markdown=markdown||'Changed.'||char(10)");
          else db.exec("INSERT INTO files SELECT 'notes/'||id||'.md',CAST(markdown AS BLOB) FROM pages; DELETE FROM pages;");
          return sql.capi.sqlite3_js_db_export(db.pointer);
        } finally { db.close(); }
      } finally { pool.pauseVfs(); }
    }
    self.onmessage = async ({ data: { method, args }, ports: [port] }) => {
      try {
        const db = await store;
        if (["shrinkPool", "changePage", "misplacePage"].includes(method))
          return port.postMessage({ result: await changeFixture(method) });
        if (method === "snapshot" || method === "backup") {
          wasm ??= await import("${base}odin.js").then(() => fetch("${base}rebraid.wasm")).then(r => r.arrayBuffer());
          const snapshot = await db.snapshot(await createEngine(wasm));
          if (method === "backup") return port.postMessage({ result: await exportDatabase(snapshot) });
          const files = new Map(Array.from(snapshot.files, ([path, bytes]) => [path, toBase64(bytes)]));
          return port.postMessage({ result: { files, revision: snapshot.revision } });
        }
        if (method === "commit" && args[2] === "deadline") {
          let checks = 0;
          args[2] = () => { if (++checks === 2) throw Error("Synthetic deadline"); };
        }
        port.postMessage({ result: await db[method](...args) });
      } catch (error) { port.postMessage({ error: error.message }); }
    };`;
  const blob = URL.createObjectURL(new Blob([source], { type: "text/javascript" }));
  const worker = new Worker(blob, { type: "module" });
  const store = { close() { worker.terminate(); URL.revokeObjectURL(blob); } };
  for (const method of ["settings","receipt","snapshot","commit","indexStatus","saveVectors","replace",
      "backup","shrinkPool","changePage","misplacePage"]) {
    store[method] = (...args) => new Promise((resolve, reject) => {
      const { port1, port2 } = new MessageChannel();
      const timer = setTimeout(() => { port1.close(); reject(Error("Storage worker timed out")); }, 30000);
      port1.onmessage = ({ data }) => {
        clearTimeout(timer); port1.close();
        if (data.error) reject(Error(data.error)); else resolve(data.result);
      };
      worker.postMessage({ method, args }, [port2]);
    });
  }
  return store;
}
async function removeFixture(name) {
  assert.ok(/^rebraid-(settings|reopen|synthetic|restore|ask-synthetic)-[0-9a-f-]{36}$/.test(name));
  const root = await navigator.storage.getDirectory();
  try { await root.removeEntry(name, { recursive: true }); }
  catch (error) { if (error.name !== "NotFoundError") throw error; }
}

test("SQLite recovers a one-handle pool and retains private settings across worker restarts", async () => {
  const name = "rebraid-settings-" + crypto.randomUUID();
  try {
    const store = await openStore(name);
    try {
      await store.settings("saved");
      assert.equal(await store.shrinkPool(), 1);
    } finally { store.close(); }
    const reopened = await openStore(name);
    try {
      assert.equal(await reopened.settings(), "saved");
      await reopened.settings("journal works");
    } finally { reopened.close(); }
    const again = await openStore(name);
    try { assert.equal(await again.settings(), "journal works"); } finally { again.close(); }
  } finally { await removeFixture(name); }
});

test("fresh SQLite preserves original bytes, survives reopen and invalidates obsolete embeddings", async () => {
  const name = "rebraid-reopen-" + crypto.randomUUID();
  const plans = [];
  const wasm = await wasmReady(), engine = await createEngine(wasm), vaultId = crypto.randomUUID();
  const command = (op, fields) => ({ op, id: crypto.randomUUID(), vaultId, now: "2026-12-20T12:00:00Z", ...fields });
  function mutate(op, fields) {
    const plan = engine.command(command(op, fields));
    plans.push(plan);
    engine.command({ op: "commit", id: plan.id, revision: plan.baseRevision + 1 });
    return plan.result;
  }
  mutate("init");
  const quote = "Exact evidence 😀.";
  const source = mutate("intake", { fileName: "sample.txt", title: "Source", original: toBase64(new TextEncoder().encode(quote)) });
  const review = mutate("excerpt", { title: "Example", sourceHash: source.id, start: 0, end: quote.length });
  const draft = mutate("draft", { reviewId: review.id, version: 1, reviewHash: review.reviewHash, draft: [{ decision: "include", body: quote }] });
  const publication = mutate("approve", { reviewId: review.id, version: draft.version, reviewHash: draft.reviewHash, confirmation: "APPLY 1 CHANGES" });
  const files = engine.files(), revision = engine.command({ op: "status" }).result.revision;
  let store = await openStore(name);
  try {
    assert.deepEqual(await store.snapshot(), { files: new Map(), revision: 0 });
    await store.settings("private");
    for (const plan of plans) await store.commit(plan, "old");
    store.close(); store = await openStore(name);
    assert.deepEqual(await store.snapshot(), { files, revision });
    assert.deepEqual(await store.receipt(plans.at(-1).id), { fingerprint: "old", revision, result: publication });
    assert.equal(await store.settings(), "private");
    const initial = await store.indexStatus(revision), page = initial.pages[0];
    const profile = { endpoint: "http://127.0.0.1:11434", model: "synthetic", modelDigest: "a".repeat(64), dimensions: 2 };
    const row = { ...page, vectors: new Uint8Array(new Float32Array([1,0]).buffer), chunks: 1 };
    const generation = await store.saveVectors(revision, initial.generation, profile, row);
    await assert.rejects(store.saveVectors(revision, initial.generation, profile, row), /changed/);
    store.close(); store = await openStore(name);
    assert.equal((await store.indexStatus(revision)).pages[0].indexed, 1);
    const backup = await store.backup();
    const preview = await createEngine(wasm);
    const inspect = data => inspectDatabase(data, preview, revision + 1);
    assert.ok(isDatabase(backup));
    assert.equal((await inspect(backup)).id, vaultId);
    assert.deepEqual(preview.files(), files);
    const damaged = backup.slice();
    damaged[68] ^= 1; // application_id
    await assert.rejects(inspect(damaged), /SQLite backup/);
    await assert.rejects(inspect(backup.slice(0, -512)), /SQLite backup/);
    assert.deepEqual(await store.snapshot(), { files, revision });
    const undo = engine.command(command("undo", { operationId: publication.operationId, confirmation: "UNDO 1 OPERATION" }));
    await store.commit(undo, "undo");
    assert.equal((await store.indexStatus(revision + 1)).pages.length, 0);
    await assert.rejects(store.saveVectors(revision, generation, profile, row), /changed/);
    await store.replace(files, revision + 1);
    const restored = await store.indexStatus(revision + 2);
    assert.equal(restored.pages[0].indexed, 0);
    assert.equal(restored.profile, null);
    assert.deepEqual((await store.snapshot()).files, files);
    assert.equal(await store.settings(), "private");
    for (const method of ["changePage", "misplacePage"]) {
      const invalid = await store[method]();
      await assert.rejects(inspect(invalid), /SQLite backup/);
      await assert.rejects(store.snapshot(), /SQLite revisions/);
      await assert.rejects(store.backup(), /SQLite revisions/);
    }
    assert.equal((await inspect(backup)).id, vaultId);
    assert.deepEqual(preview.files(), files);
  } finally {
    store.close();
    await removeFixture(name);
  }
});

test("real SQLite commits are atomic, revision-checked and receipt-idempotent", async () => {
  const name = "rebraid-synthetic-"+crypto.randomUUID();
  const first = await openStore(name), second = await openStore(name);
  try {
    const engine = await createEngine(await wasmReady());
    const plan = engine.command({ op: "init", id: crypto.randomUUID(), vaultId: crypto.randomUUID(), now: "2026-12-20T12:00:00Z" });
    const path = "legacy/synthetic";
    plan.writes.push({path,before:null,after:"dGVzdA=="});
    await first.commit(plan,"same");
    assert.equal((await second.commit(plan,"same")).replayed,true);
    await assert.rejects(second.commit({...plan,id:crypto.randomUUID()},"different"),/Another tab/);
    const snapshot = await first.snapshot();
    assert.equal(snapshot.revision,1);assert.equal(snapshot.files.get(path),"dGVzdA==");
    await assert.rejects(second.commit({...plan,id:crypto.randomUUID(),baseRevision:1,writes:[{path,before:"d3Jvbmc=",after:"b3RoZXI="}]},"conflict"),/changed/);
    assert.deepEqual(await first.snapshot(),snapshot);
    await assert.rejects(first.commit({ ...plan, id: "expired", baseRevision: 1,
      writes: [{ path, before: "dGVzdA==", after: "bmV3" }] }, "expired", "deadline"), /deadline/);
    assert.deepEqual(await first.snapshot(), snapshot);
    assert.equal(await second.receipt("expired"), undefined);
    // Descending keys make lexicographic eviction delete the newest receipts.
    for (let revision = 1; revision <= 257; revision++) {
      const id = String(1000 - revision);
      await second.commit({ ...plan, baseRevision: revision, id,
        writes: [{ path, before: "dGVzdA==", after: "dGVzdA==" }] }, id);
    }
    assert.equal(await first.receipt(plan.id), undefined);
    assert.equal(await first.receipt("999"), undefined);
    assert.equal((await first.receipt("998")).revision, 3);
    assert.equal((await first.receipt("744")).revision, 257);
    assert.equal((await first.receipt("743")).revision, 258);
    await first.replace(snapshot.files, 258);
    assert.equal(await second.receipt("743"), undefined);
  } finally {
    first.close();second.close();
    await removeFixture(name);
  }
});

let frame;
const waitFor = async (predicate, step="Expected application state") => {
  const started = performance.now();
  while (!predicate()) {
    if (performance.now()-started>20000) {
      // This controller only runs after refusing an existing library on its synthetic origin.
      const doc=frame?.contentDocument;
      const state={heading:doc?.querySelector("h1")?.textContent,startup:doc?.getElementById("content")?.dataset.startup,hash:frame?.contentWindow.location.hash,save:doc?.querySelector("main [role=status]")?.textContent,dialog:doc?.querySelector("dialog[open] h2")?.textContent,error:doc?.getElementById("dialog-error")?.textContent||doc?.querySelector("main [role=alert]")?.textContent||doc?.getElementById("notice")?.textContent};
      throw Error(`${step} timed out. Synthetic app state: ${JSON.stringify(state)}`);
    }
    await new Promise(resolve=>setTimeout(resolve,50));
  }
};
const app = () => frame.contentDocument;
const canClose = () => frame.contentWindow.dispatchEvent(new frame.contentWindow.Event("beforeunload", { cancelable: true }));
const click = text => {
  const control = [...app().querySelectorAll("button")].find(node=>node.textContent===text&&!node.disabled);
  assert.ok(control,"Missing enabled button: "+text);control.click();
};
const labelledField = label => [...app().querySelectorAll("label")].find(node => node.textContent === label)?.control;
const fill = (label,value) => {
  const control = labelledField(label);
  assert.ok(control,"Missing input: "+label);control.value=value;control.dispatchEvent(new frame.contentWindow.Event("input",{bubbles:true}));
};
const assertFocus = (expected,step) => {
  const actual=app().activeElement,describe=node=>`${node?.tagName??"none"}#${node?.id??""}`;
  assert.ok(actual===expected,`${step}: focus is ${describe(actual)}, expected ${describe(expected)}`);
};
test("rendered intake, review, publication, reload and complete isolated-page graph list", async () => {
  frame=document.createElement("iframe");frame.title="Synthetic Rebraid application";
  document.getElementById("preview").append(frame);frame.src="../";
  await waitFor(()=>app()?.getElementById("content")?.dataset.startup==="ready","Initial library startup");
  assert.equal(app().title, "Rebraid · Your library");
  const brand = app().querySelector(".brand");
  assert.equal(brand.getAttribute("aria-label"), "Rebraid Library");
  const parts = [...brand.querySelectorAll("use")];
  assert.equal(parts.length, 2);
  await waitFor(() => parts.every(part => part.getBBox().width > 0), "Render Rebraid strands and wordmark");
  assert.equal(app().querySelectorAll("nav[aria-label=Main] a").length,2);
  click("Add source");fill("Title","Rendered research");fill("Source text","Research evidence connects useful knowledge.");click("Add to library");
  await waitFor(()=>app().querySelector("h1")?.textContent==="Rendered research"&&!app().querySelector("dialog[open]"),"Source intake");
  click("Use a passage");fill("Page title","Rendered knowledge");click("Create proposal");
  await waitFor(()=>app().querySelector("h1")?.textContent==="Review before publishing","Open new review");
  assert.ok(canClose());
  const win = frame.contentWindow, status = app().getElementById("save-status");
  fill("Include this change","include");
  assert.equal(status.textContent, "Unsaved draft.");
  Object.defineProperty(app(), "hidden", { configurable: true, value: true });
  try { app().dispatchEvent(new win.Event("visibilitychange")); }
  finally { delete app().hidden; }
  assert.equal(app().querySelector("main [role=status]").textContent, "Saving draft…");
  assert.equal(canClose(), false, "Close warns until the worker acknowledges the draft");
  await waitFor(()=>app().querySelector("main [role=status]")?.textContent==="Draft saved","Autosave acknowledgement");
  assert.ok(canClose());
  assert.equal(status.textContent, "Saved in this browser.");
  const original = win.HTMLAnchorElement.prototype.click, createURL = win.URL.createObjectURL;
  const body = labelledField("Page text").value + "\n\nSaved before download.";
  let download, filename;
  try {
    win.URL.createObjectURL = blob => { download = blob; return createURL(blob); };
    win.HTMLAnchorElement.prototype.click = function() { filename = this.download; };
    fill("Page text", body);
    click("Download a backup");
    assert.equal(app().querySelector("main [role=status]").textContent, "Saving draft…");
    await waitFor(() => filename?.endsWith(".sqlite3"), "Download the latest draft");
    const preview = await createEngine(await wasmReady());
    await inspectDatabase(new Uint8Array(await download.arrayBuffer()), preview, 1);
    const reviewId = win.location.hash.split("/")[1];
    assert.equal(preview.command({ op: "review", reviewId }).result.draft[0].body, body);
    assert.ok(canClose());
  } finally { win.HTMLAnchorElement.prototype.click = original; win.URL.createObjectURL = createURL; }
  frame.contentWindow.__draftReload=true;frame.contentWindow.location.reload();
  await waitFor(()=>!frame.contentWindow.__draftReload&&app()?.querySelector("h1")?.textContent==="Review before publishing"&&[...app().querySelectorAll("label")].find(node=>node.textContent==="Include this change")?.control?.value==="include","Reload saved review");
  click("Publish selected");await waitFor(()=>app().querySelector("dialog[open]")&&app().getElementById("dialog-title").textContent==="Publish Wiki changes");
  fill("Type APPLY 1 CHANGES","APPLY 1 CHANGES");click("Confirm");
  await waitFor(()=>app().querySelector("main")?.textContent.includes("You're all caught up."));
  frame.contentWindow.__beforeReload=true;frame.contentWindow.location.reload();
  await waitFor(()=>!frame.contentWindow.__beforeReload&&app()?.getElementById("content")?.dataset.startup==="ready"&&app().querySelector("#library-list")?.textContent.includes("Rendered knowledge"));
  frame.contentWindow.location.hash="#connections";
  await waitFor(()=>app().querySelector("h1")?.textContent==="Connections");
  assert.ok(app().querySelector("details")?.textContent.includes("Rendered knowledge"));
  assert.ok(app().documentElement.scrollWidth<=frame.contentWindow.innerWidth+1,"Horizontal overflow");
});

test("Settings lists pending Wiki pages and requires a separate embedding selection", async () => {
  const win = frame.contentWindow, prototype = win.Worker.prototype, original = prototype.postMessage;
  let selected, complete, discoveries = 0;
  prototype.postMessage = function(message, ...args) {
    const { command, requestId } = message;
    const reply = result => queueMicrotask(() => this.dispatchEvent(new win.MessageEvent("message", { data: { requestId, result } })));
    if (command.op === "models") { discoveries++; return reply([{ name: "test:embedding", digest: "a".repeat(64) }]); }
    if (command.op === "update-embeddings") {
      selected = command.profile;
      complete = () => reply({ total: 1, pending: [], profile: selected, generation: command.generation + 1 });
      return;
    }
    return original.call(this, message, ...args);
  };
  try {
    click("Settings"); await waitFor(() => labelledField("Embedding model"));
    const model = labelledField("Embedding model"), section = model.closest("details");
    section.open = true;
    const update = [...section.querySelectorAll("button")].find(node => node.textContent === "Update embeddings");
    assert.ok(update.disabled && model.disabled);
    assert.ok(section.textContent.includes("Rendered knowledge")); assert.equal(discoveries, 0);
    click("Find embedding models"); await waitFor(() => !model.disabled);
    assert.equal(model.value, ""); assert.ok(update.disabled);
    model.value = "test:embedding"; model.dispatchEvent(new win.Event("change", { bubbles: true }));
    assert.ok(!update.disabled); assert.ok(canClose()); update.click();
    await waitFor(() => complete);
    assert.equal(canClose(), false, "A pending SQLite change alone protects the tab");
    complete();
    await waitFor(() => section.textContent.includes("1 of 1 pages indexed") && !update.disabled);
    assert.ok(canClose());
    assert.equal(selected.modelDigest, "a".repeat(64)); assert.equal(labelledField("Installed model").value, "");
  } finally {
    prototype.postMessage = original;
    app().getElementById("close-dialog").click();
  }
});

test("pasted YouTube URLs are validated together and only selected videos are imported", async () => {
  const win = frame.contentWindow, fetcher = win.fetch, confirm = win.confirm;
  const ids = ["dQw4w9WgXcQ", "D4uBfIe7SzA", "q90cWKfItQU"];
  const links = ids.map(id => "https://youtu.be/" + id);
  const discovered = [], captured = [];
  let sessions = 0;
  const reply = result => new Response(JSON.stringify({ ok: true, result }));
  win.fetch = async (url, options) => {
    const path = new URL(url).pathname;
    if (path === "/api/local/session") {
      sessions++;
      return reply({ token: "a".repeat(64), formatVersion: 1 });
    }
    const { inputUrl } = JSON.parse(options.body);
    const id = new URL(inputUrl).searchParams.get("v");
    if (path === "/api/local/discover") {
      discovered.push(inputUrl);
      if (id === ids[1]) return new Response(JSON.stringify({ ok: false, error: "No captions", code: "VIDEO_FAILED" }), { status: 422 });
      return reply({ metadata: JSON.stringify({ id, title: "Video " + id, requested_subtitles: { en: { ext: "vtt" } } }) });
    }
    if (path === "/api/local/capture") {
      captured.push(id);
      return new Response(JSON.stringify({ ok: false, error: "Synthetic capture failure", code: "VIDEO_FAILED" }), { status: 502 });
    }
    throw Error("Unexpected helper request");
  };
  try {
    click("Add source");
    const section = app().querySelector("dialog details");
    section.open = true;
    const status = app().querySelector("[aria-label='Video import progress'] [role=status]");
    fill("YouTube URLs", links[0] + ", invalid");
    fill("Caption language", "en");
    click("Find transcripts");
    await waitFor(() => status.textContent.includes("URL 2"));
    assert.equal(sessions, 0);
    fill("YouTube URLs", links[0] + ", " + links[1] + "; " + links[2] + "\nhttps://youtube.com/shorts/" + ids[0]);
    click("Find transcripts");
    await waitFor(() => status.textContent.includes("2 ready to import, 1 unavailable"));
    assert.equal(sessions, 1);
    assert.deepEqual(discovered, ids.map(id => "https://www.youtube.com/watch?v=" + id));
    assert.ok(section.textContent.includes("No captions"));
    assert.equal(captured.length, 0);
    const choices = section.querySelectorAll("input[type=checkbox]");
    assert.equal(choices.length, 2);
    choices[0].click();
    click("Import captions from 1 video");
    await waitFor(() => status.textContent.includes("1 failed") && !labelledField("YouTube URLs").disabled);
    assert.deepEqual(captured, [ids[2]]);
    assert.ok(status.textContent.includes("Retrieving captions — Synthetic capture failure"));
    assert.ok(![...app().querySelectorAll("dialog button")].some(node => node.textContent === "Done" && !node.hidden));
    fill("YouTube URLs", links[0]);
    assert.equal(section.querySelectorAll("input[type=checkbox]").length, 0);
    win.confirm = () => true;
    app().getElementById("close-dialog").click();
  } finally { win.fetch = fetcher; win.confirm = confirm; }
});

test("confirmed YouTube imports close cleanly while a separate source draft stays protected", async () => {
  const win = frame.contentWindow, fetcher = win.fetch, confirm = win.confirm;
  const id = "TestVid0001", track = { ext: "vtt", url: "https://captions.example/en" };
  const metadata = JSON.stringify({ id, title: "Saved video captions", requested_subtitles: { en: track }, subtitles: { en: [track] } });
  const original = toBase64(new TextEncoder().encode("WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nSynthetic video evidence.\n"));
  const reply = result => new Response(JSON.stringify({ ok: true, result }));
  const prompts = [], dialog = app().querySelector("dialog"), opener = app().getElementById("add");
  let captures = 0;
  win.confirm = message => { prompts.push(message); return false; };
  win.fetch = async url => {
    switch (new URL(url).pathname) {
      case "/api/local/session": return reply({ token: "a".repeat(64), formatVersion: 1 });
      case "/api/local/discover": return reply({ metadata });
      case "/api/local/capture": captures++; return reply({ metadata, fileName: id + ".en.vtt", original });
      default: throw Error("Unexpected helper request");
    }
  };
  const importCaptions = async draft => {
    opener.focus(); opener.click();
    if (draft) fill("Source text", draft);
    dialog.querySelector("details").open = true;
    fill("YouTube URLs", "https://youtu.be/" + id); fill("Caption language", "en");
    click("Find transcripts");
    const enabled = title => [...dialog.querySelectorAll("button")].find(node => node.textContent === title && !node.disabled && !node.hidden);
    await waitFor(() => enabled("Import captions from 1 video"));
    click("Import captions from 1 video");
    await waitFor(() => enabled("Done"));
    const done = enabled("Done");
    assertFocus(done, "Completed import");
    assert.ok(app().getElementById(done.getAttribute("aria-describedby")).textContent.includes("in your library"));
    assert.equal(win.dispatchEvent(new win.Event("beforeunload", { cancelable: true })), !draft);
  };
  try {
    await importCaptions();
    click("Done");
    assert.ok(!dialog.open); assertFocus(opener, "Finished adding captions");
    assert.ok(app().getElementById("library-list").textContent.includes("Saved video captions"));
    await importCaptions();
    app().getElementById("close-dialog").click();
    assert.ok(!dialog.open);
    await importCaptions();
    dialog.dispatchEvent(new win.Event("cancel", { cancelable: true }));
    assert.ok(!dialog.open); assert.equal(prompts.length, 0);
    await importCaptions("Keep these notes");
    click("Done");
    assert.equal(captures, 1);
    assert.ok(dialog.open && prompts.length === 1 && prompts[0].includes("Saved captions will stay in your library"));
    assert.equal(labelledField("Source text").value, "Keep these notes");
    win.confirm = () => true;
    click("Done");
    assert.ok(!dialog.open);
  } finally { win.fetch = fetcher; win.confirm = confirm; }
});

test("rendered assistant failure persists through toast expiry and navigation, with explicit retry and setup", async () => {
  click("Add source");fill("Title","Preparation feedback");fill("Source text","Synthetic evidence retains useful limits.");click("Add to library");
  await waitFor(()=>app().querySelector("h1")?.textContent==="Preparation feedback"&&!app().querySelector("dialog[open]"));
  const sourceHash=frame.contentWindow.location.hash,prototype=frame.contentWindow.Worker.prototype,original=prototype.postMessage,schedule=frame.contentWindow.setTimeout;
  const toasts=[];let release,calls=0;
  prototype.postMessage=function(message,...args){
    if(message.command?.op==="cancel"&&release){const reply=release;release=null;reply({error:"Cancelled; no new proposal was saved"});return;}
    if(message.command?.op!=="compile")return original.call(this,message,...args);
    calls++;const target=this;release=reply=>target.dispatchEvent(new frame.contentWindow.MessageEvent("message",{data:{requestId:message.requestId,...reply}}));
  };
  frame.contentWindow.setTimeout=function(callback,delay,...args){if(delay===7000){toasts.push(()=>callback(...args));return -toasts.length;}return schedule.call(this,callback,delay,...args);};
  try{
    let prepare=app().querySelector("[data-prepare-wiki]");prepare.focus();prepare.click();
    await waitFor(()=>calls===1&&release,"Start synthetic assistant request");assert.ok(prepare.disabled);assertFocus(app().getElementById("cancel-task"),"Preparation start");
    app().getElementById("dialog").dispatchEvent(new frame.contentWindow.Event("close"));assertFocus(app().getElementById("cancel-task"),"Late dialog close during preparation");
    prepare.click();assert.equal(calls,1,"Disabled Prepare cannot start another model task");
    const activity = app().getElementById("task-activity");
    release({progress:{stage:"extract",request:1,phase:"checking"}});
    assert.ok(app().getElementById("task-status").textContent.includes("Checking the selected model"));
    release({progress:{stage:"extract",request:1,phase:"waiting"}});
    assert.ok(app().getElementById("task-status").textContent.includes("Waiting for Ollama"));
    assert.ok(!activity.hidden && activity.textContent.includes("Waiting"));
    release({progress:{stage:"extract",request:1,phase:"receiving"}});
    assert.ok(activity.textContent.includes("Last data received"));
    assertFocus(app().getElementById("cancel-task"),"Streaming must not move focus");
    release({progress:{stage:"extract",request:2}});assert.ok(app().getElementById("task-status").textContent.includes("Step 2"));
    app().getElementById("ask").click();fill("Your question","Synthetic busy-task question");
    [...app().querySelectorAll("dialog button")].find(node=>node.textContent==="Ask").click();
    await waitFor(()=>!app().querySelector("dialog[open]")&&toasts.length>0,"Unrelated busy-task toast");
    app().getElementById("cancel-task").focus();const reply=release;release=null;reply({error:"Synthetic evidence validation failure"});
    await waitFor(()=>app().getElementById("task").dataset.state==="failed"&&!prepare.disabled,"Persistent preparation failure");
    assert.ok(activity.hidden);
    for(const expire of toasts)expire();
    assert.equal(app().getElementById("task-error").textContent,"Synthetic evidence validation failure");assert.ok(!app().getElementById("task").hidden);
    assert.equal(app().getElementById("task-error").getAttribute("role"),"alert");assertFocus(app().getElementById("dismiss-task"),"Preparation failure");
    app().getElementById("dialog").dispatchEvent(new frame.contentWindow.Event("close"));assertFocus(app().getElementById("dismiss-task"),"Late dialog close after failure");
    assert.ok(app().getElementById(prepare.getAttribute("aria-describedby")).textContent.includes("Synthetic evidence validation failure"));
    frame.contentWindow.location.hash="#connections";await waitFor(()=>app().querySelector("h1")?.textContent==="Connections");
    frame.contentWindow.location.hash=sourceHash;await waitFor(()=>app().querySelector("h1")?.textContent==="Preparation feedback");
    prepare=app().querySelector("[data-prepare-wiki]");assert.ok(app().getElementById(prepare.getAttribute("aria-describedby")).textContent.includes("Synthetic evidence validation failure"));
    const width=frame.style.width;frame.style.width="320px";assert.ok(app().documentElement.scrollWidth<=frame.contentWindow.innerWidth+1,"Task feedback overflows narrow view");frame.style.width=width;
    prepare.click();await waitFor(()=>calls===2&&release);click("Cancel");await waitFor(()=>app().getElementById("task").dataset.state==="stopped"&&!prepare.disabled);
    prepare.click();await waitFor(()=>calls===3&&release);const setupReply=release;release=null;setupReply({error:"Set up your assistant once to continue",code:"SETUP"});
    await waitFor(()=>app().getElementById("task").dataset.state==="setup");assert.ok(!app().querySelector("dialog[open]"),"Background failure must not open a modal");
    click("Set up assistant");await waitFor(()=>app().querySelector("dialog[open]")&&app().getElementById("dialog-title").textContent==="Settings");
    app().getElementById("close-dialog").click();await waitFor(()=>!app().querySelector("dialog[open]"));assert.equal(calls,3,"Opening Settings must not retry generation");
    click("Dismiss");assert.ok(app().getElementById("task").hidden);assert.ok(!prepare.disabled);
    prepare.click();await waitFor(()=>calls===4&&release);
    release({progress:{stage:"consolidate",request:7}});
    const timeoutReply=release;release=null;timeoutReply({error:"Timed out after 300 seconds while waiting for the model's reply.",code:"TIMEOUT"});
    await waitFor(()=>app().getElementById("task").dataset.state==="failed"&&!prepare.disabled);
    assert.ok(app().getElementById("task-error").textContent.includes("Organizing the evidence… Step 7. Timed out after 300 seconds"));
    click("Dismiss");
  }finally{if(release)release({error:"Synthetic fixture stopped"});prototype.postMessage=original;frame.contentWindow.setTimeout=schedule;}
});

test("rendered unread result, reused publication and library replacement remain actionable", async () => {
  const store=await openStore();let source,reviewId,catalogue;
  try{
    const snapshot=await store.snapshot(),engine=await createEngine(await wasmReady());engine.load(snapshot.files,snapshot.revision);
    source=engine.command({op:"library",kind:"source"}).result.items.find(item=>item.title==="Rendered research");assert.ok(source);
    catalogue=engine.command({op:"library"}).result;
    for(const [path,raw]of snapshot.files){if(!path.startsWith("reviews/"))continue;const record=JSON.parse(new TextDecoder().decode(fromBase64(raw)));if(record.status==="applied"&&record.sourceHashes.includes(source.id)){reviewId=record.id;break;}}
    assert.ok(reviewId);
  }finally{store.close();}
  const hash=`#item/source/${source.id}`;frame.contentWindow.location.hash=hash;await waitFor(()=>app().querySelector("h1")?.textContent==="Rendered research");
  const prototype=frame.contentWindow.Worker.prototype,original=prototype.postMessage;let release,calls=0,replaceCatalogue=false;
  const replacementId=crypto.randomUUID();
  prototype.postMessage=function(message,...args){
    const target=this;
    if(message.command?.op==="library"&&replaceCatalogue){queueMicrotask(()=>target.dispatchEvent(new frame.contentWindow.MessageEvent("message",{data:{requestId:message.requestId,result:{...catalogue,id:replacementId}}})));return;}
    if(message.command?.op!=="compile")return original.call(this,message,...args);calls++;release=reply=>target.dispatchEvent(new frame.contentWindow.MessageEvent("message",{data:{requestId:message.requestId,...reply}}));
  };
  try{
    click("Prepare Wiki pages");await waitFor(()=>release);frame.contentWindow.location.hash="#connections";await waitFor(()=>app().querySelector("h1")?.textContent==="Connections");
    const reply=release;release=null;reply({result:{id:reviewId,reused:true}});
    await waitFor(()=>app().getElementById("task").dataset.state==="ready"&&app().querySelector("[data-task-result]"));
    assert.ok(app().getElementById("dismiss-task").hidden,"Unread result cannot be dismissed accidentally");
    frame.contentWindow.location.hash=hash;await waitFor(()=>app().querySelector("h1")?.textContent==="Rendered research");
    const prepare=app().querySelector("[data-prepare-wiki]");assert.ok(prepare.disabled);prepare.click();assert.equal(calls,1);
    click("Open result");await waitFor(()=>app().querySelector("h1")?.textContent==="Review before publishing");
    assert.ok(app().querySelector("main [role=status]").textContent.includes("already been published"));assert.ok(app().getElementById("task").hidden);
    frame.contentWindow.location.hash=hash;await waitFor(()=>app().querySelector("h1")?.textContent==="Rendered research");
    click("Prepare Wiki pages");await waitFor(()=>release);frame.contentWindow.location.hash="#connections";await waitFor(()=>app().querySelector("h1")?.textContent==="Connections");
    const oldReply=release;release=null;oldReply({result:{id:reviewId,reused:true}});await waitFor(()=>app().getElementById("task").dataset.state==="ready");
    app().querySelector("[data-task-result]").focus();replaceCatalogue=true;app().getElementById("search").dispatchEvent(new frame.contentWindow.Event("input",{bubbles:true}));
    await waitFor(()=>app().getElementById("task").hidden&&!app().querySelector("[data-task-result]"),"Previous-library result cleanup");
    assertFocus(app().getElementById("content"),"Focused old-library result removal");
    frame.contentWindow.location.hash=hash;await waitFor(()=>app().querySelector("h1")?.textContent==="Rendered research");
    assert.ok(!app().querySelector("[data-prepare-wiki]").disabled);click("Prepare Wiki pages");await waitFor(()=>calls===3&&release);
    const newReply=release;release=null;newReply({error:"Synthetic new-library failure"});await waitFor(()=>app().getElementById("task").dataset.state==="failed");
    replaceCatalogue=false;app().getElementById("search").dispatchEvent(new frame.contentWindow.Event("input",{bubbles:true}));await waitFor(()=>app().getElementById("task").hidden);
  }finally{if(release)release({error:"Synthetic fixture stopped"});prototype.postMessage=original;}
});

test("rendered route failures remain visible until explicit dismissal", async () => {
  const prototype=frame.contentWindow.Worker.prototype,original=prototype.postMessage,schedule=frame.contentWindow.setTimeout,toasts=[];
  prototype.postMessage=function(message,...args){if(message.command?.op!=="item")return original.call(this,message,...args);const target=this;queueMicrotask(()=>target.dispatchEvent(new frame.contentWindow.MessageEvent("message",{data:{requestId:message.requestId,error:"Synthetic saved-review navigation failure"}})));};
  frame.contentWindow.setTimeout=function(callback,delay,...args){if(delay===7000){toasts.push(()=>callback(...args));return -toasts.length;}return schedule.call(this,callback,delay,...args);};
  try{
    frame.contentWindow.location.hash="#item/source/"+"a".repeat(64);await waitFor(()=>app().getElementById("notice").dataset.error==="true");
    for(const expire of toasts)expire();assert.ok(app().getElementById("notice").textContent.includes("Synthetic saved-review navigation failure"));
    frame.contentWindow.location.hash="#library";await waitFor(()=>app().querySelector("h1")?.textContent==="Separate sources. Connected understanding.");
    assert.ok(app().getElementById("notice").querySelector("[role=alert]"));click("Dismiss error");assert.equal(app().getElementById("notice").textContent,"");
  }finally{prototype.postMessage=original;frame.contentWindow.setTimeout=schedule;}
});

test("rendered autosave compares a conflicting saved draft without losing local text", async () => {
  click("Add source");fill("Title","Conflict evidence");fill("Source text","Independent evidence supports careful review.");click("Add to library");
  await waitFor(()=>app().querySelector("h1")?.textContent==="Conflict evidence"&&!app().querySelector("dialog[open]"));
  click("Use a passage");fill("Page title","Conflict proposal");click("Create proposal");
  await waitFor(()=>app().querySelector("h1")?.textContent==="Review before publishing");
  const reviewId=frame.contentWindow.location.hash.split("/")[1],store=await openStore();
  try {
    const snapshot=await store.snapshot(),engine=await createEngine(await wasmReady());engine.load(snapshot.files,snapshot.revision);
    const review=engine.command({op:"review",reviewId}).result,vaultId=engine.command({op:"status"}).result.id;
    const remote="Independent evidence supports careful review.\n\n## Other editor";
    const command={op:"draft",id:crypto.randomUUID(),now:"2026-12-09T12:00:00.000Z",vaultId,reviewId,version:review.version,reviewHash:review.reviewHash,draft:[{...review.draft[0],decision:"include",body:remote,citations:[]}]};
    const output=engine.command(command);await store.commit(output,"synthetic other editor");
    const local="Independent evidence supports careful review.\n\n## My retained edit";fill("Page text",local);
    await waitFor(()=>app().querySelector("main [role=status]")?.textContent.startsWith("Draft not saved:"));
    assert.equal(canClose(), false);
    assert.ok(app().querySelector("main [role=status]").textContent.startsWith("Draft not saved:"));
    assert.equal([...app().querySelectorAll("label")].find(node=>node.textContent==="Page text").control.value,local);
    click("Compare saved draft");await waitFor(()=>app().getElementById("dialog-title").textContent==="Compare draft versions"&&app().querySelector("dialog[open]"));
    const fields=[...app().querySelectorAll("dialog label")];
    assert.equal(fields.find(node=>node.textContent==="Your unsaved text").control.value,local);
    assert.equal(fields.find(node=>node.textContent==="Saved text").control.value,remote);
    const evidence = app().querySelectorAll("dialog [data-review-evidence]");
    assert.ok(evidence[0].querySelector("blockquote"));
    assert.ok(evidence[1].textContent.includes("All original citations removed"));
    assert.equal(evidence[1].querySelector("blockquote"), null);
    const compare=[...app().querySelectorAll("button")].find(node=>node.textContent==="Compare saved draft");
    app().getElementById("close-dialog").click();assertFocus(compare,"Comparison cancel returns to its opener");
    app().getElementById("dialog").dispatchEvent(new frame.contentWindow.Event("close"));assertFocus(compare,"Late close after comparison cancel");
    click("Compare saved draft");await waitFor(()=>app().querySelector("dialog[open]")&&app().getElementById("dialog-title").textContent==="Compare draft versions");
    click("Replace saved draft with my edits");
    await waitFor(()=>!app().querySelector("dialog[open]")&&app().querySelector("main [role=status]")?.textContent==="Draft saved");
    const saved=await store.snapshot();engine.load(saved.files,saved.revision);
    assert.equal(engine.command({op:"review",reviewId}).result.draft[0].body,local);
    const editor=[...app().querySelectorAll("label")].find(node=>node.textContent==="Page text").control;
    assertFocus(editor,"Conflict replacement returns to the review editor");
    app().getElementById("dialog").dispatchEvent(new frame.contentWindow.Event("close"));assertFocus(editor,"Late close after conflict replacement");
    const current=engine.command({op:"review",reviewId}).result;
    const remoteAgain=remote+"\n\n## Saved again";
    const remapped = { ...current.changes[0].page.citations[0], claim: "Other editor" };
    const change=engine.command({...command,id:crypto.randomUUID(),version:current.version,reviewHash:current.reviewHash,draft:[{...current.draft[0],decision:"include",body:remoteAgain,citations:[remapped]}]});
    await store.commit(change,"synthetic newer edit");
    fill("Page text",local+"\n\n## Local again");
    await waitFor(()=>app().querySelector("main [role=status]")?.textContent.startsWith("Draft not saved:"));
    click("Compare saved draft");await waitFor(()=>app().querySelector("dialog[open]")&&app().getElementById("dialog-title").textContent==="Compare draft versions");
    assert.equal(app().querySelectorAll("dialog [data-review-evidence]")[1].querySelector("p").textContent,remapped.claim);
    click("Use saved draft");await waitFor(()=>!app().querySelector("dialog[open]")&&editor.value===remoteAgain);
    assert.equal(app().querySelector("main [data-review-evidence] p").textContent,remapped.claim);
    assert.equal(app().querySelector("main [data-review-evidence] blockquote").textContent,remapped.quote);
    assertFocus(editor,"Using the saved version returns to the review editor");
    app().getElementById("dialog").dispatchEvent(new frame.contentWindow.Event("close"));assertFocus(editor,"Late close after saved draft adoption");
  } finally{store.close();}
});

test("rendered uncertain autosave resolves its real receipt and restores editor focus", async () => {
  const window=frame.contentWindow,prototype=window.Worker.prototype,original=prototype.postMessage;
  const editor=[...app().querySelectorAll("label")].find(node=>node.textContent==="Page text").control;
  let target,receive,intercepted=false;
  prototype.postMessage=function(message,...rest){
    if(!target&&message.command?.op==="draft"){
      target=this;receive=this.onmessage;
      this.onmessage=event=>{
        if(event.data.requestId===message.requestId&&event.data.result){
          this.onmessage=receive;intercepted=true;
          receive({data:{requestId:message.requestId,error:"Synthetic interrupted acknowledgement",code:"UNCERTAIN",operationId:message.command.id}});
        }else receive(event);
      };
    }
    return original.call(this,message,...rest);
  };
  try {
    editor.focus();fill("Page text",editor.value+"\n\n## Receipt recovery");
    assert.equal(canClose(), false);
    assert.equal(app().querySelector("main [role=status]").textContent, "Saving draft…");
    await waitFor(()=>intercepted&&app().getElementById("notice").querySelector("button"));
    assert.equal(canClose(), false);
    assert.equal(app().getElementById("save-status").textContent, "Save unconfirmed.");
    assert.equal(app().activeElement,editor,"Background uncertainty must not steal focus from typing");
    const check=app().getElementById("notice").querySelector("button");check.focus();check.click();
    await waitFor(()=>app().querySelector("main [role=status]")?.textContent==="Draft saved"&&!app().getElementById("notice").querySelector("button"));
    assert.ok(canClose());
    assert.equal(app().activeElement,editor,"Receipt recovery returns to the initiating editor");
  }finally{prototype.postMessage=original;if(target&&receive)target.onmessage=receive;}
});

test("rendered possible Wiki connections keep and remove without changing map geometry", async () => {
  const store=await openStore();
  try {
    let snapshot=await store.snapshot();const engine=await createEngine(await wasmReady());engine.load(snapshot.files,snapshot.revision);
    const vaultId=engine.command({op:"status"}).result.id;
    const mutate=async(op,args={})=>{
      const command={op,id:crypto.randomUUID(),now:"2026-12-09T12:00:00.000Z",vaultId,...args},output=engine.command(command);
      if(output.writes){const saved=await store.commit(output,command.id);engine.command({op:"commit",id:output.id,revision:saved.revision});}
      return output.result;
    };
    for(const [title,text] of [["Forest management","Forest carbon storage improves soil resilience."],["Restoring soils","Soil resilience supports carbon storage in forests."]]){
      const source=await mutate("intake",{title,fileName:"proof.txt",original:toBase64(new TextEncoder().encode(text))});
      const review=await mutate("excerpt",{sourceHash:source.id,title,start:0,end:text.length});
      const draft=await mutate("draft",{reviewId:review.id,version:1,reviewHash:review.reviewHash,draft:[{decision:"include",body:text}]});
      await mutate("approve",{reviewId:review.id,version:draft.version,reviewHash:draft.reviewHash,confirmation:"APPLY 1 CHANGES"});
    }
    frame.contentWindow.__connectionsReload=true;frame.contentWindow.location.hash="#connections";frame.contentWindow.location.reload();
    await waitFor(()=>!frame.contentWindow.__connectionsReload&&app()?.querySelector("h1")?.textContent==="Connections"&&app().querySelector("line[data-connection=possible_connection]"));
    click("Zoom in");const svg=app().querySelector("svg.graph"),view=svg.getAttribute("viewBox"),positions=[...svg.querySelectorAll("circle")].map(node=>[node.getAttribute("cx"),node.getAttribute("cy")]);
    const radii = () => [...svg.querySelectorAll("circle:not(.suggestion-ring)")].map(node => Number(node.getAttribute("r")));
    const rings = () => [...svg.querySelectorAll(".suggestion-ring")].filter(node => Number(node.getAttribute("r")) > 0);
    const originalRadii = radii();
    assert.equal(rings().length, 2);
    assert.ok(originalRadii.every(radius => radius === 5));
    // Exercise our forced-colours cascade even on a standard-colour test host.
    const forced = [...app().styleSheets[0].cssRules]
      .flatMap(rule => [...(rule.cssRules ?? [])])
      .find(rule => rule.media?.mediaText.includes("forced-colors"));
    assert.ok(forced, "Missing forced-colours styles");
    const media = forced.media.mediaText;
    try {
      forced.media.mediaText = "all";
      for (const ring of rings()) {
        const style = frame.contentWindow.getComputedStyle(ring);
        assert.equal(style.fill, "none", "Suggestion rings must stay hollow");
        assert.ok(style.stroke !== "none", "Suggestion rings need a visible outline");
      }
    } finally { forced.media.mediaText = media; }
    const card=app().querySelector('section[aria-label="Possible Wiki connections"] article');
    const keep=[...card.querySelectorAll("button")].find(node=>node.textContent==="Keep lead");keep.focus();keep.click();
    await waitFor(()=>app().querySelector("line[data-connection=tentative_lead]")&&card.parentElement.getAttribute("aria-label")==="Kept leads");
    const remove=[...card.querySelectorAll("button")].find(node=>node.textContent==="Remove lead");assert.equal(app().activeElement,remove);
    assert.equal(rings().length, 0);
    assert.equal(radii().filter((radius, index) => radius > originalRadii[index]).length, 2);
    assert.ok(svg.querySelector("title").textContent.includes("connected page"));
    assert.equal(svg.getAttribute("viewBox"),view);assert.ok(app().querySelector("details").textContent.includes("tentative lead"));
    const annotate=[...card.querySelectorAll("button")].find(node=>node.textContent==="Add note");
    annotate.focus();annotate.click();
    const noteInput=()=>app().querySelector("dialog[open] textarea");
    assertFocus(noteInput(),"Focus the note editor");
    app().querySelector("dialog .toolbar button:last-child").click();
    assertFocus(annotate,"Cancelling returns to the note button");
    annotate.click();
    fill("Lead note","😀".repeat(2001));click("Save note");
    await waitFor(()=>app().getElementById("dialog-error").textContent.includes("8000"));
    assert.equal(noteInput().value,"😀".repeat(2001));
    const note="Forest carbon\nCompare <soil> & storage.";
    fill("Lead note",note);click("Save note");
    await waitFor(()=>annotate.textContent==="Edit note"&&!noteInput());
    assertFocus(annotate,"Return to the saved note");
    assert.equal(card.querySelector(".lead-explanation").textContent,note);
    assert.ok(app().querySelector("details").textContent.includes(note));
    annotate.click();assert.equal(noteInput().value,note);
    fill("Lead note","");click("Save note");
    await waitFor(()=>annotate.textContent==="Add note"&&!noteInput());
    assert.ok(!app().querySelector("details").textContent.includes(note));
    assert.equal(svg.getAttribute("viewBox"),view);
    remove.focus();
    remove.click();await waitFor(()=>!card.isConnected&&!app().querySelector("line[data-connection=tentative_lead]"));
    assert.equal(app().activeElement,app().getElementById("content"),"Removing the only lead returns focus to its contextual view");
    assert.equal(svg.getAttribute("viewBox"),view);assert.deepEqual([...svg.querySelectorAll("circle")].map(node=>[node.getAttribute("cx"),node.getAttribute("cy")]),positions);
    assert.deepEqual(radii(), originalRadii);
    assert.ok(!app().querySelector("details").textContent.includes("tentative lead"));
    const reloadConnections=async selector=>{
      frame.contentWindow.__connectionsReload=true;frame.contentWindow.location.reload();
      await waitFor(()=>!frame.contentWindow.__connectionsReload&&app()?.querySelector(selector),"Reload connections");
    };
    await reloadConnections('section[aria-label="Possible Wiki connections"] article');
    click("Keep with note");fill("Lead note",note);click("Keep lead and note");
    const keptNote='section[aria-label="Kept leads"] article .lead-explanation';
    await waitFor(()=>app().querySelector(keptNote)?.textContent===note);
    await reloadConnections(keptNote);
    assert.equal(app().querySelector(keptNote).textContent,note);
    assert.ok(app().querySelector("details").textContent.includes(note));

    // The first conflict reloads the worker, but the card still shows the old note.
    snapshot = await store.snapshot();
    engine.load(snapshot.files, snapshot.revision);
    const [lead] = engine.command({op:"connections"}).result.leads;
    const newer = "New observations from another tab.";
    await mutate("edit-lead-note", {leadId: lead.id, expectedNote: note, note: newer});
    const revision = (await store.snapshot()).revision;
    for (const message of ["Another tab changed", "This note changed"]) {
      click("Remove lead");
      await waitFor(() => app().getElementById("notice").textContent.includes(message), message);
      assert.equal(app().querySelector(keptNote).textContent, note);
      assert.equal((await store.snapshot()).revision, revision);
      click("Dismiss error");
    }
    await reloadConnections(keptNote);
    assert.equal(app().querySelector(keptNote).textContent, newer);
    click("Remove lead");await waitFor(()=>!app().querySelector(keptNote));
  } finally{store.close();}
});

test("rendered caption preflight preserves prior input, rejects stale reads and retains timing on reload", async () => {
  click("Add source");fill("Title","Timed recording");
  const window=frame.contentWindow, fileInput=()=>[...app().querySelectorAll("input[type=file]")][0];
  const choose=(name,value)=>{
    const transfer=new window.DataTransfer();transfer.items.add(new window.File([value],name,{type:"text/plain"}));
    fileInput().files=transfer.files;fileInput().dispatchEvent(new window.Event("change",{bubbles:true}));
  };
  const input=label=>app().getElementById([...app().querySelectorAll("label")].find(node=>node.textContent===label)?.htmlFor);
  choose("talk.vtt",captionsFixture);
  await waitFor(()=>input("Source text")?.value==="Alpha 😀.\n\nAlpha 😀.");
  input("Language (optional)").closest("details").open=true;
  fill("Video URL (optional)","https://youtu.be/dQw4w9WgXcQ");fill("Language (optional)","fr");fill("Caption origin","manual");
  choose("bad.vtt","WEBVTT\n\n00:bad --> 00:02.000\nMalformed");
  await waitFor(()=>app().getElementById("dialog-error").textContent.includes("Caption line"));
  assert.equal(input("Source text").value,"Alpha 😀.\n\nAlpha 😀.");assert.equal(input("Language (optional)").value,"fr");assert.equal(input("Caption origin").value,"manual");
  const originalRead=window.File.prototype.arrayBuffer;let release;
  window.File.prototype.arrayBuffer=function(){if(this.name==="slow.vtt")return new Promise(resolve=>{release=()=>originalRead.call(this).then(resolve);});return originalRead.call(this);};
  try{
    choose("slow.vtt",captionsFixture.replaceAll("Alpha","Slow"));choose("notes.markdown","# Current\n\nKeep this selection.");
    assert.equal(input("Source text").readOnly,true,"Preflight must freeze the retained text");
    await waitFor(()=>input("Source text").value==="# Current\n\nKeep this selection.");
    assert.equal(input("Language (optional)").value,"");assert.ok(input("Language (optional)").closest("details").hidden);
    await release();await new Promise(resolve=>setTimeout(resolve,100));
    assert.equal(input("Source text").value,"# Current\n\nKeep this selection.");assert.equal(input("Title").value,"Timed recording");
  }finally{window.File.prototype.arrayBuffer=originalRead;}
  choose("talk.vtt",captionsFixture);await waitFor(()=>input("Source text").value==="Alpha 😀.\n\nAlpha 😀.");
  fill("Video URL (optional)","https://youtu.be/dQw4w9WgXcQ");click("Add to library");
  await waitFor(()=>app().querySelector("h1")?.textContent==="Timed recording"&&!app().querySelector("dialog[open]"));
  assert.equal(app().getElementById("reading-text").textContent,"Alpha 😀.\n\nAlpha 😀.");
  let details=app().querySelector("details[data-transcript]");assert.ok(details&&!details.open);details.open=true;
  await waitFor(()=>details.querySelectorAll("li").length===2);
  assert.ok(details.textContent.includes("00:00:01.125 – 00:00:04.500"));assert.ok(details.textContent.includes("Anna"));
  assert.ok(details.querySelector("a[target=_blank]").rel.includes("noreferrer"));
  const sourceHash=frame.contentWindow.location.hash.split("/")[2];frame.contentWindow.location.hash=`#evidence/${sourceHash}/0/20`;
  await waitFor(()=>app().querySelector("details[data-transcript] [role=status]")?.textContent.includes("intersects 2 caption cues"));
  assert.equal(app().getElementById("passage").textContent,"Alpha 😀.\n\nAlpha 😀.");
  frame.contentWindow.__beforeReload=true;frame.contentWindow.location.reload();
  await waitFor(()=>!frame.contentWindow.__beforeReload&&app()?.getElementById("content")?.dataset.startup==="ready"&&app().querySelector("details[data-transcript] [role=status]")?.textContent.includes("intersects 2 caption cues"));
  assert.ok(app().querySelector("details[data-transcript]").textContent.includes("00:00:01.125"));
  assert.ok(app().documentElement.scrollWidth<=frame.contentWindow.innerWidth+1,"Caption reflow overflow");
});

test("real module worker accepts immediate boot and library messages", async () => {
  const worker = new Worker("../worker.js",{type:"module"});
  try {
    const replies = new Map();
    await new Promise((resolve,reject)=>{
      const timeout=setTimeout(()=>reject(Error("Early worker requests were lost")),20000);
      worker.onerror=()=>{clearTimeout(timeout);reject(Error("Worker startup failed"));};
      worker.onmessage=({data})=>{
        replies.set(data.requestId,data);
        if(data.error){clearTimeout(timeout);reject(Error(data.error));}
        else if(replies.size===2){clearTimeout(timeout);resolve();}
      };
      worker.postMessage({requestId:1,command:{op:"boot"}});
      worker.postMessage({requestId:2,command:{op:"library"}});
    });
    assert.equal(replies.get(1).result.id,replies.get(2).result.id);
    assert.ok(replies.get(2).result.total>=2);
  } finally {worker.terminate();}
});

test("two workers back up durable data and promote the restored preview without a post-commit read", async () => {
  const name = "rebraid-restore-" + crypto.randomUUID();
  const base = new URL("../", import.meta.url).href;
  const source = await (await fetch(new URL("worker.js", base))).text();
  const adapted = source.replace('import { openStore } from "./storage.js";', `
    import { openStore as fixtureOpenStore } from "./storage.js";
    async function openStore() {
      const db = await fixtureOpenStore(${JSON.stringify(name)});
      const replace = db.replace;
      db.replace = async (...args) => {
        const revision = await replace(...args);
        db.snapshot = async () => { throw Error("Injected post-commit read failure"); };
        return revision;
      };
      return db;
    }`).replaceAll('"./', '"' + base);
  assert.ok(adapted.includes("fixtureOpenStore"), "Worker must use disposable storage");
  const url = URL.createObjectURL(new Blob([adapted], { type: "text/javascript" })), workers = [];
  const connect = () => {
    const worker = new Worker(url, { type: "module" }); workers.push(worker);
    const client = createRequests(worker, { timeout: () => 20000 });
    worker.onmessage = ({ data }) => client.receive(data);
    worker.onerror = () => client.terminal(Error("Backup fixture failed"));
    return client.send;
  };
  try {
    const a = connect(), { id: vaultId } = await a({ op: "boot" });
    const b = connect(); await b({ op: "boot" });
    const add = (send, vaultId, title) => send({ op: "intake", vaultId, id: crypto.randomUUID(),
      now: "2026-12-11T12:00:00Z", title, fileName: "test.txt", original: toBase64(new TextEncoder().encode(title)) });
    const backup = () => a({ op: "backup", vaultId });
    const inspect = data => a({ op: "inspect-backup", vaultId, data });
    const restore = token => a({ op: "restore", vaultId, token, confirmation: "REPLACE THIS LIBRARY" });
    const initial = await backup(), cancelled = await inspect(initial.data);
    const sqlite = await a({ op: "export-sqlite", vaultId });
    assert.ok(isDatabase(sqlite.data));
    await assert.rejects(a({ op: "export-markdown", vaultId }), /Publish a Wiki page/);
    const discard = token => a({ op: "discard-backup", token });
    assert.equal(await discard(cancelled.token), true);
    await assert.rejects(restore(cancelled.token), /Inspect/);
    const stale = await inspect(initial.data);
    assert.equal(await discard(cancelled.token), false);
    await add(b, vaultId, "From another tab");
    assert.ok((await add(b, vaultId, "From another tab")).reused);
    const wasm = await wasmReady(), copy = await createEngine(wasm);
    assert.equal(copy.importArchive((await backup()).data).items[0].title, "From another tab");
    await assert.rejects(restore(stale.token), /changed/);
    const video = { vaultId, inputUrl: "https://youtu.be/dQw4w9WgXcQ", language: "en" };
    const captured = await b({ ...video, op: "youtube-capture", id: crypto.randomUUID(), now: "2026-12-20T12:00:00Z",
      fileName: "dQw4w9WgXcQ.en.vtt", original: toBase64(new TextEncoder().encode("WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nCaptions\n")),
      metadata: JSON.stringify({ id: "dQw4w9WgXcQ", title: "Synthetic", requested_subtitles: { en: { ext: "vtt" } }, subtitles: { en: [{ ext: "vtt", url: "https://captions.example/en" }] } }) });
    const cached = () => b({ ...video, op: "youtube-cache" });
    assert.equal((await cached()).id, captured.id);
    await a({ op: "reload" });
    const current = await restore((await inspect(sqlite.data)).token);
    assert.equal(current.id, vaultId);
    assert.equal(current.total, 0);
    await assert.rejects(add(b, vaultId, "From another tab"), /Another tab/);
    await assert.rejects(cached(), /Another tab/);
    const replacement = await createEngine(wasm), other = crypto.randomUUID(), id = crypto.randomUUID();
    replacement.command({ op: "init", vaultId: other, id, now: "2026-12-11T12:00:00Z", title: "Replacement" });
    replacement.command({ op: "commit", id, revision: 1 });
    const preview = await inspect(replacement.exportArchive());
    const restored = await restore(preview.token);
    assert.equal(await discard(preview.token), false);
    assert.equal(restored.id, other); assert.equal(restored.revision, current.revision + 1);
    assert.deepEqual(await a({ op: "library" }), restored);
    await assert.rejects(restore(preview.token), /Inspect/);
    await assert.rejects(b({ op: "backup", vaultId }), /library changed/);
    await assert.rejects(b({ op: "export-sqlite", vaultId }), /library changed/);
    await assert.rejects(b({ op: "export-markdown", vaultId }), /library changed/);
    await assert.rejects(add(b, vaultId, "From another tab"), /Another tab/);
    await assert.rejects(cached(), /Another tab/);
    await assert.rejects(b({ op: "outcome", operationId: crypto.randomUUID() }), /No receipt/);
    await add(a, other, "After restore");
    assert.equal((await b({ op: "reload" })).total, 1);
  } finally {
    for (const worker of workers) worker.terminate();
    URL.revokeObjectURL(url);
    await removeFixture(name);
  }
});

test("module worker bounds Ask correction, rejects transport and JSON retries, and cancels without saving", async () => {
  // Adapt only the storage name and imports. Exercise the production worker,
  // provider, Wasm and real SQLite on OPFS with network-denying synthetic transport.
  const dbName = "rebraid-ask-synthetic-" + crypto.randomUUID();
  const base = new URL("../", import.meta.url).href;
  const source = await (await fetch(new URL("worker.js", base))).text();
  const adapted = source.replace('import { openStore } from "./storage.js";', `import { openStore as fixtureOpenStore } from "./storage.js";\nconst openStore = () => fixtureOpenStore(${JSON.stringify(dbName)});`).replaceAll('"./', '"' + base);
  const fixture = `
    let mode = "good", calls = 0, prompts = [], expire, releaseReply, preflights = 0;
    const realTimer = globalThis.setTimeout;
    globalThis.setTimeout = (fn, ms, ...args) => {
      if (ms === 600000) expire = fn;
      return realTimer(fn, ms, ...args);
    };
    const assetFetch = globalThis.fetch;
    globalThis.fetch = async (address, options) => {
      const url = new URL(address);
      if (${JSON.stringify(["rebraid.wasm", "sqlite3.wasm"].map(name => new URL(name, base).href))}.includes(url.href)) return assetFetch(address, options);
      if (url.origin !== "http://127.0.0.1:11434") throw Error("Synthetic fixture denied network");
      if (mode === "replace-preflight" && url.pathname === "/api/show" && ++preflights === 2) {
        self.postMessage({fixturePaused:true});
        await new Promise(resolve => { releaseReply = resolve; });
      }
      if (mode === "preflight-timeout" || mode === "chat-timeout" && url.pathname === "/api/chat") {
        return new Promise((resolve, reject) => {
          options.signal.addEventListener("abort", () => reject(options.signal.reason), { once: true });
          expire();
        });
      }
      let value;
      if (url.pathname === "/api/version") value = {version:"0.12.6"};
      else if (url.pathname === "/api/tags") value = {models:[{name:"synthetic:local",digest:"a".repeat(64),size:1}]};
      else if (url.pathname === "/api/show") value = {capabilities:["completion","embedding"],model_info:{"general.architecture":"fixture","fixture.context_length":32768,"fixture.embedding_length":2}};
      else if (url.pathname === "/api/embed") {
        const body = JSON.parse(options.body);
        if (body.truncate !== false) throw Error("Unexpected truncation");
        if (mode === "index-timeout" || mode === "resume-index") {
          calls++;
          if (mode === "index-timeout" && calls === 8) expire();
        } else if (!body.input[0].startsWith("Feedback\\n\\nDelayed feedback 😀")) throw Error("Wrong input");
        if (mode === "late-vector") {
          self.postMessage({fixturePaused:true});
          await new Promise(resolve => { releaseReply = resolve; });
        }
        value = {model:"synthetic:local",embeddings:mode === "bad-vector" ? [[1]] : [[0.6,0.8]]};
      }
      else if (url.pathname === "/api/chat") {
        calls++; const request = JSON.parse(options.body); prompts.push(request.messages);
        if (["replace-answer","replace-correction"].includes(mode) && calls === 1) {
          self.postMessage({fixturePaused:true});
          await new Promise(resolve => { releaseReply = resolve; });
        }
        if (mode === "partial-wiki") {
          if (!request.stream) throw Error("Expected a streamed Wiki request");
          return Response.json({ model:"synthetic:local", done:false, message:{role:"assistant",content:"Private partial reply"} });
        }
        if (mode === "transport") throw TypeError("Synthetic connection failure");
        if (mode === "cancel" && calls === 2) {
          self.postMessage({fixtureWaiting:true});
          return new Promise((resolve,reject) => {
            if(options.signal.aborted) reject(options.signal.reason);
            else options.signal.addEventListener("abort", () => reject(options.signal.reason), {once:true});
          });
        }
        const evidence = JSON.parse(request.messages[1].content).evidence[0], quote = evidence.text;
        const paragraph = {text:mode === "paraphrase" ? "Feedback can destabilise systems 😀." : quote,evidenceIds:[evidence.id]};
        if ((calls === 1 || mode === "twice") && !["direct","paraphrase","replace-answer"].includes(mode)) paragraph.evidenceIds = ["E999"];
        if (mode === "schema") paragraph.unexpected = true;
        let answer = {paragraphs:[paragraph]};
        if ((mode === "legacy" && calls === 1) || mode === "legacy-twice" || (mode === "mixed" && calls === 2)) {
          answer = {text:quote,citations:[{pageId:"22222222-2222-4222-8222-222222222222",pageHash:"b".repeat(64),claim:quote,quote:"Invented quote"}]};
        }
        const content = mode === "json" ? "{" : JSON.stringify(answer);
        value = {model:"synthetic:local",done:true,done_reason:"stop",message:{role:"assistant",content}};
      } else throw Error("Synthetic fixture denied API path");
      return new Response(JSON.stringify(value));
    };
  `;
  const controls = `
    const productionMessage = self.onmessage;
    self.onmessage = event => {
      const {requestId,command} = event.data;
      if(command.op === "fixture-mode") {mode=command.mode;calls=0;prompts=[];self.postMessage({requestId,result:true});}
      else if(command.op === "fixture-release") {releaseReply();self.postMessage({requestId,result:true});}
      else if(command.op === "fixture-stats") self.postMessage({requestId,result:{calls,prompts}});
      else productionMessage(event);
    };
  `;
  const blob = URL.createObjectURL(new Blob([fixture, adapted, controls], { type: "text/javascript" }));
  const worker = new Worker(blob, { type: "module" }), pending = new Map(); let sequence = 0, cancelWaiting = false;
  const phases = [];
  let paused = false;
  worker.onmessage = ({ data }) => {
    if (data.progress?.phase) phases.push(data.progress);
    if (data.fixturePaused) { paused = true; return; }
    if (data.fixtureWaiting && cancelWaiting) { worker.postMessage({ command: { op: "cancel" } }); return; }
    const request = pending.get(data.requestId); if (!request || data.progress) return;
    clearTimeout(request.timer); pending.delete(data.requestId);
    if (data.error) request.reject(Error(data.error)); else request.resolve(data.result);
  };
  worker.onerror = () => { for (const request of pending.values()) { clearTimeout(request.timer); request.reject(Error("Synthetic model worker failed")); } pending.clear(); };
  const send = command => new Promise((resolve, reject) => {
    const requestId = ++sequence;
    const timer = setTimeout(() => { pending.delete(requestId); reject(Error("Synthetic model worker timed out")); }, 20000);
    pending.set(requestId, { resolve, reject, timer }); worker.postMessage({ requestId, command });
  });
  try {
    const status = await send({ op: "boot" }), vaultId = status.id;
    const mutate = (op, args) => send({ op, vaultId, id: crypto.randomUUID(), now: "2026-12-11T12:00:00.000Z", ...args });
    const quote = "Delayed feedback 😀 can destabilise a system.";
    const source = await mutate("intake", { title: "Feedback", fileName: "feedback.txt", original: toBase64(new TextEncoder().encode(quote)) });
    const review = await mutate("excerpt", { sourceHash: source.id, title: "Feedback", start: 0, end: quote.length });
    const draft = await mutate("draft", { reviewId: review.id, version: 1, reviewHash: review.reviewHash, draft: [{ decision: "include", body: quote }] });
    await mutate("approve", { reviewId: review.id, version: draft.version, reviewHash: draft.reviewHash, confirmation: "APPLY 1 CHANGES" });
    await send({ op: "configure", profile: { endpoint: "http://127.0.0.1:11434", model: "synthetic:local", context: 8192 } });
    const ask = () => send({ op: "ask", vaultId, question: "How does feedback affect stability?" });
    const answer = await ask(), stats = await send({ op: "fixture-stats" });
    assert.equal(stats.calls, 2); assert.equal(stats.prompts[0][1].content, stats.prompts[1][1].content);
    assert.ok(stats.prompts[1][0].content.includes("previous answer was rejected"));
    assert.equal(answer.citations[0].sourceCitations[0].quote, quote);
    const finding = await send({ op: "save-finding", taskId: answer.taskId });
    const digest = [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(stats.prompts[1].map(message => message.content).join(""))))].map(byte => byte.toString(16).padStart(2, "0")).join("");
    assert.equal(finding.requestHash, digest, "Worker must retain correction identity for explicit saving");
    const before = await send({ op: "backup", vaultId });
    const index = await send({ op: "embedding-status", vaultId });
    assert.equal(index.pending.length, 1);
    const update = { op: "update-embeddings", vaultId, generation: index.generation,
      profile: { endpoint: "http://127.0.0.1:11434", model: "synthetic:local", modelDigest: "a".repeat(64) } };
    await send({ op: "fixture-mode", mode: "bad-vector" });
    await assert.rejects(send(update), /invalid embedding/);
    await send({ op: "fixture-mode", mode: "good" });
    assert.equal((await send(update)).pending.length, 0);
    await assert.rejects(send(update), /changed/);
    assert.deepEqual(await send({ op: "backup", vaultId }), before, "The portable archive excludes vectors and model settings");
    for (const mode of ["preflight-timeout", "chat-timeout"]) {
      await send({ op: "fixture-mode", mode });
      await assert.rejects(ask(), /ten-minute limit/);
      assert.equal((await send({ op: "library" })).id, vaultId);
      assert.deepEqual(await send({ op: "backup", vaultId }), before);
    }
    for (const mode of ["direct", "paraphrase", "legacy"]) {
      await send({ op: "fixture-mode", mode });
      const recovered = await ask(), stats = await send({ op: "fixture-stats" });
      assert.equal(stats.calls, mode === "legacy" ? 2 : 1);
      if (mode === "legacy") assert.equal(stats.prompts[0][1].content, stats.prompts[1][1].content);
      assert.ok(!stats.prompts[0][1].content.includes('"pageHash"') && !stats.prompts[0][1].content.includes('"pageId"'));
      assert.equal(recovered.citations[0].sourceCitations[0].quote, quote);
      if (mode === "paraphrase") assert.equal(recovered.text, "Feedback can destabilise systems 😀.");
      assert.deepEqual(await send({ op: "backup", vaultId }), before, "A corrected answer stays unsaved until explicit Save");
    }
    for (const [mode, pattern, count] of [["twice", /correction.*unsuccessful/i, 2], ["legacy-twice", /correction.*unsuccessful/i, 2], ["mixed", /correction.*unsuccessful/i, 2], ["schema", /fields.*invalid/i, 1], ["transport", /Cannot reach Ollama/, 1], ["json", /structured answer/, 1], ["cancel", /Cancelled/, 2]]) {
      cancelWaiting = mode === "cancel"; await send({ op: "fixture-mode", mode });
      await assert.rejects(ask(), pattern);
      assert.equal((await send({ op: "fixture-stats" })).calls, count);
      assert.deepEqual(await send({ op: "backup", vaultId }), before, "Failed or cancelled Ask cannot write library data");
    }
    const saved = await mutate("intake", { title: "After timeout", fileName: "another.txt", original: toBase64(new TextEncoder().encode("Independent save")) });
    assert.ok((await send({ op: "library" })).items.some(item => item.id === saved.id));
    const savedFiles = await send({ op: "backup", vaultId });
    await send({ op: "fixture-mode", mode: "partial-wiki" });
    await assert.rejects(send({ op: "compile", sourceHash: saved.id, vaultId }), /did not finish/);
    assert.deepEqual(phases, ["checking", "waiting", "receiving"].map(phase => ({ stage: "extract", request: 1, phase })));
    assert.equal((await send({ op: "fixture-stats" })).calls, 1);
    assert.deepEqual(await send({ op: "backup", vaultId }), savedFiles, "A partial reply must never change the library");
    const peer = new Worker(blob, { type: "module" });
    const client = createRequests(peer, { timeout: () => 20000 });
    peer.onmessage = ({ data }) => client.receive(data);
    peer.onerror = () => client.terminal(Error("Replacement worker failed"));
    try {
      await client.send({ op: "boot" });
      for (const mode of ["replace-preflight", "replace-answer", "replace-correction"]) {
        const inspected = await client.send({ op: "inspect-backup", vaultId, data: before.data });
        paused = false;
        await send({ op: "fixture-mode", mode });
        const declined = assert.rejects(ask(), /changed/);
        await waitFor(() => paused, "Synthetic Ask reply");
        await client.send({ op: "restore", vaultId, token: inspected.token, confirmation: "REPLACE THIS LIBRARY" });
        await send({ op: "fixture-release" });
        await declined;
        await assert.rejects(ask(), /changed/);
        assert.equal((await send({ op: "fixture-stats" })).calls, mode === "replace-preflight" ? 0 : 1);
        await send({ op: "reload" });
      }
      const restored = await send({ op: "embedding-status", vaultId });
      assert.equal(restored.pending.length, 1);
      assert.equal(restored.profile, null);
      paused = false;
      await send({ op: "fixture-mode", mode: "late-vector" });
      const late = assert.rejects(send({ ...update, generation: restored.generation }), /changed/);
      await waitFor(() => paused, "Synthetic embedding reply");
      const inspected = await client.send({ op: "inspect-backup", vaultId, data: before.data });
      await client.send({ op: "restore", vaultId, token: inspected.token, confirmation: "REPLACE THIS LIBRARY" });
      await send({ op: "fixture-release" });
      await late;
      await send({ op: "reload" });
      assert.equal((await send({ op: "embedding-status", vaultId })).pending.length, 1);
      await send({ op: "fixture-mode", mode: "direct" });
      assert.ok((await ask()).taskId);

      // The deadline can arrive before eight slow pages finish. A second
      // worker must see the seven completed pages and resume only the last.
      for (let i = 1; i <= 7; i++) {
        const review = await mutate("excerpt", { sourceHash: source.id, title: "Feedback " + i, start: 0, end: quote.length });
        const draft = await mutate("draft", { reviewId: review.id, version: 1, reviewHash: review.reviewHash,
          draft: [{ decision: "include", body: quote }] });
        await mutate("approve", { reviewId: review.id, version: draft.version, reviewHash: draft.reviewHash, confirmation: "APPLY 1 CHANGES" });
      }
      const start = await send({ op: "embedding-status", vaultId });
      assert.equal(start.pending.length, 8);
      await send({ op: "fixture-mode", mode: "index-timeout" });
      await assert.rejects(send({ ...update, generation: start.generation }), /ten-minute limit/);
      await client.send({ op: "reload" });
      const partial = await client.send({ op: "embedding-status", vaultId });
      assert.equal(partial.total, 8);
      assert.deepEqual(partial.pending, start.pending.slice(7));
      await client.send({ op: "fixture-mode", mode: "resume-index" });
      const complete = await client.send({ ...update, generation: partial.generation });
      assert.equal(complete.pending.length, 0);
      assert.equal((await client.send({ op: "fixture-stats" })).calls, 1);
    } finally { peer.terminate(); }
  } finally {
    worker.terminate(); URL.revokeObjectURL(blob);
    for (const request of pending.values()) { clearTimeout(request.timer); request.reject(Error("Fixture stopped")); }
    await removeFixture(dbName);
  }
});

test("URL caption import binds Odin metadata, preserves timing, cache, reload and tar", async () => {
  const engine = await createEngine(await wasmReady()), files = new Map(); let revision = 0;
  const vaultId = crypto.randomUUID();
  const mutate = (op, args = {}) => {
    const command = { op, id: crypto.randomUUID(), now: "2026-12-05T12:00:00Z", vaultId, ...args }, output = engine.command(command);
    if (output.writes) { for (const write of output.writes) { assert.equal(files.get(write.path) ?? null, write.before); if (write.after === null) files.delete(write.path); else files.set(write.path, write.after); } engine.command({ op: "commit", id: command.id, revision: ++revision }); }
    return output.result;
  };
  const query = (op, args = {}) => engine.command({ op, ...args }).result;
  mutate("init", { vaultId });
  const inputUrl = "https://youtu.be/dQw4w9WgXcQ", language = "en";
  const metadata = JSON.stringify({ id: "dQw4w9WgXcQ", title: "URL evidence 😀", requested_subtitles: { en: { ext: "vtt", url: "https://captions.example/en" } }, subtitles: { en: [{ ext: "vtt", url: "https://captions.example/en" }] } });
  const raw = "WEBVTT\r\nKind: captions\r\nLanguage: en\r\n\r\n00:00:01.125 --> 00:00:04.500\r\n \r\nAlpha 😀.\r\n\r\n00:00:02.500 --> 00:00:05.000\r\nAlpha 😀.\r\n \r\n";
  const input = { inputUrl, language, metadata, fileName: "dQw4w9WgXcQ.en.vtt", original: toBase64(new TextEncoder().encode(raw)) };
  const saved = mutate("youtube-capture", input), oldRevision = revision;
  mutate("youtube-capture", input); assert.equal(oldRevision, revision);
  assert.equal(query("youtube-cache", { inputUrl, language }).id, saved.id);
  assert.equal(query("youtube-cache", { inputUrl, language: "fr" }), null);
  assert.throws(() => mutate("youtube-capture", { ...input, fileName: "wrong.vtt" }), /expected caption file/);
  assert.throws(() => mutate("youtube-capture", { ...input, metadata: metadata.replaceAll("dQw4w9WgXcQ", "D4uBfIe7SzA") }), /match/);
  const quote = "Alpha 😀.\n\nAlpha 😀.", claim = "The speaker repeats the same phrase.";
  const compilation = () => ({ op: "compile", id: crypto.randomUUID(), now: "2026-12-06T12:00:00Z", vaultId, sourceHash: saved.id, expectedRevision: revision, inputBudget: 24000, responses: [] });
  const failed = compilation(), beforeFailure = new Map(engine.files());
  for (let attempt = 0; attempt < 2; attempt++) {
    const output = engine.command(failed); assert.equal(output.request.role, "extract");
    const context = JSON.parse(output.request.input);
    if (attempt === 0) assert.equal(context.source, quote);
    else assert.deepEqual(context.passages, [[1, quote]]);
    failed.capture = output.capture; failed.responses.push({ ...output.request, reply: JSON.stringify({ claims: [{ claim, quote: "Alpha 😀." }] }) });
  }
  assert.throws(() => engine.command(failed), /multiple passages.*one correction/);
  assert.deepEqual(engine.files(), beforeFailure); assert.equal(query("status").pending, 0);
  const compile = compilation(), roles = []; let reviewId;
  for (let turn = 0; turn < 7; turn++) {
    const output = engine.command(compile);
    if (!output.request) {
      assert.ok(output.writes); for (const write of output.writes) { assert.equal(files.get(write.path) ?? null, write.before); files.set(write.path, write.after); }
      engine.command({ op: "commit", id: output.id, revision: ++revision }); reviewId = output.result.id; break;
    }
    compile.capture = output.capture; roles.push(output.request.role);
    const context = JSON.parse(output.request.input); let reply;
    if (output.request.role === "extract") {
      if (roles.length === 1) {
        assert.equal(context.source, quote);
        reply = { claims: [{ claim, quote: "Alpha 😀. Alpha 😀." }] };
      } else {
        assert.ok(output.request.system.includes("previous extraction was discarded"));
        assert.deepEqual(context.passages, [[1, quote]]);
        reply = { claims: [{ claim, passageId: 1 }] };
      }
    } else if (output.request.role === "consolidate") reply = { groups: [{ title: "Repeated caption", type: "concept", tags: [], claimIds: [0] }] };
    else if (output.request.role === "integrate") reply = { decisions: [{ group: 0, action: "new", pageId: null }] };
    else reply = { paragraphs: [{ text: claim, evidenceIds: [0], operation: "append" }], links: [] };
    compile.responses.push({ ...output.request, reply: JSON.stringify(reply) });
  }
  assert.deepEqual(roles, ["extract", "extract", "consolidate", "integrate", "rewrite"]); assert.ok(reviewId);
  const currentReview = query("review", { reviewId });
  const draft = mutate("draft", { reviewId, version: currentReview.version, reviewHash: currentReview.reviewHash, draft: [{ decision: "include", body: claim }] });
  mutate("approve", { reviewId, version: draft.version, reviewHash: draft.reviewHash, confirmation: "APPLY 1 CHANGES" });
  const page = query("item", { kind: "page", itemId: query("library", { kind: "page" }).items[0].id });
  assert.equal(page.citations[0].quote, quote); assert.equal(page.citations[0].start, 0); assert.equal(page.citations[0].end, quote.length);
  const transcriptId = query("item", { kind: "source", itemId: saved.id }).transcripts[0].id;
  const citedTiming = query("transcript", { sourceHash: saved.id, transcriptId, start: 0, end: quote.length });
  assert.equal(citedTiming.total, 2); assert.equal(citedTiming.cues[0].seekMs, 1125); assert.equal(citedTiming.cues[1].seekMs, 2500);
  const archive = engine.exportArchive(), restored = await createEngine(await wasmReady()); restored.importArchive(archive);
  const item = restored.command({ op: "item", kind: "source", itemId: saved.id }).result;
  assert.equal(item.body, "Alpha 😀.\n\nAlpha 😀."); assert.equal(item.transcripts[0].captionOrigin, "manual");
  const timing = restored.command({ op: "transcript", sourceHash: saved.id, transcriptId: item.transcripts[0].id }).result;
  assert.equal(timing.cues[0].startMs, 1125); assert.equal(timing.cues[1].startMs, 2500);
  assert.equal(timing.cues[0].payload, " \nAlpha 😀.");
  const restoredPage = restored.command({ op: "item", kind: "page", itemId: page.id }).result;
  assert.deepEqual(restoredPage.citations, page.citations);
  assert.equal(new TextDecoder().decode(fromBase64(restored.files().get(`sources/${saved.id}/originals/${item.originals[0].hash}.bin`))), raw);
});

test("failed imports report the stage and reason in the batch summary", async () => {
  const { importVideos, importSummary } = await import("../video.js");
  const videos = [{}, {}, {}];
  const operations = {
    signal: new AbortController().signal,
    cached: async () => null,
    capture: async () => { throw Error("No captions available"); },
  };
  let result = await importVideos(videos, operations);
  const summary = importSummary(videos, result, false);
  assert.ok(summary.startsWith("Import failed: 0 saved or already in library, 3 failed, 0 not started."));
  assert.equal(summary.split("Retrieving captions — No captions available").length, 2);
  result = await importVideos(videos, {
    ...operations,
    cached: async video => {
      if (video === videos[0]) throw Error("Revision changed");
      return null;
    },
    capture: async () => ({}),
    save: async video => { if (video === videos[1]) throw Error("Storage full"); },
  });
  assert.ok(importSummary(videos, result, false).includes("Checking saved captions — Revision changed"));
  assert.ok(importSummary(videos, result, false).includes("Check each video"));
  assert.equal(videos[1].error, "Checking evidence and saving — Storage full");
  assert.equal(videos[2].error, undefined);
});

test("URL batches preserve partial completion, explicit retry and cancel after durable save", async () => {
  const { importVideos, captionInput } = await import("../video.js");
  assert.deepEqual(captionInput("https://youtu.be/dQw4w9WgXcQ", "en", { op: "approve", id: "untrusted", vaultId: "other", inputUrl: "other", language: "fr", metadata: "metadata", fileName: "caption.vtt", original: "bytes" }), { inputUrl: "https://youtu.be/dQw4w9WgXcQ", language: "en", metadata: "metadata", fileName: "caption.vtt", original: "bytes" });
  const videos = ["one", "two", "three"].map(id => ({ id, status: "Not started" })); const saved = [], fetched = [];
  const controller = new AbortController();
  let result = await importVideos(videos, { signal: controller.signal, cached: async () => null, capture: async video => { fetched.push(video.id); if (video.id === "two") throw Error("Missing captions"); return video.id; }, save: async (video, value) => { saved.push(value); if (video.id === "three") controller.abort(); } });
  assert.deepEqual(result, { saved: 2, failed: 1, remaining: 0 }); assert.deepEqual(saved, ["one", "three"]);
  result = await importVideos(videos.filter(video => video.status === "Failed"), { signal: new AbortController().signal, cached: async () => null, capture: async video => video.id, save: async (video, value) => saved.push(value) });
  assert.equal(result.saved, 1); assert.deepEqual(saved, ["one", "three", "two"]);
  const stopped = new AbortController(), pending = [{ id: "new", status: "Not started" }, { id: "last", status: "Not started" }];
  result = await importVideos(pending, { signal: stopped.signal, cached: async () => null, capture: async () => { stopped.abort(); throw new DOMException("Stopped", "AbortError"); }, save: async () => { throw Error("Must not save"); } });
  assert.deepEqual(result, { saved: 0, failed: 0, remaining: 2 });
  let attempts = 0;
  result = await importVideos(pending, { signal: new AbortController().signal, cached: async () => null, capture: async () => { attempts++; throw Object.assign(Error("Importer stopped"), { code: "IMPORTER_STOPPED" }); }, save: async () => {} });
  assert.equal(attempts, 1); assert.deepEqual(result, { saved: 0, failed: 1, remaining: 1 });
  attempts = 0;
  await importVideos(pending, { signal: new AbortController().signal, cached: async () => null, capture: async () => attempts++,
    save: async () => { throw Object.assign(Error("Unknown"), { code: "UNRESOLVED" }); } });
  assert.equal(attempts, 1); assert.equal(pending[0].status, "Save unknown");
});

test("local transport refuses remote origins and cancels only its owned retrieval", async () => {
  const { openLocalImporter } = await import("../video.js");
  const calls = [], token = "a".repeat(64), origin = "http://127.0.0.1:8080";
  const reply = result => new Response(JSON.stringify({ ok: true, result }), { headers: { "Content-Type": "application/json" } });
  let pending;
  const request = async (url, options) => {
    const target = new URL(url); calls.push({ target, options });
    assert.equal(target.origin, origin); assert.ok(!target.href.includes(token));
    if (target.pathname.endsWith("session")) return reply({ token, formatVersion: 1 });
    assert.equal(options.headers["X-Rebraid-Token"], token); assert.equal(options.credentials, "omit"); assert.equal(options.redirect, "error");
    if (target.pathname.endsWith("cancel")) return reply(true);
    if (target.pathname.endsWith("discover")) return reply({ metadata: "fixture" });
    return new Promise((resolve, reject) => { pending = JSON.parse(options.body); options.signal.addEventListener("abort", () => reject(new DOMException("Stopped", "AbortError")), { once: true }); });
  };
  await assert.rejects(openLocalImporter({ language: "en" }, { origin: "https://remote.example", fetch: request }), /127.0.0.1/); assert.equal(calls.length, 0);
  const importer = await openLocalImporter({ language: "en", relayUrl: "https://old-relay.example", runtimeUrl: "https://old-importer.example" }, { origin, fetch: request });
  assert.equal((await importer.discover("https://youtu.be/dQw4w9WgXcQ")).metadata, "fixture");
  const capture = importer.capture("https://youtu.be/dQw4w9WgXcQ"); importer.close(); await assert.rejects(capture, /stop requested/);
  const canceled = calls.find(call => call.target.pathname.endsWith("cancel")); assert.ok(canceled); assert.equal(JSON.parse(canceled.options.body).id, pending.id);
  assert.equal(pending.language, "en"); assert.equal(pending.inputUrl, "https://youtu.be/dQw4w9WgXcQ");
  const { importVideos } = await import("../video.js"); let attempts = 0;
  const result = await importVideos([{ id: "first" }, { id: "untouched" }], { signal: new AbortController().signal, cached: async () => null, capture: async () => { attempts++; return openLocalImporter({ language: "en" }, { origin, fetch: async () => new Response("Not found", { status: 404 }) }); }, save: async () => { throw Error("Must not save after startup failure"); } });
  assert.equal(attempts, 1); assert.deepEqual(result, { saved: 0, failed: 1, remaining: 1 });
  const stale = await openLocalImporter({ language: "en" }, { origin, fetch: async (url, options) => String(url).endsWith("session") ? reply({ token, formatVersion: 1 }) : new Response(JSON.stringify({ ok: false, error: "Session refused", code: "LOCAL_FAILED" }), { status: 403 }) });
  let staleAttempts = 0;
  const stopped = await importVideos([{ id: "first" }, { id: "untouched" }], { signal: new AbortController().signal, cached: async () => null, capture: async () => { staleAttempts++; return stale.capture("https://youtu.be/dQw4w9WgXcQ"); }, save: async () => {} });
  assert.equal(staleAttempts, 1); assert.deepEqual(stopped, { saved: 0, failed: 1, remaining: 1 }); stale.close();
});

test("Odin caption-language validation is bounded and needs no library or network", async () => {
  const engine = await createEngine(await wasmReady());
  assert.equal(engine.command({ op: "youtube-language", language: "fr-CA" }).result, "fr-CA");
  for (const language of ["", "en-", "en/other", "en.*", "x".repeat(64)]) assert.throws(() => engine.command({ op: "youtube-language", language }), /language/);
  assert.throws(() => engine.command({ op: "youtube-language", language: "en", relayUrl: "https://remote.example" }), /field/);
});

test("rendered local-helper instructions preserve drafts, visible Stop and file fallback", async () => {
  click("Add source"); fill("Title", "Unsaved notes"); fill("Source text", "Keep this draft while finding video captions.");
  const section = [...app().querySelectorAll("details")].find(node => node.querySelector("summary")?.textContent === "From YouTube videos or a playlist"); section.open = true;
  const setup = [...section.querySelectorAll("details")].find(node => node.querySelector("summary")?.textContent === "Local video import (optional)");
  const input = label => app().getElementById([...app().querySelectorAll("label")].find(node => node.textContent === label)?.htmlFor);
  assert.equal(app().querySelectorAll("input[type=password]").length, 0); assert.ok(!input("Relay address"));
  fill("YouTube URLs", "https://youtu.be/dQw4w9WgXcQ"); fill("Caption language", "en");
  const originalFetch = frame.contentWindow.fetch; let sessionRequested = false;
  frame.contentWindow.fetch = (url, options) => String(url).endsWith("/api/local/session") ? new Promise((resolve, reject) => { sessionRequested = true; options.signal.addEventListener("abort", () => reject(new frame.contentWindow.DOMException("Stopped", "AbortError")), { once: true }); }) : originalFetch(url, options);
  try {
    click("Find transcripts"); await waitFor(() => sessionRequested && [...app().querySelectorAll("button")].find(node => node.textContent === "Stop video import" && !node.hidden));
    section.open = false;
    const stop = [...app().querySelectorAll("button")].find(node => node.textContent === "Stop video import"); assert.ok(!section.contains(stop)); click("Stop video import");
    await waitFor(() => app().querySelector("[aria-label='Video import progress']")?.textContent.includes("Stopped importing"));
    assert.equal(app().activeElement, section.querySelector("summary"));
    assert.ok(!setup.open, "Cancellation must not open installation instructions");
  } finally { frame.contentWindow.fetch = originalFetch; }
  section.open = true;
  try {
    let sessions = 0, discoveries = 0, failureCode = "VIDEO_FAILED";
    frame.contentWindow.fetch = async url => {
      if (String(url).endsWith("/api/local/session")) { sessions++; return new Response(JSON.stringify({ ok: true, result: { token: "a".repeat(64), formatVersion: 1 } })); }
      if (String(url).endsWith("/api/local/discover")) { discoveries++; return new Response(JSON.stringify({ ok: false, error: "Synthetic YouTube caption retrieval failed", code: failureCode }), { status: 502 }); }
      throw Error("Unexpected synthetic helper request");
    };
    click("Try again");
    await waitFor(() => app().querySelector("[aria-label='Video import progress']")?.textContent.includes("Synthetic YouTube caption retrieval failed") && [...app().querySelectorAll("button")].some(node => node.textContent === "Try again" && !node.disabled));
    assert.equal(sessions, 1); assert.equal(discoveries, 1); assert.ok(!setup.open, "A running helper's retrieval error must not open installation instructions");
    const find = [...app().querySelectorAll("button")].find(node => node.textContent === "Try again"), statusId = find.getAttribute("aria-describedby");
    assert.ok(input("YouTube URLs").getAttribute("aria-describedby").split(" ").includes(statusId)); assert.ok(app().getElementById(statusId).textContent.includes("Synthetic YouTube")); assert.equal(app().activeElement, find);
    failureCode = "IMPORTER_STOPPED"; click("Try again");
    await waitFor(() => discoveries === 2 && !find.disabled); assert.ok(!setup.open, "A post-session importer failure must not open setup");
    setup.open = true; click("Try again");
    await waitFor(() => discoveries === 3 && !find.disabled); assert.ok(setup.open, "User-opened setup must stay open");
    setup.open = false;
    frame.contentWindow.fetch = async () => new Response("Not found", { status: 404 }); click("Try again");
    await waitFor(() => app().querySelector("[aria-label='Video import progress']")?.textContent.includes("local helper is unavailable") && !find.disabled);
    assert.ok(setup.open, "An unavailable session must open contextual setup");
  } finally { frame.contentWindow.fetch = originalFetch; }
  assert.ok(section.textContent.includes("odin run build.odin -file -- local"));
  assert.ok([...app().querySelectorAll("button")].some(node => node.textContent === "Choose a caption file" && !node.disabled));
  assert.equal(input("Title").value, "Unsaved notes"); assert.equal(input("Source text").value, "Keep this draft while finding video captions.");
  const oldConfirm = frame.contentWindow.confirm; let confirmations = 0;
  try { frame.contentWindow.confirm = () => { confirmations++; return false; }; app().getElementById("close-dialog").click(); assert.ok(app().querySelector("dialog[open]")); assert.equal(confirmations, 1); frame.contentWindow.confirm = () => true; app().getElementById("close-dialog").click(); }
  finally { frame.contentWindow.confirm = oldConfirm; }
});

test("Wiki streaming joins split Unicode and rejects unsafe or incomplete replies", async () => {
  const profile = { endpoint: "http://127.0.0.1:11434", model: "fixture", modelDigest: "a".repeat(64) };
  const input = { role: "extract", system: "Test", input: "{}" };
  const first = { model: "fixture", done: false, message: { role: "assistant", content: '{"text":"😀' } };
  const last = { model: "fixture", done: true, done_reason: "stop", message: { role: "assistant", content: '"}' } };
  let updates = 0;
  const run = (...records) => generate(profile, input, undefined, async (url, options) => {
    const path = new URL(url).pathname;
    if (path === "/api/version") return Response.json({ version: "0.12.6" });
    if (path === "/api/tags") return Response.json({ models: [{ name: profile.model, digest: profile.modelDigest, size: 1 }] });
    if (path === "/api/show") return Response.json({ capabilities: ["completion"], model_info: { "general.architecture": "test", "test.context_length": 8192 } });
    assert.equal(JSON.parse(options.body).stream, true);
    const data = new TextEncoder().encode(records.map(record => JSON.stringify(record)).join("\r\n"));
    const cut = data.indexOf(240) + 1;
    return new Response(new ReadableStream({ start(controller) {
      controller.enqueue(data.slice(0, cut)); controller.enqueue(data.slice(cut)); controller.close();
    } }));
  }, undefined, (...args) => { assert.equal(args.length, 0); updates++; });
  assert.equal(await run(first, last), '{"text":"😀"}'); assert.equal(updates, 2);
  await assert.rejects(run(first), /did not finish/);
  await assert.rejects(run(first, last, last), /did not finish/);
  await assert.rejects(run(first, { ...last, done_reason: "length" }), /did not finish/);
  await assert.rejects(run({ ...first, model: "different" }, last), /did not finish/);
  await assert.rejects(run({ ...first, remote_host: "remote" }, last), /remote/);
  await assert.rejects(run({ ...first, message: { ...first.message, tool_calls: [{}] } }, last), /tool-call/);
  const large = { ...first, message: { ...first.message, content: "x".repeat(70000) } };
  await assert.rejects(run(first, large, large, last), /did not finish/);
  await assert.rejects(run(first, ...Array(16).fill(large), last), /supported bound/);
});

test("Ollama deadlines distinguish model checks, slow Wiki replies, stalled bodies and cancellation", async () => {
  const profile = { endpoint: "http://127.0.0.1:11434", model: "fixture", modelDigest: "b".repeat(64) };
  const original = AbortSignal.timeout;
  let timer, limit, chats = 0;
  AbortSignal.timeout = ms => { limit = ms; timer = new AbortController(); return timer.signal; };
  try {
    for (const mode of ["check", "slow", "stalled", "cancel", "ask"]) {
      const task = new AbortController(), calls = [], role = mode === "ask" ? "ask" : "extract";
      const mock = async (url, { signal }) => {
        const path = new URL(url).pathname;
        calls.push([path, limit]);
        if (path === "/api/version") return Response.json({ version: "0.12.6" });
        if (path === "/api/tags") return Response.json({ models: [{ name: profile.model, digest: profile.modelDigest, size: 1 }] });
        if (path === "/api/show") {
          if (mode === "check") { timer.abort(); throw signal.reason; }
          return Response.json({ capabilities: ["completion"], model_info: { "general.architecture": "test", "test.context_length": 8192 } });
        }
        chats++;
        if (mode === "cancel") { task.abort(); throw signal.reason; }
        if (mode === "stalled") return new Response(new ReadableStream({
          pull(controller) { timer.abort(); controller.error(signal.reason); },
        }));
        // Simulate a reply arriving after the old two-minute cutoff.
        if (mode === "slow" && limit <= 120000) { timer.abort(); throw signal.reason; }
        return Response.json({ model: profile.model, done: true, message: { role: "assistant", content: "{}" } });
      };
      const reply = generate(profile, { role, system: "Test", input: "{}" }, task.signal, mock);
      if (mode === "check") await assert.rejects(reply, /30 seconds.*checking the selected model/);
      else if (mode === "stalled") await assert.rejects(reply, /300 seconds.*model's reply/);
      else if (mode === "cancel") await assert.rejects(reply, /Cancelled/);
      else assert.equal(await reply, "{}");
      const expected = [["/api/version", 30000], ["/api/tags", 30000], ["/api/show", 30000]];
      if (mode !== "check") expected.push(["/api/chat", role === "ask" ? 120000 : 300000]);
      assert.deepEqual(calls, expected);
    }
    assert.equal(chats, 4);
  } finally { AbortSignal.timeout = original; }
});

test("model discovery normalizes localhost and preserves selection across failures and stale replies", async () => {
  const { createModelChoices } = await import("../model-choices.js"), { models, request } = await import("../provider.js");
  const choices = createModelChoices(); assert.equal(choices.available(), false); assert.equal(choices.canSave(), false);
  let requested;
  const list = await models("http://localhost:11434", undefined, async url => { requested = url; return new Response(JSON.stringify({ models: [{ name: "one", digest: "a".repeat(64), size: 1024 }, { name: "two", digest: "b".repeat(64), size: 2048 }] })); });
  assert.equal(requested, "http://127.0.0.1:11434/api/tags");
  for (const invalid of ["https://localhost:11434", "http://localhost.evil:11434", "http://user@localhost:11434", "http://localhost:11434/private", "http://localhost:11434/?key=anything"]) assert.throws(() => endpoint(invalid));
  await choices.refresh("http://localhost:11434", async () => list);
  assert.equal(choices.available(), true); assert.equal(choices.canSave(), false); choices.select("two"); assert.equal(choices.canSave(), true);
  await choices.refresh("http://127.0.0.1:11434", async () => { throw Error("Synthetic SSH tunnel failure"); });
  assert.equal(choices.state.selected, "two"); assert.equal(choices.state.items.length, 2); assert.ok(choices.state.message.includes("retained"));
  choices.changeAddress("http://[::1]:11434"); assert.equal(choices.available(), false); assert.equal(choices.canSave(), false);
  await choices.refresh("http://[::1]:11434", async () => [{ name: "one" }]); assert.equal(choices.state.selected, ""); assert.equal(choices.canSave(), false);
  let release; const late = choices.refresh("http://[::1]:11434", () => new Promise(resolve => { release = resolve; }));
  choices.changeAddress("http://127.0.0.1:11435"); release([{ name: "stale" }]); await late;
  assert.equal(choices.state.items[0].name, "one"); assert.equal(choices.available(), false);
  await choices.refresh("http://127.0.0.1:11435", async () => []); assert.equal(choices.state.items.length, 0); assert.ok(choices.state.message.includes("no local models"));
  await assert.rejects(request("http://127.0.0.1:11434", "/api/tags", undefined, undefined, 1000, async () => new Response("", { status: 403 })), /HTTP 403/);
  await assert.rejects(request("http://127.0.0.1:11434", "/api/tags", undefined, undefined, 1000, async () => new Response("", { status: 404 })), /HTTP 404/);
  let calls = 0; await assert.rejects(models("http://localhost.evil:11434", undefined, async () => { calls++; }), /numeric loopback/); assert.equal(calls, 0);
});

test("rendered Settings enables discovered choices and retains the chosen model after failed refresh", async () => {
  const prototype = frame.contentWindow.Worker.prototype, original = prototype.postMessage;
  let release, address;
  prototype.postMessage = function(message, ...args) {
    if (message.command?.op !== "models") return original.call(this, message, ...args);
    address = message.command.endpoint; const target = this;
    release = reply => target.dispatchEvent(new frame.contentWindow.MessageEvent("message", { data: { requestId: message.requestId, ...reply } }));
  };
  const input = label => app().getElementById([...app().querySelectorAll("label")].find(node => node.textContent === label)?.htmlFor);
  try {
    click("Settings"); await waitFor(() => input("Installed model"));
    const model = input("Installed model"), find = [...app().querySelectorAll("button")].find(node => node.textContent === "Find installed models"), save = [...app().querySelectorAll("button")].find(node => node.textContent === "Save assistant");
    const status = app().getElementById(model.getAttribute("aria-describedby"));
    assert.ok(model.disabled && save.disabled); assert.equal(model.options[0].textContent, "Find installed models first");
    fill("Local Ollama address", "http://localhost:11434"); fill("Context size", "16384");
    click("Find installed models"); await waitFor(() => release); assert.equal(address, "http://127.0.0.1:11434"); assert.ok(status.textContent.includes("Finding"));
    release({ result: [{ name: "one" }, { name: "two" }] }); release = null;
    await waitFor(() => !model.disabled); assert.equal(model.options.length, 3); assert.equal(model.value, ""); assert.ok(save.disabled);
    model.value = "two"; model.dispatchEvent(new frame.contentWindow.Event("change", { bubbles: true })); assert.ok(!save.disabled);
    click("Find installed models"); await waitFor(() => release); release({ error: "Synthetic SSH tunnel failure" }); release = null;
    await waitFor(() => !find.disabled); assert.equal(model.value, "two"); assert.equal(model.options.length, 3); assert.ok(!model.disabled && !save.disabled); assert.ok(status.textContent.includes("retained")); assert.equal(input("Context size").value, "16384"); assert.equal(app().activeElement, find);
    click("Find installed models"); await waitFor(() => release); release({ result: [{ name: "one" }] }); release = null;
    await waitFor(() => !find.disabled); assert.equal(model.value, ""); assert.ok(save.disabled);
    fill("Local Ollama address", "http://127.0.0.1:11435"); assert.ok(model.disabled && save.disabled); assert.ok(status.textContent.includes("Previous models belong"));
  } finally {
    prototype.postMessage = original;
    const previous = frame.contentWindow.confirm; frame.contentWindow.confirm = () => true;
    app().getElementById("close-dialog").click(); frame.contentWindow.confirm = previous;
  }
});

test("rendered Include all preserves edits across pending saves and reload, with exact-count publication", async () => {
  const store = await openStore();
  let release, prototype, originalPost;
  try {
    const snapshot = await store.snapshot(), engine = await createEngine(await wasmReady()); engine.load(snapshot.files, snapshot.revision);
    const vaultId = engine.command({ op: "status" }).result.id;
    const command = (op, args = {}) => ({ op, id: crypto.randomUUID(), now: "2026-12-11T12:00:00Z", vaultId, ...args });
    const commit = async (input, output = engine.command(input)) => {
      const saved = await store.commit(output, input.id); engine.command({ op: "commit", id: input.id, revision: saved.revision }); return output.result;
    };
    const quotes = ["First finding retains its scope.", "Second finding preserves its limits.", "Third finding needs explicit review."];
    const source = await commit(command("intake", { title: "Bulk review evidence", fileName: "bulk.txt", original: toBase64(new TextEncoder().encode(quotes.join("\n\n"))) }));
    const request = command("compile", { sourceHash: source.id, expectedRevision: (await store.snapshot()).revision, inputBudget: 24000, responses: [] });
    let reviewId;
    for (let turn = 0; turn < 10; turn++) {
      const output = engine.command(request);
      if (!output.request) { reviewId = (await commit(request, output)).id; break; }
      request.capture = output.capture;
      const { role, input } = output.request, context = JSON.parse(input); let reply;
      if (role === "extract") reply = { claims: quotes.map(quote => ({ claim: quote, quote })) };
      else if (role === "consolidate") reply = { groups: quotes.map((_, index) => ({ title: `Bulk finding ${index + 1}`, type: "concept", tags: [], claimIds: [index] })) };
      else if (role === "integrate") reply = { decisions: quotes.map((_, group) => ({ group, action: "new", pageId: null })) };
      else reply = { paragraphs: context.evidence.map(item => ({ text: item.claim, evidenceIds: [item.id], operation: "append" })), links: [] };
      request.responses.push({ ...output.request, reply: JSON.stringify(reply) });
    }
    assert.ok(reviewId, "Synthetic multi-change review must be created");
    const review = engine.command({ op: "review", reviewId }).result;
    const draft = review.draft.map((item, index) => ({ ...item, decision: ["pending", "exclude", "include"][index] }));
    draft[0].citations = [{ ...review.changes[0].page.citations[0], claim: "First finding" }];
    draft[2].citations = [];
    await commit(command("draft", { reviewId, version: review.version, reviewHash: review.reviewHash, draft }));
    const restored = await createEngine(await wasmReady());
    restored.importArchive(engine.exportArchive());
    await store.replace(restored.files(), (await store.snapshot()).revision);
    const before = await store.snapshot();
    frame.contentWindow.location.hash = `#review/${reviewId}`; frame.contentWindow.__bulkReload = true; frame.contentWindow.location.reload();
    const choices = () => [...app().querySelectorAll("label")].filter(node => node.textContent === "Include this change").map(node => node.control);
    const editors = () => [...app().querySelectorAll("label")].filter(node => node.textContent === "Page text").map(node => node.control);
    await waitFor(() => !frame.contentWindow.__bulkReload && app()?.getElementById("content")?.dataset.startup === "ready" && choices().length === 3, "Open three-change review");
    function checkEvidence() {
      const groups = app().querySelectorAll("main [data-review-evidence]");
      assert.equal(groups[0].querySelector("p").textContent, "First finding");
      assert.equal(groups[0].querySelector("blockquote").textContent, quotes[0]);
      assert.ok(groups[0].querySelector("a").hash.includes(source.id));
      assert.equal(groups[1].querySelector("blockquote").textContent, quotes[1]);
      assert.ok(groups[2].textContent.includes("All original citations removed"));
      assert.equal(groups[2].querySelector("a"), null);
    }
    checkEvidence();
    assert.deepEqual(choices().map(node => node.value), ["pending", "exclude", "include"]);
    const all = [...app().querySelectorAll("button")].find(node => node.textContent === "Include all"); assert.ok(all);
    assert.equal(app().getElementById(all.getAttribute("aria-describedby")).getAttribute("role"), "status");
    prototype = frame.contentWindow.Worker.prototype; originalPost = prototype.postMessage;
    const saves = [];
    prototype.postMessage = function(message, ...args) {
      if (message.command?.op !== "draft") return originalPost.call(this, message, ...args);
      saves.push(message.command);
      if (saves.length === 1) { const target = this; release = () => { release = null; originalPost.call(target, message, ...args); }; }
      else return originalPost.call(this, message, ...args);
    };
    const edit = text => { editors()[0].value = text; editors()[0].dispatchEvent(new frame.contentWindow.Event("input", { bubbles: true })); };
    edit(quotes[0] + "\n\n## Earlier edit");
    await waitFor(() => release, "Hold the earlier autosave before storage");
    all.focus(); click("Include all"); assert.deepEqual(choices().map(node => node.value), ["include", "include", "include"]);
    const latest = quotes[0] + "\n\n## Retained latest edit"; editors()[0].focus(); edit(latest);
    assert.equal(saves.length, 1, "Bulk choice must wait for the in-flight save"); release();
    await waitFor(() => !all.disabled && app().querySelector("main [role=status]")?.textContent === "Draft saved", "Bulk choices and newer edit saved");
    assert.equal(saves.length, 2); assert.deepEqual(saves[1].draft.map(item => item.decision), ["include", "include", "include"]); assert.equal(saves[1].draft[0].body, latest);
    assertFocus(editors()[0], "Save completion preserves later editor focus");
    // The native button can lose focus while disabled; check the completed action.
    all.focus(); click("Include all"); await waitFor(() => !all.disabled, "Repeated bulk choice completes");
    assertFocus(all, "Completed bulk choice restores keyboard context"); assert.equal(saves.length, 2);
    prototype.postMessage = originalPost; prototype = null;
    const saved = await store.snapshot(); engine.load(saved.files, saved.revision);
    const savedReview = engine.command({ op: "review", reviewId }).result;
    assert.deepEqual(savedReview.draft.map(item => item.decision), ["include", "include", "include"]); assert.equal(savedReview.draft[0].body, latest);
    assert.equal(savedReview.status, "pending");
    for (const [path, raw] of before.files) if (path.startsWith("notes/") || path.startsWith("sources/")) assert.equal(saved.files.get(path), raw);
    frame.contentWindow.__bulkReload = true; frame.contentWindow.location.reload();
    await waitFor(() => !frame.contentWindow.__bulkReload && app()?.getElementById("content")?.dataset.startup === "ready" && choices().length === 3, "Reload bulk choices");
    assert.deepEqual(choices().map(node => node.value), ["include", "include", "include"]); assert.equal(editors()[0].value, latest);
    choices()[2].value = "exclude"; choices()[2].dispatchEvent(new frame.contentWindow.Event("input", { bubbles: true }));
    click("Publish selected"); await waitFor(() => app().querySelector("dialog[open]") && app().getElementById("dialog-title").textContent === "Publish Wiki changes");
    fill("Type APPLY 2 CHANGES", "APPLY 3 CHANGES"); click("Confirm");
    await waitFor(() => app().getElementById("dialog-error").textContent.includes("APPLY 2 CHANGES"));
    const unpublished = await store.snapshot(); engine.load(unpublished.files, unpublished.revision);
    assert.equal(engine.command({ op: "review", reviewId }).result.status, "pending");
    for (const [path, raw] of before.files) if (path.startsWith("notes/")) assert.equal(unpublished.files.get(path), raw);
    fill("Type APPLY 2 CHANGES", "APPLY 2 CHANGES"); click("Confirm");
    await waitFor(() => !app().querySelector("dialog[open]") && frame.contentWindow.location.hash === "#reviews", "Publish selected bulk choices");
    const published = await store.snapshot(); engine.load(published.files, published.revision);
    const titles = engine.command({ op: "library", kind: "page" }).result.items.map(item => item.title);
    assert.ok(titles.includes("Bulk finding 1") && titles.includes("Bulk finding 2") && !titles.includes("Bulk finding 3"));
    assert.equal(engine.command({ op: "review", reviewId }).result.status, "applied");
    frame.contentWindow.location.hash = `#review/${reviewId}`;
    await waitFor(() => choices().length === 3 && choices().every(node => node.disabled), "Open published bulk review");
    checkEvidence();
    const page = engine.command({ op: "library", kind: "page" }).result.items.find(item => item.title === "Bulk finding 1");
    assert.equal(engine.command({ op: "item", kind: "page", itemId: page.id }).result.citations[0].claim, "First finding");
    assert.ok(![...app().querySelectorAll("button")].some(node => node.textContent === "Include all"));
  } finally { if (release) release(); if (prototype) prototype.postMessage = originalPost; store.close(); }
});

test("closing backup confirmation releases the inspected preview", async () => {
  const win = frame.contentWindow, prototype = win.Worker.prototype, post = prototype.postMessage;
  const engine = await createEngine(await wasmReady()), id = crypto.randomUUID();
  engine.command({ op: "init", id, vaultId: crypto.randomUUID(), now: "2026-12-20T12:00:00Z" });
  engine.command({ op: "commit", id, revision: 1 });
  let discarded = false;
  prototype.postMessage = function(message, ...args) {
    if (message.command.op === "discard-backup") {
      const receive = event => {
        if (event.data.requestId !== message.requestId) return;
        this.removeEventListener("message", receive);
        discarded = event.data.result === true;
      };
      this.addEventListener("message", receive);
    }
    return post.call(this, message, ...args);
  };
  try {
    click("Settings"); await waitFor(() => app().querySelector("dialog[open] input[type=file]"));
    const transfer = new win.DataTransfer();
    transfer.items.add(new win.File([engine.exportArchive()], "synthetic.tar"));
    app().querySelector("dialog input[type=file]").files = transfer.files;
    click("Inspect backup");
    await waitFor(() => app().getElementById("dialog-title").textContent === "Restore library");
    app().getElementById("close-dialog").click();
    await waitFor(() => discarded && !app().querySelector("dialog[open]"), "Release inspected engine");
  } finally { prototype.postMessage = post; }
});

test("video capture conflict with a replacement library releases the dialog and preserves input", async () => {
  const win = frame.contentWindow, prototype = win.Worker.prototype, post = prototype.postMessage;
  const fetcher = win.fetch, confirm = win.confirm, replacement = crypto.randomUUID();
  const metadata = JSON.stringify({ id: "dQw4w9WgXcQ", title: "Synthetic", requested_subtitles: { en: { ext: "vtt" } },
    subtitles: { en: [{ ext: "vtt", url: "https://captions.example/en" }] } });
  let conflict = false;
  win.fetch = async url => {
    const path = new URL(url).pathname;
    if (path === "/api/local/session") return new Response(JSON.stringify({ ok: true, result: { token: "a".repeat(64), formatVersion: 1 } }));
    if (path === "/api/local/discover" || path === "/api/local/capture")
      return new Response(JSON.stringify({ ok: true, result: { metadata, fileName: "dQw4w9WgXcQ.en.vtt", original: "V0VCVlRU" } }));
    throw Error("Unexpected helper request");
  };
  prototype.postMessage = function(message, ...args) {
    const { requestId, command } = message;
    const reply = data => queueMicrotask(() => this.dispatchEvent(new win.MessageEvent("message", { data: { requestId, ...data } })));
    if (command.op === "youtube-cache") return reply({ result: null });
    if (command.op === "youtube-capture") { conflict = true; return reply({ error: "Another tab changed the library" }); }
    if (command.op === "library" && conflict) return reply({ result: { id: replacement, items: [], page: 0, total: 0, pending: 0 } });
    return post.call(this, message, ...args);
  };
  try {
    click("Add source"); fill("Source text", "Keep this text");
    app().querySelector("dialog details").open = true;
    fill("YouTube URLs", "https://youtu.be/dQw4w9WgXcQ"); fill("Caption language", "en");
    click("Find transcripts");
    const control = title => [...app().querySelectorAll("dialog button")].find(node => node.textContent === title);
    await waitFor(() => control("Import captions from 1 video") && !control("Import captions from 1 video").disabled);
    click("Import captions from 1 video");
    await waitFor(() => conflict && app().querySelector("[aria-label='Video import progress']").textContent.includes("library changed"));
    const input = labelledField("Source text");
    assert.equal(input.value, "Keep this text"); assert.ok(!input.disabled);
    assert.ok(control("Find transcripts").disabled && control("Retry 1 failed").disabled);
    assertFocus(app().getElementById("close-dialog"), "Return to the available close control");
    win.confirm = () => true;
    app().getElementById("close-dialog").click();
    assert.ok(!app().querySelector("dialog[open]"));
  } finally { win.fetch = fetcher; win.confirm = confirm; prototype.postMessage = post; }
  win.__afterConflict = true; win.location.reload();
  await waitFor(() => !frame.contentWindow.__afterConflict && app()?.getElementById("content")?.dataset.startup === "ready");
});

test("rendered missing receipt releases the original form without resubmission", async () => {
  const win = frame.contentWindow, prototype = win.Worker.prototype, post = prototype.postMessage, confirm = win.confirm;
  let writes = 0;
  prototype.postMessage = function(message, ...args) {
    const { requestId, command } = message;
    if (command.op !== "intake") return post.call(this, message, ...args);
    writes++;
    queueMicrotask(() => this.dispatchEvent(new win.MessageEvent("message", { data: {
      requestId, code: "UNCERTAIN", operationId: command.id, error: "Interrupted",
    } })));
  };
  try {
    click("Add source"); fill("Title", "Unknown outcome"); fill("Source text", "Keep this text");
    const input = labelledField("Source text");
    click("Add to library");
    await waitFor(() => app().querySelector("dialog [role=alert] button"));
    assert.ok(input.disabled);
    click("Check whether it saved");
    await waitFor(() => [...app().querySelectorAll("dialog button")].some(node => node.textContent === "Keep input and stop waiting" && !node.hidden));
    click("Keep input and stop waiting");
    await waitFor(() => !input.disabled && app().getElementById("dialog-error").textContent.includes("outcome unknown"));
    assert.equal(input.value, "Keep this text");
    const submit = [...app().querySelectorAll("dialog button")].find(node => node.textContent === "Add to library");
    submit.click(); await waitFor(() => !submit.disabled);
    assert.equal(writes, 1); assert.equal(input.value, "Keep this text");
    win.confirm = () => true;
    app().getElementById("close-dialog").click();
    assert.ok(!app().querySelector("dialog[open]"));
    assert.equal(canClose(), false, "An unresolved save remains protected after the form closes");
  } finally { prototype.postMessage = post; win.confirm = confirm; }
});

async function emptyApplicationDatabase() {
  if (!navigator.storage?.getDirectory)
    throw Error("These checks need OPFS. Use a fresh disposable browser profile with file storage enabled.");
  const root = await navigator.storage.getDirectory();
  for await (const name of root.keys()) if (name === DB_NAME) return false;
  return true;
}
document.getElementById("run").onclick=async()=>{
  const button=document.getElementById("run"),status=document.getElementById("status");button.disabled=true;
  try {
    if (!await emptyApplicationDatabase()) throw Error("This origin already has library data. No tests ran. Use a fresh private window and the temporary test origin.");
    let passed=0;
    for(const item of cases){
      status.textContent="Running: "+item.name;
      const row=document.createElement("li");row.textContent=item.name+"…";document.getElementById("results").append(row);
      try{await item.run();row.textContent="PASS: "+item.name;passed++;}
      catch(error){row.className="failed";row.textContent="FAIL: "+item.name+" — "+error.message;throw error;}
    }
    status.textContent=`PASS: ${passed} browser checks. Inspect the embedded app and complete the manual accessibility checks.`;
    document.documentElement.dataset.result="passed";
  }catch(error){status.textContent="STOPPED: "+error.message;document.documentElement.dataset.result="failed";}
};
