// Runs in the page's main world. Only return media fields from the requested
// post. X's player commonly exposes a blob URL and a JPEG poster in the DOM.
function readPostMedia(id) {
  const embed = location.hostname === "platform.twitter.com"
    && location.pathname === "/embed/Tweet.html" && new URL(location.href).searchParams.get("id") === id;
  if (!embed && !/(^|\.)(x|twitter)\.com$/i.test(location.hostname)) return [];
  const links = document.querySelectorAll(`a[href*="/status/${id}"]`);
  const posts = new Set();
  const linked = [];
  for (const link of links) {
    const url = new URL(link.href, location.href);
    if (!/(^|\.)(x|twitter)\.com$/i.test(url.hostname)) continue;
    const match = url.pathname.match(/\/status\/(\d+)(?:\/(photo|video)\/([1-4]))?\/?$/i);
    if (match?.[1] !== id) continue;
    const post = link.closest("article");
    if (post) posts.add(post);
    posts.add(link);
    if (!match[2]) continue;
    const type = match[2].toLowerCase();
    const el = link.querySelector(type === "photo" ? 'img[src*="/media/"]' : "video");
    const urlString = el?.currentSrc || el?.src;
    if (urlString) linked.push({ type, index: Number(match[3]), urls: [urlString] });
  }
  // Read the rendered post's media metadata, never page-wide resources,
  // quoted tweets, replies, storage or authentication state.
  for (const post of posts) {
    const key = Object.keys(post).find(k => k.startsWith("__reactFiber$"));
    let node = post[key];
    for (let depth = 0; node && depth < 48; ++depth, node = node.return) {
      const props = node.memoizedProps;
      const tweet = props?.tweet?.result || props?.tweet || props?.tweetResult?.result;
      if (!tweet || (tweet.id_str || tweet.rest_id || tweet.legacy?.id_str || tweet.id) !== id) continue;
      const data = tweet.legacy || tweet;
      const entries = data.mediaDetails || data.extended_entities?.media || data.entities?.media;
      if (!Array.isArray(entries) || !entries.length) continue;
      const media = entries.slice(0, 4).map((item, i) => {
        if (item.type === "photo") {
          return { type: "photo", index: i + 1, urls: [item.media_url_https] };
        }
        const urls = (item.video_info?.variants || []).slice()
          .sort((a, b) => (b.bitrate || 0) - (a.bitrate || 0))
          .map(v => v.url);
        return { type: "video", index: i + 1, urls };
      });
      if (media.some(entry => entry.urls.some(Boolean))) return media;
    }
  }
  return linked;
}

export function selectPostMedia(entries, target) {
  const items = [];
  for (const entry of entries || []) {
    if (target.type && (entry.type !== target.type || entry.index !== target.index)) continue;
    const photo = entry.type === "photo";
    for (const raw of entry.urls || []) {
      let url;
      try { url = new URL(raw); } catch { continue; }
      if (url.protocol !== "https:" || url.port || url.username || url.password) continue;
      if (photo ? url.hostname !== "pbs.twimg.com" || !url.pathname.startsWith("/media/")
        : url.hostname !== "video.twimg.com" || !/\.mp4$/i.test(url.pathname)) continue;
      const candidates = photo ? globalThis.__LuminaMedia.getHighResCandidates(url.href) : [url.href];
      items.push({ media_url: candidates[0], candidate_urls: candidates });
      break;
    }
  }
  return items;
}

async function scanPost(tabId, target) {
  const [frame] = await chrome.scripting.executeScript({
    target: { tabId }, world: "MAIN", func: readPostMedia, args: [target.id],
  });
  return selectPostMedia(frame?.result, target);
}

async function scanTemporaryPost(target, url, timeout, original) {
  const belongs = address => address === url || (original
    && globalThis.__LuminaMedia.parseXStatusAddress(address)?.id === target.id);
  const tab = await chrome.tabs.create({ url, active: false });
  try {
    const until = Date.now() + timeout;
    while (Date.now() < until) {
      await new Promise(resolve => setTimeout(resolve, 400));
      const current = await chrome.tabs.get(tab.id);
      if (!belongs(current.pendingUrl || current.url) || current.active) break;
      if (current.pendingUrl) continue;
      const items = await scanPost(tab.id, target).catch(() => []);
      if (items.length) return items;
    }
    return [];
  } finally {
    const current = await chrome.tabs.get(tab.id).catch(() => null);
    if (current && !current.active && belongs(current.pendingUrl || current.url)) {
      await chrome.tabs.remove(tab.id).catch(() => {});
    }
  }
}

export async function findXMedia(target, tabs, retryOriginal = false) {
  for (const tab of tabs) {
    const items = await scanPost(tab.id, target).catch(() => []);
    if (items.length) return { items, page_title: tab.title };
  }
  // A blocked public embed need not prevent the browser displaying the source
  // post. Only load the exact ID, and never read or export browser credentials.
  const url = "https://platform.twitter.com/embed/Tweet.html?id=" + target.id + "&lang=en&dnt=true";
  let items = await scanTemporaryPost(target, url, retryOriginal ? 10_000 : 25_000, false).catch(() => []);
  if (!items.length && retryOriginal) {
    items = await scanTemporaryPost(target, "https://x.com/i/status/" + target.id, 18_000, true).catch(() => []);
  }
  return { items };
}
