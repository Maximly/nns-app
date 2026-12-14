// nns-app web client bridge controller.
//
// State model:
//   selectedId  — the profile the user has chosen in the popup (intent)
//   connectedId — the profile the Chrome proxy is actually configured for
//   connected   — the proxy is configured by this extension
//   connecting  — an operation is in flight
//   degraded    — connected, but the last verification failed (fail-closed)
//   webrtcOk    — the WebRTC leak guard is verified to be in effect
//   errorCode   — tcp|tls|auth|tunnel|proxy classification for the popup
//
// Authentication: strict per-connection Basic by default. Chrome's 407
// challenges are answered automatically by the onAuthRequired handler with
// the connected (or pending) profile's credential — no dialogs, no IP
// sessions, no session registration.
//
// Invariants:
//   - The proxy is cleared ONLY by an explicit disconnect().
//   - "Disconnected" is never displayed while the proxy is configured.
//   - "Connected" is never reported until the end-to-end probe passes.
//   - Credentials are supplied only for the gateway Chrome is actually
//     configured to use (effective proxy verified), never for websites.
//   - All state-mutating operations run serialized through runExclusive()
//     with a generation token issued when a task STARTS.
"use strict";

const WEBRTC_POLICY = "disable_non_proxied_udp";
const HEALTH_TIMEOUT_MS = 20000;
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
  auth: "The bridge rejected the client credential. Re-import the current " +
    ".nnsweb bundle (the token may have been rotated) or rotate the client " +
    "on the gateway and export a fresh bundle.",
  tunnel: "The bridge accepted the connection but its egress through the " +
    "gateway's exit is failing (upstream tunnel down or data plane broken " +
    "on the gateway). Check the gateway's upstream app and data plane.",
  proxy: "Chrome is not using the requested proxy configuration. " +
    "Another proxy/VPN extension is controlling Chrome's proxy settings — " +
    "Chrome allows only one winner. Disable the conflicting extension in " +
    "chrome://extensions and press Connect again.",
  unprotected: "UNPROTECTED \u2014 Chrome's proxy is no longer under " +
    "nns-app control; traffic may bypass the tunnel and go direct. " +
    "Re-enable the extension's control (check chrome://extensions for " +
    "conflicting proxy extensions) and press Connect.",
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
    webrtcOk: true,
    errorCode: "",
    lastError: "",
    removedProfileIds: [],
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

async function fetchJson(url, options = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), HEALTH_TIMEOUT_MS);
  try {
    return await fetch(url, { ...options, signal: controller.signal });
  } finally {
    clearTimeout(timer);
  }
}

// End-to-end verification through the tunnel: the bridge's /healthz only
// answers 200 after its own marked egress probe (TCP + TLS + HTTP against
// canaries) succeeds or recent tunnel traffic proves the path. One retry
// absorbs transient fetch aborts; the bridge answers instantly while
// browsing is active, and its idle probe is budgeted well inside the
// fetch timeout.
async function healthCheck(profile) {
  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      const response = await fetchJson(
        `http://${profile.host}:${profile.port}/healthz`,
        { cache: "no-store" }
      );
      if (response.status === 407 || response.status === 401 ||
          response.status === 403) {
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
      if (attempt === 0) {
        await new Promise((resolve) => setTimeout(resolve, 300));
        continue;
      }
      return { ok: false, code: "tcp", text: GUIDANCE.tcp };
    }
  }
  return { ok: false, code: "tcp", text: GUIDANCE.tcp };
}

async function refreshBadge() {
  const { connected, connecting, degraded, webrtcOk, errorCode } = await getState();
  if (connecting) {
    await chrome.action.setBadgeText({ text: "\u2026" });
    await chrome.action.setBadgeBackgroundColor({ color: "#5f6368" });
  } else if (errorCode === "unprotected") {
    await chrome.action.setBadgeText({ text: "U" });
    await chrome.action.setBadgeBackgroundColor({ color: "#d93025" });
  } else if (connected && degraded) {
    await chrome.action.setBadgeText({ text: "!" });
    await chrome.action.setBadgeBackgroundColor({ color: "#e37400" });
  } else if (connected && !webrtcOk) {
    // Connected but the WebRTC leak guard is not in effect: warn.
    await chrome.action.setBadgeText({ text: "W" });
    await chrome.action.setBadgeBackgroundColor({ color: "#e37400" });
  } else if (connected) {
    await chrome.action.setBadgeText({ text: "ON" });
    await chrome.action.setBadgeBackgroundColor({ color: "#1a73e8" });
  } else {
    await chrome.action.setBadgeText({ text: "OFF" });
    await chrome.action.setBadgeBackgroundColor({ color: "#5f6368" });
  }
}

