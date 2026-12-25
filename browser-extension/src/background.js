// Background service worker: context menu + local Lumina HTTP API bridge

import "./media_candidates.js";
import { findXMedia } from "./x_media.js";

const DEFAULT_CONFIG = {
  baseUrl: "http://127.0.0.1:41590",
  host: "127.0.0.1",
  port: 41590,
  token: "",
  defaultFolder: "",
  autoTag: true,
};

const MENU_ID = "lumina-save-media";
const REQUEST_TIMEOUT_MS = 120_000;
const VIDEO_START_TIMEOUT_MS = 25_000;
const VIDEO_STATUS_TIMEOUT_MS = 12_000;
const HEALTH_TIMEOUT_MS = 4_000;
const BROWSER_DOWNLOAD_TIMEOUT_MS = 60_000;
const MAX_CLIP_BYTES = 100 * 1024 * 1024;
const NETWORK_MEDIA_TTL_MS = 10 * 60 * 1000;
const NETWORK_MEDIA_LIMIT = 120;
const NETWORK_MEDIA_TYPES = new Set(["image", "media", "video"]);
const networkMediaByTab = new Map();

const media = globalThis.__LuminaMedia;

function rememberNetworkMedia(details) {
  const tabId = Number(details?.tabId);
  const rawUrl = details?.url;
  if (!Number.isInteger(tabId) || tabId < 0 || typeof rawUrl !== "string") return;
  const type = String(details.type || "").toLowerCase();
  if (!NETWORK_MEDIA_TYPES.has(type) && !media.isLikelyDirectMediaUrl(rawUrl)) return;
  if (media.isLikelyPageUrl(rawUrl)) return;
  const now = Date.now();
  const current = networkMediaByTab.get(tabId) || [];
  const fresh = current.filter(item => now - item.time < NETWORK_MEDIA_TTL_MS && item.url !== rawUrl);
  fresh.push({ url: rawUrl, time: now });
  if (fresh.length > NETWORK_MEDIA_LIMIT) fresh.splice(0, fresh.length - NETWORK_MEDIA_LIMIT);
  networkMediaByTab.set(tabId, fresh);
}

function getNetworkMedia(tabId) {
  const key = Number(tabId);
  const now = Date.now();
  const current = networkMediaByTab.get(key) || [];
  const fresh = current.filter(item => now - item.time < NETWORK_MEDIA_TTL_MS);
  if (fresh.length) networkMediaByTab.set(key, fresh);
  else networkMediaByTab.delete(key);
  const candidates = fresh.flatMap(item => media.getHighResCandidates(item.url));
  return media.cleanCandidateUrls(candidates).slice(0, 80);
}

function isMatchingPageAddress(left, right) {
  try {
    const a = new URL(left || "");
    const b = new URL(right || "");
    if (a.origin !== b.origin || a.pathname !== b.pathname) return false;
    return ["v", "p", "id"].every(key => a.searchParams.get(key) === b.searchParams.get(key));
  } catch {}
  return false;
}

async function scanAllFrames(tabId) {
  const numericTab = Number(tabId);
  if (!Number.isInteger(numericTab) || numericTab < 0) {
    throw new Error("无效的标签页");
  }
  let frames = [{ frameId: 0 }];
  if (chrome.webNavigation?.getAllFrames) {
    try {
      const listed = await chrome.webNavigation.getAllFrames({ tabId: numericTab });
      if (Array.isArray(listed) && listed.length) frames = listed;
    } catch {
      // Restricted pages may reject frame enumeration. The top frame still works.
    }
  }
  const items = [];
  const seen = new Set();
  for (const frame of frames) {
    try {
      const response = await chrome.tabs.sendMessage(
        numericTab,
        { type: "LUMINA_SCAN_PAGE_IMAGES" },
        { frameId: frame.frameId },
      );
      if (!response?.ok) continue;
      for (const item of response.items || []) {
        const key = item.media_url || item.source_url || JSON.stringify(item);
        if (seen.has(key)) continue;
        seen.add(key);
        items.push(item);
      }
    } catch {
      // A frame without an injected script is simply skipped.
    }
  }
  return { ok: true, items };
}

