// nns-app web client bridge controller.
//
// State model:
//   selectedId  — the profile the user has chosen in the popup (intent)
//   connectedId — the profile the Chrome proxy is actually configured for
//   connected   — the proxy is configured by this extension
//   connecting  — an operation is in flight
//   degraded    — connected, but the last verification failed (fail-closed)
//   needsLogin  — session registration failed (Basic dialog fallback)
//   webrtcOk    — the WebRTC leak guard is verified to be in effect
//   errorCode   — tcp|tls|auth|tunnel|proxy classification for the popup
//
// Invariants:
//   - The proxy is cleared ONLY by an explicit disconnect().
//   - "Disconnected" is never displayed while the proxy is configured.
//   - "Connected" is never reported until the end-to-end probe passes.
//   - All state-mutating operations (connect, disconnect, recovery, profile
//     selection/import/removal, startup migration) run serialized through
//     runExclusive() with a generation counter that is incremented when a
//     task STARTS, so an already-running task is never invalidated by a
//     merely queued one.
"use strict";

const WEBRTC_POLICY = "disable_non_proxied_udp";
const HEALTH_TIMEOUT_MS = 15000;
const RECOVER_ALARM = "nns-web-recover";
const RECOVER_PERIOD_MINUTES = 5;

const GUIDANCE = {
  tcp: "Chrome cannot reach the bridge (connection failed). Check that the " +
    "gateway is running the bridge (nns-app gateway web status), that the " +
    "port is reachable from this machine, and that the bridge certificate " +
    "is trusted in the OS store.",
  tls: "Chrome rejected the bridge certificate. Trust the bridge " +
    "certificate in the OS store (install_chrome does this) and fully " +
    "restart Chrome.",
  auth: "Chrome cannot authenticate to the bridge. Open any website \u2014 " +
    "Chrome shows its proxy login dialog once; enter the client name and " +
    "the token shown in the popup.",
  tunnel: "The bridge accepted the connection but its egress through the " +
    "gateway's exit is failing (upstream tunnel down or data plane broken " +
    "on the gateway). Check the gateway's upstream app and data plane.",
  proxy: "Chrome could not apply the requested proxy configuration " +
    "(usually another proxy extension holds control; disable it in " +
    "chrome://extensions).",
  webrtc: "The WebRTC leak guard could not be verified \u2014 your real IP " +
    "may leak around the tunnel. Disable other extensions that control " +
    "privacy settings or disconnect.",
};

let opChain = Promise.resolve();
let generation = 0;

// Serialize every state-mutating operation. The generation token is issued
// when the task STARTS (not when it is queued): a running task is never
// invalidated by operations that have not begun yet.
function runExclusive(task) {
  const run = opChain.then(async () => {
    const gen = ++generation;
    return task(gen);
  });
  opChain = run.catch(() => {});
  return run;
}

function getState() {
  return chrome.storage.local.get({
    profiles: [],
    selectedId: null,
    connectedId: null,
    connected: false,
    connecting: false,
    degraded: false,
    needsLogin: false,
    webrtcOk: true,
    errorCode: "",
    lastError: "",
  });
}

function findProfile(state, id) {
  return (state.profiles || []).find((p) => p.id === id);
}

async function setProxy(profile) {
  await chrome.proxy.settings.set({
    scope: "regular",
    value: {
      mode: "fixed_servers",
      rules: {
        singleProxy: {
          scheme: "https",
          host: profile.host,
          port: profile.port,
        },
      },
    },
  });
}

async function proxyIsOurs() {
  try {
    const current = await chrome.proxy.settings.get({});
    return current.levelOfControl === "controlled_by_this_extension";
  } catch (error) {
    return false;
  }
}

// Ownership alone is not enough: the applied configuration must be OUR
// profile's endpoint, or traffic is protected by the wrong gateway.
async function proxyMatches(profile) {
  try {
    const current = await chrome.proxy.settings.get({});
    if (current.levelOfControl !== "controlled_by_this_extension") return false;
    const value = current.value || {};
    if (value.mode !== "fixed_servers") return false;
    const single = (value.rules && value.rules.singleProxy) || null;
    return Boolean(
      single &&
      single.scheme === "https" &&
      single.host === profile.host &&
      single.port === profile.port
    );
  } catch (error) {
    return false;
  }
}

