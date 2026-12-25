// Site-specific highest-resolution media & metadata extractors.
// Delegates URL upgrading and candidate generation to `globalThis.__LuminaMedia`.

(() => {
  if (window.__LuminaAdapters) return;

  const m = globalThis.__LuminaMedia;
  const cache = new WeakMap();
  const site = m.siteTag(window.location.hostname.toLowerCase());

  const HIGHRES_ATTRS = [
    "data-original",
    "data-orig-src",
    "data-full-src",
    "data-zoom-image",
    "data-highres",
    "data-large-file",
    "data-src",
    "data-lazy-src",
    "data-lazy",
    "data-url",
    "data-image",
    "data-original-src",
    "data-fallback-src",
    "data-full",
    "data-large",
    "data-video",
    "data-video-src",
    "data-video-url",
    "data-media",
    "data-media-url",
    "data-file",
    "data-hls",
    "data-m3u8",
    "data-mp4",
  ];

  const BACKGROUND_ATTRS = [
    "data-bg",
    "data-background",
    "data-background-image",
    "data-bg-image",
    "data-lazy-background",
  ];
  const DEFERRED_ATTRS = new Set(["data-src", "data-lazy-src", "data-lazy", "data-url"]);

  /**
   * Parses an HTML `srcset` attribute safely even when CDN URLs contain commas
   * (e.g. Cloudinary/Imgix transforms like `w_800,f_auto`).
   */
  function parseSrcset(srcset) {
    if (!srcset) return [];
    const results = [];
    let i = 0;
    const len = srcset.length;

    while (i < len) {
      while (i < len && /[\s,]/.test(srcset[i])) i += 1;
      if (i >= len) break;

      const urlStart = i;
      while (i < len && !/\s/.test(srcset[i])) i += 1;
      let url = srcset.slice(urlStart, i);

      let hasDescriptor = true;
      if (url.endsWith(",")) {
        url = url.slice(0, -1);
        hasDescriptor = false;
      }

      let descriptor = "";
      if (hasDescriptor) {
        while (i < len && /\s/.test(srcset[i])) i += 1;
        const descStart = i;
        while (i < len && srcset[i] !== ",") i += 1;
        descriptor = srcset.slice(descStart, i).trim();
        if (i < len && srcset[i] === ",") i += 1;
      }

      if (!url) continue;
      let absolute;
      try { absolute = new URL(url, document.baseURI); } catch { continue; }
      if (!/^https?:$/.test(absolute.protocol)) continue;
      const num = parseFloat(descriptor);
      const isWidth = descriptor.endsWith("w");
      results.push({
        url: absolute.href,
        score: isWidth ? num : (descriptor.endsWith("x") ? num : 1),
        isWidth,
      });
    }
    return results;
  }

  function rankSrcset(candidates) {
    if (!candidates.length) return [];
    const withWidth = candidates.filter((c) => c.isWidth);
    const pool = withWidth.length ? withWidth : candidates;
    return pool.slice().sort((a, b) => b.score - a.score).map((c) => c.url);
  }

  // Cache only the candidate list. Per-post text and links can change independently.
  function collectBestCandidatesForElement(img, base = document.baseURI) {
    if (!img) return [];
    const tag = String(img.tagName || "").toLowerCase();
    const current = img.currentSrc || img.src || "";
    const src = img.getAttribute?.("src") || "";
    const srcset = img.getAttribute?.("srcset") || "";
    const poster = img.getAttribute?.("poster") || "";
    const href = img.closest?.("a[href]")?.href || "";
    const picture = img.parentElement?.tagName === "PICTURE" ? img.parentElement : null;
    const mediaParent = tag === "source" ? img.parentElement : (tag === "video" ? img : null);
    const inputs = [base, current, src, srcset, poster, href];
    const attrStart = inputs.length;
    for (const name of HIGHRES_ATTRS.concat(BACKGROUND_ATTRS)) inputs.push(img.getAttribute?.(name) || "");
    const sourceStart = inputs.length;
    if (picture) {
      for (const source of picture.querySelectorAll("source[srcset], source[src]")) {
        inputs.push(source.getAttribute?.("srcset") || source.getAttribute?.("src") || source.srcset || "");
      }
    }
    if (mediaParent && mediaParent.tagName === "VIDEO") {
      for (const source of mediaParent.querySelectorAll("source[src], source[srcset], source[data-src], source[data-url]")) {
        inputs.push(
          source.getAttribute?.("src")
          || source.getAttribute?.("srcset")
          || source.getAttribute?.("data-src")
          || source.getAttribute?.("data-url")
          || "",
        );
      }
    }
    if (tag === "source") {
      inputs.push(img.getAttribute("src") || "");
    }
    const style = img.getAttribute?.("style") || "";
    if (style) inputs.push(style);
    try {
      const computed = getComputedStyle(img);
      if (computed?.backgroundImage && computed.backgroundImage !== "none") inputs.push(computed.backgroundImage);
    } catch {}
    const old = cache.get(img);
    if (old && old.inputs.length === inputs.length && inputs.every((v, i) => old.inputs[i] === v)) {
      return old.urls;
    }

    const scored = new Map();
    let sequence = 0;
    const add = (raw, allowGeneric = false, sourceScore = 0) => {
      if (!raw) return;
      const cssUrls = typeof raw === "string" && raw.includes("url(")
        ? Array.from(raw.matchAll(/url\(\s*["']?([^"')]+)["']?\s*\)/gi), match => match[1])
        : [raw];
      for (const value of cssUrls) {
        const candidates = m.getHighResCandidates(value, base);
        const direct = candidates.filter(url => m.isLikelyDirectMediaUrl(url, base));
        const ordered = allowGeneric ? candidates : direct;
        for (const [index, url] of ordered.entries()) {
          const score = sourceScore - index * 12 + m.mediaCandidateQualityScore(url, base);
          const old = scored.get(url);
          if (!old || score > old.score) {
            scored.set(url, { score, sequence: old?.sequence ?? sequence++ });
          }
        }
      }
    };
    if (href && m.isLikelyDirectMediaUrl(href, base)) add(href, true, 20);
    for (const [index, name] of HIGHRES_ATTRS.entries()) {
      if (!DEFERRED_ATTRS.has(name)) {
        const sourceScore = name === "data-original" || name === "data-orig-src"
          ? 320
          : name.includes("highres") || name.includes("full") || name.includes("large")
            ? 260
            : 150 - index;
        add(img.getAttribute?.(name) || "", false, sourceScore);
      }
    }
    for (const name of BACKGROUND_ATTRS) add(img.getAttribute?.(name) || "", false, 100);
    {
      const variants = [];
      for (const value of inputs.slice(sourceStart)) {
        if (typeof value === "string" && value.includes("url(")) add(value, false, 90);
        else variants.push(...parseSrcset(value));
      }
      variants.push(...parseSrcset(srcset));
      for (const variant of variants) {
        add(variant.url, true, 180 + Math.min(variant.score, 4000) / 10);
      }
    }
    for (const name of DEFERRED_ATTRS) add(img.getAttribute?.(name) || "", false, 80);
    const hasLoadedMedia = Number(img.naturalWidth || img.videoWidth || 0) > 0;
    add(current, hasLoadedMedia, hasLoadedMedia ? 210 : 70);
    add(src, hasLoadedMedia, hasLoadedMedia ? 120 : 60);
    add(poster, hasLoadedMedia || tag === "video", hasLoadedMedia || tag === "video" ? 120 : 60);
    const list = Array.from(scored.entries())
      .sort((a, b) => b[1].score - a[1].score || a[1].sequence - b[1].sequence)
      .slice(0, 10)
      .map(([url]) => url);
    // Always retain a URL that the browser actually displayed.
    const fallback = current || img.src;
    if (list.length === 10 && fallback && !scored.has(fallback) && m.isHttpUrl(fallback)) list[9] = fallback;
    cache.set(img, { inputs, urls: list });
    return list;
  }

  function collectMediaElements(root = document) {
    const result = [];
    const seen = new Set();
    const add = (el) => {
      if (!el || seen.has(el)) return;
      seen.add(el);
      result.push(el);
    };
    const selector = [
      "img", "picture source", "video", "video source",
      ...HIGHRES_ATTRS.map(name => `[${name}]`),
      ...BACKGROUND_ATTRS.map(name => `[${name}]`),
    ].join(",");
    try {
      if (root.matches?.(selector)) add(root);
      const all = root.querySelectorAll?.("*") || [];
      for (const el of all) {
        const tag = String(el.tagName || "").toLowerCase();
        const knownTag = tag === "img" || tag === "video" || Boolean(el.currentSrc || el.src || el.getAttribute?.("src") || el.getAttribute?.("srcset"))
          || (tag === "source" && el.parentElement?.tagName === "PICTURE")
          || (tag === "source" && el.parentElement?.tagName === "VIDEO");
        const knownAttrs = HIGHRES_ATTRS.concat(BACKGROUND_ATTRS).some(name => el.getAttribute?.(name));
        if (el.matches?.(selector) || knownTag || knownAttrs) {
          add(el);
          continue;
        }
        try {
          const background = getComputedStyle(el).backgroundImage;
          if (background && background !== "none" && background.includes("url(")) add(el);
        } catch {}
      }
      root.images?.forEach?.(add);
    } catch {}
    return result;
  }

  function walkMediaRoots(root, visit, seen = new Set()) {
    if (!root || seen.has(root)) return;
    seen.add(root);
    visit(root);
    const elements = [];
    try { root.querySelectorAll?.("*").forEach(el => elements.push(el)); } catch {}
    for (const el of elements) {
      if (el.shadowRoot) walkMediaRoots(el.shadowRoot, visit, seen);
      if (el.tagName === "IFRAME") {
        try { if (el.contentDocument) walkMediaRoots(el.contentDocument, visit, seen); } catch {}
      }
    }
  }

  function collectPageMedia(base = document.baseURI) {
    const items = [];
    const seenElements = new Set();
    const seenPrimary = new Set();
    const seenUrls = new Set();
    walkMediaRoots(document, root => {
      for (const el of collectMediaElements(root)) {
        if (seenElements.has(el)) continue;
        seenElements.add(el);
        const candidates = collectBestCandidatesForElement(el, root.baseURI || base);
        if (!candidates.length) continue;
        // Any high-resolution candidate is sufficient to keep a lazy or hidden image.
        // Only reject obvious non-media data URLs and tiny tracking pixels.
        const width = Number(el.naturalWidth || el.videoWidth || el.width || 0);
        const height = Number(el.naturalHeight || el.videoHeight || el.height || 0);
        if (width > 0 && height > 0 && width <= 2 && height <= 2) continue;
        const primary = candidates[0];
        // Deduplicate by the chosen high-resolution URL. A shared lazy-loading
        // placeholder may appear in many candidate lists and must not suppress
        // distinct images that each have their own data-* source.
        if (seenPrimary.has(primary) || candidates.every(url => seenUrls.has(url))) continue;
        seenPrimary.add(primary);
        candidates.forEach(url => seenUrls.add(url));
        items.push({ element: el, candidates });
      }
    });
    return items;
  }

  // Pinterest boards expose a first page in __PWS_INITIAL_PROPS__ and keep the
  // rest behind BoardFeedResource pagination. Keep this path separate from the
  // generic DOM scanner so avatars, recommendation modules and preload links
  // cannot become collectible board pins.
  function parsePinterestJsonScript(script) {
    const text = script?.textContent || script?.innerText || "";
    if (!text.trim()) return null;
    try { return JSON.parse(text); } catch {}
    const start = text.indexOf("{");
    const end = text.lastIndexOf("}");
    if (start < 0 || end <= start) return null;
    try {
      return JSON.parse(text.slice(start, end + 1)
        .replace(/&quot;/g, '"')
        .replace(/&#x2F;/gi, "/"));
    } catch {
      return null;
    }
  }

  function pinterestImageScore(key) {
    const value = String(key || "").toLowerCase();
    if (value === "orig" || value === "original" || value === "originals") return 100000;
    const match = value.match(/^(\d+)x(?:\d+)?$/);
    return match ? Number(match[1]) : 0;
  }

  function pinterestImageUrl(value, base) {
    if (!value || typeof value !== "string") return "";
    const normalized = value
      .replace(/\\u002F/gi, "/")
      .replace(/\\\//g, "/")
      .replace(/&amp;/g, "&")
      .trim();
    try {
      const parsed = new URL(normalized, base);
      return /^https?:$/.test(parsed.protocol) ? parsed.href : "";
    } catch {
      return "";
    }
  }

  function pinterestPinCandidates(pin, base) {
    if (!pin || typeof pin !== "object") return [];
    const values = [];
    const images = pin.images && typeof pin.images === "object" ? pin.images : {};
    for (const [key, value] of Object.entries(images)) {
      const url = pinterestImageUrl(value?.url, base);
      if (!url || !m.isLikelyDirectMediaUrl(url, base)) continue;
      values.push({ url, score: pinterestImageScore(key) + Number(value?.width || 0) * Number(value?.height || 0) / 1000 });
    }
    values.sort((a, b) => b.score - a.score);
    const result = [];
    for (const item of values) {
      result.push(...m.getHighResCandidates(item.url, base));
    }
    if (pin.videos && typeof pin.videos === "object") {
      const walk = value => {
        if (!value) return;
        if (typeof value === "string") {
          const url = pinterestImageUrl(value, base);
          if (url && m.isLikelyDirectVideoUrl(url, base)) result.push(...m.getHighResCandidates(url, base));
          return;
        }
        if (Array.isArray(value)) return value.forEach(walk);
        if (typeof value === "object") Object.values(value).forEach(walk);
      };
      walk(pin.videos);
    }
    return m.cleanCandidateUrls(result, base).slice(0, 10);
  }

  function getPinterestFeedSnapshot(root = document, base = document.baseURI) {
    if (site !== "Pinterest") return null;
    let script = null;
    try {
      script = root.querySelector?.('script#__PWS_INITIAL_PROPS__')
        || root.querySelector?.('script[id="__PWS_INITIAL_PROPS__"]');
    } catch {}
    const payload = parsePinterestJsonScript(script);
    const state = payload?.initialReduxState;
    if (!state || typeof state !== "object") return null;

    const resources = state.resources?.BoardFeedResource;
    let resource = null;
    let resourceKey = "";
    if (resources && typeof resources === "object") {
      for (const [key, value] of Object.entries(resources)) {
        if (value && Array.isArray(value.data)) {
          resource = value;
          resourceKey = key;
          break;
        }
      }
    }
    if (!resource) return null;

    let options = {};
    try {
      const pairs = JSON.parse(resourceKey);
      if (Array.isArray(pairs)) options = Object.fromEntries(pairs);
    } catch {}
    const boardId = String(options.board_id || "");
    const expectedCount = Number(state.boards?.[boardId]?.pin_count || 0);
    const pins = Array.isArray(resource.data)
      ? resource.data.filter(pin => pin && pin.type === "pin")
      : [];
    return {
      boardId,
      expectedCount,
      options: { ...options, board_id: boardId || options.board_id },
      pins,
      nextBookmark: resource.nextBookmark || "",
    };
  }

  function collectPinterestDomItems(base = document.baseURI, expectedCount = 0) {
    if (site !== "Pinterest") return [];
    const pinLinks = Array.from(document.querySelectorAll?.('a[href*="/pin/"]') || []);
    if (!pinLinks.length) return [];
    const marker = pinLinks.length
      ? Array.from(document.querySelectorAll?.('a[href*="/_tools/shop/"]') || [])
        .find(link => /更多基于此图板推荐|recommend/i.test(link.textContent || ""))
      : null;
    const seenPins = new Set();
    const result = [];
    for (const link of pinLinks) {
      if (marker && (link.compareDocumentPosition(marker) & Node.DOCUMENT_POSITION_PRECEDING) !== 0) continue;
      const pinUrl = link.href || "";
      if (!pinUrl || seenPins.has(pinUrl)) continue;
      seenPins.add(pinUrl);
      let card = link;
      let media = [];
      for (let depth = 0; card && depth < 7; depth += 1, card = card.parentElement) {
        media = Array.from(card.querySelectorAll?.("img,video,source") || []);
        if (media.length) break;
      }
      let chosen = null;
      for (const element of media) {
        const candidates = collectBestCandidatesForElement(element, base);
        if (!candidates.length) continue;
        chosen = { element, candidates };
        break;
      }
      if (!chosen) continue;
      result.push({
        media_url: chosen.candidates[0],
        candidate_urls: chosen.candidates,
        ...extractContextForElement(chosen.element, pageContext()),
      });
      if (expectedCount > 0 && result.length >= expectedCount) break;
    }
    return result;
  }

  function getPinterestBoardId() {
    const links = Array.from(document.querySelectorAll?.('a[href*="boardId="],a[href*="board_id="]') || []);
    for (const link of links) {
      const match = String(link.href || "").match(/[?&](?:boardId|board_id)=(\d+)/i);
      if (match) return match[1];
    }
    const text = String(document.documentElement?.innerHTML || "");
    return text.match(/(?:boardId|board_id)[^\d]{0,8}(\d{10,})/i)?.[1] || "";
  }

  async function collectPinterestBoardFeedById(base = document.baseURI, expectedCount = 0) {
    if (site !== "Pinterest" || typeof fetch !== "function") return [];
    const boardId = getPinterestBoardId();
    if (!boardId) return [];
    const optionsBase = {
      add_vase: true,
      board_id: boardId,
      field_set_key: "react_grid_pin",
      filter_section_pins: false,
      gated: true,
      is_react: true,
      page_size: 25,
      prepend: false,
      redux_normalize_feed: true,
    };
    const allPins = [];
    const seen = new Set();
    let bookmark = "";
    for (let page = 0; page < 8; page += 1) {
      const options = { ...optionsBase };
      if (bookmark) options.bookmarks = [bookmark];
      const data = encodeURIComponent(JSON.stringify({ options, context: {} }));
      const sourceUrl = encodeURIComponent(`${location.pathname}${location.search || ""}`);
      try {
        const response = await fetch(`/resource/BoardFeedResource/get/?source_url=${sourceUrl}&data=${data}&_=${Date.now()}`, {
          credentials: "include",
          headers: {
            Accept: "application/json, text/javascript, */*; q=0.01",
            "X-Requested-With": "XMLHttpRequest",
            "X-Pinterest-AppState": "active",
            "X-Pinterest-PWS-Handler": "www/[username]/[slug]/[section_slug].js",
          },
        });
        if (!response.ok) break;
        const feed = (await response.json())?.resource_response;
        const pins = Array.isArray(feed?.data) ? feed.data.filter(pin => pin && pin.type === "pin") : [];
        for (const pin of pins) {
          const key = pin.id || pin.image_signature || pin.node_id;
          if (!key || seen.has(key)) continue;
          seen.add(key);
          allPins.push(pin);
          if (expectedCount > 0 && allPins.length >= expectedCount) break;
        }
        const next = feed?.bookmark || "";
        if (expectedCount > 0 && allPins.length >= expectedCount) break;
        if (!next || next === bookmark) break;
        bookmark = next;
      } catch {
        break;
      }
    }
    const page = pageContext();
    return allPins.map(pin => {
      const candidates = pinterestPinCandidates(pin, base);
      if (!candidates.length) return null;
      return { media_url: candidates[0], candidate_urls: candidates, ...page };
    }).filter(Boolean);
  }

  async function collectPinterestPageItems(base = document.baseURI) {
    const snapshot = getPinterestFeedSnapshot(document, base);
    if (!snapshot) {
      const match = String(document.body?.innerText || "").match(/(\d+)\s*张\s*Pin\s*图/i);
      const expectedCount = Number(match?.[1] || 0);
      const feedItems = await collectPinterestBoardFeedById(base, expectedCount);
      if (feedItems.length) return feedItems;
      const domItems = collectPinterestDomItems(base, expectedCount);
      return domItems.length ? domItems : null;
    }
    const allPins = [...snapshot.pins];
    const seenPins = new Set(allPins.map(pin => pin.id || pin.image_signature || pin.node_id));
    let bookmark = snapshot.nextBookmark;

    // A board feed is usually 47 items and Pinterest returns 25 per page. Keep
    // pagination bounded so a malformed bookmark cannot turn a scan into an
    // unbounded network loop.
    for (let page = 0; bookmark && page < 8; page += 1) {
      if (snapshot.expectedCount > 0 && allPins.length >= snapshot.expectedCount) break;
      if (typeof fetch !== "function") break;
      const options = { ...snapshot.options, bookmarks: [bookmark] };
      delete options.add_vase;
      const data = encodeURIComponent(JSON.stringify({ options, context: {} }));
      const sourceUrl = encodeURIComponent(`${location.pathname}${location.search || ""}`);
      let response;
      try {
        response = await fetch(`/resource/BoardFeedResource/get/?source_url=${sourceUrl}&data=${data}&_=${Date.now()}`, {
          credentials: "include",
          headers: {
            Accept: "application/json, text/javascript, */*; q=0.01",
            "X-Requested-With": "XMLHttpRequest",
            "X-Pinterest-AppState": "active",
            "X-Pinterest-PWS-Handler": "www/[username]/[slug]/[section_slug].js",
            "X-APP-VERSION": "c643827",
          },
        });
        if (!response.ok) break;
        const json = await response.json();
        const feed = json?.resource_response;
        const nextPins = Array.isArray(feed?.data) ? feed.data.filter(pin => pin && pin.type === "pin") : [];
        for (const pin of nextPins) {
          if (snapshot.expectedCount > 0 && allPins.length >= snapshot.expectedCount) break;
          const key = pin.id || pin.image_signature || pin.node_id;
          if (!key || seenPins.has(key)) continue;
          seenPins.add(key);
          allPins.push(pin);
        }
        const next = feed?.bookmark || feed?.nextBookmark || "";
        if (!next || next === bookmark) break;
        bookmark = next;
      } catch {
        break;
      }
    }

    const page = pageContext();
    const pins = snapshot.expectedCount > 0 ? allPins.slice(0, snapshot.expectedCount) : allPins;
    const items = pins.map(pin => {
      const candidates = pinterestPinCandidates(pin, base);
      if (!candidates.length) return null;
      return { media_url: candidates[0], candidate_urls: candidates, ...page };
    }).filter(Boolean);
    if (snapshot.expectedCount > 0 && items.length < snapshot.expectedCount) {
      const domItems = collectPinterestDomItems(base, snapshot.expectedCount);
      const seen = new Set(items.map(item => item.media_url));
      for (const item of domItems) {
        if (seen.has(item.media_url)) continue;
        seen.add(item.media_url);
        items.push(item);
        if (items.length >= snapshot.expectedCount) break;
      }
    }
    return items;
  }

  function extractEmbeddedMediaUrls(root = document, base = document.baseURI) {
    const urls = [];
    const seen = new Set();
    const add = raw => {
      if (!raw || typeof raw !== "string") return;
      const normalized = raw
        .replace(/\\u002F/gi, "/")
        .replace(/\\\//g, "/")
        .replace(/&amp;/g, "&")
        .replace(/[,);}\]]+$/g, "")
        .trim();
      let parsed;
      try { parsed = new URL(normalized, base); } catch { return; }
      if (!/^https?:$/.test(parsed.protocol)) return;
      const value = parsed.href;
      if (seen.has(value) || !m.isLikelyDirectMediaUrl(value, base)) return;
      seen.add(value);
      urls.push(value);
    };

    // Pinterest keeps the complete set of loaded Pins in a JSON bootstrap
    // script even when the masonry grid virtualizes most cards out of the DOM.
    // Reading the Pin records gives us a stable source for batch collection and
    // still leaves URL upgrading and validation to the shared media resolver.
    const pinterestScripts = () => {
      if (site !== "Pinterest") return [];
      const result = [];
      try {
        const selectors = [
          'script#__PWS_INITIAL_PROPS__',
          'script[id="__PWS_INITIAL_PROPS__"]',
        ];
        for (const selector of selectors) {
          root.querySelectorAll?.(selector).forEach(script => result.push(script));
        }
      } catch {}
      return result;
    };

    const parseJsonScript = script => {
      const text = script?.textContent || script?.innerText || "";
      if (!text.trim()) return null;
      try { return JSON.parse(text); } catch {}
      // Some Pinterest shells wrap the JSON in an assignment or HTML escape.
      const start = text.indexOf("{");
      const end = text.lastIndexOf("}");
      if (start < 0 || end <= start) return null;
      try {
        return JSON.parse(text.slice(start, end + 1)
          .replace(/&quot;/g, '"')
          .replace(/&#x2F;/gi, "/"));
      } catch {
        return null;
      }
    };

    const pinterestUrl = value => {
      if (!value || typeof value !== "string") return "";
      let normalized = value
        .replace(/\\u002F/gi, "/")
        .replace(/\\\//g, "/")
        .replace(/&amp;/g, "&")
        .trim();
      try {
        const parsed = new URL(normalized, base);
        return /^https?:$/.test(parsed.protocol) ? parsed.href : "";
      } catch {
        return "";
      }
    };

    const imageKeyScore = key => {
      const value = String(key || "").toLowerCase();
      if (value === "orig" || value === "original" || value === "originals") return 100000;
      const match = value.match(/^(\d+)x(?:\d+)?$/);
      return match ? Number(match[1]) : 0;
    };

    const collectUrlValues = (value, out = []) => {
      if (!value) return out;
      if (typeof value === "string") {
        const url = pinterestUrl(value);
        if (url) out.push({ url, score: 0 });
        return out;
      }
      if (Array.isArray(value)) {
        value.forEach(entry => collectUrlValues(entry, out));
        return out;
      }
      if (typeof value !== "object") return out;
      const width = Number(value.width || 0);
      const height = Number(value.height || 0);
      const dimensions = width > 0 && height > 0 ? width * height / 1000 : 0;
      for (const [key, entry] of Object.entries(value)) {
        if (key === "url" || key === "src" || key === "source_url" || key === "download_url") {
          if (typeof entry === "string") {
            const url = pinterestUrl(entry);
            if (url) out.push({ url, score: dimensions });
          }
        } else if (typeof entry === "object") {
          collectUrlValues(entry, out);
        }
      }
      return out;
    };

    const addPinterestPin = pin => {
      if (!pin || typeof pin !== "object" || Array.isArray(pin)) return;
      const imageCandidates = [];
      const images = pin.images;
      if (images && typeof images === "object") {
        for (const [key, value] of Object.entries(images)) {
          const keyScore = imageKeyScore(key);
          if (!keyScore) continue;
          for (const item of collectUrlValues(value)) {
            imageCandidates.push({ ...item, score: item.score + keyScore });
          }
        }
      }
      imageCandidates.sort((a, b) => b.score - a.score);
      if (imageCandidates[0]) add(imageCandidates[0].url);

      const videoCandidates = [];
      if (pin.videos) {
        for (const item of collectUrlValues(pin.videos)) {
          if (m.isLikelyDirectVideoUrl(item.url, base)) videoCandidates.push(item);
        }
      }
      videoCandidates.sort((a, b) => b.score - a.score);
      if (videoCandidates[0]) add(videoCandidates[0].url);
    };

    for (const script of pinterestScripts()) {
      const payload = parseJsonScript(script);
      const pins = payload?.initialReduxState?.pins;
      if (!pins || typeof pins !== "object") continue;
      for (const pin of Object.values(pins)) addPinterestPin(pin);
    }

    try {
      // Pinterest's other bootstrap and route scripts contain hundreds of
      // thumbnails, CSS assets, and unrelated recommendations. The structured
      // Pin records above are the authoritative page source, so do not run the
      // generic script/meta URL miner on this site.
      if (site !== "Pinterest") {
        root.querySelectorAll?.("meta[content],link[href]").forEach(el => {
          const key = `${el.getAttribute?.("property") || ""} ${el.getAttribute?.("name") || ""} ${el.getAttribute?.("rel") || ""} ${el.getAttribute?.("as") || ""}`.toLowerCase();
          if (/(video|stream|media|player|image|thumbnail|preload)/.test(key)) {
            add(el.getAttribute?.("content") || el.getAttribute?.("href"));
          }
        });
        root.querySelectorAll?.("script").forEach(script => {
          const text = script.textContent || "";
          const matches = text.match(/(?:https?:)?\/\/[^\s"'<>\\]+|\/(?:[^\s"'<>\\]+\.(?:jpe?g|png|webp|avif|gif|bmp|tiff?|svg|mp4|m4v|mov|webm|mkv|m3u8|mpd|ts)(?:\?[^\s"'<>\\]*)?)/gi) || [];
          matches.forEach(add);
          const keyed = text.match(/(?:src|url|image|imageUrl|original|originalUrl|media|mediaUrl|video|videoUrl|poster)\s*["']?\s*:\s*["']((?:https?:)?\/\/[^"'\\\s]+)["']/gi) || [];
          for (const entry of keyed) {
            const value = entry.match(/["']((?:https?:)?\/\/[^"'\\\s]+)["']\s*$/)?.[1];
            if (value) add(value);
          }
        });
      }
    } catch {}
    return m.cleanCandidateUrls(urls, base);
  }

  function pageContext() {
    return { page_url: location.href, page_title: document.title || "", site };
  }

  function extractContextForElement(el, page = pageContext()) {
    let notes = "";
    let sourceUrl = page.page_url;

    if (site === "X") {
      const article = el?.closest?.("article");
      if (article) {
        const tweetText = article.querySelector('[data-testid="tweetText"]')?.innerText?.trim();
        const statusLink = article.querySelector('a[href*="/status/"] time')?.closest("a")?.href;
        if (tweetText) notes = tweetText;
        if (statusLink) sourceUrl = statusLink;
      }
    }

    if (site === "Pinterest") {
      const pinLink = el?.closest?.('a[href*="/pin/"]')?.href;
      if (pinLink) sourceUrl = pinLink;
      if (el?.alt) notes = el.alt.trim();
    }

    if (!notes && el?.alt) {
      notes = el.alt.trim();
    }

    return { source_url: sourceUrl, ...page, notes };
  }

  function bestFromSrcset(img) {
    if (!img) return "";
    const picture = img.parentElement?.tagName === "PICTURE" ? img.parentElement : null;
    const sources = Array.from(picture?.querySelectorAll("source[srcset]") || [], el => el.srcset);
    const ranked = rankSrcset([...sources, img.getAttribute("srcset")].flatMap(parseSrcset));
    const raw = ranked[0] || HIGHRES_ATTRS.map(k => img.getAttribute(k)).find(u => m.isHttpUrl(u, document.baseURI))
      || img.currentSrc || img.getAttribute("src");
    return m.isHttpUrl(raw, document.baseURI) ? new URL(raw, document.baseURI).href : "";
  }

  window.__LuminaAdapters = {
    isHttpUrl: (u) => m.isHttpUrl(u, window.location.href),
    upgradeMediaUrl: (u) => m.upgradeMediaUrl(u, window.location.href),
    getHighResCandidates: (u) => m.getHighResCandidates(u, window.location.href),
    pageContext,
    bestFromSrcset,
    collectBestCandidatesForElement,
    collectMediaElements,
    collectPageMedia,
    collectPinterestPageItems,
    collectPinterestDomItems,
    collectPinterestBoardFeedById,
    extractEmbeddedMediaUrls,
    detectSiteTag: () => site,
    parseSrcset,
    extractContextForElement,
  };
})();
