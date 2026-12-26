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
const media = globalThis.__LuminaMedia;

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
  // Bound concurrent frame scans so nested feeds don't serialize every scroll.
  let cursor = 0;
  const batches = new Array(frames.length);
  async function scan() {
    while (cursor < frames.length) {
      const i = cursor++;
      try {
        const response = await chrome.tabs.sendMessage(numericTab,
          { type: "LUMINA_SCAN_PAGE_IMAGES" }, { frameId: frames[i].frameId });
        if (response?.ok) batches[i] = response.items;
      } catch { /* Restricted frame. */ }
    }
  }
  await Promise.all(Array.from({ length: Math.min(4, frames.length) }, scan));
  for (const batch of batches) {
    for (const item of batch || []) {
      const key = item.media_url || item.source_url;
      if (!key || seen.has(key)) continue;
      seen.add(key);
      items.push(item);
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

// For share links, never fall through to the whole-page scanner. Resolve a
// single work, and keep the user's own tabs untouched.
async function findSharedPost(address, retry) {
  const initial = media.shareTarget(address);
  if (!initial || initial.site === "X") throw new Error("请粘贴单条作品的完整分享链接");
  let target = initial;
  let temporary;
  let abandoned = false;
  let queried = false;
  const same = info => info?.site === target.site && (target.mode === "short" || info.id === target.id);
  async function read(tab) {
    const info = media.shareTarget(tab.url);
    if (!same(info) || info.mode === "short") return null;
    if (target.mode === "short") target = info;
    if (target.mode === "video" && !retry) return { target, items: [] };
    const [frame] = await chrome.scripting.executeScript({
      target: { tabId: tab.id }, world: "MAIN", func: globalThis.__LuminaReadPost,
      args: [tab.url, target.site, target.id, target.mode, !queried],
    });
    if (frame?.result) queried = true;
    const items = media.postItems(target, frame?.result?.items);
    if (items.length || frame?.result?.video) return { target, items };
    return null;
  }
  try {
    if (target.mode !== "short") {
      const tabs = (await chrome.tabs.query({})).filter(tab => tab.id != null && same(media.shareTarget(tab.url)));
      for (const tab of tabs) {
        const result = await read(tab).catch(() => null);
        if (result) return result;
      }
      if (tabs.length) return { target, items: [] };
    }
    temporary = await chrome.tabs.create({ active: false, url: initial.url });
    const until = Date.now() + 16000;
    while (Date.now() < until) {
      await new Promise(resolve => setTimeout(resolve, 550));
      const tab = await chrome.tabs.get(temporary.id);
      if (tab.active) { abandoned = true; break; }
      if (tab.pendingUrl || !tab.url || tab.url === "about:blank") continue;
      const info = media.shareTarget(tab.url);
      if (!same(info)) {
        if (info || !initial.hosts.some(h => media.isHost(new URL(tab.url).hostname, h))) { abandoned = true; break; }
        continue;
      }
      if (info.mode === "short") continue;
      const result = await read(tab).catch(() => null);
      if (result) return result;
    }
    if (target.mode === "short") throw new Error("未能展开短链接，请打开原帖后粘贴地址栏中的完整链接");
    return { target, items: [] };
  } finally {
    if (temporary && !abandoned) {
      const tab = await chrome.tabs.get(temporary.id).catch(() => null);
      const address = tab?.pendingUrl || tab?.url;
      const current = media.shareTarget(address);
      if (tab && !tab.active && (address === initial.url || same(current))) {
        await chrome.tabs.remove(temporary.id).catch(() => {});
      }
    }
  }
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

if (chrome.webNavigation?.onHistoryStateUpdated) {
  chrome.webNavigation.onHistoryStateUpdated.addListener(({ tabId, frameId }) => {
    chrome.tabs.sendMessage(tabId, { type: "LUMINA_ROUTE_CHANGED" }, { frameId }).catch(() => {});
  });
}

// Only the service worker talks to the app. Never return the native reply or
// its credential to a content script, and never persist a remote app token.
let resolving;
function currentTarget() {
  if (!resolving) {
    resolving = chrome.runtime.sendNativeMessage("com.lumina.collector", { action: "current" })
      .finally(() => { resolving = undefined; });
  }
  return resolving;
}
const pairingError = () => Object.assign(
  new Error("未能配对。请先打开 Lumina，确认「设置 → 采集器」已关联本浏览器加载的目录。"),
  { pairing: true });
const changed = () => Object.assign(new Error("素材库已切换，请重新打开采集器后继续。"), { changed: true });
async function verifiedTarget() {
  let target;
  try {
    target = await currentTarget();
    const url = new URL(target.baseUrl);
    if (!/^https?:$/.test(url.protocol) || url.username || url.password || url.hash || url.search ||
        typeof target.token !== "string" || !target.token.trim() || !target.libraryID ||
        !/^[a-f0-9]{64}$/.test(target.rootHash)) throw pairingError();
    target.baseUrl = url.toString().replace(/\/$/, "");
  } catch { throw pairingError(); }
  return target;
}

async function checkTarget(cfg) {
  const health = await api(cfg, "health");
  if (health?.ok !== true || health.service !== "lumina-server" || typeof health.library_root !== "string") throw pairingError();
  const bytes = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(health.library_root));
  const hash = Array.from(new Uint8Array(bytes), v => v.toString(16).padStart(2, "0")).join("");
  if (hash !== cfg.rootHash) throw changed();
  return health;
}

async function getConfig(pair = false) {
  const stored = await chrome.storage.local.get({ ...DEFAULT_CONFIG, followApp: null, pairedID: "", folderChoices: {} });
  let manual;
  try { manual = manualConfig(stored); }
  catch (error) { if (!pair && !stored.followApp) throw error; }
  // Upgrade a previously working connection only when it already names this app.
  const legacy = stored.followApp === null && manual?.token && chrome.runtime.sendNativeMessage;
  if (!pair && !stored.followApp && !legacy) return manual;
  let target;
  try { target = await verifiedTarget(); }
  catch (err) { if (!pair && !stored.followApp) return manual; throw err; }
  const same = manual?.baseUrl === target.baseUrl && manual.token === target.token;
  if (!pair && !stored.followApp && !same) return manual;
  const id = target.libraryID;
  const folder = stored.folderChoices[id] ?? (same && !stored.pairedID ? stored.defaultFolder : "");
  const cfg = { ...stored, ...target, followApp: true, defaultFolder: folder };
  if (pair || !stored.followApp || stored.pairedID !== id) {
    const health = await checkTarget(cfg);
    const folderChoices = { ...stored.folderChoices, [id]: folder };
    await chrome.storage.local.set({ followApp: true, pairedID: id, folderChoices });
    cfg.health = health;
  }
  return cfg;
}

function manualConfig(stored) {
  let baseUrl = String(stored.baseUrl || "").trim();
  if (!baseUrl) {
    const host = stored.host === "localhost" ? "localhost" : "127.0.0.1";
    const port = Number(stored.port);
    baseUrl = `http://${host}:${Number.isInteger(port) && port >= 1 && port <= 65535 ? port : 41590}`;
  }
  try {
    const parsed = new URL(baseUrl);
    if (!/^https?:$/.test(parsed.protocol) || parsed.username || parsed.password || parsed.search || parsed.hash) throw new Error("unsupported protocol");
    baseUrl = parsed.toString().replace(/\/$/, "");
  } catch {
    throw new Error("服务地址无效，请检查手动连接。");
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
        method: body ? "POST" : "GET", redirect: "error", credentials: "omit",
        headers: {
          Authorization: 'Bearer ' + cfg.token,
          ...(cfg.rootHash && { "X-Lumina-Library": cfg.rootHash }),
          ...(body && { "Content-Type": "application/json" }),
        },
        body: body && JSON.stringify(body),
        signal: AbortSignal.timeout(timeout),
      });
      if (res.ok) return await res.json();
      const detail = (await res.text().catch(() => "")).trim();
      const message = res.status === 401 ? "连接凭据已失效，请重新配对" : detail || 'HTTP ' + res.status;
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
  const shared = media.shareTarget(pageUrl);
  const response = await fetch(candidate, {
    credentials: xCdn || shared ? "omit" : "include",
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
    method: "POST", redirect: "error", credentials: "omit",
    headers: {
      Authorization: "Bearer " + cfg.token,
      ...(cfg.rootHash && { "X-Lumina-Library": cfg.rootHash }),
      "Content-Type": blob.type || contentType || "application/octet-stream",
    },
    body: blob,
    signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  }).catch(error => { throw requestError(error, true); });
  if (res.ok) return res.json().catch(error => { throw requestError(error, true); });
  const detail = (await res.text().catch(() => "")).trim();
  throw Object.assign(new Error(detail || `HTTP ${res.status}`), { status: res.status });
}

async function ingestToLumina({ candidate_urls, media_url, fallback_url, ...payload }, cfg = null) {
  cfg ??= await getConfig();
  if (!cfg.token) throw new Error("请打开采集器与 Lumina 配对");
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
      if (error.uncertain || error.status === 409 || /100 MiB|Token|HTTP 401/i.test(error.message)) throw error;
      browserFailure = error;
    }
  }
  try {
    return await api(cfg, "ingest", ingestPayload);
  } catch (error) {
    const message = String(error?.message || "");
    if (browserFailure && error.status === 502) throw browserFailure;
    if (isXPage || browserFailure || !/Unsupported media response|HTML instead of media|Upstream error|Download failed|All candidate URLs failed|HTTP (?:400|404|415|422|500|502|503|504)/i.test(message)) {
      throw error;
    }
    let lastError = error;
    for (const candidate of candidates) {
      try {
        return await uploadBrowserCandidate(candidate, ingestPayload, cfg);
      } catch (browserError) {
        if (browserError.uncertain || browserError.status === 409) throw browserError;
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
  const post = media.shareTarget(pageUrl);
  if (info.mediaType === "video" && post && !/^https?:/i.test(info.srcUrl || "")) {
    try {
      const cfg = await getConfig();
      if (post.mode === "post" && post.site !== "X") {
        const result = await findSharedPost(pageUrl, true);
        const videos = result.items.filter(item => item.type === "video");
        if (videos.length > 1) throw new Error("帖子包含多个视频，请用采集器粘贴分享链接采集整帖");
        if (videos.length && (!post.canVideo || result.items.length > 1)) {
          const data = await ingestToLumina({ ...videos[0], source_url: post.source,
            page_url: post.source, site: post.site }, cfg);
          await notifyTab(tab?.id, data.status === "duplicate" ? "已跳过重复视频" : "视频已保存到素材库");
          return;
        }
        if (!post.canVideo) throw new Error("未读取到视频，请打开原帖后重试");
      }
      await startVideo(cfg, post.source);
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
      source_url: post?.source || pageUrl,
      page_url: post?.source || pageUrl,
      page_title: tab?.title || "",
      site: media.siteTag(new URL(pageUrl || info.srcUrl).hostname) || "Web",
    });
    await notifyTab(tab?.id, formatSavedToast(data));
  } catch (err) {
    await notifyTab(tab?.id, `保存失败：${err.message}`, true);
  }
});