function classifyProxyError(details) {
  const reason = (details && (details.error || details.details)) || "";
  if (reason.includes("CERTIFICATE")) {
    return { code: "tls", text: `${GUIDANCE.tls} (${reason})` };
  }
  if (reason.includes("TUNNEL_CONNECTION_FAILED")) {
    return { code: "tunnel", text: `${GUIDANCE.tunnel} (${reason})` };
  }
  if (reason.includes("PROXY_CONNECTION_FAILED")) {
    return { code: "tcp", text: `${GUIDANCE.tcp} (${reason})` };
  }
  return { code: "tcp", text: `${GUIDANCE.tcp} (${reason})` };
}

async function fetchJson(url, options = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), HEALTH_TIMEOUT_MS);
  try {
    return await fetch(url, { ...options, signal: controller.signal });
  } finally {
    clearTimeout(timer);
  }
}

// Register a short-lived bridge session for this client IP with the bundle
// token: tunnels from this IP are then accepted without a login dialog.
// Runs directly (https, no proxy configured) or over the proxy — in the
// latter case the request is an end-to-end TLS tunnel to the bridge, so
// the bearer token is visible only to the intended bridge, never to the
// gateway currently carrying the tunnel.
async function registerSession(profile, scheme = "https") {
  try {
    const response = await fetchJson(
      `${scheme}://${profile.host}:${profile.port}/register`,
      {
        method: "POST",
        headers: { Authorization: `Bearer ${profile.token}` },
        cache: "no-store",
      }
    );
    if (!response.ok) return false;
    const body = await response.json();
    return Boolean(body && body.ok === true);
  } catch (error) {
    return false;
  }
}

// End-to-end verification through the tunnel: the bridge's /healthz only
// answers 200 after its own marked egress probe (TCP + TLS + HTTP against
// a canary) succeeds.
async function healthCheck(profile) {
  try {
    const response = await fetchJson(
      `http://${profile.host}:${profile.port}/healthz`,
      { cache: "no-store" }
    );
    if (response.status === 407) {
      return { ok: false, code: "auth", text: GUIDANCE.auth };
    }
    if (response.status === 502) {
      return { ok: false, code: "tunnel", text: GUIDANCE.tunnel };
    }
    const body = await response.text();
    if (response.ok && body.trim() === "nns-web-ok") {
      return { ok: true, code: "", text: "" };
    }
    if (body.trim() === "nns-web-egress-failed") {
      return { ok: false, code: "tunnel", text: GUIDANCE.tunnel };
    }
    return { ok: false, code: "tcp", text: GUIDANCE.tcp };
  } catch (error) {
    return { ok: false, code: "tcp", text: GUIDANCE.tcp };
  }
}

async function refreshBadge() {
  const { connected, connecting, degraded } = await getState();
  if (connecting) {
    await chrome.action.setBadgeText({ text: "\u2026" });
    await chrome.action.setBadgeBackgroundColor({ color: "#5f6368" });
  } else if (connected && degraded) {
    await chrome.action.setBadgeText({ text: "!" });
    await chrome.action.setBadgeBackgroundColor({ color: "#e37400" });
  } else if (connected) {
    await chrome.action.setBadgeText({ text: "ON" });
    await chrome.action.setBadgeBackgroundColor({ color: "#1a73e8" });
  } else {
    await chrome.action.setBadgeText({ text: "OFF" });
    await chrome.action.setBadgeBackgroundColor({ color: "#5f6368" });
  }
}