// --- Automatic proxy authentication ---------------------------------------
// Chrome's 407 challenges are answered with the profile whose endpoint
// matches the challenger (connected or pending — during a switch the
// pending one must win for the new gateway) and which is VERIFIED to be
// the effective HTTPS proxy. Rejections repeat the SAME requestId, so
// retries are counted per request; distinct requests (normal browsing)
// never trip the cap. The pending profile is persisted so a service
// worker restart does not orphan a mid-flight connect.
const AUTH_RETRY_LIMIT = 3;
const AUTH_RETRY_WINDOW_MS = 10 * 60 * 1000;
const authRetries = new Map(); // requestId -> { count, since }
let pendingAuthProfile = null;

function pruneAuthRetries(now) {
  for (const [id, entry] of authRetries) {
    if (now - entry.since > AUTH_RETRY_WINDOW_MS) authRetries.delete(id);
  }
}

function nextAuthRetryCount(details) {
  const now = Date.now();
  pruneAuthRetries(now);
  const id = details && details.requestId;
  const entry = authRetries.get(id);
  if (!entry) {
    authRetries.set(id, { count: 1, since: now });
    return 1;
  }
  entry.count += 1;
  entry.since = now;
  return entry.count;
}

function resetAuthFailures() {
  authRetries.clear();
  pendingAuthProfile = null;
  chrome.storage.local.remove("pendingAuth").catch(() => {});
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
      if (!pendingAuthProfile) {
        // Cold start: the persisted pending profile may not be loaded into
        // memory yet — read it directly so an early challenge never falls
        // through to Chrome's native dialog.
        const stored = await chrome.storage.local.get({ pendingAuth: null });
        if (stored.pendingAuth) pendingAuthProfile = stored.pendingAuth;
      }
      const candidates = [];
      const connected = findProfile(state, state.connectedId);
      if (connected) candidates.push(connected);
      if (pendingAuthProfile && pendingAuthProfile.id !== (connected && connected.id)) {
        candidates.push(pendingAuthProfile);
      }
      // Match the challenger against every candidate: during a switch the
      // pending profile must answer the new gateway's challenges even
      // before connectedId is updated.
      const profile = candidates.find(
        (p) => p.host === challenger.host && p.port === challenger.port
      );
      if (!profile) {
        callback({}); // not our proxy: leave the challenge to Chrome
        return;
      }
      // Supply credentials only when this profile is (or is becoming) the
      // effective HTTPS proxy; otherwise cancel rather than feed a dialog.
      if (!(await proxyMatches(profile))) {
        callback({ cancel: true });
        return;
      }
      if (nextAuthRetryCount(details) > AUTH_RETRY_LIMIT) {
        // A rejected credential: cancel the request instead of looping,
        // and SURFACE the failure — a silent cancel leaves the user with
        // dead pages and no explanation.
        callback({ cancel: true });
        runExclusive(async (gen) => {
          const current = await getState();
          if (!current.connected) return;
          if (gen !== generation) return;
          await chrome.storage.local.set({
            degraded: true,
            errorCode: "auth",
            lastError: GUIDANCE.auth,
          });
          await refreshBadge();
        }).catch(() => {});
        return;
      }
      callback({
        authCredentials: {
          username: profile.username,
          password: profile.token,
        },
      });
      kickRecover();
    })().catch(() => {
      // An exception while handling a challenge for a RECOGNIZED nns-app
      // endpoint must not fall through to Chrome's native login dialog.
      const challenger = (details && details.challenger) || {};
      getState()
        .then((state) => {
          const known = (state.profiles || []).some(
            (p) => p.host === challenger.host && p.port === challenger.port
          );
          callback(known ? { cancel: true } : {});
        })
        .catch(() => callback({}));
    });
  },
  { urls: ["<all_urls>"] },
  ["asyncBlocking"]
);

