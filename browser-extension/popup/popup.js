const DEFAULT_CONFIG = {
  baseUrl: "http://127.0.0.1:41590",
  port: 41590,
  token: "",
  defaultFolder: "",
  autoTag: true,
};

const CONCURRENCY = 3;
let lastSelectedFolder = DEFAULT_CONFIG.defaultFolder;

async function init() {
  const cfg = await chrome.storage.local.get(DEFAULT_CONFIG);
  document.getElementById("baseUrl").value = cfg.baseUrl || `http://127.0.0.1:${cfg.port || 41590}`;
  document.getElementById("token").value = cfg.token;
  document.getElementById("autoTag").checked = Boolean(cfg.autoTag);
  lastSelectedFolder = typeof cfg.defaultFolder === "string" ? cfg.defaultFolder : DEFAULT_CONFIG.defaultFolder;
  checkHealth();
  syncFolders();
  const { videoTask } = await chrome.storage.session.get("videoTask");
  if (videoTask && videoTask.baseUrl === cfg.baseUrl && !videoButton.disabled && !videoInput.value) {
    videoInput.value = videoTask.url;
    await collectManual(videoTask);
  }
}

function setBadge(text, state) {
  const badge = document.getElementById("status-badge");
  badge.textContent = text;
  badge.className = `badge ${state}`;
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
    chrome.storage.local.set({ defaultFolder: "" });
    flashFeedback("原分类已不存在，已切换为不归类");
    return false;
  }
  return true;
}

let folderRequest = 0;
function syncFolders(showFeedback = false) {
  const request = ++folderRequest;
  const select = document.getElementById("defaultFolder");
  select.disabled = true;
  const refreshBtn = document.getElementById("refresh-folders-btn");
  refreshBtn.disabled = true;
  chrome.runtime.sendMessage({ type: "LUMINA_LIST_FOLDERS" }, (resp) => {
    if (request !== folderRequest) return;
    refreshBtn.disabled = false;
    if (chrome.runtime.lastError || !resp?.ok) {
      if (showFeedback) {
        const msg =
          resp?.reason === "missing_token"
            ? "请先填入 API Token 再同步文件夹"
            : resp?.reason === "unauthorized"
              ? "API Token 无效，无法同步文件夹"
              : "未连接到 Lumina 服务，暂无法同步文件夹";
        flashFeedback(msg, true);
      }
      return;
    }
    const folders = resp.folders || [];
    select.disabled = false;
    if (renderFolderOptions(folders) && showFeedback) {
      flashFeedback(`已同步 ${folders.length} 个文件夹`);
    }
  });
}

function checkHealth() {
  chrome.runtime.sendMessage({ type: "LUMINA_HEALTH" }, (resp) => {
    if (chrome.runtime.lastError) {
      setBadge("未连接服务", "offline");
      return;
    }
    if (resp?.ok) {
      const count = resp.data?.total_assets;
      setBadge(typeof count === "number" ? `已连接 · ${count}` : "已连接本机", "online");
    } else if (resp?.reason === "missing_token") {
      setBadge("请填 Token", "warning");
    } else if (resp?.reason === "unauthorized") {
      setBadge("Token 无效", "offline");
    } else {
      setBadge("未连接服务", "offline");
    }
  });
}

function flashFeedback(message, isError = false) {
  const el = document.getElementById("save-feedback");
  el.textContent = message;
  el.classList.toggle("error", isError);
  clearTimeout(flashFeedback._timer);
  flashFeedback._timer = setTimeout(() => {
    el.textContent = "";
    el.classList.remove("error");
  }, 2600);
}

document.getElementById("defaultFolder").addEventListener("change", async (e) => {
  const value = e.target.value;
  lastSelectedFolder = value;
  await chrome.storage.local.set({ defaultFolder: value });
  flashFeedback(value ? `默认归类：${value}` : "已设为不归类");
});

document.getElementById("refresh-folders-btn").addEventListener("click", () => {
  syncFolders(true);
});

