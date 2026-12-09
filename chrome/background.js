// nns-app web client bridge controller.
//
// Connect flow: register a short-lived IP session at the bridge
// (POST /register with the bundle token), then point Chrome's proxy at it
// and verify with the bridge's /healthz endpoint. Sessions remove the proxy
// login dialog: Chrome never sees a 407 because the bridge accepts the
// registered IP. A periodic alarm refreshes the session and self-heals the
// degraded state; the classic Basic credential remains the fallback when
// the bridge does not support registration.
//
// Fail-closed by design: while connected, the proxy stays pointed at the
// bridge; if the bridge is unreachable, traffic stops instead of leaking.
"use strict";

const WEBRTC_POLICY = "disable_non_proxied_udp";
const HEALTH_TIMEOUT_MS = 8000;
const RECOVER_ALARM = "nns-web-recover";
const RECOVER_PERIOD_MINUTES = 5;
const BRIDGE_GUIDANCE =
  "Check that the gateway is running the bridge " +
  "(nns-app gateway web status), that the port is reachable, and that the " +
  "bridge certificate is trusted in the OS store. Traffic is blocked, not " +
  "leaked; the extension retries every few minutes.";

function getState() {
  return chrome.storage.local.get({
    profiles: [],
    activeId: null,
    connected: false,
    connecting: false,
    degraded: false,
    needsLogin: false,
    lastError: "",
  });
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

async function refreshBadge() {
  const { connected, connecting, degraded } = await getState();
  if (connecting) {
    await chrome.action.setBadgeText({ text: "\u2026" });
    await chrome.action.setBadgeBackgroundColor({ color: "#5f6368" });
  } else if (connected && degraded) {
    // Proxy stays configured (fail-closed); the bridge is just unreachable.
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

async function fetchJson(url, options = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), HEALTH_TIMEOUT_MS);
  try {
    return await fetch(url, { ...options, signal: controller.signal });
  } finally {
    clearTimeout(timer);
  }
}

// Registration runs directly (https, before the proxy is enabled) or
// through the proxy (http inside the TLS tunnel to the bridge, which
// serves it via the self-target path).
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

// Health checks run after the proxy is enabled: http:// through the
// HTTPS proxy tunnels to the bridge's own endpoint (self-target).
async function healthCheck(profile) {
  try {
    const response = await fetchJson(
      `http://${profile.host}:${profile.port}/healthz`,
      { cache: "no-store" }
    );
    const text = await response.text();
    return response.ok && text.trim() === "nns-web-ok";
  } catch (error) {
    return false;
  }
}

async function connect() {
  const state = await getState();
  const profile = (state.profiles || []).find((p) => p.id === state.activeId);
  if (!profile) throw new Error("Select a profile first.");
  const wasConnected = Boolean(state.connected);

  // Capture the policy to restore later; persist it so a service-worker
  // restart cannot lose it.
  const stored = await chrome.storage.local.get({ previousWebRTC: null });
  if (!stored.previousWebRTC) {
    const current = await chrome.privacy.network.webRTCIPHandlingPolicy.get({});
    await chrome.storage.local.set({ previousWebRTC: current.value || "default" });
  }

  try {
    await chrome.storage.local.set({
      connecting: true,
      degraded: false,
      needsLogin: false,
      lastError: "",
    });
    await refreshBadge();

    let registered;
    if (wasConnected) {
      // Reconnecting while connected: the proxy stays in place the whole
      // time (fail-closed, no leak window) — register through the tunnel.
      registered = await registerSession(profile, "http");
    } else {
      // Fresh connect: registration must reach the bridge directly.
      try {
        await chrome.proxy.settings.clear({ scope: "regular" });
      } catch (error) {
        // Not our setting or already cleared; registration still attempts.
      }
      registered = await registerSession(profile, "https");
    }
    await setProxy(profile);
    await chrome.privacy.network.webRTCIPHandlingPolicy.set({ value: WEBRTC_POLICY });
    const healthy = await healthCheck(profile);
    // Arm the recovery loop whenever connected, healthy or not: a degraded
    // first connect must still retry (and self-heal) without a browser restart.
    await chrome.alarms.create(RECOVER_ALARM, {
      periodInMinutes: RECOVER_PERIOD_MINUTES,
    });
    await chrome.storage.local.set({
      connected: true,
      connecting: false,
      degraded: !healthy,
      needsLogin: !registered,
      lastError: healthy
        ? ""
        : registered
          ? `The bridge is unreachable (proxy connection failed). ${BRIDGE_GUIDANCE}`
          : "The bridge did not accept the session registration; Chrome will " +
            "show its proxy login dialog once \u2014 use the username and token " +
            "shown in the popup.",
    });
    await refreshBadge();
  } catch (error) {
    // Never leave the extension stuck in the connecting state; restore the
    // prior connected/degraded picture and surface the failure.
    await chrome.storage.local.set({
      connecting: false,
      connected: wasConnected,
      degraded: wasConnected,
      lastError: String((error && error.message) || error),
    });
    await refreshBadge();
    throw error;
  }
}

async function disconnect() {
  await chrome.alarms.clear(RECOVER_ALARM);
  await chrome.proxy.settings.clear({ scope: "regular" });
  const stored = await chrome.storage.local.get({ previousWebRTC: null });
  if (stored.previousWebRTC) {
    try {
      await chrome.privacy.network.webRTCIPHandlingPolicy.set({
        value: stored.previousWebRTC,
      });
    } catch (error) {
      // Restoring the previous policy is best-effort.
    }
    await chrome.storage.local.remove("previousWebRTC");
  }
  await chrome.storage.local.set({
    connected: false,
    connecting: false,
    degraded: false,
    needsLogin: false,
    lastError: "",
  });
  await refreshBadge();
}

// Refresh the session and clear the degraded state once the bridge answers.
// Runs on a periodic alarm while connected, so sessions never lapse and a
// recovered bridge reconnects without user action. Re-registration goes
// through the proxy (http inside the tunnel) so it works while connected.
async function recover() {
  const state = await getState();
  const profile = (state.profiles || []).find((p) => p.id === state.activeId);
  if (!state.connected || !profile) return;
  const registered = await registerSession(profile, "http");
  const healthy = registered && (await healthCheck(profile));
  if (healthy) {
    // Recovery always clears the blocked state and the login fallback flag.
    await chrome.storage.local.set({
      degraded: false,
      needsLogin: false,
      lastError: "",
    });
    await refreshBadge();
  } else {
    // A failed periodic check must surface as blocked, even if no user
    // traffic happened to trigger onProxyError in the meantime.
    await chrome.storage.local.set({
      degraded: true,
      needsLogin: !registered,
      lastError: registered
        ? `The bridge is unreachable (periodic check failed). ${BRIDGE_GUIDANCE}`
        : "The bridge did not accept the session registration; Chrome will " +
          "show its proxy login dialog once \u2014 use the username and token " +
          "shown in the popup.",
    });
    await refreshBadge();
  }
}

chrome.alarms.onAlarm.addListener(async (alarm) => {
  if (alarm.name === RECOVER_ALARM) await recover();
});

chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  (async () => {
    switch (message && message.type) {
      case "connect":
        await connect();
        sendResponse({ ok: true });
        break;
      case "disconnect":
        await disconnect();
        sendResponse({ ok: true });
        break;
      case "state":
        sendResponse(await getState());
        break;
      default:
        sendResponse({ ok: false, error: "unknown message" });
    }
  })().catch((error) =>
    sendResponse({ ok: false, error: String((error && error.message) || error) })
  );
  return true; // asynchronous sendResponse
});

