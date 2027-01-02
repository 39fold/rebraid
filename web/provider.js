const bytes = value => new TextEncoder().encode(value).length;
export function endpoint(value) {
  let url; try { url = new URL(value); } catch { throw Error("Enter a local Ollama address such as http://127.0.0.1:11434"); }
  if (url.hostname === "localhost") url.hostname = "127.0.0.1";
  if (url.protocol !== "http:" || url.port === "0" || !["127.0.0.1", "[::1]"].includes(url.hostname) || url.username || url.password || url.search || url.hash || url.pathname !== "/")
    throw Error("Use numeric loopback HTTP for this local assistant");
  return url.origin;
}
function remote(value) {
  return ["remote_host", "remote_model", "cloud_model"].some(key => key in value && value[key] !== "" && value[key] !== false && value[key] !== null);
}
export async function request(base, path, body, signal, timeout = 15000, fetcher = fetch, onData) {
  const combined = AbortSignal.any([...(signal ? [signal] : []), AbortSignal.timeout(timeout)]);
  const address = endpoint(base) + path;
  let response;
  try {
    response = await fetcher(address, { method: body === undefined ? "GET" : "POST", body: body === undefined ? undefined : JSON.stringify(body), headers: body === undefined ? {} : { "Content-Type": "application/json" }, signal: combined, credentials: "omit", redirect: "error", cache: "no-store", referrerPolicy: "no-referrer" });
    const result = await readResponse(response, path === "/api/chat" ? body : null, onData);
    combined.throwIfAborted();
    return result;
  } catch (error) {
    if (signal?.aborted) throw Error("Cancelled; no new proposal was saved");
    if (!combined.aborted) {
      if (response) throw error;
      throw Error("Cannot reach Ollama. Check Ollama and the SSH tunnel; the browser may also be blocking this page's origin or local-network access.");
    }
    const action = {
      "/api/version": "checking the Ollama server",
      "/api/tags": "listing installed models",
      "/api/show": "checking the selected model",
      "/api/chat": "waiting for the model's reply",
      "/api/embed": "creating Wiki embeddings",
    }[path] ?? "waiting for Ollama";
    throw Object.assign(Error(`Timed out after ${timeout / 1000} seconds while ${action}. Check that Ollama is reachable and has finished other work before trying again.`), { code: "TIMEOUT" });
  }
}

async function readResponse(response, chat, onData) {
  if (!response.ok) {
    if (response.status === 403) throw Error("Ollama rejected this page (HTTP 403). Check its allowed origins and browser local-network permission.");
    if (response.status === 404) throw Error("The Ollama API was not found at this address (HTTP 404).");
    throw Error(`Ollama could not complete the request (HTTP ${response.status}).`);
  }
  if (!response.body) throw Error("Ollama returned an empty response");
  const reader = response.body.getReader(), chunks = []; let size = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.length;
      if (size > 2 ** 20) throw Error("The assistant response exceeds its supported bound");
      chunks.push(value);
      if (value.length) onData?.();
    }
  } finally { await reader.cancel().catch(() => {}); }
  // Decode once so network boundaries can split a UTF-8 scalar or a JSON line.
  const output = new Uint8Array(size); let offset = 0;
  for (const chunk of chunks) { output.set(chunk, offset); offset += chunk.length; }
  let text;
  try { text = new TextDecoder("utf-8", { fatal: true }).decode(output); }
  catch { throw Error("The assistant returned invalid JSON"); }
  if (!chat) return parseObject(text);

  // Only activity crosses the worker boundary before a complete, checked reply.
  let content = "", finished = false;
  for (const line of chat.stream ? text.split("\n") : [text]) {
    if (!line.trim()) continue;
    const part = parseObject(line);
    if (finished || part.model !== chat.model || typeof part.done !== "boolean" ||
        (part.done_reason && (!part.done || part.done_reason !== "stop")) ||
        part.message?.role !== "assistant" || typeof part.message.content !== "string")
      throw Error("The assistant did not finish a valid answer; no proposal was accepted");
    if ("tool_calls" in part.message && (!Array.isArray(part.message.tool_calls) || part.message.tool_calls.length))
      throw Error("The assistant returned an invalid tool-call field");
    content += part.message.content;
    finished = part.done;
  }
  if (!finished || bytes(content) > 128 * 1024)
    throw Error("The assistant did not finish a valid answer; no proposal was accepted");
  return content;
}