// Injected in the top frame only. Prefer page-specific metadata to a player
// that may be serving an ad. Don't inspect network history or unrelated frames.
function readPageVideo(expected) {
  if (location.href !== expected) return null;
  const links = new Set();
  function add(value) {
    if (typeof value !== "string" || !value.trim()) return;
    try {
      const url = new URL(value, document.baseURI);
      if (/^https?:$/.test(url.protocol) && !url.username && !url.password) links.add(url.href);
    } catch {}
  }
  for (const tag of document.querySelectorAll('meta[property="og:video"],meta[property="og:video:url"],meta[property="og:video:secure_url"]')) {
    add(tag.content);
  }
  for (const script of document.querySelectorAll('script[type="application/ld+json"]')) {
    if (script.textContent.length > 512000) continue;
    try {
      const root = JSON.parse(script.textContent);
      for (const item of [root].flat()) {
        if (item?.["@type"] === "VideoObject") add(item.contentUrl);
        if (item?.mainEntity?.["@type"] === "VideoObject") add(item.mainEntity.contentUrl);
      }
    } catch {}
  }
  const players = document.querySelectorAll("video");
  if (players.length > 1 && !links.size) return null;
  if (players.length === 1) {
    const player = players[0];
    add(player.currentSrc || player.src);
    for (const source of player.querySelectorAll("source[src]")) add(source.src);
  }
  return [...links].slice(0, 32);
}

