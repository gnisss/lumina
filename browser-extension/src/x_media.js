import "./post_media.js";

export const selectPostMedia = globalThis.__LuminaMedia.selectPostMedia;

async function scanPost(tabId, target) {
  const [frame] = await chrome.scripting.executeScript({
    target: { tabId }, world: "MAIN", func: globalThis.__LuminaReadX, args: [target.id],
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