document.getElementById("save-btn").addEventListener("click", async () => {
  const rawBaseUrl = document.getElementById("baseUrl").value.trim().replace(/\/$/, "");
  let parsed;
  try {
    parsed = new URL(rawBaseUrl);
    if (!/^https?:$/.test(parsed.protocol)) throw new Error();
  } catch {
    flashFeedback("服务地址必须是 http 或 https 地址", true);
    return;
  }
  const token = document.getElementById("token").value.trim();
  const autoTag = document.getElementById("autoTag").checked;

  await chrome.storage.local.set({
    baseUrl: parsed.toString().replace(/\/$/, ""),
    host: parsed.hostname,
    port: parsed.port ? Number(parsed.port) : (parsed.protocol === "https:" ? 443 : 80),
    token,
    autoTag,
  });
  flashFeedback(token ? "设置已保存" : "已保存（请填入 Token 才能采集）", !token);
  checkHealth();
  syncFolders();
});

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
    return "这不是可直接下载的媒体地址。请粘贴图片、视频直链或完整的 X 帖子地址。";
  }
  if (/blob:/i.test(text)) {
    return "这是浏览器临时 blob 地址，无法直接采集。请粘贴原始图片/视频地址，或使用当前 X 帖子地址解析。";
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

  const network = pageMedia?.ok && pageMedia.found
    ? (pageMedia.urls || [])
    : tab?.id && samePageAddress(inputUrl.href, tab.url || "")
      ? await new Promise(resolve => {
        chrome.runtime.sendMessage({ type: "LUMINA_NETWORK_MEDIA", tabId: tab.id }, response => {
          resolve(chrome.runtime.lastError || !response?.ok ? [] : response.urls || []);
        });
      })
      : [];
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
      type: "LUMINA_VIDEO_STATUS", id: task.id, baseUrl: task.baseUrl,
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
  checkHealth();
  syncFolders();
}