async function findPageMedia(pageUrl, retryOriginal) {
  if (!/^https?:\/\//i.test(String(pageUrl || ""))) return { ok: false, items: [], urls: [] };
  const target = media.parseXStatusAddress(pageUrl);
  let tabs = [];
  try {
    tabs = await chrome.tabs.query({});
  } catch {
    return { ok: false, items: [], urls: [] };
  }
  if (target) {
    const related = tabs.filter(tab => tab.id != null && media.parseXStatusAddress(tab.url)?.id === target.id);
    // A copied link can point to a post still displayed in the active timeline.
    // readPostMedia matches the exact article and attachment, not the whole feed.
    for (const tab of tabs) {
      if (tab.active && tab.id != null && /^https:\/\/(?:www\.|mobile\.)?(?:x|twitter)\.com\//i.test(tab.url)
          && !related.includes(tab)) related.push(tab);
    }
    const result = await findXMedia(target, related, retryOriginal).catch(() => ({ items: [] }));
    return { ok: true, found: result.items.length > 0, ...result };
  }
  const matches = tabs.filter(tab => tab?.id != null && isMatchingPageAddress(pageUrl, tab.url));
  const items = [];
  const seenItems = new Set();
  const seenUrls = new Set();
  for (const tab of matches) {
    if (retryOriginal && media.isPlatformVideo(pageUrl)) {
      try {
        const [frame] = await chrome.scripting.executeScript({
          target: { tabId: tab.id }, func: readPageVideo, args: [tab.url],
        });
        if (!frame?.result) continue;
        for (const url of frame.result) {
          if (media.isLikelyDirectVideoUrl(url)) seenUrls.add(url);
        }
        if (seenUrls.size) continue;
      } catch {}
    }
    try {
      const scanned = await scanAllFrames(tab.id);
      for (const item of scanned.items || []) {
        const key = item.media_url || JSON.stringify(item);
        if (seenItems.has(key)) continue;
        seenItems.add(key);
        items.push(item);
      }
    } catch {}
    for (const url of getNetworkMedia(tab.id)) seenUrls.add(url);
  }
  return {
    ok: true,
    found: matches.length > 0,
    tab_id: matches[0]?.id ?? null,
    page_title: matches[0]?.title || "",
    items,
    urls: [...seenUrls],
  };
}

if (chrome.tabs?.onRemoved) {
  chrome.tabs.onRemoved.addListener(tabId => networkMediaByTab.delete(Number(tabId)));
}
if (chrome.webNavigation?.onCommitted) {
  chrome.webNavigation.onCommitted.addListener(details => {
    if (details?.frameId === 0) networkMediaByTab.delete(Number(details.tabId));
  });
}
if (chrome.webNavigation?.onHistoryStateUpdated) {
  chrome.webNavigation.onHistoryStateUpdated.addListener(details => {
    if (details?.frameId === 0) networkMediaByTab.delete(Number(details.tabId));
  });
}

async function getConfig() {
  const stored = await chrome.storage.local.get(DEFAULT_CONFIG);
  let baseUrl = String(stored.baseUrl || "").trim();
  if (!baseUrl) {
    const host = stored.host === "localhost" ? "localhost" : "127.0.0.1";
    const port = Number(stored.port);
    baseUrl = `http://${host}:${Number.isInteger(port) && port >= 1 && port <= 65535 ? port : 41590}`;
  }
  try {
    const parsed = new URL(baseUrl);
    if (!/^https?:$/.test(parsed.protocol)) throw new Error("unsupported protocol");
    baseUrl = parsed.toString().replace(/\/$/, "");
  } catch {
    baseUrl = DEFAULT_CONFIG.baseUrl;
  }
  return {
    ...DEFAULT_CONFIG,
    ...stored,
    baseUrl,
    token: String(stored.token || "").trim(),
  };
}

function buildApiUrl(cfg, path) {
  return `${cfg.baseUrl.replace(/\/$/, "")}${path}`;
}

function timedOut(error) {
  return error?.name === "TimeoutError" || error?.name === "AbortError"
    || /signal timed out|operation was aborted/i.test(error?.message || "");
}

function requestError(error, submitting = false) {
  if (error?.status) return error;
  if (submitting && (timedOut(error) || error?.name === "TypeError")) {
    return Object.assign(new Error("未收到服务确认，任务可能仍在处理。请先检查素材库，避免重复提交。"), { uncertain: true });
  }
  if (timedOut(error)) return new Error("等待服务响应超时，请确认 Lumina 已启动且素材库可用。");
  return error;
}

async function api(cfg, route, body) {
  const status = route.startsWith("videos/");
  const timeout = route === "videos" ? VIDEO_START_TIMEOUT_MS : status ? VIDEO_STATUS_TIMEOUT_MS
    : route === "ingest" ? REQUEST_TIMEOUT_MS : HEALTH_TIMEOUT_MS;
  // Only retry safe reads. A lost response can follow a successful POST.
  // The popup retries progress reads with the existing job ID.
  const attempts = body || status ? 1 : 3;
  let lastError;
  for (let attempt = 0; attempt < attempts; attempt += 1) {
    try {
      const res = await fetch(buildApiUrl(cfg, "/api/v1/" + route), {
        method: body ? "POST" : "GET",
        headers: {
          Authorization: 'Bearer ' + cfg.token,
          ...(body && { "Content-Type": "application/json" }),
        },
        body: body && JSON.stringify(body),
        signal: AbortSignal.timeout(timeout),
      });
      if (res.ok) return await res.json();
      const detail = (await res.text().catch(() => "")).trim();
      const message = res.status === 401 ? "API Token 无效，请在插件弹窗重新填写" : detail || 'HTTP ' + res.status;
      lastError = Object.assign(new Error(message), { status: res.status });
      if (![408, 425, 429, 500, 502, 503, 504].includes(res.status)) throw lastError;
    } catch (error) {
      lastError = requestError(error, Boolean(body));
      if (error?.status === 503 && /未配置 X 采集凭据/.test(error.message)) throw error;
      if (error?.status && ![408, 425, 429, 500, 502, 503, 504].includes(error.status)) throw error;
    }
    if (attempt + 1 < attempts) await new Promise(resolve => setTimeout(resolve, 250 * (2 ** attempt)));
  }
  throw lastError || new Error("Lumina 服务请求失败");
}

function extensionFromContentType(contentType) {
  const value = String(contentType || "").toLowerCase().split(";", 1)[0].trim();
  return ({
    "image/jpeg": "jpg", "image/jpg": "jpg", "image/png": "png", "image/webp": "webp",
    "image/gif": "gif", "image/avif": "avif", "image/heic": "heic", "image/heif": "heic",
    "image/tiff": "tiff", "image/bmp": "bmp", "image/svg+xml": "svg", "video/mp4": "mp4",
    "video/quicktime": "mov", "video/webm": "webm", "video/x-matroska": "mkv",
    "video/mpeg": "mpeg", "video/mp2t": "ts",
  })[value] || "";
}

function uploadFilename(url, contentType) {
  try {
    const segment = new URL(url).pathname.split("/").pop() || "";
    const match = segment.match(/\.([a-z0-9]{2,5})$/i);
    const ext = extensionFromContentType(contentType) || match?.[1]?.toLowerCase() || "jpg";
    return `browser-${Date.now()}.${ext}`;
  } catch {
    return `browser-${Date.now()}.${extensionFromContentType(contentType) || "jpg"}`;
  }
}

function isXDownload(raw) {
  const url = new URL(raw);
  return url.protocol === "https:" && (
    (url.hostname === "video.twimg.com" && /\.mp4$/i.test(url.pathname))
    || (url.hostname === "pbs.twimg.com" && url.pathname.startsWith("/media/"))
  );
}

async function uploadBrowserCandidate(candidate, payload, cfg) {
  const pageUrl = payload.source_url || payload.page_url || "";
  const xCdn = isXDownload(candidate);
  const response = await fetch(candidate, {
    credentials: xCdn ? "omit" : "include",
    referrer: /^https?:\/\//i.test(pageUrl) ? pageUrl : undefined,
    headers: { Accept: "image/*,video/*,*/*;q=0.8" },
    signal: AbortSignal.timeout(xCdn ? 120_000 : BROWSER_DOWNLOAD_TIMEOUT_MS),
  });
  if (!response.ok) throw new Error(`浏览器下载失败 HTTP ${response.status}`);
  const contentType = response.headers.get("content-type") || "";
  if (/^(text\/html|application\/json|text\/plain|application\/vnd\.apple\.mpegurl|application\/dash\+xml)\b/i.test(contentType)) {
    throw new Error("播放列表或网页内容未转换");
  }
  if (Number(response.headers.get("content-length")) > MAX_CLIP_BYTES) {
    throw new Error("网页素材超过 100 MiB");
  }
  const blob = await response.blob();
  if (blob.size > MAX_CLIP_BYTES) throw new Error("网页素材超过 100 MiB");
  if (!blob.size) throw new Error("浏览器下载为空文件");

  const params = new URLSearchParams({
    filename: uploadFilename(candidate, contentType),
    resolved_media_url: candidate,
  });
  for (const key of ["folder", "source_url", "page_url", "page_title", "notes", "site"]) {
    if (payload[key]) params.set(key, String(payload[key]));
  }
  if (payload.auto_tag !== undefined) params.set("auto_tag", String(Boolean(payload.auto_tag)));
  const res = await fetch(buildApiUrl(cfg, "/api/v1/upload?") + params.toString(), {
    method: "POST",
    headers: {
      Authorization: "Bearer " + cfg.token,
      "Content-Type": blob.type || contentType || "application/octet-stream",
    },
    body: blob,
    signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  }).catch(error => { throw requestError(error, true); });
  if (res.ok) return res.json().catch(error => { throw requestError(error, true); });
  const detail = (await res.text().catch(() => "")).trim();
  throw new Error(detail || `HTTP ${res.status}`);
}

async function ingestToLumina({ candidate_urls, media_url, fallback_url, ...payload }, cfg = null) {
  cfg ??= await getConfig();
  if (!cfg.token) throw new Error("未配置 API Token，请点击插件图标填入 Token");
  const isXPage = Boolean(media.parseXStatusAddress(media_url));
  const urls = Array.isArray(candidate_urls) && candidate_urls[0] === media_url
    ? candidate_urls
    : media.mergeCandidateLists(candidate_urls, media.getHighResCandidates(media_url));
  const pageUrl = payload.source_url || payload.page_url || "";
  const candidates = media.cleanCandidateUrls(
    media.mergeCandidateLists(urls, media.getHighResCandidates(fallback_url)),
    pageUrl,
  ).slice(0, 10);
  // X status URLs are resolver requests, not downloadable media. Preserve the
  // page URL so the local server can resolve the post through X's public API.
  if (!candidates.length && isXPage) candidates.push(String(media_url));
  if (!candidates.length) throw new Error("不支持的媒体链接（仅支持 http/https）");
  const ingestPayload = {
    ...payload,
    media_url: candidates[0],
    candidate_urls: isXPage ? undefined : candidates,
    folder: cfg.defaultFolder,
    auto_tag: payload.auto_tag ?? cfg.autoTag,
  };
  // The browser and the local server may use different network routes.
  // For X originals use the same route that loaded the post.
  let browserFailure;
  if (isXDownload(candidates[0])) {
    try {
      return await uploadBrowserCandidate(candidates[0], ingestPayload, cfg);
    } catch (error) {
      if (error.uncertain || /100 MiB|Token|HTTP 401/i.test(error.message)) throw error;
      browserFailure = error;
    }
  }
  try {
    return await api(cfg, "ingest", ingestPayload);
  } catch (error) {
    const message = String(error?.message || "");
    if (browserFailure && error.status === 502) throw browserFailure;
    if (isXPage || browserFailure || !/Unsupported media response|HTML instead of media|All candidate URLs failed|HTTP (?:400|404|415|422|500|502|503|504)/i.test(message)) {
      throw error;
    }
    let lastError = error;
    for (const candidate of candidates) {
      try {
        return await uploadBrowserCandidate(candidate, ingestPayload, cfg);
      } catch (browserError) {
        if (browserError.uncertain) throw browserError;
        lastError = requestError(browserError);
      }
    }
    throw lastError;
  }
}

function formatSavedToast(data) {
  if (data?.status === "duplicate") return "已跳过重复素材，库中已有同一文件";
  if (data?.width > 0 && data?.height > 0) {
    return `已保存原图 ${data.width}×${data.height}`;
  }
  return "已保存到 Lumina 灵感库";
}

async function notifyTab(tabId, message, isError = false) {
  if (!tabId) return;
  try {
    await chrome.tabs.sendMessage(tabId, {
      type: "LUMINA_TOAST",
      message,
      isError,
    });
  } catch {
    // Restricted pages or tabs without an injected content script ignore toast notifications.
  }
}

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.removeAll(() => {
    chrome.contextMenus.create({
      id: MENU_ID,
      title: "保存到 Lumina 灵感库（最高分辨率）",
      contexts: ["image", "video"],
    });
  });
});

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  if (info.menuItemId !== MENU_ID) return;
  const pageUrl = info.pageUrl || tab?.url || "";
  if (info.mediaType === "video" && media.isPlatformVideo(pageUrl) && !/^https?:/i.test(info.srcUrl || "")) {
    try {
      await startVideo(await getConfig(), pageUrl);
      await notifyTab(tab?.id, "视频已开始后台采集，可在插件中查看进度");
    } catch (error) {
      await notifyTab(tab?.id, error.message, true);
    }
    return;
  }
  const candidates = media.getHighResCandidates(info.srcUrl, pageUrl);
  if (!candidates.length) {
    await notifyTab(tab?.id, "保存失败：不支持的媒体链接", true);
    return;
  }

  try {
    const data = await ingestToLumina({
      media_url: candidates[0],
      candidate_urls: candidates,
      source_url: pageUrl,
      page_url: pageUrl,
      page_title: tab?.title || "",
      site: media.siteTag(new URL(pageUrl || info.srcUrl).hostname) || "Web",
    });
    await notifyTab(tab?.id, formatSavedToast(data));
  } catch (err) {
    await notifyTab(tab?.id, `保存失败：${err.message}`, true);
  }
});