function parseObject(text) {
  let value; try { value = JSON.parse(text); } catch { throw Error("The assistant returned invalid JSON"); }
  if (!value || typeof value !== "object" || Array.isArray(value) || value.error || remote(value)) throw Error("The assistant returned an unsupported or remote response");
  return value;
}
export async function models(base, signal, fetcher, timeout = 15000) {
  const value = await request(base, "/api/tags", undefined, signal, timeout, fetcher);
  if (!Array.isArray(value.models) || value.models.length > 256) throw Error("The installed model list is invalid");
  const seen = new Set();
  return value.models.filter(item => {
    if (!item || typeof item !== "object" || typeof item.name !== "string" || !/^[A-Za-z0-9][A-Za-z0-9._:/-]{0,199}$/.test(item.name) || seen.has(item.name) || !/^[a-f0-9]{64}$/.test(item.digest) || !Number.isSafeInteger(item.size) || item.size < 0) throw Error("An installed model descriptor is invalid");
    seen.add(item.name); return !remote(item) && !/(?:cloud|remote)(?:$|[-:])/i.test(item.name);
  }).map(({ name, digest }) => ({ name, digest }));
}
async function inspectModel(profile, signal, fetcher, timeout) {
  const base = endpoint(profile?.endpoint);
  const version = await request(base, "/api/version", undefined, signal, timeout, fetcher);
  const parts = /^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$/.exec(version.version);
  if (!parts || !(+parts[1] > 0 || +parts[2] > 12 || +parts[2] === 12 && +parts[3] >= 6)) throw Error("Use stable Ollama 0.12.6 or newer to prevent silent context truncation");
  const installed = (await models(base, signal, fetcher, timeout)).find(item => item.name === profile.model);
  if (!installed || profile.modelDigest && installed.digest !== profile.modelDigest) throw Error("This model is missing or changed. Check your assistant selection again.");
  const info = await request(base, "/api/show", { model: profile.model }, signal, timeout, fetcher);
  const capacity = info.model_info?.[info.model_info?.["general.architecture"] + ".context_length"];
  return { base, installed, info, capacity };
}
export async function check(profile, signal, fetcher, timeout = 15000) {
  const context = profile?.context ?? 8192;
  if (!Number.isInteger(context) || context < 4096 || context > 32768 || typeof profile?.model !== "string") throw Error("Choose an installed model and a context of 4096–32768");
  const { base, installed, info, capacity } = await inspectModel(profile, signal, fetcher, timeout);
  if (!Array.isArray(info.capabilities) || !info.capabilities.includes("completion") || !Number.isSafeInteger(capacity) || capacity < context) throw Error("This model does not advertise enough context for the selected request size");
  return { endpoint: base, model: profile.model, modelDigest: installed.digest, context, inputBudget: context - Math.min(4096, Math.floor(context / 3)) - 1024 };
}

export async function checkEmbedding(profile, signal, fetcher) {
  if (!/^[a-f0-9]{64}$/.test(profile?.modelDigest)) throw Error("Find installed models and choose a local embedding model.");
  const { base, installed, info, capacity } = await inspectModel(profile, signal, fetcher, 30000);
  const dimensions = info.model_info?.[info.model_info?.["general.architecture"] + ".embedding_length"];
  if (!Array.isArray(info.capabilities) || !info.capabilities.includes("embedding") ||
      !Number.isSafeInteger(capacity) || capacity < 1 ||
      !Number.isSafeInteger(dimensions) || dimensions < 1 || dimensions > 4096)
    throw Error("Choose a local embedding model with a known context and up to 4,096 dimensions.");
  return { endpoint: base, model: installed.name, modelDigest: installed.digest, dimensions };
}

