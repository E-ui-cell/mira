const BRIDGE_URL = "ws://127.0.0.1:9223/gemma";
let socket = null;
let attachedTabId = null;
let connecting = false;
let reconnectTimer = null;

function isStudioUrl(url) {
  return typeof url === "string" && url.startsWith("https://aistudio.google.com/");
}

async function findStudioTab(preferredTabId) {
  if (Number.isInteger(preferredTabId)) {
    try {
      const tab = await chrome.tabs.get(preferredTabId);
      if (tab && isStudioUrl(tab.url)) return tab;
    } catch (_) {}
  }
  const tabs = await chrome.tabs.query({ url: "https://aistudio.google.com/*" });
  if (!tabs.length) throw new Error("No AI Studio tab is open in this Chrome profile.");
  const active = tabs.find(tab => tab.active);
  return active || tabs[0];
}

async function detachCurrent() {
  if (attachedTabId === null) return;
  const id = attachedTabId;
  attachedTabId = null;
  try { await chrome.debugger.detach({ tabId: id }); } catch (_) {}
}

function scheduleReconnect(tabId, delay = 1200) {
  if (reconnectTimer !== null) clearTimeout(reconnectTimer);
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    ensureBridge(tabId).catch(() => {});
  }, delay);
}

async function ensureBridge(preferredTabId) {
  if (socket && socket.readyState === WebSocket.OPEN) return;
  if (connecting) return;
  connecting = true;
  try {
    const tab = await findStudioTab(preferredTabId);
    const ws = new WebSocket(BRIDGE_URL);
    socket = ws;

    ws.onopen = async () => {
      try {
        await chrome.debugger.attach({ tabId: tab.id }, "1.3");
        attachedTabId = tab.id;
        ws.send(JSON.stringify({
          type: "hello",
          extensionId: chrome.runtime.id,
          tabId: tab.id,
          tabUrl: tab.url
        }));
      } catch (error) {
        ws.send(JSON.stringify({
          type: "hello-error",
          extensionId: chrome.runtime.id,
          tabId: tab.id,
          error: String(error && error.message ? error.message : error)
        }));
        ws.close();
      }
      connecting = false;
    };

    ws.onmessage = async event => {
      let message;
      try { message = JSON.parse(event.data); }
      catch (_) { return; }
      if (message.type === "ping") {
        ws.send(JSON.stringify({ type: "pong" }));
        return;
      }
      if (message.type !== "cdp" || !Number.isInteger(message.id)) return;

      try {
        if (attachedTabId === null) throw new Error("Chrome debugger is not attached to an AI Studio tab.");
        const result = await chrome.debugger.sendCommand(
          { tabId: attachedTabId },
          String(message.method),
          message.params || {}
        );
        ws.send(JSON.stringify({ type: "response", id: message.id, ok: true, result: result || {} }));
      } catch (error) {
        ws.send(JSON.stringify({
          type: "response",
          id: message.id,
          ok: false,
          error: String(error && error.message ? error.message : error)
        }));
      }
    };

    ws.onerror = () => {};
    ws.onclose = async () => {
      if (socket === ws) socket = null;
      await detachCurrent();
      connecting = false;
      scheduleReconnect(tab.id, 1500);
    };
  } catch (_) {
    connecting = false;
    scheduleReconnect(preferredTabId, 2000);
  }
}

chrome.runtime.onMessage.addListener((message, sender) => {
  if (message && message.type === "gemma-aistudio-page") {
    const tabId = sender && sender.tab ? sender.tab.id : undefined;
    ensureBridge(tabId).catch(() => {});
  }
});

chrome.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
  if (changeInfo.status === "complete" && isStudioUrl(tab.url)) {
    ensureBridge(tabId).catch(() => {});
  }
});

chrome.tabs.onActivated.addListener(async activeInfo => {
  try {
    const tab = await chrome.tabs.get(activeInfo.tabId);
    if (tab && isStudioUrl(tab.url)) ensureBridge(tab.id).catch(() => {});
  } catch (_) {}
});

chrome.runtime.onStartup.addListener(() => {
  chrome.tabs.query({ url: "https://aistudio.google.com/*" })
    .then(tabs => { if (tabs.length) ensureBridge(tabs[0].id).catch(() => {}); })
    .catch(() => {});
});

chrome.runtime.onInstalled.addListener(() => {
  chrome.tabs.query({ url: "https://aistudio.google.com/*" })
    .then(tabs => { if (tabs.length) ensureBridge(tabs[0].id).catch(() => {}); })
    .catch(() => {});
});

chrome.tabs.onRemoved.addListener(tabId => {
  if (tabId === attachedTabId) {
    detachCurrent().catch(() => {});
    if (socket) {
      try { socket.close(); } catch (_) {}
    }
  }
});

chrome.debugger.onDetach.addListener((source, reason) => {
  if (source && source.tabId === attachedTabId) {
    attachedTabId = null;
    if (socket && socket.readyState === WebSocket.OPEN) {
      socket.send(JSON.stringify({ type: "detached", reason: String(reason || "unknown") }));
    }
  }
});