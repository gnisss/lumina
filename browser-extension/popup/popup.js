const DEFAULT_CONFIG = {
  baseUrl: "http://127.0.0.1:41590",
  port: 41590,
  token: "",
  defaultFolder: "",
  autoTag: true,
};

const CONCURRENCY = 3;
let lastSelectedFolder = DEFAULT_CONFIG.defaultFolder;
let healthRequest = 0;
let activeTarget;
let pairing = false;
const pairButton = document.getElementById("pair-btn");
const pairStatus = document.getElementById("pair-status");
let collecting = false;
let stopPage = false;
let failedItems = [];
const connection = document.getElementById("connection");
const pageButton = document.getElementById("collect-page-btn");
const retryButton = document.getElementById("retry-page-btn");
const stopButton = document.getElementById("stop-page-btn");
const pageProgress = document.getElementById("page-progress");

async function init() {
  checkCollectorUpdate();
  const cfg = await chrome.storage.local.get(DEFAULT_CONFIG);
  document.getElementById("baseUrl").value = cfg.baseUrl || `http://127.0.0.1:${cfg.port || 41590}`;
  document.getElementById("token").value = cfg.token;
  document.getElementById("autoTag").checked = Boolean(cfg.autoTag);
  if (!await checkHealth()) return;
  const { videoTask } = await chrome.storage.session.get("videoTask");
  if (videoTask && videoTask.baseUrl === activeTarget.baseUrl && videoTask.libraryID === activeTarget.libraryID &&
      !videoButton.disabled && !videoInput.value) {
    videoInput.value = videoTask.url;
    await collectManual(videoTask);
  }
}

// Unpacked extensions keep the old runtime manifest until the browser reloads.
// Only offer files already installed at this extension's own URL.
async function checkCollectorUpdate() {
  try {
    const active = chrome.runtime.getManifest();
    const response = await fetch(chrome.runtime.getURL("manifest.json"), { cache: "no-store" });
    const disk = await response.json();
    if (disk.name !== active.name || !/^\d+\.\d+\.\d+$/.test(disk.version)) return;
    const previous = active.version.split(".").map(Number);
    const change = disk.version.split(".").map((v, i) => Number(v) - previous[i]).find(Boolean);
    if (!(change > 0)) return;
    const button = document.getElementById("update-collector");
    button.textContent = "更新采集器至 " + disk.version;
    button.hidden = false;
    button.addEventListener("click", () => {
      if (!collecting && !pairing) chrome.runtime.reload();
    });
  } catch { /* Some browsers do not expose the unpacked manifest. */ }
}

function setBadge(text, state) {
  const badge = document.getElementById("status-badge");
  badge.textContent = text;
  badge.className = `badge ${state}`;
  if (state !== "online") connection.open = true;
}

function renderFolderOptions(folders) {
  const select = document.getElementById("defaultFolder");
  select.replaceChildren(new Option("不归类", ""));
  for (const { name, count } of folders) {
    if (name) select.add(new Option(typeof count === "number" ? name + " (" + count + ")" : name, name));
  }
  select.value = lastSelectedFolder;
  if (select.selectedIndex < 0) {
    select.value = lastSelectedFolder = "";
    saveFolder("").catch(() => flashFeedback("分类未保存，请重试", true));
    flashFeedback("原分类已不存在，已切换为不归类");
    return false;
  }
  return true;
}

let folderRequest = 0;

// A pending folder response must not reset the destination mid-import.
function setCollecting(active) {
  collecting = active;
  if (active) healthRequest++;
  folderRequest++;
  for (const id of ["collect-page-btn", "collect-video-btn", "retry-page-btn", "autoTag",
                    "baseUrl", "token", "save-btn", "pair-btn", "refresh-folders-btn", "status-badge", "update-collector"]) {
    document.getElementById(id).disabled = active;
  }
  if (active) document.getElementById("defaultFolder").disabled = true;
  else if (!pairing) checkHealth();
}