// Retry state must not survive the request it belongs to.
chrome.webRequest.onCompleted.addListener((details) => {
  if (details && details.requestId) authRetries.delete(details.requestId);
}, { urls: ["<all_urls>"] });
chrome.webRequest.onErrorOccurred.addListener((details) => {
  if (details && details.requestId) authRetries.delete(details.requestId);
}, { urls: ["<all_urls>"] });

// Recovery scheduling with coalescing: at most ONE running and ONE pending
// recovery operation, so a storm of proxy errors (or ownership-change
// events) can never queue unbounded work ahead of an explicit Disconnect.
// `force` bypasses the probe debounce but still coalesces.
let lastRecoverKick = 0;
let recoveryRunning = false;
let recoveryQueued = false;

function startRecovery() {
  recoveryRunning = true;
  runExclusive(recoverTask)
    .catch(() => {})
    .finally(() => {
      recoveryRunning = false;
      if (recoveryQueued) {
        recoveryQueued = false;
        lastRecoverKick = Date.now();
        startRecovery();
      }
    });
}

function kickRecover(force = false) {
  const now = Date.now();
  if (!force && now - lastRecoverKick < 15000) return;
  lastRecoverKick = now;
  if (recoveryRunning || recoveryQueued) {
    recoveryQueued = true;
    return;
  }
  startRecovery();
}

// --- Connection state machine ---------------------------------------------

async function verifyWebRTC() {
  try {
    await chrome.privacy.network.webRTCIPHandlingPolicy.set({ value: WEBRTC_POLICY });
    const current = await chrome.privacy.network.webRTCIPHandlingPolicy.get({});
    return (
      current.levelOfControl === "controlled_by_this_extension" &&
      current.value === WEBRTC_POLICY
    );
  } catch (error) {
    return false;
  }
}

// Transactional connect. The proxy is configured and VERIFIED first; only
// then is the connection recorded, and only after the end-to-end probe
// passes is the operation reported as completed. On failure the state is
// reconciled with the REAL proxy configuration — a failed switch must not
// claim Disconnected while the previous proxy still routes traffic.
async function connectTask(gen) {
  const state = await getState();
  const profile = findProfile(state, state.selectedId);
  if (!profile) throw new Error("Select a profile first.");
  const wasConnected = Boolean(state.connected);
  const wasId = state.connectedId;
  const switching = wasConnected && profile.id !== wasId;
  const previous = switching ? findProfile(state, wasId) : null;

  await chrome.storage.local.set({
    connecting: true,
    degraded: false,
    webrtcOk: true,
    errorCode: "",
    lastError: "",
  });
  await refreshBadge();

  pendingAuthProfile = profile;
  await chrome.storage.local.set({ pendingAuth: profile });
  try {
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

    const webrtcOk = await verifyWebRTC();
    await chrome.alarms.create(RECOVER_ALARM, {
      periodInMinutes: RECOVER_PERIOD_MINUTES,
    });

    const probe = await healthCheck(profile);
    if (gen !== generation) return;
    await chrome.storage.local.set({
      connecting: false,
      degraded: !probe.ok,
      webrtcOk,
      errorCode: probe.code || "",
      lastError: probe.ok ? "" : probe.text,
    });
    await refreshBadge();
  } catch (error) {
    if (gen !== generation) return;
    // Reconcile with what Chrome is ACTUALLY using right now.
    const appliedNow = await proxyMatches(profile);
    const oldStillApplied = Boolean(previous && (await proxyMatches(previous)));
    const actuallyConnected = appliedNow || oldStillApplied;
    // When another extension holds the proxy, name the conflict explicitly
    // instead of a generic failure.
    let errorText = `${GUIDANCE.proxy} (${String((error && error.message) || error)})`;
    try {
      const level = (await chrome.proxy.settings.get({})).levelOfControl;
      if (level === "controlled_by_other_extensions") errorText = GUIDANCE.proxy;
    } catch (ignore) {
      // Best-effort diagnosis.
    }
    await chrome.storage.local.set({
      connecting: false,
      connected: actuallyConnected,
      connectedId: appliedNow
        ? profile.id
        : oldStillApplied
          ? wasId
          : profile.id, // keep the intent: recovery/reclaim target this profile
      degraded: actuallyConnected,
      webrtcOk: false,
      errorCode: appliedNow ? "tunnel" : "proxy",
      lastError: appliedNow ? GUIDANCE.tunnel : errorText,
    });
    await refreshBadge();
    throw error;
  } finally {
    pendingAuthProfile = null;
    chrome.storage.local.remove("pendingAuth").catch(() => {});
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
    webrtcOk: true,
    errorCode: "",
    lastError: "",
  });
  await refreshBadge();
}

