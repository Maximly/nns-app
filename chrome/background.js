// nns-app web client bridge controller.
//
// The proxy is configured without credentials: Chrome's proxy API cannot
// carry them in MV3 (chrome.webRequest.onAuthRequired is enterprise-only),
// so Chrome shows its native proxy login dialog on first use — username is
// the client name, password is the token. Chrome caches proxy credentials
// in the profile, so later connects are silent.
//
// Fail-closed by design: while connected, the proxy stays pointed at the
// bridge; if the bridge is unreachable, traffic stops instead of leaking.
"use strict";

const WEBRTC_POLICY = "disable_non_proxied_udp";
let savedWebRTC = null;

function getState() {
  return chrome.storage.local.get({
    profiles: [],
    activeId: null,
    connected: false,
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
  const { connected } = await getState();
  if (connected) {
    await chrome.action.setBadgeText({ text: "ON" });
    await chrome.action.setBadgeBackgroundColor({ color: "#1a73e8" });
  } else {
    await chrome.action.setBadgeText({ text: "OFF" });
    await chrome.action.setBadgeBackgroundColor({ color: "#5f6368" });
  }
}

async function connect() {
  const state = await getState();
  const profile = (state.profiles || []).find((p) => p.id === state.activeId);
  if (!profile) throw new Error("Select a profile first.");

  const current = await chrome.privacy.network.webRTCIPHandlingPolicy.get({});
  savedWebRTC = current.value || "default";

  await setProxy(profile);
  await chrome.privacy.network.webRTCIPHandlingPolicy.set({ value: WEBRTC_POLICY });
  await chrome.storage.local.set({ connected: true });
  await refreshBadge();
}

async function disconnect() {
  await chrome.proxy.settings.clear({ scope: "regular" });
  if (savedWebRTC) {
    try {
      await chrome.privacy.network.webRTCIPHandlingPolicy.set({ value: savedWebRTC });
    } catch (error) {
      // Restoring the previous policy is best-effort.
    }
  }
  savedWebRTC = null;
  await chrome.storage.local.set({ connected: false });
  await refreshBadge();
}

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
// the WebRTC guard and refresh the badge whenever the browser comes back.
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
  await refreshBadge();
});

chrome.runtime.onInstalled.addListener(refreshBadge);

// Fail-closed bookkeeping: an unreachable bridge flips the badge off so the
// popup can tell the user instead of pretending the tunnel is up.
chrome.proxy.onProxyError.addListener(async () => {
  const { connected } = await getState();
  if (connected) {
    await chrome.storage.local.set({ connected: false });
    await refreshBadge();
  }
});

refreshBadge();
