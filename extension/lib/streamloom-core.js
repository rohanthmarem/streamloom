(function (root, factory) {
  const api = factory();
  if (typeof module === "object" && module.exports) {
    module.exports = api;
  } else {
    root.StreamLoomCore = api;
  }
})(typeof globalThis !== "undefined" ? globalThis : this, function () {
  const PROTOCOL_VERSION = 1;
  const DEFAULT_PORT = 47821;
  const MESSAGE_KEY = "__streamloom_frame_rect__";

  function intersectionArea(rect, viewport) {
    const left = Math.max(rect.x, 0);
    const top = Math.max(rect.y, 0);
    const right = Math.min(rect.x + rect.width, viewport.width);
    const bottom = Math.min(rect.y + rect.height, viewport.height);
    return Math.max(0, right - left) * Math.max(0, bottom - top);
  }

  function scoreVideo(candidate, viewport) {
    const area = intersectionArea(candidate.rect, viewport);
    if (area < 64 * 36) return 0;
    if (candidate.readyState < 2 || candidate.videoWidth === 0) return 0;
    const playingBonus = !candidate.paused && !candidate.ended ? 4 : 1;
    const audibleBonus = candidate.muted ? 1 : 1.25;
    return area * playingBonus * audibleBonus;
  }

  function pickActiveVideo(candidates, viewport) {
    let best = -1;
    let bestScore = 0;
    candidates.forEach((candidate, index) => {
      const score = scoreVideo(candidate, viewport);
      if (score > bestScore) {
        best = index;
        bestScore = score;
      }
    });
    return best;
  }

  function roundRect(rect) {
    return {
      x: Math.round(rect.x * 100) / 100,
      y: Math.round(rect.y * 100) / 100,
      width: Math.round(rect.width * 100) / 100,
      height: Math.round(rect.height * 100) / 100
    };
  }

  function offsetRect(rect, offset) {
    return { x: rect.x + offset.x, y: rect.y + offset.y, width: rect.width, height: rect.height };
  }

  function iframeContentOffset(frameRect, style) {
    const value = (name) => parseFloat((style && style[name]) || "0") || 0;
    return {
      x: frameRect.x + value("borderLeftWidth") + value("paddingLeft"),
      y: frameRect.y + value("borderTopWidth") + value("paddingTop")
    };
  }

  function clipToViewport(rect, viewport) {
    const left = Math.max(rect.x, 0);
    const top = Math.max(rect.y, 0);
    const right = Math.min(rect.x + rect.width, viewport.width);
    const bottom = Math.min(rect.y + rect.height, viewport.height);
    return { x: left, y: top, width: Math.max(0, right - left), height: Math.max(0, bottom - top) };
  }

  function contentRectForVideo(rect, videoWidth, videoHeight, objectFit) {
    if (!videoWidth || !videoHeight || objectFit === "fill" || objectFit === "cover") return rect;
    const scale = Math.min(rect.width / videoWidth, rect.height / videoHeight);
    const width = videoWidth * scale;
    const height = videoHeight * scale;
    return { x: rect.x + (rect.width - width) / 2, y: rect.y + (rect.height - height) / 2, width, height };
  }

  function rectsDiffer(a, b, tolerance) {
    if (!a || !b) return true;
    const t = tolerance === undefined ? 0.5 : tolerance;
    return Math.abs(a.x - b.x) > t || Math.abs(a.y - b.y) > t || Math.abs(a.width - b.width) > t || Math.abs(a.height - b.height) > t;
  }

  function buildVideoMessage(input) {
    return {
      v: PROTOCOL_VERSION,
      type: "video",
      videoId: String(input.videoId),
      pageUrl: input.pageUrl,
      title: input.title,
      playing: Boolean(input.playing),
      fullscreen: Boolean(input.fullscreen),
      rect: roundRect(input.rect),
      viewport: {
        screenX: input.viewport.screenX,
        screenY: input.viewport.screenY,
        outerWidth: input.viewport.outerWidth,
        outerHeight: input.viewport.outerHeight,
        innerWidth: input.viewport.innerWidth,
        innerHeight: input.viewport.innerHeight
      },
      dpr: input.dpr,
      videoWidth: Math.round(input.videoWidth),
      videoHeight: Math.round(input.videoHeight),
      inIframe: Boolean(input.inIframe),
      ts: input.now
    };
  }

  function buildLostMessage(videoId) {
    return { v: PROTOCOL_VERSION, type: "video-lost", videoId: videoId ? String(videoId) : undefined };
  }

  function buildHelloMessage(version, browser) {
    return { v: PROTOCOL_VERSION, type: "hello", client: "streamloom-extension", version, browser };
  }

  function validateVideoMessage(message) {
    const errors = [];
    const isNumber = (value) => typeof value === "number" && Number.isFinite(value);
    if (message.v !== PROTOCOL_VERSION) errors.push("v must equal " + PROTOCOL_VERSION);
    if (message.type !== "video") errors.push("type must be video");
    if (typeof message.videoId !== "string" || message.videoId.length === 0) errors.push("videoId required");
    if (typeof message.playing !== "boolean") errors.push("playing must be boolean");
    if (typeof message.fullscreen !== "boolean") errors.push("fullscreen must be boolean");
    const rect = message.rect || {};
    ["x", "y", "width", "height"].forEach((key) => { if (!isNumber(rect[key])) errors.push("rect." + key + " must be finite"); });
    if (!(rect.width > 0 && rect.height > 0)) errors.push("rect must have positive size");
    const viewport = message.viewport || {};
    ["screenX", "screenY", "outerWidth", "outerHeight", "innerWidth", "innerHeight"].forEach((key) => {
      if (!isNumber(viewport[key])) errors.push("viewport." + key + " must be finite");
    });
    if (!(isNumber(message.dpr) && message.dpr > 0)) errors.push("dpr must be positive");
    if (!Number.isInteger(message.videoWidth) || !Number.isInteger(message.videoHeight)) errors.push("video dimensions must be integers");
    return errors;
  }

  class BridgeClient {
    constructor(options) {
      this.url = options.url || "ws://127.0.0.1:" + DEFAULT_PORT;
      this.WebSocketImpl = options.WebSocketImpl;
      this.schedule = options.setTimeout || setTimeout;
      this.cancel = options.clearTimeout || clearTimeout;
      this.onState = options.onState || function () {};
      this.onMessage = options.onMessage || function () {};
      this.hello = options.hello;
      this.heartbeatMs = options.heartbeatMs || 20000;
      this.socket = null;
      this.queue = [];
      this.attempt = 0;
      this.stopped = false;
      this.retryTimer = null;
      this.heartbeatTimer = null;
      this.state = "idle";
    }

    static backoffDelay(attempt) {
      return Math.min(500 * Math.pow(2, attempt), 15000);
    }

    setState(state) {
      this.state = state;
      this.onState(state);
    }

    start() {
      this.stopped = false;
      this.connect();
    }

    connect() {
      if (this.stopped) return;
      this.setState("connecting");
      let socket;
      try {
        socket = new this.WebSocketImpl(this.url);
      } catch (error) {
        this.scheduleRetry();
        return;
      }
      this.socket = socket;
      socket.onopen = () => {
        this.attempt = 0;
        this.setState("connected");
        if (this.hello) socket.send(JSON.stringify(this.hello));
        const pending = this.queue.splice(0);
        pending.forEach((message) => socket.send(JSON.stringify(message)));
        this.startHeartbeat();
      };
      socket.onmessage = (event) => {
        try {
          this.onMessage(JSON.parse(typeof event.data === "string" ? event.data : String(event.data)));
        } catch (error) {
          this.onMessage({ type: "error", error: "unparseable reply" });
        }
      };
      socket.onclose = () => {
        this.stopHeartbeat();
        if (this.socket === socket) this.socket = null;
        if (!this.stopped) {
          this.setState("disconnected");
          this.scheduleRetry();
        }
      };
      socket.onerror = () => {};
    }

    scheduleRetry() {
      if (this.stopped || this.retryTimer) return;
      const delay = BridgeClient.backoffDelay(this.attempt);
      this.attempt += 1;
      this.retryTimer = this.schedule(() => {
        this.retryTimer = null;
        this.connect();
      }, delay);
    }

    startHeartbeat() {
      this.stopHeartbeat();
      this.heartbeatTimer = this.schedule(() => {
        this.send({ v: PROTOCOL_VERSION, type: "ping" });
        this.startHeartbeat();
      }, this.heartbeatMs);
    }

    stopHeartbeat() {
      if (this.heartbeatTimer) this.cancel(this.heartbeatTimer);
      this.heartbeatTimer = null;
    }

    send(message) {
      const open = this.socket && this.socket.readyState === 1;
      if (open) {
        this.socket.send(JSON.stringify(message));
        return true;
      }
      if (message.type !== "ping") {
        this.queue = this.queue.filter((queued) => queued.type !== message.type || queued.videoId !== message.videoId);
        this.queue.push(message);
        if (this.queue.length > 16) this.queue.shift();
      }
      return false;
    }

    stop() {
      this.stopped = true;
      this.stopHeartbeat();
      if (this.retryTimer) this.cancel(this.retryTimer);
      this.retryTimer = null;
      if (this.socket) this.socket.close();
      this.socket = null;
      this.setState("stopped");
    }
  }

  return {
    PROTOCOL_VERSION,
    DEFAULT_PORT,
    MESSAGE_KEY,
    intersectionArea,
    scoreVideo,
    pickActiveVideo,
    roundRect,
    offsetRect,
    iframeContentOffset,
    clipToViewport,
    contentRectForVideo,
    rectsDiffer,
    buildVideoMessage,
    buildLostMessage,
    buildHelloMessage,
    validateVideoMessage,
    BridgeClient
  };
});
