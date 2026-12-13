// nns-app popup: import .nnsweb bundles, pick a profile, connect/disconnect.
"use strict";

const $ = (id) => document.getElementById(id);

// Every background call is watched: a dead or hung service worker must
// surface as a message, never as silently dead buttons.
function sendMessage(payload, timeoutMs = 3000) {
  return new Promise((resolve) => {
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      resolve({
        ok: false,
        error:
          "The extension service worker is not responding. Open " +
          "chrome://extensions, click Reload on the nns-app card, then " +
          "reopen this popup.",
      });
    }, timeoutMs);
    const finish = (resp) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve(resp);
    };
    try {
      chrome.runtime.sendMessage(payload).then(finish).catch((error) =>
        finish({
          ok: false,
          error:
            "Worker unreachable (" +
            String((error && error.message) || error) +
            "). Click Reload on chrome://extensions.",
        })
      );
    } catch (error) {
      finish({ ok: false, error: String(error) });
    }
  });
}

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
  if (state.errorCode === "unprotected" && !state.connected) {
    return `UNPROTECTED\n${state.lastError || ""}`;
  }
  if (!selected && !connected) return "Import an .nnsweb profile to start.";
  if (!state.connected && !state.connecting) {
    // A failed connect is never silent: render the stored failure reason.
    if (state.errorCode && state.lastError) {
      return `Connect failed\n${state.lastError}`;
    }
  }
  if (state.connecting) {
    const target = selected || connected;
    return `Connecting \u2192 ${target.host}:${target.port}\nVerifying the tunnel end to end\u2026`;
  }
  if (state.connected && state.degraded) {
    const hint =
      "Traffic is blocked, not leaked. Fix the cause or press Disconnect " +
      "to restore direct browsing.\n" +
      (state.lastError || "");
    return `Bridge blocked \u00b7 ${connected.host}:${connected.port}\n${hint}`;
  }
  if (state.connected) {
    const guard = state.webrtcOk ? "" : "\nWarning: WebRTC leak guard is not in effect \u2014 your real IP may leak.";
    const line = `Connected \u2192 ${connected.host}:${connected.port} (generation ${connected.generation})`;
    const note = selected && selected.id !== state.connectedId
      ? `\nSelected profile ${selected.name} is not connected yet \u2014 press Connect to switch.`
      : "\nBrowser traffic only; other applications are unaffected.";
    return line + note + guard;
  }
  // Disconnected; the connected gateway may still be shown independently
  // of the selection, but with nothing applied the selection is the story.
  return `Disconnected \u00b7 ${selected.host}:${selected.port}\n` +
    "Browser traffic only; other applications are unaffected.";
}

async function load() {
  const state = await sendMessage({ type: "state" });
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
  // The proxy login dialog (if it ever appears) authenticates against the
  // CONNECTED bridge, so show and copy the connected profile's credential.
  const credential = connected || selected;
  $("dot").classList.toggle("on", Boolean(state.connected && !state.degraded));
  $("status").textContent = statusText(state);
  $("user").textContent = credential ? credential.username : "\u2014";
  $("copy").disabled = !credential;
  const reclaiming =
    (state.errorCode === "unprotected" || state.errorCode === "proxy") &&
    (state.connectedId || state.selectedId);
  $("connect").textContent = reclaiming
    ? "Reclaim proxy"
    : state.connected && state.selectedId !== state.connectedId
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
      await sendMessage({ type: "selectProfile", id: p.id });
      await load();
    });

    const remove = document.createElement("a");
    remove.href = "#";
    remove.textContent = "remove";
    remove.addEventListener("click", async (event) => {
      event.preventDefault();
      const result = await sendMessage({ type: "removeProfile", id: p.id });
      if (!result.ok) $("status").textContent = `Cannot remove profile: ${result.error}`;
      await load();
    });

    li.append(activate, " \u00b7 ", remove);
    if (state.selectedId === p.id) li.append(" \u00b7 selected");
    if (state.connectedId === p.id) li.append(" \u00b7 connected");
    ul.appendChild(li);
  }
}

$("profile").addEventListener("change", async () => {
  const result = await sendMessage({
    type: "selectProfile",
    id: $("profile").value || null,
  });
  if (!result.ok) $("status").textContent = `Error: ${result.error}`;
  await load();
});

$("connect").addEventListener("click", async () => {
  const state = await sendMessage({ type: "state" });
  const type =
    (state.errorCode === "unprotected" || state.errorCode === "proxy") &&
    (state.connectedId || state.selectedId)
      ? "reclaimProxy"
      : "connect";
  const result = await sendMessage({ type });
  if (!result.ok) {
    // Show the actual failure; do NOT re-render over it.
    $("status").textContent = `Error: ${result.error}`;
    return;
  }
  await load();
});

$("disconnect").addEventListener("click", async () => {
  await sendMessage({ type: "disconnect" });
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
  const result = await sendMessage({
    type: "importProfile",
    profile,
  });
  if (!result.ok) {
    $("status").textContent = `Import failed: ${result.error}`;
    return;
  }
  await load();
  $("status").textContent = `Imported ${profile.name}; press Connect.`;
});

$("copy").addEventListener("click", async () => {
  const state = await sendMessage({ type: "state" });
  const profile =
    findProfile(state.profiles, state.connectedId) ||
    findProfile(state.profiles, state.selectedId);
  if (!profile) return;
  await navigator.clipboard.writeText(profile.token);
  $("status").textContent = "Token copied to clipboard.";
});

load();
