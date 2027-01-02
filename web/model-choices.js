import { endpoint } from "./provider.js";

/** Selection ownership and request lifetimes; transport stays in the worker. */
export function createModelChoices(profile, instruction = "Choose one, then save.") {
  let serial = 0;
  const state = { items: profile ? [{ name: profile.model, digest: profile.modelDigest }] : [], selected: profile?.model ?? "", address: profile?.endpoint ?? "http://127.0.0.1:11434", optionsAddress: "", loading: false, message: "Find installed models to load the list." };
  const canonical = value => { try { return endpoint(value); } catch { return ""; } };
  state.optionsAddress = profile ? canonical(profile.endpoint) : "";
  const available = () => !!canonical(state.address) && canonical(state.address) === state.optionsAddress && state.items.length > 0 && !state.loading;
  const canSave = () => available() && state.items.some(item => item.name === state.selected);
  const changeAddress = value => {
    serial++; state.loading = false; state.address = value;
    state.message = available() ? `${state.items.length} installed model${state.items.length === 1 ? "" : "s"}.` : state.items.length ? `Previous models belong to ${state.optionsAddress}. Find installed models for this address.` : "Find installed models to load the list.";
  };
  const select = value => { state.selected = state.items.some(item => item.name === value) ? value : ""; };
  const refresh = async (value, load) => {
    changeAddress(value); const request = ++serial, address = canonical(value);
    if (!address) { try { endpoint(value); } catch (error) { state.message = error.message; } return; }
    state.loading = true; state.message = "Finding installed models…";
    try {
      const items = await load(address);
      if (request !== serial) return;
      if (!Array.isArray(items)) throw Error("Ollama returned an invalid model list");
      const selected = state.selected;
      state.items = items; state.optionsAddress = address;
      state.selected = items.some(item => item.name === selected) ? selected : "";
      state.message = items.length ? `${items.length} installed model${items.length === 1 ? "" : "s"}. ${instruction}` : "Ollama returned no local models. Your address and other settings are kept.";
    } catch (error) {
      if (request !== serial) return;
      state.message = `${error.message} ${state.items.length ? `Previous selection retained for ${state.optionsAddress}.` : "Your settings are kept."}`;
    } finally { if (request === serial) state.loading = false; }
  };
  return { state, available, canSave, changeAddress, select, refresh };
}