async function startVideo(cfg, url) {
  if (!cfg.token) throw new Error("请先与 Lumina 配对");
  const { videoTask } = await chrome.storage.session.get("videoTask");
  if (videoTask?.url === url && videoTask.baseUrl === cfg.baseUrl && videoTask.libraryID === cfg.libraryID && videoTask.folder === cfg.defaultFolder) {
    return videoTask;
  }
  const job = await api(cfg, "videos", { url, folder: cfg.defaultFolder, auto_tag: cfg.autoTag });
  if (!/^[0-9A-Z]{26}$/.test(job.id)) throw new Error("视频任务响应无效");
  const task = { id: job.id, url, baseUrl: cfg.baseUrl, libraryID: cfg.libraryID, folder: cfg.defaultFolder };
  await chrome.storage.session.set({ videoTask: task });
  return task;
}

async function respond(msg) {
  if (msg.type === "LUMINA_FIND_POST") {
    return { ok: true, ...await findSharedPost(msg.url, msg.retry === true) };
  }
  if (msg.type === "LUMINA_SCAN_ALL_FRAMES") {
    return scanAllFrames(msg.tabId);
  }
  if (msg.type === "LUMINA_FIND_PAGE_MEDIA") {
    return findPageMedia(msg.page_url, msg.retryOriginal === true);
  }
  const cfg = await getConfig(msg.type === "LUMINA_PAIR");
  if (msg.libraryID && msg.libraryID !== cfg.libraryID) throw changed();
  if (!cfg.token) return { ok: false, reason: "missing_token", error: "请先与 Lumina 配对" };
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
    case "LUMINA_PAIR":
    case "LUMINA_HEALTH": {
      const health = cfg.health || await (cfg.followApp ? checkTarget(cfg) : api(cfg, "health"));
      return { ok: true, data: { total_assets: health.total_assets }, baseUrl: cfg.baseUrl,
        libraryID: cfg.libraryID, folder: cfg.defaultFolder, label: cfg.label, mode: cfg.mode };
    }
    case "LUMINA_LIST_FOLDERS":
      return { ok: true, ...await api(cfg, "folders"), libraryID: cfg.libraryID, folder: cfg.defaultFolder };
  }
}

chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  if (["LUMINA_PAIR", "LUMINA_FIND_POST"].includes(msg?.type) && _sender.url !== chrome.runtime.getURL("popup/popup.html")) return;
  if (!["LUMINA_PAIR", "LUMINA_FIND_POST", "LUMINA_VIDEO_START", "LUMINA_VIDEO_STATUS", "LUMINA_INGEST", "LUMINA_HEALTH", "LUMINA_LIST_FOLDERS", "LUMINA_FIND_PAGE_MEDIA", "LUMINA_SCAN_ALL_FRAMES"].includes(msg?.type)) return;
  respond(msg).then(sendResponse, err => {
    const reason = err.pairing ? "pairing" : err.changed || err.status === 409 ? "changed" : err.uncertain ? "uncertain" : err.status === 401 ? "unauthorized"
      : err.status ? "http_" + err.status : "offline";
    sendResponse({ ok: false, reason, error: requestError(err).message });
  });
  return true;
});

// Only the paired native host can originate App requests. This channel is
// separate from onMessage, so an injected script cannot trigger a download.
let appPort;
let appListening = false;
async function handleAppRequest(request) {
  const cfg = await getConfig();
  if (!cfg.followApp || !cfg.libraryID || cfg.libraryID !== request.libraryID ||
      cfg.rootHash !== request.library) throw changed();
  const address = media.shareAddress(request.url);
  if (!address) throw new Error("分享地址无效");
  const target = media.shareTarget(address);
  if (request.action === "plan") {
    if (target) return { ok: true, target };
    if (!media.isLikelyDirectMediaUrl(address)) return { ok: false };
    const source = new URL(address);
    source.search = ""; source.hash = "";
    const links = media.getHighResCandidates(address.href).slice(0, 10);
    return { ok: true, target: { site: media.siteTag(address.hostname), id: "", mode: "direct",
      hosts: [], canVideo: false, url: address.href, source: source.href,
      direct: [{ media_url: links[0], candidate_urls: links }] } };
  }
  if (address.href !== request.url) throw new Error("分享地址无效");
  if (request.action === "resolve") {
    if (!target) return { ok: false };
    if (target.site === "X") {
      const found = await findPageMedia(target.url, true);
      const items = found.items.map(item => ({
        ...item, type: media.isLikelyDirectVideoUrl(item.media_url) ? "video" : "image",
      }));
      return { ok: true, target, items };
    }
    const found = await findSharedPost(target.url, Boolean(request.retry));
    return { ok: true, target: found.target, items: found.items };
  }
  if (request.action !== "save" || !request.clip) return { ok: false };
  const clip = request.clip;
  const candidates = clip.candidate_urls;
  if (!Array.isArray(candidates) || !candidates.length || candidates.length > 10 ||
      clip.media_url !== candidates[0]) throw new Error("作品附件无效");
  // Recheck the platform and delivery host before using browser networking.
  if (target?.site === "X") {
    if (!candidates.every(isXDownload) || (target.type === "photo" && clip.type !== "image") ||
        (target.type === "video" && clip.type !== "video")) throw new Error("X 附件不匹配");
  } else if (target) {
    const checked = media.postItems(target, [{ type: clip.type, urls: candidates }]);
    if (!checked.length || !candidates.every(url => checked[0].candidate_urls.includes(url))) {
      throw new Error("作品附件与平台不匹配");
    }
  } else {
    const direct = media.getHighResCandidates(address.href);
    if (!media.isLikelyDirectMediaUrl(address) || !candidates.every(url => direct.includes(url))) {
      throw new Error("媒体直链无效");
    }
  }
  const source = new URL(target?.source || address);
  if (!target) { source.hash = ""; source.search = ""; }
  const data = await ingestToLumina({
    candidate_urls: candidates, media_url: clip.media_url, site: target?.site || media.siteTag(address.hostname),
    source_url: source.href, page_url: source.href, auto_tag: Boolean(request.autoTag),
  }, { ...cfg, defaultFolder: request.folder || "" });
  const { id, filename, status, duplicate_of } = data;
  return { ok: true, data: { id, filename, status, duplicate_of } };
}