async function collectManual(resume = null) {
  const input = videoInput;
  const button = videoButton;
  const rawUrl = input.value.trim();
  if (!rawUrl) {
    setVideoResult("请先粘贴图片、视频直链或平台分享链接", true);
    input.focus();
    return;
  }

  let videoUrl;
  try {
    videoUrl = new URL(rawUrl);
    if (!/^https?:$/.test(videoUrl.protocol)) throw new Error("仅支持 http 或 https 地址");
  } catch (error) {
    setVideoResult(error.message || "视频地址无效", true);
    input.focus();
    return;
  }

  button.disabled = true;
  input.readOnly = true;
  const isPost = globalThis.__LuminaMedia.parseXStatusAddress(videoUrl);
  setVideoResult(isPost ? "正在读取 X 帖子，请保持弹窗打开…" : "正在解析并保存图片/视频...");
  let failedTask;
  let fallbackReason;
  try {
    const media = globalThis.__LuminaMedia;
    const platform = media.isPlatformVideo(videoUrl);
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    // Bare X posts may have multiple photos and videos. Resolve those first.
    let items = !platform && !resume ? await resolveManualMediaItems(videoUrl, tab) : null;
    const unresolvedPost = isPost && !isPost.type && items?.[0]?.media_url === videoUrl.href;
    if (platform || unresolvedPost || resume) {
      showProgress({ stage: "resolving" });
      let task = resume;
      let reason = "请更新 Lumina App 至 0.2.0 或更高版本";
      if (!task) {
        const start = await chrome.runtime.sendMessage({ type: "LUMINA_VIDEO_START", url: videoUrl.href });
        if (start?.ok) task = start.task;
        else if (start?.reason === "uncertain") return setVideoResult(start.error);
        else if (start?.reason !== "http_404") throw new Error(start?.error || "无法启动视频任务");
      }
      if (task) {
        const result = await followVideo(task);
        if (result.stage === "done") return showSavedVideo(result.data);
        if (result.stage === "paused") {
          return setVideoResult("暂时无法读取进度。已保留任务，重新打开插件或再次点击采集可继续查询。");
        }
        failedTask = task;
        reason = result.error;
        const cfg = await chrome.storage.local.get(DEFAULT_CONFIG);
        if (cfg.baseUrl !== task.baseUrl || cfg.defaultFolder !== task.folder || /2 GiB|入库|写入|空间/.test(reason)) throw new Error(reason);
      }
      videoProgress.hidden = true;
      setVideoResult("正在从原页查找视频，请保持弹窗打开…");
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
    if (!items.length) throw new Error("没有找到可采集的图片或视频");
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
        const response = await chrome.runtime.sendMessage({ type: "LUMINA_INGEST", payload: items[index] })
          .catch(error => ({ ok: false, error: error.message }));
        completed += 1;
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
    if (!unconfirmed && (!failures.length || saved > 0 || duplicate > 0)) {
      input.value = "";
      checkHealth();
      syncFolders();
    }
  } catch (error) {
    setVideoResult(`素材保存失败：${explainManualMediaError(error.message)}`, true);
  } finally {
    if (failedTask) await forgetTask(failedTask).catch(() => {});
    videoProgress.hidden = true;
    input.readOnly = false;
    button.disabled = false;
  }
}

videoButton.addEventListener("click", () => collectManual());

document.getElementById("video-url").addEventListener("keydown", (event) => {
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

document.getElementById("collect-page-btn").addEventListener("click", async () => {
  const btn = document.getElementById("collect-page-btn");
  const resultEl = document.getElementById("collect-result");

  btn.disabled = true;
  resultEl.textContent = "正在扫描页面图片和视频...";

  try {
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    const resp = tab?.id && await scanActiveTabImages(tab.id);
    if (!resp?.ok) {
      resultEl.textContent = "当前页面暂不支持采集，请刷新网页后重试";
      return;
    }
    const items = resp.items || [];
    const isPinterestPage = /(^|\.)pinterest\./i.test(tab?.url || "");
    const network = isPinterestPage ? [] : await new Promise(resolve => {
      chrome.runtime.sendMessage({ type: "LUMINA_NETWORK_MEDIA", tabId: tab?.id }, response => {
        resolve(chrome.runtime.lastError || !response?.ok ? [] : response.urls || []);
      });
    });
    const page = {
      source_url: tab?.url || "",
      page_url: tab?.url || "",
      page_title: tab?.title || "",
    };
    const seen = new Set(items.map(item => item.media_url));
    for (const url of network) {
      if (!url || seen.has(url)) continue;
      seen.add(url);
      items.push({ media_url: url, candidate_urls: [url], ...page });
    }
    if (!items.length) {
      resultEl.textContent = "未检测到可采集的高清素材（会自动升级为原图）";
      return;
    }

    let okCount = 0;
    let skippedCount = 0;
    let failedCount = 0;
    let doneCount = 0;
    const errorCounts = new Map();
    let cursor = 0;

    async function worker() {
      while (cursor < items.length) {
        const item = items[cursor];
        cursor += 1;
        const res = await chrome.runtime.sendMessage({ type: "LUMINA_INGEST", payload: item })
          .catch(error => ({ ok: false, error: error.message }));
        doneCount += 1;
        if (res?.ok) {
          if (res.data?.status === "duplicate") skippedCount += 1;
          else okCount += 1;
        } else {
          failedCount += 1;
          const reason = res?.error || "未知错误";
          errorCounts.set(reason, (errorCounts.get(reason) || 0) + 1);
        }
        resultEl.textContent = `正在导入 ${doneCount} / ${items.length}（新增 ${okCount}，重复 ${skippedCount}，失败 ${failedCount}）...`;
      }
    }

    await Promise.all(
      Array.from({ length: Math.min(CONCURRENCY, items.length) }, () => worker())
    );

    if (okCount + skippedCount === items.length) {
      resultEl.textContent = skippedCount
        ? `采集完成：新增 ${okCount} 个素材，跳过重复 ${skippedCount} 个`
        : `采集完成：成功导入 ${okCount} / ${items.length} 个素材`;
    } else {
      const [reason, count] = [...errorCounts.entries()][0] || ["未知错误", failedCount];
      const suffix = failedCount > count ? `，另有 ${failedCount - count} 个其他错误` : "";
      resultEl.textContent = `完成：新增 ${okCount}，重复 ${skippedCount}，失败 ${failedCount}（${reason}${count > 1 ? ` ×${count}` : ""}${suffix}）`;
    }
    checkHealth();
    syncFolders();
  } catch (error) {
    resultEl.textContent = "采集失败：" + error.message;
  } finally {
    btn.disabled = false;
  }
});

init();
