importScripts("lib/streamloom-core.js");

const core = self.StreamLoomCore;
const status = { state: "idle", mode: null, lastReply: null, activeTabId: null, lastVideo: null };

const client = new core.BridgeClient({
  url: "ws://127.0.0.1:" + core.DEFAULT_PORT,
  WebSocketImpl: WebSocket,
  hello: core.buildHelloMessage(chrome.runtime.getManifest().version, navigator.userAgent),
  onState: (state) => { status.state = state; },
  onMessage: (reply) => {
    status.lastReply = reply;
    if (reply.mode) status.mode = reply.mode;
  }
});
client.start();

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (message && message.type === "popup-status") {
    sendResponse(status);
    return false;
  }
  if (!sender.tab || !message) return false;
  if (message.type === "video") {
    if (!sender.tab.active) return false;
    const errors = core.validateVideoMessage(message);
    if (errors.length > 0) return false;
    status.activeTabId = sender.tab.id;
    status.lastVideo = { rect: message.rect, videoWidth: message.videoWidth, videoHeight: message.videoHeight, pageUrl: message.pageUrl };
    client.send(Object.assign({}, message, { tabId: sender.tab.id }));
  } else if (message.type === "video-lost") {
    client.send(Object.assign({}, message, { tabId: sender.tab.id }));
  }
  return false;
});

chrome.tabs.onActivated.addListener(({ tabId }) => {
  if (status.activeTabId !== null && status.activeTabId !== tabId) {
    client.send({ v: core.PROTOCOL_VERSION, type: "video-lost", tabId: status.activeTabId });
    status.activeTabId = null;
  }
});

chrome.tabs.onRemoved.addListener((tabId) => {
  if (status.activeTabId === tabId) {
    client.send({ v: core.PROTOCOL_VERSION, type: "video-lost", tabId });
    status.activeTabId = null;
  }
});
