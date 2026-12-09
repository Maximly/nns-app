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

  // 10. Session registration flow: register before proxy; failure → auth fallback.
  await scenario("session registration flow", async (m, ctx) => {
    let registerWorks = true;
    const registerCalls = [];
    ctx.fetch = async (url, options) => {
      if (url.endsWith("/register")) {
        registerCalls.push(url);
        if (registerWorks) return { ok: true, status: 200, json: async () => ({ ok: true }) };
        return { ok: false, status: 403, json: async () => ({ ok: false }) };
      }
      if (url.endsWith("/healthz")) {
        if (registerWorks) return { ok: true, status: 200, text: async () => "nns-web-ok" };
        return { ok: false, status: 407, text: async () => "" };
      }
      throw new TypeError("Failed to fetch");
    };
    await m.chrome.storage.local.set({ profiles: [PROFILE], selectedId: PROFILE.id });
    await send(m.listeners, "connect");
    assert(registerCalls.length === 1, "registration was not performed on connect");
    assert(registerCalls[0].startsWith("https://"), "fresh connect must register directly (https)");
    assert(m.state.degraded === false, "healthy session connect degraded");
    assert(m.state.needsLogin === false, "needsLogin set with working registration");

    // Registration broken: fall back to the login-dialog guidance.
    registerWorks = false;
    await send(m.listeners, "connect");
    assert(m.state.degraded === true, "auth failure not marked degraded");
    assert(m.state.needsLogin === true, "needsLogin not set on registration failure");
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

  // 12. Gateway switch: the target's registration token goes over https to
  // the TARGET bridge (end-to-end TLS through the old proxy), never via a
  // plaintext http request the old gateway could read.
  await scenario("gateway switch registers via https to target", async (m, ctx) => {
    const registerUrls = [];
    ctx.fetch = async (url) => {
      if (url.endsWith("/register")) {
        registerUrls.push(url);
        return { ok: true, status: 200, json: async () => ({ ok: true }) };
      }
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
    const switchUrl = registerUrls[registerUrls.length - 1];
    assert(switchUrl.startsWith("https://127.0.0.2:45001/register"),
      "switch registration must be https to the target bridge, got " + switchUrl);
    assert(registerUrls[0].startsWith("https://127.0.0.1:45000/register"),
      "fresh registration should be direct https, got " + registerUrls[0]);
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

    const mine = { isProxy: true, challenger: { host: "127.0.0.1", port: 45000 }, statusCode: 407 };
    let r = await answer(mine);
    assert(r.authCredentials && r.authCredentials.username === "browser" &&
      r.authCredentials.password === "tok", "wrong credentials supplied");
    r = await answer({ isProxy: false, challenger: { host: "example.com", port: 443 }, statusCode: 401 });
    assert(!r.authCredentials && !r.cancel, "answered a website challenge");
    r = await answer({ isProxy: true, challenger: { host: "evil.example", port: 45000 }, statusCode: 407 });
    assert(!r.authCredentials && !r.cancel, "answered a foreign proxy challenge");
    await answer(mine);
    await answer(mine);
    r = await answer(mine);
    assert(r.cancel === true, "retry cap not enforced");
  });

  console.log("Chrome extension state-machine regression tests passed.");
}

main().catch((error) => {
  console.error("FAIL: " + (error && error.stack || error));
  process.exit(1);
});