function syncFolders(showFeedback = false) {
  const request = ++folderRequest;
  const select = document.getElementById("defaultFolder");
  select.disabled = true;
  const refreshBtn = document.getElementById("refresh-folders-btn");
  refreshBtn.disabled = true;
  chrome.runtime.sendMessage({ type: "LUMINA_LIST_FOLDERS", libraryID: activeTarget?.libraryID }, (resp) => {
    if (request !== folderRequest) return;
    refreshBtn.disabled = false;
    if (chrome.runtime.lastError || !resp?.ok || resp.libraryID !== activeTarget?.libraryID) {
      if (showFeedback || resp?.reason === "changed") flashFeedback(resp?.error || "请重新检查连接后同步分类", true);
      return;
    }
    lastSelectedFolder = resp.folder || "";
    const folders = resp.folders || [];
    select.disabled = false;
    if (renderFolderOptions(folders) && showFeedback) {
      flashFeedback(`已同步 ${folders.length} 个文件夹`);
    }
  });
}

async function checkHealth(pair = false, feedback = false) {
  const request = ++healthRequest;
  for (const id of ["collect-video-btn", "collect-page-btn", "retry-page-btn", "defaultFolder"]) {
    document.getElementById(id).disabled = true;
  }
  folderRequest++;
  const type = pair ? "LUMINA_PAIR" : "LUMINA_HEALTH";
  let resp;
  try { resp = await chrome.runtime.sendMessage({ type }); } catch {}
  if (request !== healthRequest) return false;
  if (resp?.ok && !collecting) {
    for (const id of ["collect-video-btn", "collect-page-btn", "retry-page-btn"]) document.getElementById(id).disabled = false;
  }
  if (!resp?.ok) {
    if (pair) {
      flashFeedback(resp?.error || "配对失败，已保留原连接。请先打开 Lumina。", true);
    } else {
      const first = resp?.reason === "missing_token";
      setBadge(first ? "待配对" : "未连接", first ? "warning" : "offline");
      pairStatus.textContent = first ? "打开 Lumina 后配对，采集器会跟随 App 切换素材库。"
        : resp?.reason === "pairing" ? resp.error : "请确认 Lumina 已启动且素材库可用。";
      document.getElementById("defaultFolder").disabled = true;
    }
    return false;
  }
  if (activeTarget?.libraryID !== resp.libraryID || activeTarget?.baseUrl !== resp.baseUrl) {
    failedItems = [];
    retryButton.hidden = true;
    document.getElementById("defaultFolder").value = "";
  }
  activeTarget = resp;
  lastSelectedFolder = resp.folder || "";
  const count = resp.data?.total_assets;
  const mode = resp.libraryID ? resp.mode : "固定连接";
  setBadge(mode + (typeof count === "number" ? " · " + count.toLocaleString("zh-CN") + " 项" : " · 已连接"), "online");
  pairStatus.textContent = resp.libraryID ? "跟随 App · " + resp.label : "使用固定连接，切换 App 素材库时保持不变。";
  pairButton.textContent = resp.libraryID ? "重新配对" : "与 Lumina 配对";
  if (pair) flashFeedback("已配对，跟随 App 切换素材库");
  if (!collecting) syncFolders(feedback);
  return true;
}

async function saveFolder(value) {
  const id = activeTarget?.libraryID;
  if (!id) return chrome.storage.local.set({ defaultFolder: value });
  const { folderChoices } = await chrome.storage.local.get({ folderChoices: {} });
  await chrome.storage.local.set({ folderChoices: { ...folderChoices, [id]: value } });
}

pairButton.addEventListener("click", async () => {
  if (collecting || pairing) return;
  pairing = true;
  setCollecting(true);
  flashFeedback("正在连接 Lumina…");
  try {
    if (await checkHealth(true)) document.getElementById("manual-connection").open = false;
  } finally {
    setCollecting(false);
    pairing = false;
    if (activeTarget) syncFolders();
  }
});

function flashFeedback(message, isError = false) {
  const el = document.getElementById("save-feedback");
  el.textContent = message;
  el.classList.toggle("error", isError);
  clearTimeout(flashFeedback._timer);
  flashFeedback._timer = setTimeout(() => {
    el.textContent = "";
    el.classList.remove("error");
  }, isError ? 7000 : 2800);
}