// Periodic verification + self-heal. The intended connection lives in
// connectedId even when ownership is lost (unprotected), so recovery can
// recognize and re-assert the connection the moment Chrome's effective
// proxy matches our profile again.
async function recoverTask(gen) {
  const state = await getState();
  const profile = findProfile(state, state.connectedId);
  if (!profile) return;

  const matched = await proxyMatches(profile);
  if (state.connected && !matched) {
    // Ownership lost: report unprotected but KEEP the connection intent.
    if (gen !== generation) return;
    await chrome.storage.local.set({
      connected: false,
      connecting: false,
      degraded: false,
      webrtcOk: false,
      errorCode: "unprotected",
      lastError: GUIDANCE.unprotected,
    });
    await refreshBadge();
    return;
  }
  if (!state.connected && !matched) {
    // Still lost: the intent stays; wait for the proxy to come back.
    return;
  }
  // Ownership is (back) under our control: re-assert the connection.
  if (!state.connected) {
    await chrome.storage.local.set({
      connected: true,
      connecting: false,
      degraded: false,
      errorCode: "",
      lastError: "",
    });
    await chrome.alarms.create(RECOVER_ALARM, {
      periodInMinutes: RECOVER_PERIOD_MINUTES,
    });
  }

  const webrtcOk = await verifyWebRTC();
  const probe = await healthCheck(profile);
  if (gen !== generation) return;
  // The ONLY connectivity evidence is the bridge's own verdict: its probe
  // plus its record of confirmed bytes through the tunnel. Answering an
  // auth challenge proves nothing about egress, so no local override.
  await chrome.storage.local.set({
    degraded: !probe.ok,
    webrtcOk,
    errorCode: probe.code || "",
    lastError: probe.ok ? "" : probe.text,
  });
  await refreshBadge();
}

// Effective proxy changes are always processed immediately (ownership
// transitions must never be dropped); only the connectivity probe itself
// is subject to the kickRecover debounce, and storms coalesce into one
// pending recovery.
chrome.proxy.settings.onChange.addListener(() => {
  kickRecover(true);
});

// Serialized profile operations (selection/import/removal must not race
// connection and recovery tasks).
async function selectProfileTask(gen, id) {
  const state = await getState();
  if (id !== null && !findProfile(state, id)) throw new Error("Unknown profile.");
  await chrome.storage.local.set({ selectedId: id });
}

async function importProfileTask(gen, profile, options = {}) {
  const state = await getState();
  const existing = findProfile(state, profile.id);
  if (
    existing &&
    existing.token === profile.token &&
    existing.host === profile.host &&
    existing.port === profile.port
  ) {
    // Idempotent: an unchanged re-import must never disturb a running
    // connection.
    if (state.selectedId === null) {
      await chrome.storage.local.set({ selectedId: profile.id });
    }
    return;
  }
  if (existing && state.connectedId === profile.id) {
    // The CONNECTED (or intent-held) profile is being replaced. Credential
    // rotation (same endpoint) is transactional: update in place and stay
    // as-is — the proxy keeps protecting traffic, and the next auth
    // challenge uses the new token. An endpoint change means a different
    // gateway: require an explicit disconnect first.
    if (existing.host === profile.host && existing.port === profile.port) {
      const rest = (state.profiles || []).filter((p) => p.id !== profile.id);
      await chrome.storage.local.set({ profiles: [...rest, profile] });
      kickRecover();
      return;
    }
    throw new Error(
      "The connected gateway's endpoint changed: disconnect first, then import."
    );
  }
  const after = await getState();
  const rest = (after.profiles || []).filter((p) => p.id !== profile.id);
  await chrome.storage.local.set({
    profiles: [...rest, profile],
    selectedId: profile.id,
  });
}

