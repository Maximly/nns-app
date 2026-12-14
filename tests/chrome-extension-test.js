#!/usr/bin/env node
/* Regression tests for the nns-app Chrome extension state machine.
 *
 * Runs background.js against an in-memory chrome/fetch mock. Covers:
 * connect success/failure, reconnect-without-proxy-clear (fail-closed),
 * recovery classification, profile switching vs connected profile,
 * disconnected state consistency, service-worker restart, concurrency.
 */
"use strict";

const fs = require("fs");
const path = require("path");
const vm = require("vm");

const ROOT = path.resolve(__dirname, "..");
const BG = fs.readFileSync(path.join(ROOT, "chrome", "background.js"), "utf-8");

function assert(cond, msg) {
  if (!cond) {
    console.error("FAIL: " + msg);
    process.exit(1);
  }
}

function makeChrome() {
  const storage = {};
  const defaults = {
    profiles: [],
    selectedId: null,
    connectedId: null,
    connected: false,
    connecting: false,
    degraded: false,
    errorCode: "",
    lastError: "",
  };
  const state = { ...defaults };

  const proxy = {
    levelOfControl: "controllable_by_this_extension",
    value: null,
    setCalls: 0,
    clearCalls: 0,
    setFail: false,
    setFailOnce: false,
  };
  const webrtc = {
    value: "default",
    levelOfControl: "controllable_by_this_extension",
    setCalls: 0,
    clearCalls: 0,
    setFail: false,
  };
  const alarms = {};
  const badge = { text: "", color: "" };

  const listeners = {
    alarm: [],
    message: [],
    startup: [],
    installed: [],
    proxyError: [],
    authRequired: [],
    completed: [],
    errorOccurred: [],
    settingsChanged: [],
  };

  const chrome = {
    storage: {
      local: {
        async get(keys) {
          const out = {};
          for (const [k, v] of Object.entries(keys)) out[k] = state[k] !== undefined ? state[k] : v;
          return out;
        },
        async set(patch) {
          Object.assign(state, patch);
        },
        async remove(key) {
          delete state[key];
        },
      },
    },
    proxy: {
      settings: {
        async set(detail) {
          if (proxy.setFailOnce) {
            proxy.setFailOnce = false;
            throw new Error("controlled by another extension");
          }
          if (proxy.setFail) throw new Error("controlled by another extension");
          proxy.setCalls += 1;
          proxy.levelOfControl = "controlled_by_this_extension";
          proxy.value = detail.value;
        },
        async clear() {
          proxy.clearCalls += 1;
          proxy.levelOfControl = "controllable_by_this_extension";
          proxy.value = null;
        },
        async get() {
          return { levelOfControl: proxy.levelOfControl, value: proxy.value };
        },
        onChange: {
          addListener(fn) {
            listeners.settingsChanged.push(fn);
          },
        },
      },
      onProxyError: {
        addListener(fn) {
          listeners.proxyError.push(fn);
        },
      },
    },
    webRequest: {
      onAuthRequired: {
        addListener(fn) {
          listeners.authRequired.push(fn);
        },
      },
      onCompleted: {
        addListener(fn) {
          listeners.completed.push(fn);
        },
      },
      onErrorOccurred: {
        addListener(fn) {
          listeners.errorOccurred.push(fn);
        },
      },
    },
    privacy: {
      network: {
        webRTCIPHandlingPolicy: {
          async get() {
            return { value: webrtc.value, levelOfControl: webrtc.levelOfControl };
          },
          async set(detail) {
            if (webrtc.setFail) throw new Error("policy controlled by policy");
            webrtc.setCalls += 1;
            webrtc.value = detail.value;
            webrtc.levelOfControl = "controlled_by_this_extension";
          },
          async clear() {
            webrtc.clearCalls += 1;
            webrtc.value = "default";
            webrtc.levelOfControl = "controllable_by_this_extension";
          },
        },
      },
    },
    alarms: {
      async create(name, info) {
        alarms[name] = info;
      },
      async clear(name) {
        delete alarms[name];
      },
      onAlarm: { addListener(fn) { listeners.alarm.push(fn); } },
    },
    action: {
      async setBadgeText(d) { badge.text = d.text; },
      async setBadgeBackgroundColor(d) { badge.color = d.color; },
    },
    runtime: {
      onMessage: { addListener(fn) { listeners.message.push(fn); } },
      onStartup: { addListener(fn) { listeners.startup.push(fn); } },
      onInstalled: { addListener(fn) { listeners.installed.push(fn); } },
      getURL(p) { return "chrome-extension://test/" + p; },
    },
  };

  return { chrome, state, proxy, webrtc, alarms, badge, listeners };
}

async function send(listeners, type, payload) {
  return new Promise((resolve) => {
    let done = false;
    listeners.message[0]({ type, ...(payload || {}) }, {}, (resp) => {
      if (!done) { done = true; resolve(resp); }
    });
    setTimeout(() => { if (!done) { done = true; resolve({ ok: false, error: "timeout" }); } }, 2000);
  });
}