// Transactional connect. The proxy is configured and VERIFIED first; only
// then is the connection recorded, and only after the end-to-end probe
// passes is the operation reported as completed. On failure the state is
// reconciled with the REAL proxy configuration.
async function connectTask(gen) {
  const state = await getState();
  const profile = findProfile(state, state.selectedId);
  if (!profile) throw new Error("Select a profile first.");
  const wasConnected = Boolean(state.connected);
  const wasId = state.connectedId;
  const switching = wasConnected && profile.id !== wasId;
  resetAuthFailures();

  await chrome.storage.local.set({
    connecting: true,
    degraded: false,
    needsLogin: false,
    webrtcOk: true,
    errorCode: "",
    lastError: "",
  });
  await refreshBadge();

  try {
    let registered = false;
    if (wasConnected && !switching) {
      // Same-profile reconnect: the proxy stays in place the whole time
      // (fail-closed, no leak window) — register through the tunnel.
      registered = await registerSession(profile, "http");
    } else {
      // Fresh connect or gateway switch: register over end-to-end TLS to
      // the intended bridge. When switching, the current proxy merely
      // carries the opaque TLS tunnel and never sees the bearer token.
      if (!wasConnected && (await proxyIsOurs())) {
        try {
          await chrome.proxy.settings.clear({ scope: "regular" });
        } catch (error) {
          // Not our setting after all; registration still attempts.
        }
      }
      registered = await registerSession(profile, "https");
    }

    await setProxy(profile);
    const applied = await proxyMatches(profile);
    if (!applied) {
      throw new Error("proxy-mismatch");
    }

    // The verified proxy is applied: record it immediately (fail-closed
    // bookkeeping), but stay in the connecting state until the probe.
    await chrome.storage.local.set({
      connected: true,
      connectedId: profile.id,
    });

    let webrtcOk = true;
    try {
      await chrome.privacy.network.webRTCIPHandlingPolicy.set({ value: WEBRTC_POLICY });
      const current = await chrome.privacy.network.webRTCIPHandlingPolicy.get({});
      webrtcOk =
        current.levelOfControl === "controlled_by_this_extension" &&
        current.value === WEBRTC_POLICY;
    } catch (error) {
      webrtcOk = false;
    }

    await chrome.alarms.create(RECOVER_ALARM, {
      periodInMinutes: RECOVER_PERIOD_MINUTES,
    });

    const probe = await healthCheck(profile);
    if (gen !== generation) return;
    await chrome.storage.local.set({
      connecting: false,
      degraded: !probe.ok,
      needsLogin: !registered,
      webrtcOk,
      errorCode: probe.code || "",
      lastError: !probe.ok && !registered && probe.code === "auth"
        ? GUIDANCE.auth
        : probe.ok
          ? ""
          : probe.text,
    });
    await refreshBadge();
  } catch (error) {
    if (gen !== generation) return;
    const applied = await proxyMatches(profile);
    await chrome.storage.local.set({
      connecting: false,
      connected: applied,
      connectedId: applied ? profile.id : wasId,
      degraded: applied,
      webrtcOk: false,
      errorCode: applied ? "tunnel" : "proxy",
      lastError: applied
        ? GUIDANCE.tunnel
        : `${GUIDANCE.proxy} (${String((error && error.message) || error)})`,
    });
    await refreshBadge();
    throw error;
  }
}

// The ONLY place the proxy is cleared. Direct Internet access returns only
// through an explicit user disconnect.
async function disconnectTask() {
  await chrome.alarms.clear(RECOVER_ALARM);
  resetAuthFailures();
  await chrome.proxy.settings.clear({ scope: "regular" });
  // Release control instead of re-writing a captured value: another
  // configuration source may have taken over meanwhile.
  try {
    await chrome.privacy.network.webRTCIPHandlingPolicy.clear({});
  } catch (error) {
    // Best-effort; some Chrome versions disallow clearing.
  }
  await chrome.storage.local.set({
    connected: false,
    connecting: false,
    connectedId: null,
    degraded: false,
    needsLogin: false,
    webrtcOk: true,
    errorCode: "",
    lastError: "",
  });
  await refreshBadge();
}

// Periodic verification + self-heal. Uses connectedId (never the selection)
// and never touches the proxy.
async function recoverTask(gen) {
  const state = await getState();
  const profile = findProfile(state, state.connectedId);
  if (!state.connected || !profile) return;
  const registered = await registerSession(profile, "http");
  const probe = await healthCheck(profile);
  if (gen !== generation) return;
  await chrome.storage.local.set({
    degraded: !probe.ok,
    needsLogin: !registered,
    errorCode: probe.code || "",
    lastError: !probe.ok && !registered && probe.code === "auth"
      ? GUIDANCE.auth
      : probe.ok
        ? ""
        : probe.text,
  });
  await refreshBadge();
}

