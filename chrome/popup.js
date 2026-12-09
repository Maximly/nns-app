// nns-app popup: import .nnsweb bundles, pick a profile, connect/disconnect.
"use strict";

const $ = (id) => document.getElementById(id);

function findProfile(profiles, id) {
  return (profiles || []).find((p) => p.id === id);
}

function validBundle(data) {
  if (!data || data.format !== "nnsweb") return "not an nnsweb bundle";
  const endpoint = data.endpoint || {};
  const auth = data.auth || {};
  if (typeof endpoint.host !== "string" || !endpoint.host)
    return "bundle endpoint host is invalid";
  if (!Number.isInteger(endpoint.port) || endpoint.port < 1 || endpoint.port > 65535)
    return "bundle endpoint port is invalid";
  if (typeof auth.username !== "string" || !auth.username)
    return "bundle username is invalid";
  if (typeof auth.token !== "string" || !auth.token)
    return "bundle token is invalid";
  return null;
}

function statusText(state) {
  const selected = findProfile(state.profiles, state.selectedId);
  const connected = findProfile(state.profiles, state.connectedId);
  if (!selected) return "Import an .nnsweb profile to start.";
  if (state.connecting) {
    return `Connecting \u2192 ${selected.host}:${selected.port}\nVerifying the tunnel end to end\u2026`;
  }
  if (state.connected && state.degraded) {
    const hint =
      "Traffic is blocked, not leaked. Fix the cause or press Disconnect " +
      "to restore direct browsing.\n" +
      (state.lastError || "");
    return `Bridge blocked \u00b7 ${connected.host}:${connected.port}\n${hint}`;
  }
  if (state.connected) {
    const line = `Connected \u2192 ${connected.host}:${connected.port} (generation ${connected.generation})`;
    const note =
      state.selectedId === state.connectedId
        ? "\nBrowser traffic only; other applications are unaffected."
        : `\nSelected profile ${selected.name} is not connected yet \u2014 press Connect to switch.`;
    return line + note;
  }
  return `Disconnected \u00b7 ${selected.host}:${selected.port}\n` +
    "Browser traffic only; other applications are unaffected.";
}

async function load() {
  const state = await chrome.runtime.sendMessage({ type: "state" });
  const profiles = state.profiles || [];

  const select = $("profile");
  select.innerHTML = '<option value="">\u2014 none \u2014</option>';
  for (const p of profiles) {
    const option = document.createElement("option");
    option.value = p.id;
    option.textContent = `${p.name} \u00b7 ${p.host}:${p.port}`;
    select.appendChild(option);
  }
  select.value = state.selectedId || "";

  const selected = findProfile(profiles, state.selectedId);
  const connected = findProfile(profiles, state.connectedId);
  $("dot").classList.toggle("on", Boolean(state.connected && !state.degraded));
  $("status").textContent = statusText(state);
  $("user").textContent = connected ? connected.username : selected ? selected.username : "\u2014";
  $("copy").disabled = !selected;
  $("connect").textContent =
    state.connected && state.selectedId !== state.connectedId
      ? "Switch to selected"
      : "Connect";

  const ul = $("profiles");
  ul.innerHTML = "";
  for (const p of profiles) {
    const li = document.createElement("li");
    li.className = "small";

    const activate = document.createElement("a");
    activate.href = "#";
    activate.textContent = p.name;
    activate.addEventListener("click", async (event) => {
      event.preventDefault();
      await chrome.storage.local.set({ selectedId: p.id });
      await load();
    });

    const remove = document.createElement("a");
    remove.href = "#";
    remove.textContent = "remove";
    remove.addEventListener("click", async (event) => {
      event.preventDefault();
      const current = await chrome.runtime.sendMessage({ type: "state" });
      // A connected profile is removed only after a controlled disconnect:
      // never delete the configuration a live proxy depends on.
      if (current.connected && p.id === current.connectedId) {
        const result = await chrome.runtime.sendMessage({ type: "disconnect" });
        if (!result.ok) {
          $("status").textContent = `Cannot remove connected profile: ${result.error}`;
          return;
        }
      }
      const after = await chrome.runtime.sendMessage({ type: "state" });
      const rest = (after.profiles || []).filter((x) => x.id !== p.id);
      const nextSelected =
        after.selectedId === p.id ? (rest.length ? rest[0].id : null) : after.selectedId;
      await chrome.storage.local.set({
        profiles: rest,
        selectedId: nextSelected,
        connectedId: after.connectedId === p.id ? null : after.connectedId,
      });
      await load();
    });

    li.append(activate, " \u00b7 ", remove);
    if (state.selectedId === p.id) li.append(" \u00b7 selected");
    if (state.connectedId === p.id) li.append(" \u00b7 connected");
    ul.appendChild(li);
  }
}

$("profile").addEventListener("change", async () => {
  await chrome.storage.local.set({ selectedId: $("profile").value || null });
  await load();
});

$("connect").addEventListener("click", async () => {
  const result = await chrome.runtime.sendMessage({ type: "connect" });
  if (!result.ok) $("status").textContent = `Error: ${result.error}`;
  await load();
});

$("disconnect").addEventListener("click", async () => {
  await chrome.runtime.sendMessage({ type: "disconnect" });
  await load();
});

$("file").addEventListener("change", async (event) => {
  const file = event.target.files[0];
  event.target.value = "";
  if (!file) return;
  let data;
  try {
    data = JSON.parse(await file.text());
  } catch (error) {
    $("status").textContent = "Import failed: not valid JSON.";
    return;
  }
  const problem = validBundle(data);
  if (problem) {
    $("status").textContent = `Import rejected: ${problem}.`;
    return;
  }
  const profile = {
    id: `${data.gateway}/${data.client}`,
    name: `${data.gateway}/${data.client}`,
    host: data.endpoint.host,
    port: data.endpoint.port,
    username: data.auth.username,
    token: data.auth.token,
    generation: data.generation ?? 1,
    ca: data.ca ?? "",
  };
  const state = await chrome.runtime.sendMessage({ type: "state" });
  const rest = (state.profiles || []).filter((p) => p.id !== profile.id);
  await chrome.storage.local.set({ profiles: [...rest, profile], selectedId: profile.id });
  await load();
  $("status").textContent = `Imported ${profile.name}; press Connect.`;
});

$("copy").addEventListener("click", async () => {
  const state = await chrome.runtime.sendMessage({ type: "state" });
  const profile = findProfile(state.profiles, state.selectedId);
  if (!profile) return;
  await navigator.clipboard.writeText(profile.token);
  $("status").textContent = "Token copied to clipboard.";
});

load();
