(() => {
  "use strict";

  const statusElement = document.querySelector("#status");
  const searchElement = document.querySelector("#video-search");
  const listElement = document.querySelector("#video-list");
  const template = document.querySelector("#video-template");
  let allVideos = [];

  const formatBytes = (bytes) => {
    if (bytes === 0) return "0 B";

    const units = ["B", "KB", "MB", "GB", "TB"];
    const unitIndex = Math.min(
      Math.floor(Math.log(bytes) / Math.log(1024)),
      units.length - 1,
    );
    const value = bytes / 1024 ** unitIndex;
    return `${value.toFixed(unitIndex === 0 ? 0 : 1)} ${units[unitIndex]}`;
  };

  const localTimeZone = Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC";
  const uploadTimeFormatter = new Intl.DateTimeFormat("en-CA", {
    timeZone: localTimeZone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hourCycle: "h23",
    timeZoneName: "longOffset",
  });

  const formatUploadTime = (value) => {
    const date = new Date(value);
    if (Number.isNaN(date.getTime())) return "upload date not found";

    const parts = Object.fromEntries(
      uploadTimeFormatter
        .formatToParts(date)
        .filter((part) => part.type !== "literal")
        .map((part) => [part.type, part.value]),
    );

    return (
      `${parts.year}-${parts.month}-${parts.day} ` +
      `${parts.hour}:${parts.minute}:${parts.second} ` +
      `${parts.timeZoneName} (${localTimeZone})`
    );
  };

  const displayTitle = (name) => name.replace(/\.mp4$/i, "");

  const normalize = (value) => value.normalize("NFKC").toLocaleLowerCase("ko-KR");

  const showMessage = (message, className) => {
    const paragraph = document.createElement("p");
    paragraph.className = className;
    paragraph.textContent = message;
    listElement.replaceChildren(paragraph);
  };

  const renderVideos = (videos, hasQuery = false) => {
    if (videos.length === 0) {
      showMessage(
        hasQuery ? "No matching results found" : "No videos found",
        "empty",
      );
      return;
    }

    const fragment = document.createDocumentFragment();

    videos.forEach((item, index) => {
      const article = template.content.firstElementChild.cloneNode(true);
      const toggle = article.querySelector(".video-toggle");
      const panel = article.querySelector(".video-panel");
      const video = article.querySelector("video");
      const meta = article.querySelector(".file-meta");
      const panelId = `video-panel-${index}`;

      panel.id = panelId;
      toggle.textContent = item.title;
      toggle.setAttribute("aria-controls", panelId);
      video.dataset.src = item.url;
      video.setAttribute("aria-label", `${item.title} Play`);
      meta.textContent = `${formatBytes(item.size)} · ${formatUploadTime(item.lastModified)}`;

      toggle.addEventListener("click", () => {
        const willOpen = toggle.getAttribute("aria-expanded") !== "true";
        toggle.setAttribute("aria-expanded", willOpen.toString());
        panel.hidden = !willOpen;

        if (willOpen && !video.getAttribute("src")) {
          video.src = video.dataset.src;
          video.load();
        }

        if (!willOpen) video.pause();
      });

      video.addEventListener("play", () => {
        document.querySelectorAll("video").forEach((otherVideo) => {
          if (otherVideo !== video) otherVideo.pause();
        });
      });

      fragment.append(article);
    });

    listElement.replaceChildren(fragment);
  };

  const applySearch = () => {
    const query = normalize(searchElement.value.trim());
    const filtered = query
      ? allVideos.filter((item) => normalize(item.title).includes(query))
      : allVideos;
    renderVideos(filtered, query.length > 0);
  };

  const loadVideos = async () => {
    const apiUrl = window.APP_CONFIG?.apiUrl;
    if (!apiUrl) {
      throw new Error("API URL is not configured");
    }

    const endpoint = new URL(apiUrl, window.location.origin);
    endpoint.searchParams.set("refresh", Date.now().toString());

    const response = await fetch(endpoint, {
      cache: "no-store",
      headers: { Accept: "application/json" },
    });

    if (!response.ok) {
      throw new Error(`Video API returned ${response.status}`);
    }

    const payload = await response.json();
    if (!Array.isArray(payload.videos)) {
      throw new Error("Video API returned an invalid response");
    }

    allVideos = payload.videos.map((item) => ({
      ...item,
      title: displayTitle(item.name),
    }));
    applySearch();
    statusElement.textContent = "";
  };

  searchElement.addEventListener("input", applySearch);

  loadVideos()
    .catch((error) => {
      console.error(error);
      statusElement.textContent = "Failed to load the video list";
      showMessage("Refresh the page", "error");
    })
    .finally(() => {
      listElement.setAttribute("aria-busy", "false");
    });
})();