// The proxy setting persists in the Chrome profile across restarts; re-apply
// the WebRTC guard, refresh the alarm, and validate the bridge once.
chrome.runtime.onStartup.addListener(async () => {
  const { connected, profiles, activeId } = await getState();
  if (!connected) return;
  const profile = (profiles || []).find((p) => p.id === activeId);
  if (!profile) return;
  try {
    await setProxy(profile);
    await chrome.privacy.network.webRTCIPHandlingPolicy.set({ value: WEBRTC_POLICY });
  } catch (error) {
    // The persisted proxy setting already survives; nothing else to do.
  }
  await chrome.alarms.create(RECOVER_ALARM, {
    periodInMinutes: RECOVER_PERIOD_MINUTES,
  });
  await recover();
});

chrome.runtime.onInstalled.addListener(refreshBadge);

// Fail-closed bookkeeping: an unreachable bridge must never silently drop
// the proxy, or traffic would leak. Instead the proxy stays configured and
// the badge/popup surface an error state while the alarm keeps retrying.
chrome.proxy.onProxyError.addListener(async (details) => {
  const { connected } = await getState();
  if (!connected) return;
  const reason =
    (details && (details.error || details.details)) || "proxy connection failed";
  await chrome.storage.local.set({
    degraded: true,
    lastError: `Chrome reported a proxy error: ${reason}. ${BRIDGE_GUIDANCE}`,
  });
  await refreshBadge();
});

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
  const state = await getState();
  const existing = (state.profiles || []).find((p) => p.id === profile.id);
  if (existing && existing.token === profile.token) return; // already imported
  const rest = (state.profiles || []).filter((p) => p.id !== profile.id);
  const activeId = state.activeId || profile.id;
  await chrome.storage.local.set({ profiles: [...rest, profile], activeId });
  await refreshBadge();
}

(async () => {
  await importPreload();
  const { connected } = await getState();
  if (!connected) {
    const stored = await chrome.storage.local.get({ previousWebRTC: null });
    if (stored.previousWebRTC) {
      try {
        await chrome.privacy.network.webRTCIPHandlingPolicy.set({
          value: stored.previousWebRTC,
        });
      } catch (error) {
        // Best-effort restore after an unclean shutdown.
      }
      await chrome.storage.local.remove("previousWebRTC");
    }
  }
  await refreshBadge();
})();