async function removeProfileTask(gen, id) {
  const state = await getState();
  if (!findProfile(state, id)) throw new Error("Unknown profile.");
  // Removal is driven by connection INTENT: in the unprotected state
  // `connected` is false but connectedId retains the intent and the
  // underlying proxy may still apply. Deleting those credentials would
  // orphan an unusable proxy, so disconnect (clearing our proxy) whenever
  // the profile holds the intent.
  if (id === state.connectedId) {
    await disconnectTask();
  }
  const after = await getState();
  const rest = (after.profiles || []).filter((p) => p.id !== id);
  const nextSelected =
    after.selectedId === id ? (rest.length ? rest[0].id : null) : after.selectedId;
  // Tombstone removed profiles so a stale preload.json can never
  // resurrect them on a later service worker restart.
  const removed = after.removedProfileIds || [];
  if (!removed.includes(id)) removed.push(id);
  await chrome.storage.local.set({
    profiles: rest,
    selectedId: nextSelected,
    connectedId: after.connectedId === id ? null : after.connectedId,
    removedProfileIds: removed,
  });
}

chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === RECOVER_ALARM) {
    kickRecover(true);
  }
});

// Reclaim the proxy after ownership loss: Chrome lets extensions override
// each other's proxy settings (last-writer-wins), so an explicit
// user-initiated set() takes control back from a competing VPN extension
// the same way it took it from us. One-shot on purpose: automatic
// re-assertion from both sides would ping-pong the setting forever.
async function reclaimTask(gen) {
  const state = await getState();
  const profile =
    findProfile(state, state.connectedId) ||
    findProfile(state, state.selectedId);
  if (!profile) throw new Error("No profile to reclaim.");
  // Reclaim may have to out-write a competing extension that re-asserts
  // its own configuration: retry at widening intervals so a one-shot
  // re-assert burst dies down before the next attempt. A continuously
  // re-asserting opponent cannot be beaten from inside Chrome — that
  // case is reported honestly below.
  const RETRY_DELAYS_MS = [0, 1000, 3000];
  let lastWriteError = "";
  for (let attempt = 0; attempt < RETRY_DELAYS_MS.length; attempt++) {
    if (attempt > 0) {
      await new Promise((resolve) => setTimeout(resolve, RETRY_DELAYS_MS[attempt]));
    }
    try {
      await setProxy(profile);
    } catch (error) {
      lastWriteError = String((error && error.message) || error);
    }
    if (await proxyMatches(profile)) {
      const webrtcOk = await verifyWebRTC();
      await chrome.storage.local.set({
        connected: true,
        connectedId: profile.id,
        connecting: false,
        degraded: false,
        webrtcOk,
        errorCode: "",
        lastError: "",
      });
      await chrome.alarms.create(RECOVER_ALARM, {
        periodInMinutes: RECOVER_PERIOD_MINUTES,
      });
      await refreshBadge();
      kickRecover();
      return;
    }
  }
  const detail = lastWriteError ? ` Chrome refused the write: ${lastWriteError}.` : "";
  throw new Error(
    `${GUIDANCE.proxy}${detail} If the conflict persists after retries, the other extension is actively re-asserting control — disable it and try again.`
  );
}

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
      case "reclaimProxy":
        await runExclusive(reclaimTask);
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
        await runExclusive((gen) =>
          importProfileTask(gen, message.profile, {
            replaceConnected: Boolean(message.replaceConnected),
          })
        );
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
// and the alarm, then verify once — all serialized with other operations.
chrome.runtime.onStartup.addListener(() => {
  runExclusive(async (gen) => {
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
    await recoverTask(gen);
  }).catch(() => {});
});

chrome.runtime.onInstalled.addListener(refreshBadge);