// An entire page is accepted together. Vectors are packed in passage order as
// little-endian floats, independent of the architecture running this browser.
export async function embedPage(profile, texts, signal, guard, fetcher) {
  if (!texts.length || texts.length > 16) throw Error("This Wiki page exceeds the embedding limit.");
  const { endpoint, model, dimensions, modelDigest } = profile;
  const vectors = new Uint8Array(texts.length * dimensions * 4);
  const view = new DataView(vectors.buffer);
  const verifyModel = async () => {
    const installed = await models(endpoint, signal, fetcher, 30000);
    if (!installed.some(item => item.name === model && item.digest === modelDigest))
      throw Error("The embedding model changed. Find installed models and choose it again.");
  };
  await verifyModel();
  for (let offset = 0; offset < texts.length; offset += 4) {
    const input = texts.slice(offset, offset + 4);
    await guard();
    const result = await request(endpoint, "/api/embed", { model, input, truncate: false }, signal, 120000, fetcher);
    if (result.model !== model || !Array.isArray(result.embeddings) || result.embeddings.length !== input.length)
      throw Error("Ollama returned an incomplete set of embeddings.");
    for (const [i, vector] of result.embeddings.entries()) {
      if (!Array.isArray(vector) || vector.length !== dimensions ||
          !vector.every(n => Number.isFinite(n) && Number.isFinite(Math.fround(n))) ||
          !vector.some(n => Math.fround(n) !== 0))
        throw Error("Ollama returned an invalid embedding vector.");
      vector.forEach((n, j) => view.setFloat32(((offset + i) * dimensions + j) * 4, n, true));
    }
    await verifyModel();
  }
  return { vectors, chunks: texts.length };
}
// Claim IDs are global to this compilation. Later batches can have gaps and
// need not contain zero. Constrain both attempts to the IDs Odin supplied.
function groupingFormat({ candidates, maxGroups }) {
  const ids = [...new Set(candidates.flatMap(candidate => candidate.claimIds))];
  const group = {
    type: "object", additionalProperties: false, required: ["title", "type", "claimIds"],
    properties: {
      title: { type: "string", minLength: 1, maxLength: 120 },
      type: { type: "string", enum: ["concept", "entity", "synthesis"] },
      tags: { type: "array", maxItems: 12, items: { type: "string", minLength: 1, maxLength: 64 } },
      claimIds: { type: "array", minItems: 1, maxItems: Math.min(4, ids.length), items: { type: "integer", enum: ids } },
    },
  };
  return {
    type: "object", additionalProperties: false, required: ["groups"],
    properties: { groups: { type: "array", minItems: 1, maxItems: maxGroups, items: group } },
  };
}

// The worker's overall deadline and Cancel also cover these checks.
export function checkForTask(profile, signal, fetcher) {
  return check(profile, signal, fetcher, 30000);
}

export async function generate(profile, input, signal, fetcher, beforeChat, onData) {
  const checked = await checkForTask(profile, signal, fetcher);
  if (bytes(input.system) + bytes(input.input) > checked.inputBudget) throw Error("This evidence exceeds the checked context allowance. Nothing was truncated.");
  // Wiki generation can spend up to half of the worker's ten-minute budget
  // on a slow step. The task deadline still covers all steps and corrections.
  const stream = input.role !== "ask";
  const timeout = stream ? 300000 : 120000;
  const format = input.role === "consolidate" ? groupingFormat(JSON.parse(input.input)) : "json";
  // The provider checks above can outlive the library snapshot.
  if (beforeChat) await beforeChat();
  const content = await request(checked.endpoint, "/api/chat", { model: checked.model, messages: [{ role: "system", content: input.system }, { role: "user", content: input.input }], stream, think: false, truncate: false, shift: false, format, options: { num_ctx: checked.context, num_predict: Math.min(4096, Math.floor(checked.context / 3)), temperature: 0 } }, signal, timeout, fetcher, onData);
  try { const parsed = JSON.parse(content); if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw Error(); } catch { throw Error("The assistant did not return the required structured answer"); }
  if (signal?.aborted) throw Error("Cancelled; no new proposal was saved");
  return content;
}
