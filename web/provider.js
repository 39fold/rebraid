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
export async function request(base, path, body, signal, timeout = 15000, fetcher = fetch) {
  const combined = AbortSignal.any([...(signal ? [signal] : []), AbortSignal.timeout(timeout)]);
  const address = endpoint(base) + path;
  let response;
  try { response = await fetcher(address, { method: body === undefined ? "GET" : "POST", body: body === undefined ? undefined : JSON.stringify(body), headers: body === undefined ? {} : { "Content-Type": "application/json" }, signal: combined, credentials: "omit", redirect: "error", cache: "no-store", referrerPolicy: "no-referrer" }); }
  catch (error) { if (combined.aborted) throw Error(signal?.aborted ? "Cancelled; no new proposal was saved" : "The assistant reached its time limit"); throw Error("Cannot reach Ollama. Check Ollama and the SSH tunnel; the browser may also be blocking this page's origin or local-network access."); }
  if (!response.ok) {
    if (response.status === 403) throw Error("Ollama rejected this page (HTTP 403). Check its allowed origins and browser local-network permission.");
    if (response.status === 404) throw Error("The Ollama API was not found at this address (HTTP 404).");
    throw Error(`Ollama could not complete the request (HTTP ${response.status}).`);
  }
  if (!response.body) throw Error("Ollama returned an empty response");
  const reader = response.body.getReader(), chunks = []; let size = 0;
  try { for (;;) { const { done, value } = await reader.read(); if (done) break; size += value.length; if (size > 2 ** 20) throw Error("The assistant response exceeds its supported bound"); chunks.push(value); } }
  finally { await reader.cancel().catch(() => {}); }
  const output = new Uint8Array(size); let offset = 0; for (const chunk of chunks) { output.set(chunk, offset); offset += chunk.length; }
  let value; try { value = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(output)); } catch { throw Error("The assistant returned invalid JSON"); }
  if (!value || typeof value !== "object" || Array.isArray(value) || value.error || remote(value)) throw Error("The assistant returned an unsupported or remote response");
  return value;
}
export async function models(base, signal, fetcher) {
  const value = await request(base, "/api/tags", undefined, signal, 15000, fetcher);
  if (!Array.isArray(value.models) || value.models.length > 256) throw Error("The installed model list is invalid");
  const seen = new Set();
  return value.models.filter(item => {
    if (!item || typeof item !== "object" || typeof item.name !== "string" || !/^[A-Za-z0-9][A-Za-z0-9._:/-]{0,199}$/.test(item.name) || seen.has(item.name) || !/^[a-f0-9]{64}$/.test(item.digest) || !Number.isSafeInteger(item.size) || item.size < 0) throw Error("An installed model descriptor is invalid");
    seen.add(item.name); return !remote(item) && !/(?:cloud|remote)(?:$|[-:])/i.test(item.name);
  }).map(({ name, digest }) => ({ name, digest }));
}
export async function check(profile, signal, fetcher) {
  const base = endpoint(profile?.endpoint), context = profile.context ?? 8192;
  if (!Number.isInteger(context) || context < 4096 || context > 32768 || typeof profile.model !== "string") throw Error("Choose an installed model and a context of 4096–32768");
  const version = await request(base, "/api/version", undefined, signal, 15000, fetcher);
  const parts = /^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$/.exec(version.version);
  if (!parts || !(+parts[1] > 0 || +parts[2] > 12 || +parts[2] === 12 && +parts[3] >= 6)) throw Error("Use stable Ollama 0.12.6 or newer to prevent silent context truncation");
  const installed = (await models(base, signal, fetcher)).find(item => item.name === profile.model);
  if (!installed || profile.modelDigest && installed.digest !== profile.modelDigest) throw Error("This model is missing or changed. Check your assistant selection again.");
  const info = await request(base, "/api/show", { model: profile.model }, signal, 15000, fetcher);
  const capacity = info.model_info?.[info.model_info?.["general.architecture"] + ".context_length"];
  if (!Array.isArray(info.capabilities) || !info.capabilities.includes("completion") || !Number.isSafeInteger(capacity) || capacity < context) throw Error("This model does not advertise enough context for the selected request size");
  return { endpoint: base, model: profile.model, modelDigest: installed.digest, context, inputBudget: context - Math.min(4096, Math.floor(context / 3)) - 1024 };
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

export async function generate(profile, input, signal, fetcher, beforeChat) {
  const checked = await check(profile, signal, fetcher);
  if (bytes(input.system) + bytes(input.input) > checked.inputBudget) throw Error("This evidence exceeds the checked context allowance. Nothing was truncated.");
  const format = input.role === "consolidate" ? groupingFormat(JSON.parse(input.input)) : "json";
  // The provider checks above can outlive the library snapshot.
  if (beforeChat) await beforeChat();
  const output = await request(checked.endpoint, "/api/chat", { model: checked.model, messages: [{ role: "system", content: input.system }, { role: "user", content: input.input }], stream: false, think: false, truncate: false, shift: false, format, options: { num_ctx: checked.context, num_predict: Math.min(4096, Math.floor(checked.context / 3)), temperature: 0 } }, signal, 120000, fetcher);
  if (output.model !== checked.model || output.done !== true || output.done_reason && output.done_reason !== "stop" || output.message?.role !== "assistant" || typeof output.message.content !== "string" || bytes(output.message.content) > 128 * 1024 || output.message.tool_calls?.length)
    throw Error("The assistant did not finish a valid answer; no proposal was accepted");
  if ("tool_calls" in output.message && !Array.isArray(output.message.tool_calls)) throw Error("The assistant returned an invalid tool-call field");
  try { const parsed = JSON.parse(output.message.content); if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw Error(); } catch { throw Error("The assistant did not return the required structured answer"); }
  if (signal?.aborted) throw Error("Cancelled; no new proposal was saved");
  return output.message.content;
}
