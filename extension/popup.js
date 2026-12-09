function render(status) {
  const state = document.getElementById("state");
  state.textContent = status ? status.state : "unavailable";
  state.className = status ? status.state : "";
  document.getElementById("mode").textContent = (status && status.mode) || "—";
  const video = status && status.lastVideo;
  document.getElementById("video").textContent = video
    ? video.videoWidth + "×" + video.videoHeight + " at " + Math.round(video.rect.width) + "×" + Math.round(video.rect.height)
    : "none";
}

chrome.runtime.sendMessage({ type: "popup-status" }).then(render).catch(() => render(null));