// Serialized profile operations (review: selection/import/removal must not
// race connection and recovery tasks).
async function selectProfileTask(gen, id) {
  const state = await getState();
  if (id !== null && !findProfile(state, id)) throw new Error("Unknown profile.");
  await chrome.storage.local.set({ selectedId: id });
}

async function importProfileTask(gen, profile) {
  const state = await getState();
  const rest = (state.profiles || []).filter((p) => p.id !== profile.id);
  await chrome.storage.local.set({
    profiles: [...rest, profile],
    selectedId: profile.id,
  });
}

async function removeProfileTask(gen, id) {
  const state = await getState();
  if (!findProfile(state, id)) throw new Error("Unknown profile.");
  // A connected profile is removed only after a controlled disconnect:
  // never delete the configuration a live proxy depends on.
  if (state.connected && id === state.connectedId) {
    await disconnectTask();
  }
  const after = await getState();
  const rest = (after.profiles || []).filter((p) => p.id !== id);
  const nextSelected =
    after.selectedId === id ? (rest.length ? rest[0].id : null) : after.selectedId;
  await chrome.storage.local.set({
    profiles: rest,
    selectedId: nextSelected,
    connectedId: after.connectedId === id ? null : after.connectedId,
  });
}

chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === RECOVER_ALARM) {
    runExclusive(recoverTask).catch(() => {});
  }
});

// Automatic proxy authentication: answer Chrome's 407 challenges with the
// connected profile's credential, so browsing stays dialog-free even when
// the bridge requires per-connection Basic auth (WEB_STRICT_AUTH) and no
// IP-session fallback exists. Challenge-scoped: only PROXY challenges for
// the connected gateway are answered — never website logins, never other
// proxies — and repeated rejections cancel the request instead of looping.
const AUTH_RETRY_LIMIT = 3;
const AUTH_FAIL_WINDOW_MS = 10 * 60 * 1000;
const authFailures = new Map(); // "host:port" -> { count, since }

function recordAuthFailure(profile) {
  const key = `${profile.host}:${profile.port}`;
  const now = Date.now();
  const entry = authFailures.get(key);
  if (!entry || now - entry.since > AUTH_FAIL_WINDOW_MS) {
    authFailures.set(key, { count: 1, since: now });
  } else {
    entry.count += 1;
  }
}

function authFailureCount(profile) {
  const key = `${profile.host}:${profile.port}`;
  const entry = authFailures.get(key);
  return entry && Date.now() - entry.since <= AUTH_FAIL_WINDOW_MS ? entry.count : 0;
}

function resetAuthFailures() {
  authFailures.clear();
}

// Active browsing just challenged our proxy: re-verify promptly so a stale
// degraded badge clears as soon as traffic flows again, not only when the
// 5-minute alarm happens to fire. Debounced to one check per minute.
let lastRecoverKick = 0;
function kickRecover() {
  const now = Date.now();
  if (now - lastRecoverKick < 60 * 1000) return;
  lastRecoverKick = now;
  runExclusive(recoverTask).catch(() => {});
}

chrome.webRequest.onAuthRequired.addListener(
  (details, callback) => {
    (async () => {
      if (!details || !details.isProxy) {
        callback({}); // never answer website authentication challenges
        return;
      }
      const challenger = details.challenger || {};
      const state = await getState();
      const profile = findProfile(state, state.connectedId);
      if (
        !state.connected ||
        !profile ||
        challenger.host !== profile.host ||
        challenger.port !== profile.port
      ) {
        callback({}); // not our proxy: leave the challenge to Chrome
        return;
      }
      if (authFailureCount(profile) >= AUTH_RETRY_LIMIT) {
        callback({ cancel: true }); // stop looping on a rejected credential
        return;
      }
      recordAuthFailure(profile);
      callback({
        authCredentials: {
          username: profile.username,
          password: profile.token,
        },
      });
      kickRecover();
    })().catch(() => callback({}));
  },
  { urls: ["<all_urls>"] },
  ["asyncBlocking"]
);

chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  (async () => {
    switch (message && message.type) {
      case "connect":
        await runExclusive(connectTask);
        sendResponse({ ok: true });
        break;
      case "disconnect":
        await runExclusive(disconnectTask);
        sendResponse({ ok: true });
        break;
      case "state":
        sendResponse(await getState());
        break;
      case "selectProfile":
        await runExclusive((gen) => selectProfileTask(gen, message.id));
        sendResponse({ ok: true });
        break;
      case "importProfile":
        await runExclusive((gen) => importProfileTask(gen, message.profile));
        sendResponse({ ok: true });
        break;
      case "removeProfile":
        await runExclusive((gen) => removeProfileTask(gen, message.id));
        sendResponse({ ok: true });
        break;
      default:
        sendResponse({ ok: false, error: "unknown message" });
    }
  })().catch((error) =>
    sendResponse({ ok: false, error: String((error && error.message) || error) })
  );
  return true; // asynchronous sendResponse
});

// Chrome restart: the persisted proxy setting survives; re-arm the guard
// and the alarm, then verify once.
chrome.runtime.onStartup.addListener(async () => {
  const { connected, connectedId, profiles } = await getState();
  if (!connected) return;
  const profile = findProfile({ profiles }, connectedId);
  if (!profile) return;
  try {
    await setProxy(profile);
    await chrome.privacy.network.webRTCIPHandlingPolicy.set({ value: WEBRTC_POLICY });
  } catch (error) {
    // The persisted setting already survives; nothing else to do.
  }
  await chrome.alarms.create(RECOVER_ALARM, {
    periodInMinutes: RECOVER_PERIOD_MINUTES,
  });
  runExclusive(recoverTask).catch(() => {});
});

chrome.runtime.onInstalled.addListener(refreshBadge);

// Fail-closed bookkeeping: a proxy error annotates the blocked state but
// never clears the proxy. Classification distinguishes the failure modes.
chrome.proxy.onProxyError.addListener((details) => {
  runExclusive(async (gen) => {
    const state = await getState();
    if (!state.connected) return;
    if (gen !== generation) return;
    const classified = classifyProxyError(details);
    await chrome.storage.local.set({
      degraded: true,
      errorCode: classified.code,
      lastError: `${classified.text} Traffic is blocked, not leaked; the extension retries every few minutes.`,
    });
    await refreshBadge();
  }).catch(() => {});
});

// Migrate state written by pre-2.4.137 builds (activeId / connected): the
// selected/connected profile split replaced the single activeId key.
async function migrateLegacyState() {
  const state = await getState();
  if (state.selectedId !== null) return;
  const legacy = await chrome.storage.local.get({ activeId: null });
  if (!legacy.activeId) return;
  const patch = { selectedId: legacy.activeId };
  if (state.connected) patch.connectedId = legacy.activeId;
  await chrome.storage.local.set(patch);
  await chrome.storage.local.remove("activeId");
}

// The install_chrome sideloader copies a .nnsweb bundle into the unpacked
// extension directory as preload.json. Import it automatically so a
// fresh install needs no manual bundle import in the popup.
async function importPreload() {
  let data;
  try {
    const response = await fetch(chrome.runtime.getURL("preload.json"), {
      cache: "no-store",
    });
    if (!response.ok) return;
    data = await response.json();
  } catch (error) {
    return;
  }
  if (!data || data.format !== "nnsweb") return;
  const endpoint = data.endpoint || {};
  const auth = data.auth || {};
  if (!endpoint.host || !Number.isInteger(endpoint.port) ||
      typeof auth.username !== "string" || !auth.username ||
      typeof auth.token !== "string" || !auth.token) {
    return;
  }
  const profile = {
    id: `${data.gateway}/${data.client}`,
    name: `${data.gateway}/${data.client}`,
    host: endpoint.host,
    port: endpoint.port,
    username: auth.username,
    token: auth.token,
    generation: data.generation ?? 1,
    ca: data.ca ?? "",
  };
  runExclusive((gen) => importProfileTask(gen, profile)).catch(() => {});
}

(async () => {
  runExclusive(async (gen) => {
    await migrateLegacyState();
    await importPreload();
  }).catch(() => {});
  await refreshBadge();
})();