function updateAppListener(enabled) {
  appListening = Boolean(enabled);
  if (!appListening) {
    const previous = appPort;
    appPort = undefined;
    previous?.disconnect();
    return;
  }
  if (appPort || !chrome.runtime.connectNative) return;
  const port = chrome.runtime.connectNative("com.lumina.collector");
  appPort = port;
  port.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    if (appPort === port) appPort = undefined;
  });
  port.onMessage.addListener(async request => {
    if (appPort !== port || !request?.action) return;
    let response;
    try {
      response = await handleAppRequest(request);
      if (new TextEncoder().encode(JSON.stringify(response)).length > 990000) response = { ok: false };
    } catch (error) {
      const message = String(error?.message || "");
      response = { ok: false, uncertain: Boolean(error.uncertain), status: error.status,
        changed: Boolean(error.changed), error: message.includes("://") ? "平台未返回可用媒体" : message.slice(0, 256) };
    }
    try { port.postMessage(response); } catch { /* browser is closing */ }
  });
  port.postMessage({ action: "listen" });
}

if (chrome.runtime.connectNative) {
  chrome.storage.local.get({ followApp: false }).then(s => updateAppListener(s.followApp));
  chrome.storage.onChanged.addListener((changes, area) => {
    if (area === "local" && changes.followApp) updateAppListener(changes.followApp.newValue);
  });
  chrome.tabs.onActivated.addListener(() => {
    if (appListening && !appPort) updateAppListener(true);
  });
}
