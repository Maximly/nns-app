// nns-app popup: import .nnsweb bundles, pick a profile, connect/disconnect.
"use strict";

const $ = (id) => document.getElementById(id);

function activeProfile(profiles, activeId) {
  return (profiles || []).find((p) => p.id === activeId);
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
  const profile = activeProfile(state.profiles, state.activeId);
  if (!state.activeId || !profile) return "Import an .nnsweb profile to start.";
  if (state.connecting) {
    return `Connecting \u2192 ${profile.host}:${profile.port}\n` +
      "Registering the session and verifying the bridge\u2026";
  }
  if (state.connected && state.degraded) {
    const login = state.needsLogin
      ? "The bridge did not accept session registration \u2014 Chrome will " +
        "show its proxy login dialog once (see \u201cProxy login\u201d below).\n"
      : "";
    const hint =
      "Traffic is being blocked, not leaked. Fix the bridge or press " +
      "Disconnect to restore direct browsing.\n" +
      (state.lastError || "");
    return `Bridge unreachable \u00b7 ${profile.host}:${profile.port}\n${login}${hint}`;
  }
  const line = state.connected
    ? `Connected \u2192 ${profile.host}:${profile.port} (generation ${profile.generation})`
    : `Disconnected \u00b7 ${profile.host}:${profile.port}`;
  return `${line}\nBrowser traffic only; other applications are unaffected.`;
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
  select.value = state.activeId || "";

  const profile = activeProfile(profiles, state.activeId);
  $("dot").classList.toggle("on", Boolean(state.connected));
  $("status").textContent = statusText(state);
  $("user").textContent = profile ? profile.username : "\u2014";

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
      await chrome.storage.local.set({ activeId: p.id });
      await load();
    });

    const remove = document.createElement("a");
    remove.href = "#";
    remove.textContent = "remove";
    remove.addEventListener("click", async (event) => {
      event.preventDefault();
      const current = await chrome.runtime.sendMessage({ type: "state" });
      const rest = (current.profiles || []).filter((x) => x.id !== p.id);
      const nextActive =
        current.activeId === p.id ? (rest.length ? rest[0].id : null) : current.activeId;
      await chrome.storage.local.set({ profiles: rest, activeId: nextActive });
      await load();
    });

    li.append(activate, " \u00b7 ", remove);
    if (state.activeId === p.id) li.append(" \u00b7 active");
    ul.appendChild(li);
  }
}

$("profile").addEventListener("change", async () => {
  await chrome.storage.local.set({ activeId: $("profile").value || null });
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
  await chrome.storage.local.set({ profiles: [...rest, profile], activeId: profile.id });
  await load();
  $("status").textContent = `Imported ${profile.name}; press Connect.`;
});

$("copy").addEventListener("click", async () => {
  const state = await chrome.runtime.sendMessage({ type: "state" });
  const profile = activeProfile(state.profiles, state.activeId);
  if (!profile) return;
  await navigator.clipboard.writeText(profile.token);
  $("status").textContent = "Token copied to clipboard.";
});

load();