async function startVideo(cfg, url) {
  if (!cfg.token) throw new Error("请先填写 API Token");
  const { videoTask } = await chrome.storage.session.get("videoTask");
  if (videoTask?.url === url && videoTask.baseUrl === cfg.baseUrl && videoTask.folder === cfg.defaultFolder) {
    return videoTask;
  }
  const job = await api(cfg, "videos", { url, folder: cfg.defaultFolder, auto_tag: cfg.autoTag });
  if (!/^[0-9A-Z]{26}$/.test(job.id)) throw new Error("视频任务响应无效");
  const task = { id: job.id, url, baseUrl: cfg.baseUrl, folder: cfg.defaultFolder };
  await chrome.storage.session.set({ videoTask: task });
  return task;
}

async function respond(msg) {
  if (msg.type === "LUMINA_SCAN_ALL_FRAMES") {
    return scanAllFrames(msg.tabId);
  }
  if (msg.type === "LUMINA_NETWORK_MEDIA") {
    return { ok: true, urls: getNetworkMedia(msg.tabId) };
  }
  if (msg.type === "LUMINA_FIND_PAGE_MEDIA") {
    return findPageMedia(msg.page_url, msg.retryOriginal === true);
  }
  const cfg = await getConfig();
  if (!cfg.token) return { ok: false, reason: "missing_token", error: "请先填入 API Token" };
  switch (msg.type) {
    case "LUMINA_VIDEO_START":
      return { ok: true, task: await startVideo(cfg, msg.url) };
    case "LUMINA_VIDEO_STATUS":
      if (!/^[0-9A-Z]{26}$/.test(msg.id) || cfg.baseUrl !== msg.baseUrl) {
        return { ok: false, reason: "changed", error: "视频任务所属服务已变更" };
      }
      return { ok: true, progress: await api(cfg, "videos/" + msg.id) };
    case "LUMINA_INGEST":
      return { ok: true, data: await ingestToLumina(msg.payload, cfg) };
    case "LUMINA_HEALTH":
      return { ok: true, data: await api(cfg, "health") };
    case "LUMINA_LIST_FOLDERS":
      return { ok: true, ...await api(cfg, "folders") };
  }
}

chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  if (!["LUMINA_VIDEO_START", "LUMINA_VIDEO_STATUS", "LUMINA_INGEST", "LUMINA_HEALTH", "LUMINA_LIST_FOLDERS", "LUMINA_NETWORK_MEDIA", "LUMINA_FIND_PAGE_MEDIA", "LUMINA_SCAN_ALL_FRAMES"].includes(msg?.type)) return;
  respond(msg).then(sendResponse, err => {
    const reason = err.uncertain ? "uncertain" : err.status === 401 ? "unauthorized"
      : err.status ? "http_" + err.status : "offline";
    sendResponse({ ok: false, reason, error: requestError(err).message });
  });
  return true;
});
