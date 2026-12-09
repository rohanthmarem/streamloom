(() => {
  if (window.__streamLoomContentLoaded) return;
  window.__streamLoomContentLoaded = true;

  const core = globalThis.StreamLoomCore;
  const isTop = window === window.top;
  const childReports = new Map();
  const observed = new WeakSet();
  const ids = new WeakMap();
  const frameToken = Math.random().toString(36).slice(2, 8);
  let nextId = 1;
  let lastMessage = null;
  let lastSentAt = 0;
  let activeVideoId = null;
  let lostSince = 0;
  let frameRequested = false;
  let lastShadowScan = 0;
  let shadowVideos = [];

  const resizeObserver = new ResizeObserver(() => schedule());

  function idFor(video) {
    if (!ids.has(video)) ids.set(video, frameToken + "-" + nextId++);
    return ids.get(video);
  }

  function collectShadowVideos(root, out, depth) {
    if (depth > 4) return;
    root.querySelectorAll("*").forEach((element) => {
      if (element.shadowRoot) {
        element.shadowRoot.querySelectorAll("video").forEach((video) => out.push(video));
        collectShadowVideos(element.shadowRoot, out, depth + 1);
      }
    });
  }

  function allVideos() {
    const now = performance.now();
    if (now - lastShadowScan > 2000) {
      lastShadowScan = now;
      shadowVideos = [];
      collectShadowVideos(document, shadowVideos, 0);
    }
    const videos = Array.from(document.querySelectorAll("video")).concat(shadowVideos.filter((video) => video.isConnected));
    videos.forEach(observe);
    return videos;
  }

  function observe(video) {
    if (observed.has(video)) return;
    observed.add(video);
    resizeObserver.observe(video);
    ["play", "playing", "pause", "ended", "loadedmetadata", "resize", "emptied", "seeked"].forEach((name) => {
      video.addEventListener(name, schedule, { passive: true });
    });
  }

  function viewportSize() {
    return { width: window.innerWidth, height: window.innerHeight };
  }

  function localCandidates() {
    return allVideos().map((video) => {
      const bounds = video.getBoundingClientRect();
      const fit = getComputedStyle(video).objectFit;
      const content = core.contentRectForVideo({ x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height }, video.videoWidth, video.videoHeight, fit);
      return {
        id: idFor(video),
        rect: core.clipToViewport(content, viewportSize()),
        paused: video.paused,
        ended: video.ended,
        muted: video.muted || video.volume === 0,
        readyState: video.readyState,
        videoWidth: video.videoWidth,
        videoHeight: video.videoHeight
      };
    });
  }

  function bestCandidate() {
    const now = performance.now();
    const candidates = localCandidates();
    childReports.forEach((report, source) => {
      if (now - report.at > 2500) {
        childReports.delete(source);
      } else if (report.candidate) {
        candidates.push(report.candidate);
      }
    });
    const index = core.pickActiveVideo(candidates, viewportSize());
    return index >= 0 ? candidates[index] : null;
  }

  function isFullscreen() {
    return Boolean(document.fullscreenElement || document.webkitFullscreenElement);
  }

  function report() {
    frameRequested = false;
    const candidate = document.visibilityState === "visible" ? bestCandidate() : null;
    if (!isTop) {
      window.parent.postMessage({ [core.MESSAGE_KEY]: true, candidate }, "*");
      return;
    }
    const now = performance.now();
    if (!candidate) {
      if (activeVideoId && !lostSince) lostSince = now;
      if (activeVideoId && now - lostSince > 1500) {
        send(core.buildLostMessage(activeVideoId));
        activeVideoId = null;
        lastMessage = null;
      }
      return;
    }
    lostSince = 0;
    const message = core.buildVideoMessage({
      videoId: candidate.id,
      pageUrl: location.href,
      title: document.title,
      playing: !candidate.paused && !candidate.ended,
      fullscreen: isFullscreen(),
      rect: candidate.rect,
      viewport: {
        screenX: window.screenX,
        screenY: window.screenY,
        outerWidth: window.outerWidth,
        outerHeight: window.outerHeight,
        innerWidth: window.innerWidth,
        innerHeight: window.innerHeight
      },
      dpr: window.devicePixelRatio || 1,
      videoWidth: candidate.videoWidth,
      videoHeight: candidate.videoHeight,
      inIframe: !candidate.id.startsWith(frameToken),
      now: Date.now()
    });
    const changed = !lastMessage || core.rectsDiffer(lastMessage.rect, message.rect) || lastMessage.videoId !== message.videoId
      || lastMessage.fullscreen !== message.fullscreen || lastMessage.playing !== message.playing
      || lastMessage.viewport.screenX !== message.viewport.screenX || lastMessage.viewport.screenY !== message.viewport.screenY;
    if (changed || now - lastSentAt > 1000) {
      if (activeVideoId && activeVideoId !== message.videoId) send(core.buildLostMessage(activeVideoId));
      activeVideoId = message.videoId;
      lastMessage = message;
      lastSentAt = now;
      send(message);
    }
  }

  function send(message) {
    try {
      const pending = chrome.runtime.sendMessage(message);
      if (pending && pending.catch) pending.catch(() => {});
    } catch (error) {
      lastMessage = null;
    }
  }

  function schedule() {
    if (frameRequested) return;
    frameRequested = true;
    requestAnimationFrame(report);
  }

  window.addEventListener("message", (event) => {
    const data = event.data;
    if (!data || data[core.MESSAGE_KEY] !== true || !event.source) return;
    const frame = Array.from(document.querySelectorAll("iframe, frame")).find((element) => element.contentWindow === event.source);
    if (!frame) return;
    let candidate = null;
    if (data.candidate && data.candidate.rect) {
      const bounds = frame.getBoundingClientRect();
      const offset = core.iframeContentOffset({ x: bounds.x, y: bounds.y }, getComputedStyle(frame));
      candidate = Object.assign({}, data.candidate, {
        rect: core.clipToViewport(core.offsetRect(data.candidate.rect, offset), viewportSize())
      });
    }
    childReports.set(event.source, { candidate, at: performance.now() });
    schedule();
  });

  ["scroll", "resize", "fullscreenchange", "webkitfullscreenchange", "visibilitychange"].forEach((name) => {
    window.addEventListener(name, schedule, { passive: true, capture: true });
  });
  document.addEventListener("fullscreenchange", schedule, { passive: true });
  new MutationObserver(schedule).observe(document.documentElement, { childList: true, subtree: true });
  setInterval(schedule, 1000);
  schedule();
})();