const PROFILE = {
  id: "gw/browser",
  name: "gw/browser",
  host: "127.0.0.1",
  port: 45000,
  username: "browser",
  token: "tok",
  generation: 1,
  ca: "",
};
const PROFILE2 = {
  ...PROFILE,
  id: "gw/other",
  name: "gw/other",
  host: "127.0.0.2",
  port: 45001,
  token: "tok2",
};

async function scenario(name, fn) {
  const m = makeChrome();
  const context = vm.createContext({
    chrome: m.chrome,
    fetch: async () => {
      throw new TypeError("Failed to fetch");
    },
    setTimeout,
    clearTimeout,
    AbortController,
    console,
  });
  vm.runInContext(BG, context, { filename: "background.js" });
  await new Promise((r) => setTimeout(r, 10)); // let the init IIFE settle
  try {
    await fn(m, context);
    console.log("ok: " + name);
  } catch (error) {
    console.error("FAIL: " + name + " :: " + error.message);
    process.exit(1);
  }
}

async function main() {
  // 1. Fresh connect with a healthy bridge: connected, not degraded.
  await scenario("connect success", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    const resp = await send(m.listeners, "connect");
    assert(resp.ok, "connect failed: " + JSON.stringify(resp));
    assert(m.state.connected === true, "not connected");
    assert(m.state.connectedId === PROFILE.id, "connectedId not set");
    assert(m.state.degraded === false, "healthy connect degraded");
    assert(m.proxy.setCalls === 1, "proxy not set");
    assert(m.proxy.clearCalls === 0, "fresh connect cleared the proxy");
    assert(m.webrtc.value === "disable_non_proxied_udp", "webrtc guard not set");
  });

  // 2. Failed initial connection (bridge down): connected + degraded, proxy kept.
  await scenario("connect failure stays blocked, not disconnected", async (m, ctx) => {
    ctx.fetch = async () => {
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    const resp = await send(m.listeners, "connect");
    assert(resp.ok, "connect threw");
    assert(m.state.connected === true, "failed connect claimed disconnected");
    assert(m.state.degraded === true, "failed connect not marked degraded");
    assert(m.state.errorCode === "tcp", "wrong classification: " + m.state.errorCode);
    assert(m.proxy.clearCalls === 0, "connect cleared the proxy");
  });

  // 3. Reconnect while connected never clears the proxy (fail-closed).
  await scenario("reconnect keeps proxy (no leak window)", async (m, ctx) => {
    let fail = false;
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) {
        if (fail) throw new TypeError("Failed to fetch");
        return { ok: true, status: 200, text: async () => "nns-web-ok" };
      }
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    const clearsBefore = m.proxy.clearCalls;
    fail = true;
    await send(m.listeners, "connect"); // degraded reconnect
    assert(m.proxy.clearCalls === clearsBefore, "reconnect cleared the proxy");
    assert(m.state.connected === true, "reconnect flipped to disconnected");
    assert(m.state.degraded === true, "reconnect did not mark degraded");
  });

  // 4. Recovery classifies auth vs tunnel failures and self-heals.
  await scenario("recovery classifies and self-heals", async (m, ctx) => {
    let mode = "auth";
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) {
        if (mode === "auth") return { ok: false, status: 407, text: async () => "" };
        if (mode === "tunnel") return { ok: false, status: 502, text: async () => "nns-web-egress-failed" };
        return { ok: true, status: 200, text: async () => "nns-web-ok" };
      }
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    assert(m.state.errorCode === "auth", "auth not classified: " + m.state.errorCode);
    mode = "tunnel";
    m.listeners.alarm[0]({ name: "nns-web-recover" });
    await new Promise((r) => setTimeout(r, 30));
    assert(m.state.errorCode === "tunnel", "tunnel not classified: " + m.state.errorCode);
    mode = "ok";
    m.listeners.alarm[0]({ name: "nns-web-recover" });
    await new Promise((r) => setTimeout(r, 30));
    assert(m.state.degraded === false, "recovery did not clear degraded");
    assert(m.state.errorCode === "", "recovery left an error code");
  });

  // 5. Profile switching: selection changes, connection does not.
  await scenario("profile switch leaves connection untouched", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({
      profiles: [PROFILE, PROFILE2],
      selectedId: PROFILE.id,
    });
    await send(m.listeners, "connect");
    assert(m.state.connectedId === PROFILE.id, "connectedId wrong");
    await send(m.listeners, "selectProfile", { id: PROFILE2.id });
    await new Promise((r) => setTimeout(r, 20));
    assert(m.state.connectedId === PROFILE.id, "selection change moved the connection");
    assert(m.state.selectedId === PROFILE2.id, "selection not recorded");
    assert(m.proxy.value.rules.singleProxy.host === "127.0.0.1", "proxy changed on selection");
  });

  // 6. Explicit disconnect: the only path that clears the proxy and releases WebRTC.
  await scenario("disconnect clears proxy and releases webrtc", async (m, ctx) => {
    ctx.fetch = async () => {
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    await send(m.listeners, "disconnect");
    assert(m.state.connected === false, "still connected");
    assert(m.state.connectedId === null, "connectedId not cleared");
    assert(m.proxy.value === null, "proxy still set");
    assert(m.webrtc.clearCalls >= 1, "webrtc control not released");
    assert(!m.alarms["nns-web-recover"], "alarm not cleared");
  });

  // 7. Service worker restart (Chrome restart) restores the connected state.
  await scenario("chrome restart restores connection", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    const setCallsBefore = m.proxy.setCalls;
    m.listeners.startup[0]();
    await new Promise((r) => setTimeout(r, 30));
    assert(m.proxy.setCalls > setCallsBefore, "startup did not re-apply the proxy");
    assert(m.state.connected === true, "startup lost connected state");
  });

  // 8. Concurrency: parallel connect+disconnect serialize into a coherent state.
  await scenario("concurrent operations stay consistent", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) {
        await new Promise((r) => setTimeout(r, 20));
        return { ok: true, status: 200, text: async () => "nns-web-ok" };
      }
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    const c = send(m.listeners, "connect");
    const d = send(m.listeners, "disconnect");
    await Promise.all([c, d]);
    await new Promise((r) => setTimeout(r, 50));
    const coherent =
      (m.state.connected === false && m.proxy.value === null) ||
      (m.state.connected === true && m.proxy.value !== null);
    assert(coherent, "proxy/state mismatch after concurrent ops: " +
      JSON.stringify({ connected: m.state.connected, proxy: m.proxy.value !== null }));
  });

  // 9. Legacy storage migration: activeId/connected become selectedId/connectedId.
  await scenario("legacy state migrates", async (m, ctx) => {
    ctx.fetch = async () => {
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({
      profiles: [PROFILE],
      activeId: PROFILE.id,
      connected: true,
    });
    vm.runInContext(BG, vm.createContext({
      chrome: m.chrome,
      fetch: ctx.fetch,
      setTimeout,
      clearTimeout,
      AbortController,
      console,
    }), { filename: "background.js" });
    await new Promise((r) => setTimeout(r, 20));
    assert(m.state.selectedId === PROFILE.id, "selectedId not migrated");
    assert(m.state.connectedId === PROFILE.id, "connectedId not migrated");
    assert(m.state.activeId === undefined, "legacy activeId not removed");
  });

  // 10. No session registration remains; auth failures classify via the probe.
  await scenario("no session registration; auth classification", async (m, ctx) => {
    const urls = [];
    ctx.fetch = async (url) => {
      urls.push(url);
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    assert(!urls.some((u) => u.includes("/register")), "extension still registers sessions");
    assert(m.state.degraded === false, "healthy connect degraded");

    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: false, status: 407, text: async () => "" };
      throw new TypeError("Failed to fetch");
    };
    await send(m.listeners, "connect");
    assert(m.state.errorCode === "auth", "wrong classification: " + m.state.errorCode);
  });

  // 11. Proxy ownership conflict: failed apply must reconcile state honestly.
  await scenario("proxy ownership conflict reconciles", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    m.proxy.setFail = true;
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    const resp = await send(m.listeners, "connect");
    assert(resp.ok === false, "connect should have failed");
    assert(m.state.connected === false, "claimed connected without a proxy");
    assert(m.state.connecting === false, "stuck connecting");
    assert(m.state.errorCode === "proxy", "wrong classification: " + m.state.errorCode);
    assert(m.proxy.value === null, "phantom proxy recorded");
  });

  // 12. Gateway switch: the proxy moves to B; no session registration, and
  // the auth handler serves B's credential only for B's challenger.
  await scenario("gateway switch moves proxy and credentials", async (m, ctx) => {
    const urls = [];
    ctx.fetch = async (url) => {
      urls.push(url);
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({
      profiles: [PROFILE, PROFILE2],
      selectedId: PROFILE.id,
    });
    await send(m.listeners, "connect"); // connected to PROFILE
    await send(m.listeners, "selectProfile", { id: PROFILE2.id });
    await send(m.listeners, "connect"); // switch to PROFILE2
    assert(m.state.connectedId === PROFILE2.id, "switch did not connect B");
    assert(m.proxy.value.rules.singleProxy.port === 45001, "proxy not switched to B");
    assert(!urls.some((u) => u.includes("/register")), "switch performed session registration");

    const handler = m.listeners.authRequired[0];
    const answer = (details) => new Promise((resolve) => handler(details, resolve));
    const rB = await answer({ isProxy: true, challenger: { host: "127.0.0.2", port: 45001 }, statusCode: 407, requestId: "b1" });
    assert(rB.authCredentials && rB.authCredentials.password === "tok2",
      "switch supplied the old profile's credential");
    const rA = await answer({ isProxy: true, challenger: { host: "127.0.0.1", port: 45000 }, statusCode: 407, requestId: "a1" });
    assert(!rA.authCredentials && !rA.cancel, "answered a challenge for the previous gateway");
  });

  // 12b. Failed switch: the previous proxy still applies, so the state must
  // stay connected (blocked) to it — never Disconnected while it routes.
  await scenario("failed switch keeps previous connection", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE, PROFILE2], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    await send(m.listeners, "selectProfile", { id: PROFILE2.id });
    m.proxy.setFail = true; // setProxy throws; PROFILE's proxy stays applied
    const resp = await send(m.listeners, "connect");
    assert(resp.ok === false, "switch should have failed");
    assert(m.state.connected === true, "failed switch reported Disconnected while the old proxy applies");
    assert(m.state.connectedId === PROFILE.id, "connectedId lost the old profile");
    assert(m.state.degraded === true, "failed switch not marked degraded");
  });

  // 12c. Initial-auth race: a challenge arriving after the proxy is
  // applied but before connected/connectedId is written is answered by
  // the pending profile.
  await scenario("pending profile answers early auth challenge", async (m, ctx) => {
    let release;
    let getCalls = 0;
    const origGet = m.chrome.proxy.settings.get;
    m.chrome.proxy.settings.get = async () => {
      getCalls += 1;
      if (getCalls === 1) await new Promise((r) => (release = r));
      return origGet();
    };
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    const connecting = send(m.listeners, "connect");
    await new Promise((r) => setTimeout(r, 20));
    // The proxy is applied but connectedId is not yet recorded.
    const handler = m.listeners.authRequired[0];
    const r = await new Promise((res) =>
      handler({ isProxy: true, challenger: { host: "127.0.0.1", port: 45000 }, statusCode: 407, requestId: "early" }, res));
    release();
    await connecting;
    assert(r.authCredentials && r.authCredentials.username === "browser",
      "pending profile did not answer the early challenge");
  });

  // 13. WebRTC leak-guard failure must be reported, not swallowed.
  await scenario("webrtc failure reported", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    m.webrtc.setFail = true;
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    assert(m.state.connected === true, "not connected");
    assert(m.state.webrtcOk === false, "webrtc failure not recorded");
  });

  // 14. Removing the connected profile disconnects first (no dangling proxy).
  await scenario("connected profile removal disconnects first", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    const resp = await send(m.listeners, "removeProfile", { id: PROFILE.id });
    assert(resp.ok, "removal failed: " + JSON.stringify(resp));
    assert(m.state.connected === false, "still connected after removal");
    assert(m.proxy.value === null, "proxy still configured after removal");
    assert(m.state.profiles.length === 0, "profile not removed");
    assert(m.state.selectedId === null, "selectedId not cleared");
  });

  // 15. Automatic proxy auth handler: challenge-scoped, connected-profile
  // credentials, retry cap, never answers website/foreign challenges.
  await scenario("automatic proxy auth handler", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    const handler = m.listeners.authRequired[0];
    const answer = (details) => new Promise((resolve) => handler(details, resolve));

    const mine = { isProxy: true, challenger: { host: "127.0.0.1", port: 45000 }, statusCode: 407, requestId: "req-1" };
    let r = await answer(mine);
    assert(r.authCredentials && r.authCredentials.username === "browser" &&
      r.authCredentials.password === "tok", "wrong credentials supplied");
    r = await answer({ isProxy: false, challenger: { host: "example.com", port: 443 }, statusCode: 401 });
    assert(!r.authCredentials && !r.cancel, "answered a website challenge");
    r = await answer({ isProxy: true, challenger: { host: "evil.example", port: 45000 }, statusCode: 407, requestId: "req-2" });
    assert(!r.authCredentials && !r.cancel, "answered a foreign proxy challenge");
    // Distinct requests (normal browsing) never trip the retry cap.
    r = await answer({ ...mine, requestId: "req-3" });
    assert(r.authCredentials && !r.cancel, "distinct request tripped the retry cap");
    // The SAME request rechallenged repeatedly = rejected credential → cancel.
    await answer(mine);
    await answer(mine);
    r = await answer(mine);
    assert(r.cancel === true, "retry cap not enforced");
    // The rejection must surface: badge state degraded with auth guidance.
    await new Promise((r2) => setTimeout(r2, 40));
    assert(m.state.degraded === true, "rejected credential not surfaced");
    assert(m.state.errorCode === "auth", "rejection not classified as auth: " + m.state.errorCode);
    // A completed request clears its retry state: the next challenge starts over.
    m.listeners.completed[0]({ requestId: "req-1" });
    r = await answer(mine);
    assert(r.authCredentials && !r.cancel, "completed request kept its retry count");
  });

  // 16. A single proxy error is noise: the end-to-end health check alone
  // arbitrates the blocked state.
  await scenario("proxy errors arbitrated by health check", async (m, ctx) => {
    let healthy = true;
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) {
        if (healthy) return { ok: true, status: 200, text: async () => "nns-web-ok" };
        throw new TypeError("Failed to fetch");
      }
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    assert(m.state.degraded === false, "fresh connect degraded");
    m.listeners.proxyError[0]({ error: "net::ERR_TUNNEL_CONNECTION_FAILED" });
    await new Promise((r) => setTimeout(r, 40));
    assert(m.state.degraded === false, "a single connection error flipped the badge");
    healthy = false;
    // The periodic arbiter runs against the now-failing bridge and blocks.
    m.listeners.alarm[0]({ name: "nns-web-recover" });
    await new Promise((r) => setTimeout(r, 800));
    assert(m.state.degraded === true, "failing health check did not block");

    // Lost proxy ownership: never claim blocked — report unprotected.
    healthy = true;
    m.listeners.alarm[0]({ name: "nns-web-recover" });
    await new Promise((r) => setTimeout(r, 40));
    m.proxy.levelOfControl = "controlled_by_other_extension";
    m.listeners.alarm[0]({ name: "nns-web-recover" });
    await new Promise((r) => setTimeout(r, 40));
    assert(m.state.connected === false, "ownership loss still reported connected");
    assert(m.state.errorCode === "unprotected", "ownership loss not unprotected: " + m.state.errorCode);
  });

  // 17. Persisted pending profile survives a service worker restart.
  await scenario("pending profile survives worker restart", async (m, ctx) => {
    ctx.fetch = async () => {
      throw new TypeError("Failed to fetch");
    };
    m.proxy.levelOfControl = "controlled_by_this_extension";
    m.proxy.value = {
      mode: "fixed_servers",
      rules: { singleProxy: { scheme: "https", host: "127.0.0.1", port: 45000 } },
    };
    await m.chrome.storage.local.set({
      profiles: [PROFILE],
      selectedId: PROFILE.id,
      pendingAuth: PROFILE,
      connecting: true,
      connected: false,
    });
    vm.runInContext(BG, vm.createContext({
      chrome: m.chrome,
      fetch: ctx.fetch,
      setTimeout,
      clearTimeout,
      AbortController,
      console,
    }), { filename: "background.js" });
    await new Promise((r) => setTimeout(r, 700));
    assert(m.state.connecting === false, "stale connecting flag not reconciled");
    const handler = m.listeners.authRequired[m.listeners.authRequired.length - 1];
    const r = await new Promise((res) =>
      handler({ isProxy: true, challenger: { host: "127.0.0.1", port: 45000 }, statusCode: 407, requestId: "post-restart" }, res));
    assert(r.authCredentials && r.authCredentials.username === "browser",
      "persisted pending profile did not answer after restart");
  });

  // 18. Service worker restart with an unchanged preload must NOT clear the
  // proxy or disconnect (fail-closed across worker restarts).
  await scenario("unchanged preload never disconnects", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.includes("preload.json")) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            format: "nnsweb",
            gateway: "gw",
            client: "browser",
            endpoint: { host: "127.0.0.1", port: 45000 },
            auth: { username: "browser", token: "tok" },
            generation: 1,
          }),
        };
      }
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    const clearsBefore = m.proxy.clearCalls;
    vm.runInContext(BG, vm.createContext({
      chrome: m.chrome,
      fetch: ctx.fetch,
      setTimeout,
      clearTimeout,
      AbortController,
      console,
    }), { filename: "background.js" });
    await new Promise((r) => setTimeout(r, 30));
    assert(m.proxy.clearCalls === clearsBefore, "worker restart preload cleared the proxy");
    assert(m.state.connected === true, "worker restart preload disconnected");
  });

  // 19. Worker died after setProxy but before the connected write: the
  // restart reconciles from the EFFECTIVE proxy.
  await scenario("worker death after proxy applied reconciles", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    m.proxy.levelOfControl = "controlled_by_this_extension";
    m.proxy.value = {
      mode: "fixed_servers",
      rules: { singleProxy: { scheme: "https", host: "127.0.0.1", port: 45000 } },
    };
    await m.chrome.storage.local.set({
      profiles: [PROFILE],
      selectedId: PROFILE.id,
      connecting: true,
      connected: false,
    });
    vm.runInContext(BG, vm.createContext({
      chrome: m.chrome,
      fetch: ctx.fetch,
      setTimeout,
      clearTimeout,
      AbortController,
      console,
    }), { filename: "background.js" });
    await new Promise((r) => setTimeout(r, 40));
    assert(m.state.connected === true, "effective proxy not reconciled to connected");
    assert(m.state.connectedId === PROFILE.id, "connectedId not reconciled");
    assert(m.state.connecting === false, "stuck connecting");
    assert(m.state.degraded === false, "verification not completed");
    assert(m.alarms["nns-web-recover"], "recovery alarm not restored");
  });

  // 20. Worker died mid-verification (connected but still connecting):
  // the restart finishes the probe and clears the transitional flag.
  await scenario("worker death during verification completes", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    m.proxy.levelOfControl = "controlled_by_this_extension";
    m.proxy.value = {
      mode: "fixed_servers",
      rules: { singleProxy: { scheme: "https", host: "127.0.0.1", port: 45000 } },
    };
    await m.chrome.storage.local.set({
      profiles: [PROFILE],
      selectedId: PROFILE.id,
      connectedId: PROFILE.id,
      connecting: true,
      connected: true,
    });
    vm.runInContext(BG, vm.createContext({
      chrome: m.chrome,
      fetch: ctx.fetch,
      setTimeout,
      clearTimeout,
      AbortController,
      console,
    }), { filename: "background.js" });
    await new Promise((r) => setTimeout(r, 40));
    assert(m.state.connecting === false, "stuck connecting after verification");
    assert(m.state.connected === true, "lost connection");
    assert(m.state.degraded === false, "verification incomplete");
  });

  // 21. Rotated credentials survive worker restarts: preload never
  // overwrites an existing profile.
  await scenario("rotated credentials survive preload", async (m, ctx) => {
    const rotated = { ...PROFILE, token: "new-token" };
    ctx.fetch = async (url) => {
      if (url.includes("preload.json")) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            format: "nnsweb",
            gateway: "gw",
            client: "browser",
            endpoint: { host: "127.0.0.1", port: 45000 },
            auth: { username: "browser", token: "old-token" },
            generation: 1,
          }),
        };
      }
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [rotated], selectedId: PROFILE.id });
    vm.runInContext(BG, vm.createContext({
      chrome: m.chrome,
      fetch: ctx.fetch,
      setTimeout,
      clearTimeout,
      AbortController,
      console,
    }), { filename: "background.js" });
    await new Promise((r) => setTimeout(r, 30));
    assert(m.state.profiles.length === 1, "profile duplicated by preload");
    assert(m.state.profiles[0].token === "new-token", "rotated credentials overwritten by preload");
  });

  // 22. Removed profiles stay removed (tombstone) across restarts.
  await scenario("removed profile not resurrected", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.includes("preload.json")) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            format: "nnsweb",
            gateway: "gw",
            client: "browser",
            endpoint: { host: "127.0.0.1", port: 45000 },
            auth: { username: "browser", token: "tok" },
            generation: 1,
          }),
        };
      }
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({
      profiles: [],
      selectedId: null,
      removedProfileIds: ["gw/browser"],
    });
    vm.runInContext(BG, vm.createContext({
      chrome: m.chrome,
      fetch: ctx.fetch,
      setTimeout,
      clearTimeout,
      AbortController,
      console,
    }), { filename: "background.js" });
    await new Promise((r) => setTimeout(r, 30));
    assert(m.state.profiles.length === 0, "removed profile resurrected by preload");
  });

  // 23. Connected profile replacement: same endpoint = transactional
  // credential rotation (proxy stays); different endpoint = rejected.
  await scenario("connected profile replacement stays protected", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    const clearsBefore = m.proxy.clearCalls;
    const resp = await send(m.listeners, "importProfile", {
      profile: { ...PROFILE, token: "rotated-token" },
    });
    assert(resp.ok, "credential rotation rejected: " + JSON.stringify(resp));
    assert(m.state.connected === true, "credential rotation disconnected");
    assert(m.proxy.clearCalls === clearsBefore, "credential rotation cleared the proxy");
    assert(m.state.profiles[0].token === "rotated-token", "new token not stored");

    const reject = await send(m.listeners, "importProfile", {
      profile: { ...PROFILE, port: 46000 },
    });
    assert(reject.ok === false, "endpoint change on a connected profile accepted");
    assert(m.state.connected === true, "rejected import disconnected");
  });

  // 24. Ownership loss → unprotected (intent kept); restoration via the
  // settings change listener re-asserts the connection.
  await scenario("ownership loss and restoration", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    // Ownership loss is processed IMMEDIATELY by the settings change
    // listener — no alarm required.
    m.proxy.levelOfControl = "controlled_by_other_extension";
    m.listeners.settingsChanged[0]();
    await new Promise((r) => setTimeout(r, 40));
    assert(m.state.connected === false, "ownership loss still connected");
    assert(m.state.errorCode === "unprotected", "not unprotected: " + m.state.errorCode);
    assert(m.state.connectedId === PROFILE.id, "connection intent lost");
    // Chrome hands the proxy back to us: the change listener recovers.
    m.proxy.levelOfControl = "controlled_by_this_extension";
    m.listeners.settingsChanged[0]();
    await new Promise((r) => setTimeout(r, 40));
    assert(m.state.connected === true, "ownership restoration not recognized");
    assert(m.state.errorCode === "", "unprotected state not cleared");
    // Rapid loss+restore: transitions must never be debounced away.
    m.proxy.levelOfControl = "controlled_by_other_extension";
    m.listeners.settingsChanged[0]();
    m.proxy.levelOfControl = "controlled_by_this_extension";
    m.listeners.settingsChanged[0]();
    await new Promise((r) => setTimeout(r, 60));
    assert(m.state.connected === true, "rapid loss+restore not coalesced to connected");
    assert(m.state.errorCode === "", "stale error after rapid transition");
  });

  // 28. Recovery requests coalesce: a storm of forced kicks results in at
  // most one running and one pending operation, so Disconnect is never
  // delayed by an unbounded queue.
  await scenario("recovery requests coalesce", async (m, ctx) => {
    let gatePromise = null; let release; let slowHealthCalls = 0; let slow = false;
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) {
        if (slow) {
          slowHealthCalls += 1;
          if (!gatePromise) {
            gatePromise = new Promise((r) => { release = r; });
          }
          await gatePromise;
          return { ok: true, status: 200, text: async () => "nns-web-ok" };
        }
        return { ok: true, status: 200, text: async () => "nns-web-ok" };
      }
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    slow = true;
    for (let i = 0; i < 5; i++) {
      m.listeners.alarm[0]({ name: "nns-web-recover" });
    }
    await new Promise((r) => setTimeout(r, 30));
    assert(slowHealthCalls === 1, "expected one in-flight recovery, got " + slowHealthCalls);
    release();
    await new Promise((r) => setTimeout(r, 40));
    assert(slowHealthCalls <= 2, "storm queued more than one pending recovery: " + slowHealthCalls);
    const resp = await send(m.listeners, "disconnect");
    assert(resp.ok, "disconnect blocked behind the recovery queue");
    assert(m.state.connected === false, "disconnect did not complete");
  });

  // 29. Restart reconciliation stays in the connecting state until the
  // verification probe completes (no premature ON).
  await scenario("restart verification stays connecting", async (m, ctx) => {
    let release;
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) {
        await new Promise((r) => { release = r; });
        return { ok: true, status: 200, text: async () => "nns-web-ok" };
      }
      throw new TypeError("Failed to fetch");
    };
    m.proxy.levelOfControl = "controlled_by_this_extension";
    m.proxy.value = {
      mode: "fixed_servers",
      rules: { singleProxy: { scheme: "https", host: "127.0.0.1", port: 45000 } },
    };
    await m.chrome.storage.local.set({
      profiles: [PROFILE],
      selectedId: PROFILE.id,
      connectedId: PROFILE.id,
      connected: true,
      connecting: true,
    });
    vm.runInContext(BG, vm.createContext({
      chrome: m.chrome,
      fetch: ctx.fetch,
      setTimeout,
      clearTimeout,
      AbortController,
      console,
    }), { filename: "background.js" });
    await new Promise((r) => setTimeout(r, 30));
    assert(m.state.connected === true, "connection lost during reconciliation");
    assert(m.state.connecting === true, "reconciliation reported completed before the probe");
    release();
    await new Promise((r) => setTimeout(r, 40));
    assert(m.state.connecting === false, "reconciliation stuck connecting");
    assert(m.state.degraded === false, "verification failed");
  });

  // 30. Cold-start challenge: the handler reads the persisted pending
  // profile directly before the init task has loaded it into memory.
  await scenario("cold-start challenge uses persisted pending profile", async (m, ctx) => {
    ctx.fetch = async () => {
      throw new TypeError("Failed to fetch");
    };
    m.proxy.levelOfControl = "controlled_by_this_extension";
    m.proxy.value = {
      mode: "fixed_servers",
      rules: { singleProxy: { scheme: "https", host: "127.0.0.1", port: 45000 } },
    };
    await m.chrome.storage.local.set({
      profiles: [PROFILE],
      selectedId: PROFILE.id,
      pendingAuth: PROFILE,
    });
    vm.runInContext(BG, vm.createContext({
      chrome: m.chrome,
      fetch: ctx.fetch,
      setTimeout,
      clearTimeout,
      AbortController,
      console,
    }), { filename: "background.js" });
    // No settling delay: challenge arrives before the init task runs.
    const handler = m.listeners.authRequired[m.listeners.authRequired.length - 1];
    const r = await new Promise((res) =>
      handler({ isProxy: true, challenger: { host: "127.0.0.1", port: 45000 }, statusCode: 407, requestId: "cold" }, res));
    assert(r.authCredentials && r.authCredentials.username === "browser",
      "cold-start challenge not answered from persisted pending state");
  });

  console.log("Chrome extension state-machine regression tests passed.");

  // 25. Answering an auth challenge proves nothing about egress: a
  // "bridge unreachable" verdict must stay blocked even with recent
  // challenges (the bridge's own verdict is the only evidence).
  await scenario("auth challenges do not override bridge verdicts", async (m, ctx) => {
    let mode = "ok";
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) {
        if (mode === "tcp") throw new TypeError("Failed to fetch");
        if (mode === "tunnel") return { ok: false, status: 502, text: async () => "nns-web-egress-failed" };
        return { ok: true, status: 200, text: async () => "nns-web-ok" };
      }
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    mode = "tcp";
    m.listeners.alarm[0]({ name: "nns-web-recover" });
    await new Promise((r) => setTimeout(r, 800));
    assert(m.state.degraded === true, "unreachable verdict not blocked");
    // Chrome answers a challenge: must NOT clear the verdict.
    const handler = m.listeners.authRequired[0];
    await new Promise((res) =>
      handler({ isProxy: true, challenger: { host: "127.0.0.1", port: 45000 }, statusCode: 407, requestId: "live-1" }, res));
    m.listeners.alarm[0]({ name: "nns-web-recover" });
    await new Promise((r) => setTimeout(r, 40));
    assert(m.state.degraded === true, "auth challenge overrode the unreachable verdict");

    // Tunnel failures stay authoritative too.
    mode = "tunnel";
    m.listeners.alarm[0]({ name: "nns-web-recover" });
    await new Promise((r) => setTimeout(r, 800));
    assert(m.state.degraded === true, "tunnel failure cleared");
    assert(m.state.errorCode === "tunnel", "wrong classification: " + m.state.errorCode);
  });

  // 26. Worker restart without a matching effective proxy must not keep
  // displaying connected.
  await scenario("restart without matching proxy reports unprotected", async (m, ctx) => {
    ctx.fetch = async () => {
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({
      profiles: [PROFILE],
      selectedId: PROFILE.id,
      connectedId: PROFILE.id,
      connected: true,
      connecting: false,
    });
    vm.runInContext(BG, vm.createContext({
      chrome: m.chrome,
      fetch: ctx.fetch,
      setTimeout,
      clearTimeout,
      AbortController,
      console,
    }), { filename: "background.js" });
    await new Promise((r) => setTimeout(r, 30));
    assert(m.state.connected === false, "restart kept connected without a matching proxy");
    assert(m.state.errorCode === "unprotected", "not unprotected: " + m.state.errorCode);
    assert(m.state.connectedId === PROFILE.id, "connection intent lost");
  });

  // 27. Removing the intent-held profile while unprotected clears the
  // underlying proxy instead of orphaning it.
  await scenario("removal while unprotected clears the proxy", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    m.proxy.levelOfControl = "controlled_by_other_extension";
    m.listeners.alarm[0]({ name: "nns-web-recover" });
    await new Promise((r) => setTimeout(r, 40));
    assert(m.state.connected === false && m.state.errorCode === "unprotected", "not unprotected");
    const resp = await send(m.listeners, "removeProfile", { id: PROFILE.id });
    assert(resp.ok, "removal failed: " + JSON.stringify(resp));
    assert(m.state.connectedId === null, "intent not cleared on removal");
    assert(m.state.profiles.length === 0, "profile not removed");
  });

  // 31. Explicit reclaim: after ownership loss, a user-initiated set()
  // takes the proxy back from the competing extension.
  await scenario("reclaim takes the proxy back", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    m.proxy.levelOfControl = "controlled_by_other_extensions";
    m.listeners.settingsChanged[0]();
    await new Promise((r) => setTimeout(r, 40));
    assert(m.state.errorCode === "unprotected", "not unprotected");
    const resp = await send(m.listeners, "reclaimProxy");
    assert(resp.ok, "reclaim failed: " + JSON.stringify(resp));
    assert(m.state.connected === true, "reclaim did not reconnect");
    assert(m.state.errorCode === "", "reclaim left an error: " + m.state.errorCode);
    assert(m.proxy.levelOfControl === "controlled_by_this_extension", "proxy not reclaimed");
  });

  // 32. Fresh connect against a competing proxy extension: the failure is
  // surfaced (errorCode proxy), the intent is kept, and Reclaim recovers.
  await scenario("fresh connect conflict keeps intent and reclaims", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    m.proxy.setFail = true;
    const resp = await send(m.listeners, "connect");
    assert(resp.ok === false, "conflicted connect should fail");
    assert(m.state.errorCode === "proxy", "conflict not classified: " + m.state.errorCode);
    assert(m.state.connectedId === PROFILE.id, "connection intent lost on conflict");
    m.proxy.setFail = false;
    const reclaim = await send(m.listeners, "reclaimProxy");
    assert(reclaim.ok, "reclaim failed: " + JSON.stringify(reclaim));
    assert(m.state.connected === true, "reclaim did not connect");
    assert(m.state.errorCode === "", "reclaim left an error: " + m.state.errorCode);
  });

  // 33. Reclaim retries: a competing extension re-asserts once, and the
  // second write wins it back.
  await scenario("reclaim retries past one re-assert", async (m, ctx) => {
    ctx.fetch = async (url) => {
      if (url.endsWith("/healthz")) return { ok: true, status: 200, text: async () => "nns-web-ok" };
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    m.proxy.levelOfControl = "controlled_by_other_extensions";
    m.listeners.settingsChanged[0]();
    await new Promise((r) => setTimeout(r, 40));
    assert(m.state.errorCode === "unprotected", "not unprotected");
    m.proxy.setFailOnce = true; // the opponent re-asserts once
    const resp = await send(m.listeners, "reclaimProxy");
    assert(resp.ok, "reclaim with retries failed: " + JSON.stringify(resp));
    assert(m.state.connected === true, "retried reclaim did not connect");
    assert(m.proxy.levelOfControl === "controlled_by_this_extension", "proxy not reclaimed");
  });

  console.log("Chrome extension state-machine regression tests passed.");
}

main().catch((error) => {
  console.error("FAIL: " + (error && error.stack || error));
  process.exit(1);
});