document.getElementById("defaultFolder").addEventListener("change", async (e) => {
  const value = e.target.value;
  try {
    await saveFolder(value);
    lastSelectedFolder = value;
    flashFeedback(value ? "默认归类：" + value : "已设为不归类");
  } catch {
    e.target.value = lastSelectedFolder;
    flashFeedback("分类未保存，请重试", true);
  }
});

document.getElementById("status-badge").addEventListener("click", () => {
  checkHealth(false, true);
});

document.getElementById("autoTag").addEventListener("change", async event => {
  const autoTag = event.target.checked;
  try {
    await chrome.storage.local.set({ autoTag });
    flashFeedback(autoTag ? "已开启自动打标签" : "已关闭自动打标签");
  } catch {
    event.target.checked = !autoTag;
    flashFeedback("自动打标签设置未保存，请重试", true);
  }
});

document.getElementById("refresh-folders-btn").addEventListener("click", () => {
  checkHealth(false, true);
});

document.getElementById("token").addEventListener("paste", async event => {
  const text = event.clipboardData?.getData("text/plain").trim();
  const prefix = "lumina-connection:";
  if (!text?.startsWith(prefix)) return;
  event.preventDefault();
  if (collecting || pairing) return;
  try {
    const bytes = Uint8Array.from(atob(text.slice(prefix.length)), c => c.charCodeAt(0));
    const { baseUrl, token } = JSON.parse(new TextDecoder().decode(bytes));
    if (typeof baseUrl !== "string" || typeof token !== "string" || !token.trim()) throw new Error();
    await saveConnection(baseUrl, token.trim());
  } catch {
    flashFeedback("连接信息不完整，请从 Lumina 重新复制", true);
  }
});

document.getElementById("save-btn").addEventListener("click", () =>
  saveConnection(document.getElementById("baseUrl").value.trim(), document.getElementById("token").value.trim()));

async function saveConnection(rawBaseUrl, token) {
  if (collecting || pairing) return;
  if (!token) return flashFeedback("固定连接需要该服务的 API Token", true);
  let parsed;
  try {
    parsed = new URL(rawBaseUrl);
    if (!/^https?:$/.test(parsed.protocol) || parsed.username || parsed.password || parsed.search || parsed.hash) throw new Error();
  } catch {
    connection.open = true;
    flashFeedback("请填写 HTTP 或 HTTPS 服务地址，不含账号、密码或查询参数", true);
    return;
  }
  const baseUrl = parsed.toString().replace(/\/$/, "");
  const autoTag = document.getElementById("autoTag").checked;
  pairing = true;
  healthRequest++;
  setCollecting(true);
  flashFeedback("正在验证连接…");
  try {
    const response = await fetch(baseUrl + "/api/v1/health", {
      headers: { Authorization: "Bearer " + token }, redirect: "error", credentials: "omit",
      signal: AbortSignal.timeout(8000),
    });
    const data = response.ok && await response.json();
    if (!data.ok || data.service !== "lumina-server") throw new Error();
    const previous = await chrome.storage.local.get(DEFAULT_CONFIG);
    await chrome.storage.local.set({
      baseUrl, host: parsed.hostname,
      port: parsed.port ? Number(parsed.port) : (parsed.protocol === "https:" ? 443 : 80),
      token, autoTag, followApp: false, pairedID: "",
      defaultFolder: previous.baseUrl === baseUrl && previous.token === token ? previous.defaultFolder : "",
    });
    document.getElementById("baseUrl").value = baseUrl;
    document.getElementById("token").value = token;
    connection.open = false;
    flashFeedback("已验证并使用固定连接");
  } catch {
    flashFeedback("固定连接验证或保存失败，已保留原连接。", true);
  } finally {
    pairing = false;
    setCollecting(false);
  }
}

function setVideoResult(message, isError = false) {
  const el = document.getElementById("video-url-result");
  el.textContent = message;
  el.classList.toggle("error", isError);
}