// Fail-closed bookkeeping: an individual proxy error is noise (dead hosts
// behind the tunnel fail the same way) and must not flip the badge by
// itself. It triggers a debounced end-to-end verification instead — the
// health check is the sole arbiter of the blocked state, and the proxy is
// never cleared here.
chrome.proxy.onProxyError.addListener(() => {
  runExclusive(async (gen) => {
    const state = await getState();
    if (!state.connected) return;
    if (gen !== generation) return;
    kickRecover(state.degraded);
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
// extension directory as preload.json. Preload is a ONE-TIME bootstrap:
// it imports only when the profile has never existed here, and it never
// overwrites an existing profile (rotated credentials survive) or
// resurrects a removed one (tombstoned via removedProfileIds).
async function importPreload() {
  const state = await getState();
  const preloaded = await chrome.storage.local.get({ preloadDone: false });
  if (preloaded.preloadDone) return;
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
  const current = await getState();
  // Atomic bootstrap: the profile (if imported) and the completion flag
  // are persisted in the SAME storage operation, so a worker death between
  // them can never lose the initial profile permanently.
  if (
    findProfile(current, profile.id) ||
    (current.removedProfileIds || []).includes(profile.id)
  ) {
    await chrome.storage.local.set({ preloadDone: true });
    return;
  }
  const rest = (current.profiles || []).filter((p) => p.id !== profile.id);
  await chrome.storage.local.set({
    profiles: [...rest, profile],
    selectedId: current.selectedId === null ? profile.id : current.selectedId,
    preloadDone: true,
  });
}

// Reconcile the effective proxy after a service worker restart (this runs
// at every worker initialization — service workers restart constantly, so
// onStartup alone is not enough):
//   - a connect that died after setProxy but before the connected write is
//     completed from the APPLIED proxy, not from stale storage;
//   - a connect that died mid-verification finishes its probe;
//   - the recovery alarm is restored, and pending state is cleared only
//     after reconciliation.
async function reconcileAfterRestart(gen) {
  const state = await getState();
  const stored = await chrome.storage.local.get({ pendingAuth: null });
  if (stored.pendingAuth) pendingAuthProfile = stored.pendingAuth;

  const profiles = state.profiles || [];
  let applied = null;
  for (const profile of profiles) {
    if (await proxyMatches(profile)) {
      applied = profile;
      break;
    }
  }
  if (!applied) {
    // No profile matches the effective proxy. A stored connection with
    // intent but no matching proxy must not keep displaying ON: report
    // the honest unprotected state (intent is preserved in connectedId).
    if (state.connected) {
      await chrome.storage.local.set({
        connected: false,
        connecting: false,
        degraded: false,
        webrtcOk: false,
        errorCode: "unprotected",
        lastError: GUIDANCE.unprotected,
      });
      await refreshBadge();
    } else if (state.connecting) {
      await chrome.storage.local.set({ connecting: false });
      await refreshBadge();
    }
    return;
  }

  // The effective proxy belongs to a known profile: record the connection
  // and complete whatever verification the dead worker left unfinished.
  // Stay in the connecting state until the probe completes so an
  // unavailable gateway never briefly displays ON.
  await chrome.storage.local.set({
    connected: true,
    connectedId: applied.id,
    connecting: true,
  });
  if (state.selectedId === null) {
    await chrome.storage.local.set({ selectedId: applied.id });
  }
  await chrome.alarms.create(RECOVER_ALARM, {
    periodInMinutes: RECOVER_PERIOD_MINUTES,
  });
  pendingAuthProfile = null;
  chrome.storage.local.remove("pendingAuth").catch(() => {});
  await refreshBadge();
  // The inline verification must never hold the init task hostage: if the
  // health fetch stalls beyond its own timeout, give up and let the alarm
  // (and any message traffic) proceed.
  await Promise.race([
    recoverTask(gen),
    new Promise((resolve) => setTimeout(resolve, HEALTH_TIMEOUT_MS + 2000)),
  ]);
  await chrome.storage.local.set({ connecting: false });
  await refreshBadge();
}

(async () => {
  runExclusive(async (gen) => {
    await migrateLegacyState();
    await reconcileAfterRestart(gen);
    await importPreload();
  }).catch(() => {});
  await refreshBadge();
})();
