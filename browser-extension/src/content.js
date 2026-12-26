// Floating macOS Liquid Glass drag-and-drop collector & toast overlay

(() => {
  if (window.__luminaContentLoaded) return;
  window.__luminaContentLoaded = true;

  const DROPZONE_ID = "lumina-liquid-dropzone";
  const TOAST_ID = "lumina-clip-toast";
  let draggedElement = null;
  let routeStart = 0;
  chrome.runtime.onMessage.addListener(message => {
    if (message.type === "LUMINA_ROUTE_CHANGED") routeStart = performance.now();
  });

  function ensureDropzone() {
    let el = document.getElementById(DROPZONE_ID);
    if (el) return el;

    el = document.createElement("div");
    el.id = DROPZONE_ID;
    el.textContent = "松手保存最高分辨率素材到 Lumina";
    Object.assign(el.style, {
      position: "fixed",
      top: "18px",
      left: "50%",
      transform: "translate(-50%, -96px)",
      zIndex: "2147483647",
      padding: "12px 26px",
      borderRadius: "999px",
      fontFamily: "-apple-system, BlinkMacSystemFont, sans-serif",
      fontSize: "14px",
      fontWeight: "600",
      color: "#111827",
      background: "rgba(255, 255, 255, 0.72)",
      backdropFilter: "blur(24px) saturate(180%)",
      WebkitBackdropFilter: "blur(24px) saturate(180%)",
      border: "1px solid rgba(255, 255, 255, 0.55)",
      boxShadow: "0 12px 32px rgba(0, 0, 0, 0.18), inset 0 1px 0 rgba(255, 255, 255, 0.8)",
      transition: "transform 180ms cubic-bezier(0.22, 1, 0.36, 1), background 150ms ease",
      pointerEvents: "none",
      opacity: "0",
    });

    el.addEventListener("dragover", (e) => {
      e.preventDefault();
      el.style.background = "rgba(59, 130, 246, 0.86)";
      el.style.color = "#FFFFFF";
    });

    el.addEventListener("dragleave", () => {
      el.style.background = "rgba(255, 255, 255, 0.72)";
      el.style.color = "#111827";
    });

    el.addEventListener("drop", (e) => {
      e.preventDefault();
      e.stopPropagation();
      const targetEl = draggedElement;
      draggedElement = null;
      hideDropzone();

      const adapters = window.__LuminaAdapters;
      const fromEl = targetEl ? adapters.collectBestCandidatesForElement(targetEl) : [];
      const fromDrop = extractDroppedUrls(e.dataTransfer).flatMap((u) =>
        adapters.getHighResCandidates(u)
      );
      const candidates = globalThis.__LuminaMedia.cleanCandidateUrls(
        globalThis.__LuminaMedia.mergeCandidateLists(fromEl, fromDrop),
        document.baseURI,
      ).slice(0, 10);

      if (!candidates.length) {
        showToast("未识别到可保存的图片或视频链接", true);
        return;
      }

      const ctx = adapters.extractContextForElement(targetEl);
      chrome.runtime.sendMessage(
        {
          type: "LUMINA_INGEST",
          payload: {
            media_url: candidates[0],
            candidate_urls: candidates,
            ...ctx,
          },
        },
        (resp) => {
          if (chrome.runtime.lastError) {
            showToast(`保存失败：${chrome.runtime.lastError.message}`, true);
            return;
          }
          if (resp?.ok) {
            const w = resp.data?.width;
            const h = resp.data?.height;
            showToast(w > 0 && h > 0 ? `已保存原图 ${w}×${h}` : "已保存到 Lumina 灵感库");
          } else {
            showToast(`保存失败：${resp?.error || "请确认本机 Lumina 服务已启动"}`, true);
          }
        }
      );
    });

    document.documentElement.appendChild(el);
    return el;
  }

  function extractDroppedUrls(dataTransfer) {
    const adapters = window.__LuminaAdapters;
    const urls = [];

    // RFC 2483: text/uri-list may contain `#` comment lines and multiple URLs.
    const uriList = dataTransfer?.getData("text/uri-list") || "";
    for (const line of uriList.split(/\r?\n/)) {
      const trimmed = line.trim();
      if (trimmed && !trimmed.startsWith("#") && adapters.isHttpUrl(trimmed)) {
        urls.push(trimmed);
      }
    }

    const plain = (dataTransfer?.getData("text/plain") || "").trim();
    if (plain && adapters.isHttpUrl(plain)) urls.push(plain);
    return urls;
  }

  function showDropzone() {
    const el = ensureDropzone();
    el.style.pointerEvents = "auto";
    el.style.opacity = "1";
    el.style.transform = "translate(-50%, 0)";
  }

  function hideDropzone() {
    const el = document.getElementById(DROPZONE_ID);
    if (!el) return;
    el.style.pointerEvents = "none";
    el.style.opacity = "0";
    el.style.transform = "translate(-50%, -96px)";
    el.style.background = "rgba(255, 255, 255, 0.72)";
    el.style.color = "#111827";
  }

  function showToast(message, isError = false) {
    let toast = document.getElementById(TOAST_ID);
    if (!toast) {
      toast = document.createElement("div");
      toast.id = TOAST_ID;
      Object.assign(toast.style, {
        position: "fixed",
        bottom: "24px",
        right: "24px",
        zIndex: "2147483647",
        padding: "10px 18px",
        borderRadius: "14px",
        fontFamily: "-apple-system, BlinkMacSystemFont, sans-serif",
        fontSize: "13px",
        fontWeight: "500",
        backdropFilter: "blur(20px) saturate(160%)",
        WebkitBackdropFilter: "blur(20px) saturate(160%)",
        boxShadow: "0 10px 28px rgba(0, 0, 0, 0.16)",
        transition: "opacity 200ms ease",
        pointerEvents: "none",
      });
      document.documentElement.appendChild(toast);
    }

    toast.textContent = message;
    toast.style.background = isError ? "rgba(220, 38, 38, 0.88)" : "rgba(17, 24, 39, 0.84)";
    toast.style.color = "#FFFFFF";
    toast.style.opacity = "1";

    clearTimeout(toast._timer);
    toast._timer = setTimeout(() => {
      toast.style.opacity = "0";
    }, 2800);
  }

  async function preparePageForScan() {
    const lazyImages = document.querySelectorAll("img[loading='lazy'], img[data-src], img[data-lazy-src], img[data-lazy]");
    const changedLazyImages = [];
    for (const img of lazyImages) {
      // Let native lazy-loading and page observers fetch their real source while
      // the popup is open. The URL attributes remain available as a fallback.
      if (img.getAttribute("loading") === "lazy") {
        changedLazyImages.push(img);
        img.setAttribute("loading", "eager");
      }
    }
    const pause = (ms) => new Promise(resolve => setTimeout(resolve, ms));
    const scroller = document.scrollingElement || document.documentElement;
    const originalTop = window.scrollY || 0;
    const viewport = Math.max(window.innerHeight || 800, 400);

    const scrollElement = async (element, viewportSize, restore = true) => {
      if (!element) return;
      const original = Number(element.scrollTop || 0);
      const maxTop = Math.max(0, Number(element.scrollHeight || 0) - Math.max(Number(element.clientHeight || 0), viewportSize));
      if (maxTop < 80) return;
      const steps = Math.min(48, Math.max(2, Math.ceil(maxTop / (Math.max(Number(element.clientHeight || 0), viewportSize) * 0.72))));
      for (let index = 0; index <= steps; index += 1) {
        element.scrollTop = Math.round(maxTop * index / steps);
        element.dispatchEvent?.(new Event("scroll", { bubbles: true }));
        await pause(70);
      }
      if (restore) {
        element.scrollTop = original;
        element.dispatchEvent?.(new Event("scroll", { bubbles: true }));
      }
    };

    try {
      // Pinterest and several modern sites keep their feed in an inner overflow
      // container. Scrolling only window leaves virtualized cards undiscovered.
      const nested = [];
      try {
        document.querySelectorAll?.("*").forEach(element => {
          if (!element || element === scroller || element === document.body || element === document.documentElement) return;
          const height = Number(element.clientHeight || 0);
          const scrollHeight = Number(element.scrollHeight || 0);
          if (height < 240 || scrollHeight <= height + 120) return;
          let overflow = "";
          try { overflow = getComputedStyle(element).overflowY || getComputedStyle(element).overflow || ""; } catch {}
          if (!/(auto|scroll|overlay)/i.test(overflow) && scrollHeight < height * 2) return;
          nested.push({ element, height, scrollHeight });
        });
      } catch {}
      nested.sort((a, b) => b.scrollHeight - a.scrollHeight);
      for (const { element, height } of nested.slice(0, 4)) {
        await scrollElement(element, Math.max(height, viewport));
      }

      if (scroller && typeof window.scrollTo === "function") {
        const maxTop = Math.max(0, Number(scroller.scrollHeight || 0) - viewport);
        const steps = Math.min(36, Math.max(1, Math.ceil(maxTop / (viewport * 0.8))));
        for (let index = 0; index <= steps; index += 1) {
          const top = Math.round(maxTop * index / steps);
          window.scrollTo({ top, behavior: "auto" });
          window.dispatchEvent(new Event("scroll", { bubbles: true }));
          await pause(75);
        }
        window.scrollTo({ top: originalTop, behavior: "auto" });
        window.dispatchEvent(new Event("scroll", { bubbles: true }));
      } else {
        window.dispatchEvent(new Event("scroll", { bubbles: true }));
      }
      await pause(180);
    } finally {
      for (const img of changedLazyImages) {
        if (img.isConnected) img.setAttribute("loading", "lazy");
      }
    }
  }

  async function scanPageImages() {
    const adapters = window.__LuminaAdapters;
    if (!routeStart && document.readyState === "complete") {
      const board = adapters.completePinterestBoard?.(document.baseURI);
      if (board) return board;
    }
    await preparePageForScan();
    const page = adapters.pageContext();
    const pinterestItems = await adapters.collectPinterestPageItems?.(document.baseURI);
    if (Array.isArray(pinterestItems)) return pinterestItems;
    let hasPinterestBootstrap = false;
    try {
      hasPinterestBootstrap = Boolean(
        document.querySelector?.('script#__PWS_INITIAL_PROPS__')
        || document.querySelector?.('script[id="__PWS_INITIAL_PROPS__"]'),
      );
    } catch {}
    if (page.site === "Pinterest" && hasPinterestBootstrap) {
      const fallback = [];
      const seenFallback = new Set();
      for (const url of adapters.extractEmbeddedMediaUrls(document, document.baseURI)) {
        const candidates = globalThis.__LuminaMedia.cleanCandidateUrls(
          globalThis.__LuminaMedia.mergeCandidateLists(
            globalThis.__LuminaMedia.getHighResCandidates(url, document.baseURI),
            [url],
          ),
          document.baseURI,
        ).slice(0, 10);
        const primary = candidates[0];
        if (!primary || seenFallback.has(primary)) continue;
        seenFallback.add(primary);
        fallback.push({ media_url: primary, candidate_urls: candidates, ...page });
      }
      return fallback;
    }
    const items = [];
    const seen = new Set();
    const excluded = new Set();
    const media = adapters.collectPageMedia(document.baseURI, excluded);
    for (const { element, candidates } of media) {
      const primary = candidates[0];
      if (!primary || seen.has(primary)) continue;
      candidates.forEach(url => seen.add(url));
      items.push({
        media_url: primary,
        candidate_urls: candidates,
        ...adapters.extractContextForElement(element, page),
      });
    }
    const resources = page.site === "Pinterest" ? [] :
      adapters.resourceMedia(performance.getEntriesByType("resource"), routeStart);
    for (const url of [...adapters.extractEmbeddedMediaUrls(document, document.baseURI), ...resources]) {
      if (seen.has(url) || excluded.has(url) || adapters.decoration(url)) continue;
      const resolver = globalThis.__LuminaMedia;
      const candidates = resolver.cleanCandidateUrls(
        resolver.mergeCandidateLists(resolver.getHighResCandidates(url, document.baseURI), [url]), document.baseURI,
      ).filter(value => !excluded.has(value)).slice(0, 10);
      const primary = candidates[0];
      if (!primary || seen.has(primary)) continue;
      candidates.forEach(value => seen.add(value));
      items.push({ media_url: primary, candidate_urls: candidates, ...page });
    }
    return items;
  }

  document.addEventListener("dragstart", (e) => {
    const target = e.target;
    if (target instanceof HTMLImageElement) {
      draggedElement = target;
      showDropzone();
    } else if (target instanceof Element) {
      const img = target.querySelector("img");
      if (img && Math.max(img.naturalWidth, img.clientWidth) >= 100) {
        draggedElement = img;
        showDropzone();
      }
    }
  });

  document.addEventListener("dragend", () => {
    hideDropzone();
    draggedElement = null;
  });

  window.addEventListener("drop", () => {
    hideDropzone();
    draggedElement = null;
  });

  // Support popup batch-collect request for visible images on current page.
  // Threshold is 160px so Pinterest /236x/ masonry thumbnails are captured and upgraded to /originals/.
  chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
    if (msg?.type === "LUMINA_SCAN_PAGE_IMAGES") {
      scanPageImages().then(
        items => sendResponse({ ok: true, items }),
        error => sendResponse({ ok: false, error: error?.message || "页面扫描失败" })
      );
      return true;
    } else if (msg?.type === "LUMINA_TOAST") {
      showToast(msg.message, Boolean(msg.isError));
      sendResponse({ ok: true });
    }
  });
})();