function explainManualMediaError(message) {
  const text = String(message || "");
  if (/signal timed out|operation was aborted/i.test(text)) {
    return "等待服务响应超时，请确认 Lumina 已连接。";
  }
  if (/未配置 X 采集凭据|LUMINA_X_BEARER_TOKEN|x_bearer_token/i.test(text)) {
    return "未能从 X 获取该素材。请打开对应帖子，确认图片或视频可查看后重试，或粘贴媒体直链。";
  }
  if (/不支持的媒体链接|仅支持 http\/https|Unsupported media response/i.test(text)) {
    return "这不是可直接下载的媒体地址。请粘贴图片、视频直链或单条作品的分享链接。";
  }
  if (/blob:/i.test(text)) {
    return "这是浏览器临时 blob 地址，无法直接采集。请粘贴原始图片/视频地址，或使用当前作品的分享链接。";
  }
  return text || "素材保存失败";
}

function isLikelyDirectMediaUrl(url) {
  if (!url) return false;
  if (globalThis.__LuminaMedia?.isLikelyDirectMediaUrl(url.href)) return true;
  if (/\.(?:jpe?g|png|webp|avif|gif|bmp|tiff?|svg|mp4|m4v|mov|webm|mkv|avi|m3u8|mpd|ts)(?:$|[?#])/i.test(url.pathname)) return true;
  if (/(^|\.)video\.twimg\.com$/i.test(url.hostname)) return true;
  if (/(^|\.)pbs\.twimg\.com$/i.test(url.hostname) && /\/media\//i.test(url.pathname)) return true;
  return /(?:^|[?&])(?:format|fm|mime)=(?:jpe?g|png|webp|avif|gif|mp4|m4v|mov|webm|mkv)(?:&|$)/i.test(url.search);
}

function samePageAddress(inputUrl, tabUrl) {
  if (!tabUrl) return false;
  try {
    const input = new URL(inputUrl);
    const tab = new URL(tabUrl);
    if (input.origin !== tab.origin || input.pathname !== tab.pathname) return false;
    return ["v", "p", "id"].every(key => input.searchParams.get(key) === tab.searchParams.get(key));
  } catch {}
  return false;
}

function videoCandidates(items) {
  const videos = new Map();
  for (const item of items) {
    for (const raw of item.candidate_urls || [item.media_url]) {
      if (!globalThis.__LuminaMedia.isLikelyDirectVideoUrl(raw)) continue;
      const url = new URL(raw);
      const format = url.searchParams.get("format") || url.searchParams.get("fm") || url.searchParams.get("mime") || "";
      if (url.username || url.password || /^audio\//i.test(format)
          || /(?:^|\/)(?:ts|m4s)$/i.test(format) || /\.(?:ts|m4s)$/i.test(url.pathname)
          || /(?:^|[\/_.-])(?:audio|init|chunk|segment|frag(?:ment)?|part)\d*(?:[\/_.-]|$)/i.test(url.pathname)
          || /[?&](?:bytestart|byteend|range)=/i.test(url.search)) continue;
      videos.set(raw, { ...item, media_url: raw, candidate_urls: [raw] });
    }
  }
  return [...videos.values()];
}

function addManualItem(items, seen, item, page) {
  const rawCandidates = Array.isArray(item?.candidate_urls) ? item.candidate_urls : [item?.media_url];
  const candidates = rawCandidates.filter(url => typeof url === "string" && /^https?:\/\//i.test(url));
  const primary = candidates[0];
  const key = JSON.stringify(candidates);
  if (!primary || seen.has(key)) return;
  seen.add(key);
  items.push({
    media_url: primary,
    candidate_urls: candidates,
    source_url: page.source_url,
    page_url: page.page_url,
    page_title: page.page_title,
    site: page.site,
  });
}

async function resolveManualMediaItems(inputUrl, tab, retryOriginal = false) {
  const target = globalThis.__LuminaMedia.parseXStatusAddress(inputUrl);
  const directAddress = !target && isLikelyDirectMediaUrl(inputUrl);
  const sourceAddress = directAddress && /^https?:\/\//i.test(tab?.url || "") ? tab.url : inputUrl.href;
  const page = {
    source_url: sourceAddress,
    page_url: sourceAddress,
    page_title: tab?.title || "手动粘贴媒体",
    site: inputUrl.hostname.replace(/^www\./i, "") || "Web",
  };
  if (directAddress) {
    const candidates = globalThis.__LuminaMedia?.getHighResCandidates(inputUrl.href) || [inputUrl.href];
    return [{ media_url: candidates[0], candidate_urls: candidates, ...page }];
  }
  const items = [];
  const seen = new Set();
  let scanned = null;
  let pageMedia = null;
  try {
    pageMedia = await chrome.runtime.sendMessage({
      type: "LUMINA_FIND_PAGE_MEDIA",
      page_url: inputUrl.href, retryOriginal,
    });
  } catch {}
  if (target) {
    page.page_title = pageMedia?.page_title || "X 帖子 " + target.id;
    page.site = "X";
    for (const item of pageMedia?.items || []) addManualItem(items, seen, item, page);
    // Never use a page-wide scan for a status link. Only the final server
    // fallback receives a page URL instead of a resolved CDN address.
    return items.length ? items : [{ media_url: inputUrl.href, ...page }];
  }
  if (pageMedia?.ok && pageMedia.found) {
    scanned = { ok: true, items: pageMedia.items || [] };
  } else if (tab?.id && samePageAddress(inputUrl.href, tab.url || "")) {
    scanned = await scanActiveTabImages(tab.id).catch(() => null);
  }
  for (const item of scanned?.items || []) {
    addManualItem(items, seen, item, page);
  }

  const network = pageMedia?.ok && pageMedia.found ? pageMedia.urls || [] : [];
  for (const url of network) {
    addManualItem(items, seen, { media_url: url, candidate_urls: [url] }, page);
  }
  return items;
}

const videoButton = document.getElementById("collect-video-btn");
const videoInput = document.getElementById("video-url");
const videoProgress = document.getElementById("video-progress");

function showProgress(status) {
  videoProgress.hidden = false;
  videoProgress.removeAttribute("value");
  if (status.stage === "saving") {
    const percent = Math.min(100, Math.floor(100 * status.bytes / status.total));
    videoProgress.value = percent;
    setVideoResult("正在写入素材库 " + percent + "%");
  } else if (status.stage === "downloading") {
    const mb = ((status.previous + status.bytes) / 1048576).toFixed(1);
    const percent = status.total ? Math.min(100, Math.floor(100 * status.bytes / status.total)) : null;
    if (percent !== null) videoProgress.value = percent;
    const label = status.previous ? "正在下载下一轨" : "正在下载";
    setVideoResult(label + (percent === null ? "" : " " + percent + "%") + " · 已下载 " + mb + " MiB");
  } else {
    setVideoResult({
      resolving: "正在解析高清视频，可关闭弹窗…",
      merging: "正在合并音视频…",
      importing: "正在校验视频并保存到素材库…",
    }[status.stage] || "正在采集…");
  }
}

async function followVideo(task) {
  let disconnectedAt = 0;
  let delay = 1000;
  while (true) {
    const response = await chrome.runtime.sendMessage({
      type: "LUMINA_VIDEO_STATUS", id: task.id, baseUrl: task.baseUrl, libraryID: task.libraryID,
    }).catch(() => ({ ok: false, reason: "offline" }));
    if (!response?.ok) {
      if (response?.reason === "http_404") await forgetTask(task);
      if (/^(offline|http_(408|425|429|500|502|503|504))$/.test(response?.reason || "offline")) {
        disconnectedAt ||= Date.now();
        if (Date.now() - disconnectedAt > 120_000) {
          return { stage: "paused" };
        }
        setVideoResult("进度连接中断，正在重连原任务… 可关闭弹窗，稍后回来查看。");
        await new Promise(resolve => setTimeout(resolve, delay));
        delay = Math.min(8000, delay * 2);
        continue;
      }
      throw new Error(response.error || "无法读取下载进度，请重新打开插件查看");
    }
    disconnectedAt = 0;
    delay = 1000;
    const status = response.progress;
    if (status.stage === "failed" || status.stage === "done") {
      if (status.stage === "done") await forgetTask(task);
      videoProgress.hidden = true;
      return status;
    }
    showProgress(status);
    await new Promise(resolve => setTimeout(resolve, 650));
  }
}

async function forgetTask(task) {
  const { videoTask } = await chrome.storage.session.get("videoTask");
  if (videoTask?.id === task.id) await chrome.storage.session.remove("videoTask");
}

function showSavedVideo(data) {
  setVideoResult(data.status === "duplicate" ? "已跳过重复视频，素材库中已有同一文件"
    : "视频已保存 · " + data.width + " × " + data.height);
  videoInput.value = "";
}

async function collectManual(resume = null) {
  if (collecting) return;
  const input = videoInput;
  const rawUrl = input.value.trim();
  if (!rawUrl) {
    setVideoResult("请先粘贴图片、视频直链或平台分享链接", true);
    input.focus();
    return;
  }

  let videoUrl;
  try {
    videoUrl = globalThis.__LuminaMedia.shareAddress(rawUrl);
    if (!videoUrl) throw new Error("请粘贴含有 http 或 https 链接的分享文案");
  } catch (error) {
    setVideoResult(error.message || "视频地址无效", true);
    input.focus();
    return;
  }

  setCollecting(true);
  input.readOnly = true;
  const isPost = globalThis.__LuminaMedia.parseXStatusAddress(videoUrl);
  const plan = globalThis.__LuminaMedia.shareTarget(videoUrl);
  let shared = !isPost && plan;
  if (isPost && plan) videoUrl = new URL(plan.source);
  setVideoResult(isPost ? "正在读取 X 帖子，请保持弹窗打开…" : "正在解析并保存图片/视频...");
  let failedTask;
  let fallbackReason;
  try {
    const media = globalThis.__LuminaMedia;
    const readShared = async retry => {
      setVideoResult("正在读取分享作品，请保持弹窗打开…");
      const response = await chrome.runtime.sendMessage({ type: "LUMINA_FIND_POST", url: shared.url, retry });
      if (!response?.ok) throw new Error(response?.error || "无法读取原帖，请在浏览器中打开作品后重试");
      shared = response.target;
      videoUrl = new URL(shared.url);
      return response.items.map(item => ({
        ...item, source_url: shared.source, page_url: shared.source, site: shared.site,
      }));
    };
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    // Bare X posts may have multiple photos and videos. Resolve those first.
    let items = null;
    if (!resume && shared && shared.mode !== "video") items = await readShared(false);
    const platform = shared ? shared.canVideo && (!items?.length || (items.length === 1 && items[0].type === "video"))
      : media.isPlatformVideo(videoUrl);
    if (!shared && !resume && !platform) items = await resolveManualMediaItems(videoUrl, tab);
    const unresolvedPost = isPost && !isPost.type && items?.[0]?.media_url === videoUrl.href;
    if (platform || unresolvedPost || resume) {
      showProgress({ stage: "resolving" });
      let task = resume;
      let reason = "请更新 Lumina App 至 0.2.0 或更高版本";
      if (!task) {
        const start = await chrome.runtime.sendMessage({ type: "LUMINA_VIDEO_START", libraryID: activeTarget?.libraryID, url: shared?.source || videoUrl.href });
        if (start?.ok) task = start.task;
        else if (start?.reason === "uncertain") return setVideoResult(start.error);
        else if (start?.reason !== "http_404" && !(items?.length && start?.reason === "http_400")) throw new Error(start?.error || "无法启动视频任务");
      }
      if (task) {
        const result = await followVideo(task);
        if (result.stage === "done") return showSavedVideo(result.data);
        if (result.stage === "paused") {
          return setVideoResult("暂时无法读取进度。已保留任务，重新打开插件或再次点击采集可继续查询。");
        }
        failedTask = task;
        reason = result.error;
        if (activeTarget?.baseUrl !== task.baseUrl || activeTarget?.libraryID !== task.libraryID ||
            lastSelectedFolder !== task.folder || /2 GiB|入库|写入|空间/.test(reason)) throw new Error(reason);
      }
      videoProgress.hidden = true;
      setVideoResult("正在从原页查找视频，请保持弹窗打开…");
      if (shared) {
        // Explicit post readers already group variants and reject posters.
        // Retain a resolved video as a fallback if the track merger failed.
        if (!items?.length) items = await readShared(true);
        if (!items.length) throw new Error(reason);
      } else {
        if (!items || (task && unresolvedPost)) {
          items = await resolveManualMediaItems(videoUrl, tab, Boolean(task));
        }
        // A page scan can include posters, ads, unrelated clips and audio segments.
        // Fall back only to an unambiguous video, never a cover or a whole feed.
        const videos = videoCandidates(items);
        if (videos.length === 1) items = videos;
        else if (isPost?.type === "video" && items.length === 1 && items[0].media_url === videoUrl.href) {
          // Only the exact original post can reach the legacy resolver. Never substitute a poster.
          if (task) fallbackReason = reason;
          setVideoResult("正在用原帖地址重新解析…");
        } else if (!(isPost && !isPost.type && !task)) {
          throw new Error(videos.length > 1 ? "原页有多个视频，无法确定目标。请粘贴单条视频链接。" : reason);
        }
      }
    }
    if (!items.length) throw new Error(shared
      ? "没有读取到该作品的原图或视频，请在浏览器中打开原帖，确认可查看后重试"
      : "没有找到可采集的图片或视频");
    videoProgress.hidden = false;
    videoProgress.max = 100;
    videoProgress.value = 0;
    setVideoResult(`正在保存 0/${items.length} 个素材…`);
    let saved = 0;
    let duplicate = 0;
    const failures = [];
    let unconfirmed = 0;
    let cursor = 0;
    let completed = 0;
    async function worker() {
      while (cursor < items.length) {
        const index = cursor++;
        const response = await chrome.runtime.sendMessage({ type: "LUMINA_INGEST", libraryID: activeTarget?.libraryID, payload: items[index] })
          .catch(error => ({ ok: false, error: error.message }));
        completed += 1;
        videoProgress.value = completed * 100 / items.length;
        if (response?.ok) {
          if (response.data?.status === "duplicate") duplicate += 1;
          else saved += 1;
        } else {
          if (response?.reason === "uncertain") unconfirmed += 1;
          else failures.push(fallbackReason && /未配置 X 采集凭据|LUMINA_X_BEARER_TOKEN|x_bearer_token/i.test(response?.error)
            ? fallbackReason : response?.error || "保存失败");
        }
        setVideoResult(`正在保存 ${completed}/${items.length} 个素材...`);
      }
    }
    await Promise.all(Array.from({ length: Math.min(CONCURRENCY, items.length) }, () => worker()));
    if (unconfirmed) {
      setVideoResult("已保存 " + saved + " 个，重复 " + duplicate + " 个，失败 " + failures.length
        + " 个，另有 " + unconfirmed + " 个尚未收到入库确认，请先核对素材库。");
    } else if (failures.length) {
      setVideoResult(`已保存 ${saved} 个，重复 ${duplicate} 个，失败 ${failures.length} 个：${explainManualMediaError(failures[0])}`, true);
    } else if (items.length > 1) {
      setVideoResult(`已保存 ${saved} 个，跳过重复 ${duplicate} 个素材`);
    } else {
      setVideoResult(duplicate ? "已跳过重复素材，素材库中已有同一文件" : "素材已保存到 Lumina 灵感库");
    }
    if (!unconfirmed && !failures.length) {
      input.value = "";
    }
  } catch (error) {
    setVideoResult(`素材保存失败：${explainManualMediaError(error.message)}`, true);
  } finally {
    if (failedTask) await forgetTask(failedTask).catch(() => {});
    videoProgress.hidden = true;
    input.readOnly = false;
    setCollecting(false);
  }
}

videoInput.addEventListener("paste", event => {
  if (videoInput.readOnly) return;
  const text = event.clipboardData?.getData("text/plain");
  const address = globalThis.__LuminaMedia.shareAddress(text);
  if (address && text.trim() !== address.href) {
    event.preventDefault();
    videoInput.value = address.href;
  }
});
videoButton.addEventListener("click", () => collectManual());

document.getElementById("video-url").addEventListener("keydown", (event) => {
  if (event.isComposing) return;
  if (event.key === "Enter") {
    event.preventDefault();
    document.getElementById("collect-video-btn").click();
  }
});

async function scanActiveTabImages(tabId) {
  const framed = await new Promise(resolve => {
    chrome.runtime.sendMessage({ type: "LUMINA_SCAN_ALL_FRAMES", tabId }, response => {
      resolve(chrome.runtime.lastError || !response?.ok ? null : response);
    });
  });
  if (framed?.ok && framed.items?.length) return framed;
  const scan = () => chrome.tabs.sendMessage(tabId, { type: "LUMINA_SCAN_PAGE_IMAGES" });
  const first = await scan().catch(() => null);
  if (first?.ok) return first;
  await chrome.scripting.executeScript({
    target: { tabId },
    files: ["src/media_candidates.js", "src/site_adapters.js", "src/content.js"],
  });
  return scan();
}

pageButton.addEventListener("click", async () => {
  if (collecting) return;
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true }).catch(() => []);
  if (collecting) return;
  if (globalThis.__LuminaMedia.shareTarget(tab?.url)) {
    videoInput.value = tab.url;
    return collectManual();
  }
  return collectPage();
});
retryButton.addEventListener("click", () => collectPage(failedItems));
stopButton.addEventListener("click", () => {
  stopPage = true;
  stopButton.disabled = true;
  document.getElementById("collect-result").textContent = "正在完成已提交的素材…";
});

async function collectPage(retry = null) {
  if (collecting) return;
  const result = document.getElementById("collect-result");
  setCollecting(true);
  stopPage = false;
  failedItems = [];
  retryButton.hidden = true;
  stopButton.disabled = false;
  stopButton.hidden = false;
  pageProgress.hidden = false;
  pageProgress.removeAttribute("value");
  result.classList.remove("error");
  result.textContent = retry ? "准备重试失败项…" : "正在扫描当前页面，请保持弹窗打开…";
  try {
    let items = retry;
    if (!items) {
      const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
      const resp = tab?.id && await scanActiveTabImages(tab.id);
      if (!resp?.ok) throw new Error("当前页面暂不支持采集，请刷新网页后重试");
      items = resp.items || [];
    }
    if (!items.length) {
      result.textContent = "未检测到高清素材，可粘贴图片或视频地址单独采集。";
      return;
    }
    let saved = 0, duplicates = 0, uncertain = 0, cursor = 0, done = 0;
    let firstError = "";
    pageProgress.max = items.length;
    pageProgress.value = 0;
    const summary = () => "新增 " + saved + " · 重复 " + duplicates + " · 失败 " + failedItems.length
      + (uncertain ? " · 待核对 " + uncertain : "");
    async function worker() {
      while (!stopPage && cursor < items.length) {
        const item = items[cursor++];
        const res = await chrome.runtime.sendMessage({ type: "LUMINA_INGEST", libraryID: activeTarget?.libraryID, payload: item })
          .catch(() => ({ reason: "uncertain" }));
        if (res?.ok) {
          if (res.data?.status === "duplicate") duplicates++;
          else saved++;
        } else if (!res || res.reason === "uncertain") {
          uncertain++;
        } else {
          failedItems.push(item);
          firstError ||= explainManualMediaError(res.error);
        }
        pageProgress.value = ++done;
        result.textContent = (stopPage ? "正在停止 " : "正在采集 ") + done + " / " + items.length + " · " + summary();
      }
    }
    await Promise.all(Array.from({ length: Math.min(CONCURRENCY, items.length) }, worker));
    result.textContent = (done < items.length ? "已停止，剩余 " + (items.length - done) + " 项未处理" : "已完成")
      + " · " + summary() + (uncertain ? "。请先在 App 核对未确认项。" : "") + (firstError ? "　" + firstError : "");
    result.classList.toggle("error", Boolean(firstError));
    retryButton.textContent = "仅重试 " + failedItems.length + " 个失败项";
    retryButton.hidden = !failedItems.length;
  } catch (error) {
    result.textContent = "采集失败 · " + error.message;
    result.classList.add("error");
  } finally {
    setCollecting(false);
    stopButton.hidden = pageProgress.hidden = true;
  }
}

init();
