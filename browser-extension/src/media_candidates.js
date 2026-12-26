// Single source of truth for resolving the highest-resolution media URLs
// across Pinterest, X (Twitter), Behance, ArtStation, Dribbble, Unsplash,
// Pixiv, Huaban, Xiaohongshu, Weibo, Next.js image proxies, and generic CDNs.
// Loaded both as an ES module side-effect in the MV3 service worker and as a
// content script before `site_adapters.js`.

(() => {
  if (globalThis.__LuminaMedia) return;

  const IMAGE_EXT_RE = /\.(jpe?g|png|webp|avif|gif|bmp|tiff?|svg)(?:$|[?#])/i;
  const VIDEO_EXT_RE = /\.(mp4|m4v|mov|webm|mkv|avi|m3u8|mpd|ts)(?:$|[?#])/i;
  const MEDIA_EXT_RE = /\.(jpe?g|png|webp|avif|gif|bmp|tiff?|svg|mp4|m4v|mov|webm|mkv|avi|m3u8|mpd|ts)(?:$|[?#])/i;
  const THUMBNAIL_TOKEN_RE = /(?:^|[\/_?&=.-])(?:thumb(?:nail)?|small|tiny|micro|mini|preview|teaser|avatar|icon|pico|compact|lowres|low|medium|sq\d+|mw\d+|fw\d+|\d{2,4}x\d{2,4})(?:$|[\/_?&=.-])/i;
  const ORIGINAL_TOKEN_RE = /(?:^|[\/_?&=.-])(?:originals?|orig|full(?:size)?|source|max[_-]?\d{3,5}|4k|4096)(?:$|[\/_?&=.-])/i;

  function isHost(hostname, domain) {
    return hostname === domain || hostname.endsWith(`.${domain}`);
  }

  function isPinterestHost(hostname) {
    return /(^|\.)pinterest\.[a-z]{2,}(?:\.[a-z]{2,})?$/.test(hostname);
  }

  function isXHost(hostname) {
    return isHost(hostname, "x.com") || isHost(hostname, "twitter.com");
  }

  function parseXStatusAddress(raw) {
    const url = parseHttpUrl(raw);
    if (!url || !isXHost(url.hostname)) return null;
    const match = url.pathname.match(/\/status\/(\d+)(?:\/(photo|video)\/([1-4]))?\/?$/i);
    return match ? { id: match[1], type: match[2]?.toLowerCase(), index: Number(match[3] || 0) } : null;
  }

  // A share sentence can include a short URL, attribution text and a second
  // link to the app store. Only pass the selected HTTP URL to a resolver.
  function shareAddress(text) {
    let first;
    for (const match of String(text || "").slice(0, 32768).matchAll(/https?:\/\/[^\s<>"`“”‘’《》【】。，、！？；（）\u200b]+/gi)) {
      const raw = match[0].replace(/[.,!;:'\]}]+$/g, "").replace(/\)+$/, suffix =>
        match[0].includes("(") ? suffix : "");
      const clipped = raw.replace(/(?:复制此链接|复制链接|打开抖音|复制后打开|点击链接|打开快手|打开小红书).*$/, "");
      const url = parseHttpUrl(clipped);
      if (!url || url.username || url.password || raw.length > 8192) continue;
      if (shareTarget(url)) return url;
      first ||= url;
    }
    return first || null;
  }

  // The same routing table runs in the popup, worker and native app.
  // "post" can contain multiple files. "video" goes to the track merger first.
  function shareTarget(raw) {
    const u = parseHttpUrl(raw);
    if (!u || u.username || u.password || u.port || u.href.length > 4096) return null;
    const host = u.hostname.replace(/^www\./, "");
    const path = u.pathname.replace(/\/+$/, "");
    const param = name => u.searchParams.get(name);
    function target(site, id, mode, hosts, canVideo = true) {
      if (!id || !/^[\w:-]+$/.test(id)) return null;
      const url = new URL(u);
      url.protocol = "https:";
      url.hash = "";
      const source = new URL(url);
      source.search = "";
      for (const k of ["v", "p", "mid", "fid", "story_fbid", "fbid", "modal_id", "photoId"]) {
        if (param(k) && /^[\w:-]+$/.test(param(k))) source.searchParams.set(k, param(k));
      }
      return { site, id, mode, hosts, canVideo, url: url.href, source: source.href };
    }
    const short = path.match(/^\/(?:a\/|o\/|s\/|t\/)?([\w-]+)$/)?.[1];
    if (["x.com", "mobile.x.com", "twitter.com", "mobile.twitter.com"].includes(host)) {
      const x = parseXStatusAddress(u);
      if (x) return { ...target("X", x.id, x.type === "video" ? "video" : "post",
        ["x.com", "twitter.com"], x.type !== "photo"), type: x.type || "", index: x.index };
    }
    if (["douyin.com", "v.douyin.com", "iesdouyin.com", "m.douyin.com"].includes(host)) {
      const hosts = ["douyin.com", "iesdouyin.com"];
      if (host === "v.douyin.com") return target("Douyin", short, "short", hosts);
      const m = path.match(/^\/(?:share\/)?(video|note|slides)\/(\d+)$/);
      if (m) return target("Douyin", m[2], m[1] === "video" ? "video" : "post", hosts, m[1] === "video");
      if (/^\d+$/.test(param("modal_id"))) return target("Douyin", param("modal_id"), "post", hosts);
    }
    if (["xiaohongshu.com", "m.xiaohongshu.com", "xhslink.com"].includes(host)) {
      const hosts = ["xiaohongshu.com", "xhslink.com"];
      if (host === "xhslink.com") return target("Xiaohongshu", short, "short", hosts);
      const m = path.match(/^\/(?:explore|discovery\/item|user\/profile\/[\w-]+)\/([a-f\d]{16,32})$/i);
      if (m) return target("Xiaohongshu", m[1], "post", hosts);
    }
    if (["kuaishou.com", "v.kuaishou.com", "m.kuaishou.com", "v.m.kuaishou.com", "v.kuaishou.cn", "gifshow.com", "v.m.gifshow.com", "v.m.chenzhongtech.com"].includes(host)) {
      const hosts = ["kuaishou.com", "kuaishou.cn", "gifshow.com", "v.m.chenzhongtech.com"];
      const m = path.match(/^\/(?:short-video|fw\/photo|photo|f|s)\/([\w-]+)$/);
      if (m) return target("Kuaishou", m[1], "post", hosts, false);
      if (path === "/fw/photo" && param("photoId")) return target("Kuaishou", param("photoId"), "post", hosts, false);
      if (host.startsWith("v.")) return target("Kuaishou", short, "short", hosts, false);
    }
    if (["weibo.com", "weibo.cn", "m.weibo.cn", "video.weibo.com", "h5.video.weibo.com", "t.cn"].includes(host)) {
      const hosts = ["weibo.com", "weibo.cn", "t.cn"];
      if (host === "t.cn") return target("Weibo", short, "short", hosts);
      const m = path.match(/^\/(?:\d+|detail|status)\/([a-zA-Z\d]+)$/);
      if (m) return target("Weibo", m[1], "post", hosts);
      const fid = path.match(/^\/(?:tv\/show|show)\/([\d:]+)$/)?.[1] || (path === "/show" && param("fid"));
      if (fid) return target("Weibo", fid, "video", hosts);
    }
    if (["reddit.com", "old.reddit.com", "new.reddit.com", "m.reddit.com", "redd.it"].includes(host)) {
      const hosts = ["reddit.com", "redd.it"];
      const m = path.match(/^\/(?:r\/[\w-]+\/|user\/[\w-]+\/)?(comments|gallery|s)\/([a-z\d]+)(?:\/.*)?$/i);
      if (host === "redd.it") return target("Reddit", short, "short", hosts);
      if (m) return target("Reddit", m[2], m[1] === "s" ? "short" : "post", hosts, m[1] !== "gallery");
    }
    if (["tiktok.com", "m.tiktok.com", "vm.tiktok.com", "vt.tiktok.com"].includes(host)) {
      const hosts = ["tiktok.com"];
      const m = path.match(/^\/@[^/]+\/(video|photo)\/(\d+)$/);
      if (m) return target("TikTok", m[2], m[1] === "video" ? "video" : "post", hosts, m[1] === "video");
      if (/^v[mt]\./.test(host) || path.startsWith("/t/")) return target("TikTok", short, "short", hosts);
    }
    if (["instagram.com", "m.instagram.com"].includes(host)) {
      const m = path.match(/^\/(?:[\w.]+\/)?(p|reels?|tv)\/([\w-]+)$/);
      if (m && !path.startsWith("/share/")) return target("Instagram", m[2], m[1] === "p" ? "post" : "video", ["instagram.com"]);
      const code = path.match(/^\/share\/(?:p\/|reel\/)?([\w-]+)$/)?.[1];
      if (code) return target("Instagram", code, "short", ["instagram.com"]);
    }
    if (["facebook.com", "m.facebook.com", "web.facebook.com", "fb.watch"].includes(host)) {
      const hosts = ["facebook.com", "fb.watch"];
      if (host === "fb.watch") return target("Facebook", short, "video", hosts);
      const share = path.match(/^\/share\/(?:([prv])\/)?([\w-]+)$/);
      if (share) return target("Facebook", share[2], "short", hosts);
      const id = path.match(/^\/(?:reel|[^/]+\/videos(?:\/[^/]+)?)\/(\d+)$/)?.[1]
        || (["/watch", "/video.php"].includes(path) && param("v"));
      if (id) return target("Facebook", id, "video", hosts);
      const post = path.match(/^\/(?:[^/]+|groups\/[^/]+)\/(?:posts|permalink)\/([\w-]+)$/)?.[1]
        || param("story_fbid") || param("fbid");
      if (post) return target("Facebook", post, "post", hosts, false);
    }
    if (["youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be"].includes(host)) {
      const id = host === "youtu.be" ? short : path === "/watch" ? param("v")
        : path.match(/^\/(?:shorts|embed|live)\/([\w-]+)$/)?.[1];
      return target("YouTube", id, "video", ["youtube.com", "youtu.be"]);
    }
    if (["bilibili.com", "m.bilibili.com", "b23.tv"].includes(host)) {
      const id = host === "b23.tv" ? short : path.match(/^\/(?:[^/]+\/)?video\/([\w-]+)$/)?.[1];
      return target("Bilibili", id, "video", ["bilibili.com", "b23.tv"]);
    }
    return null;
  }

  function isPlatformVideo(raw) {
    const t = shareTarget(raw);
    return !!t && (t.mode === "video" || (t.mode === "short" && ["TikTok", "Facebook"].includes(t.site)));
  }

  function selectPostMedia(entries, target) {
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
        const candidates = photo ? getHighResCandidates(url.href) : [url.href];
        items.push({ media_url: candidates[0], candidate_urls: candidates });
        break;
      }
    }
    return items;
  }

  // Page scripts run outside the extension trust boundary. Accept only media
  // on this platform's delivery domains, then rank variants within a slide.
  const postHosts = {
    Douyin: ["douyinvod.com", "douyinpic.com", "byteimg.com", "bytecdn.cn", "amemv.com", "aweme.snssdk.com", "douyin.com", "bytegoofy.com", "douyincdn.com", "douyinstatic.com", "zjcdn.com"],
    Xiaohongshu: ["xhscdn.com", "xhscdn.net", "xiaohongshu.com"],
    Kuaishou: ["kuaishou.com", "ksyuncdn.com", "kwai.net", "kwai.com", "kwaicdn.com", "ks-cdn.com", "ks-cdn.cn", "ksord.com", "gifshow.com", "kuaishouzt.com", "ksapisrv.com", "yximgs.com", "yxixy.com", "kwaixiaodian.com"],
    Weibo: ["sinaimg.cn", "weibocdn.com", "weibo.com", "weibo.cn", "sina.com.cn"],
    Reddit: ["redd.it", "redditmedia.com"],
    TikTok: ["tiktokcdn.com", "tiktokv.com", "tiktok.com", "tiktokcdn-us.com", "tiktokcdn-eu.com", "ibytedtos.com", "byteoversea.com", "muscdn.com"],
    Instagram: ["cdninstagram.com", "fbcdn.net"],
    Facebook: ["fbcdn.net", "facebook.com"],
    YouTube: ["googlevideo.com"],
    Bilibili: ["bilivideo.com", "bilivideo.cn", "bilibili.com"],
  };

  function postItems(target, entries) {
    if (target.site === "X") return selectPostMedia(entries, target).map(item => ({
      ...item, type: isLikelyDirectVideoUrl(item.media_url) ? "video" : "image",
    }));
    const result = [], seen = new Set();
    for (const entry of Array.isArray(entries) ? entries.slice(0, 100) : []) {
      if (!["image", "video"].includes(entry?.type) || !Array.isArray(entry.urls)) continue;
      const photo = entry.type === "image";
      if (photo && target.mode === "video") continue;
      const candidates = new Set();
      for (const raw of entry.urls.slice(0, 10)) {
        if (typeof raw !== "string" || raw.length > 8192) continue;
        const u = parseHttpUrl(raw);
        if (!u || u.port || u.username || u.password || !postHosts[target.site]?.some(h => isHost(u.hostname, h))) continue;
        if (shareTarget(u) || /(?:avatar|userpic|profile_pic|profile_images|emoji|favicon)/i.test(u.pathname)) continue;
        if (photo ? VIDEO_EXT_RE.test(u.pathname) : IMAGE_EXT_RE.test(u.pathname)) continue;
        if (!photo && (/\.(?:m4s|ts|mpd)$/i.test(u.pathname) || /[?&](?:bytestart|byteend|range)=/i.test(u.search))) continue;
        u.protocol = "https:";
        if (photo && u.hostname === "preview.redd.it" && /\.\w+$/.test(u.pathname)) candidates.add("https://i.redd.it" + u.pathname);
        if (photo) {
          for (const variant of getHighResCandidates(u.href)) {
            const other = parseHttpUrl(variant);
            if (other?.origin === u.origin) candidates.add(variant);
          }
        } else candidates.add(u.href);
      }
      const links = [...candidates].slice(0, 10);
      if (!links.length || links.some(url => seen.has(url))) continue;
      links.forEach(url => seen.add(url));
      result.push({ media_url: links[0], candidate_urls: links, type: entry.type });
    }
    return result;
  }

  const sites = {
    "behance.net": "Behance", "dribbble.com": "Dribbble", "artstation.com": "ArtStation",
    "unsplash.com": "Unsplash", "huaban.com": "Huaban", "xiaohongshu.com": "Xiaohongshu",
    "weibo.com": "Weibo", "weibo.cn": "Weibo", "pixiv.net": "Pixiv",
  };

  function siteTag(host) {
    if (isPinterestHost(host)) return "Pinterest";
    if (isXHost(host)) return "X";
    return sites[host.split(".").slice(-2).join(".")] || host.replace(/^www\./, "");
  }

  function parseHttpUrl(rawUrl, baseUrl) {
    if (!rawUrl) return null;
    if (rawUrl instanceof URL) return /^(https?):$/.test(rawUrl.protocol) ? rawUrl : null;
    try {
      if (typeof rawUrl !== "string" && typeof rawUrl.href === "string") rawUrl = rawUrl.href;
      if (typeof rawUrl !== "string") return null;
      const u = baseUrl && !/^https?:\/\//i.test(rawUrl) ? new URL(rawUrl, baseUrl) : new URL(rawUrl);
      if (u.protocol !== "http:" && u.protocol !== "https:") return null;
      return u;
    } catch {
      return null;
    }
  }

  function isHttpUrl(rawUrl, baseUrl) {
    return parseHttpUrl(rawUrl, baseUrl) !== null;
  }

  function isLikelyDirectImageUrl(rawUrl, baseUrl) {
    const u = parseHttpUrl(rawUrl, baseUrl);
    if (!u) return false;
    if (IMAGE_EXT_RE.test(u.pathname)) return true;
    const fmt = u.searchParams.get("format");
    if (fmt && /^(jpe?g|png|webp|avif|gif)$/i.test(fmt)) return true;
    // Several image CDNs intentionally omit a file extension. Keep these
    // extensionless URLs because the browser already obtained them as media.
    if (isKnownMediaHost(u.hostname) && !isLikelyPageUrl(u)) return true;
    return false;
  }

  function isLikelyDirectMediaUrl(rawUrl, baseUrl) {
    const u = parseHttpUrl(rawUrl, baseUrl);
    if (!u) return false;
    if (MEDIA_EXT_RE.test(u.pathname)) return true;
    const format = u.searchParams.get("format") || u.searchParams.get("fm") || u.searchParams.get("mime");
    if (format && /^(jpe?g|png|webp|avif|gif|bmp|tiff?|svg|mp4|m4v|mov|webm|mkv|avi|m3u8|mpd)$/i.test(format)) return true;
    return isLikelyDirectImageUrl(u, baseUrl);
  }

  function isLikelyDirectVideoUrl(rawUrl, baseUrl) {
    const u = parseHttpUrl(rawUrl, baseUrl);
    if (!u) return false;
    if (VIDEO_EXT_RE.test(u.pathname)) return true;
    const format = u.searchParams.get("format") || u.searchParams.get("fm") || u.searchParams.get("mime");
    return Boolean(format && /(?:^|\/)(mp4|m4v|mov|webm|mkv|avi|m3u8|mpd|ts)$/i.test(format));
  }

  function decodedPath(url) {
    try { return decodeURIComponent(url.pathname); } catch { return url.pathname; }
  }

  function isLikelyThumbnailUrl(rawUrl, baseUrl) {
    const u = parseHttpUrl(rawUrl, baseUrl);
    if (!u) return false;
    const value = `${decodedPath(u)}${u.search}`.toLowerCase();
    if (THUMBNAIL_TOKEN_RE.test(value)) return true;
    for (const key of ["w", "width", "h", "height", "size", "max-w", "max-h"]) {
      const number = Number(u.searchParams.get(key));
      if (Number.isFinite(number) && number > 0 && number <= 800) return true;
    }
    const name = (u.searchParams.get("name") || "").toLowerCase();
    return ["thumb", "small", "medium", "mini", "preview"].includes(name);
  }

  // Used only to rank already discovered URLs. It never rejects a URL because
  // a site may expose its original without a recognizable size marker.
  function mediaCandidateQualityScore(rawUrl, baseUrl) {
    const u = parseHttpUrl(rawUrl, baseUrl);
    if (!u) return 0;
    const value = `${decodedPath(u)}${u.search}`;
    let score = 0;
    if (ORIGINAL_TOKEN_RE.test(value)) score += 360;
    if (isLikelyThumbnailUrl(u)) score -= 520;
    const sizes = [
      ...value.matchAll(/(?:^|[^0-9])(\d{2,5})x(\d{2,5})(?:[^0-9]|$)/g),
    ].map(match => Math.max(Number(match[1]), Number(match[2]))).filter(Number.isFinite);
    const querySizes = ["w", "width", "max-w", "max_width"].map(key => Number(u.searchParams.get(key))).filter(Number.isFinite);
    const largest = Math.max(0, ...sizes, ...querySizes);
    if (largest >= 3000) score += 260;
    else if (largest >= 1800) score += 150;
    else if (largest >= 1200) score += 80;
    else if (largest >= 800) score += 25;
    return score;
  }

  function isKnownMediaHost(hostname) {
    const host = String(hostname || "").toLowerCase();
    return isHost(host, "pinimg.com")
      || isHost(host, "twimg.com")
      || isHost(host, "behance.net")
      || isHost(host, "artstation.com")
      || isHost(host, "dribbble.com")
      || host === "images.unsplash.com"
      || isHost(host, "huabanimg.com")
      || isHost(host, "xhscdn.com")
      || isHost(host, "sinaimg.cn")
      || isHost(host, "pximg.net")
      || isHost(host, "shopify.com")
      || /(^|\.)googleusercontent\.com$/.test(host)
      || /(^|\.)cloudinary\.com$/.test(host)
      || /(^|\.)imgix\.net$/.test(host);
  }

  function isLikelyPageUrl(rawUrl, baseUrl) {
    const u = rawUrl instanceof URL ? rawUrl : parseHttpUrl(rawUrl, baseUrl);
    if (!u) return false;
    if (MEDIA_EXT_RE.test(u.pathname)) return false;
    const format = u.searchParams.get("format") || u.searchParams.get("fm") || u.searchParams.get("filetype") || u.searchParams.get("mime");
    if (format && /^(jpe?g|png|webp|avif|gif|bmp|tiff?|svg|mp4|m4v|mov|webm|mkv|avi|m3u8|mpd|ts)$/i.test(format)) return false;
    if (isKnownMediaHost(u.hostname)) return false;
    if (/(?:\/play\/|\/video\/|\/tos-)/.test(u.pathname)
        && Object.values(postHosts).some(domains => domains.some(d => isHost(u.hostname, d))) && !shareTarget(u)) return false;
    const path = decodedPath(u).toLowerCase();
    return /\/(?:pin|post|status|article|articles|search|explore|profile|profiles|user|users|question|questions|video|videos|watch|reel|reels|shorts|thread|threads)(?:\/|$)/.test(path)
      || path === "/"
      || path.endsWith("/");
  }

  function cleanCandidateUrls(list, pageUrl = "") {
    const page = parseHttpUrl(pageUrl);
    const direct = [];
    const generic = [];
    const seen = new Set();
    for (const raw of Array.isArray(list) ? list : []) {
      const parsed = parseHttpUrl(raw, pageUrl);
      if (!parsed) continue;
      const value = parsed.toString();
      if (seen.has(value)) continue;
      seen.add(value);
      if (
        page
        && parsed.origin === page.origin
        && parsed.pathname === page.pathname
        && parsed.search === page.search
        && !isLikelyDirectMediaUrl(parsed)
      ) continue;
      if (isLikelyPageUrl(parsed)) continue;
      (isLikelyDirectMediaUrl(parsed) ? direct : generic).push(value);
    }
    return direct.concat(generic);
  }

  /**
   * Unwraps proxy URLs such as Next.js `/_next/image?url=...&w=640&q=75` so we
   * fetch the original upstream file rather than a resized proxy copy.
   */
  function unwrapImageProxy(parsed) {
    if (parsed.pathname.endsWith("/_next/image") || parsed.pathname.includes("/_vercel/image")) {
      return parseHttpUrl(parsed.searchParams.get("url"), parsed.origin) || parsed;
    }
    return parsed;
  }

  function pushUnique(list, seen, rawUrl) {
    if (!rawUrl || seen.has(rawUrl)) return;
    seen.add(rawUrl);
    list.push(rawUrl);
  }

  /**
   * Returns an ordered list of candidate URLs from HIGHEST resolution to lowest
   * (with the original URL appended last as a guaranteed fallback).
   */
  function getHighResCandidates(rawUrl, baseUrl) {
    const initial = parseHttpUrl(rawUrl, baseUrl);
    if (!initial) return [];

    const candidates = [];
    const seen = new Set();
    const parsed = unwrapImageProxy(initial);
    if (parsed.toString() !== initial.toString()) {
      // Also allow upgraded forms of the unwrapped original first.
      for (const c of getHighResCandidates(parsed.toString())) {
        pushUnique(candidates, seen, c);
      }
      pushUnique(candidates, seen, initial.toString());
      return candidates;
    }

    const host = parsed.hostname.toLowerCase();
    function stripParams(keys) {
      const orig = new URL(parsed);
      for (const key of keys) orig.searchParams.delete(key);
      pushUnique(candidates, seen, orig.href);
    }

    // 1. Pinterest (i.pinimg.com): upgrade any sized segment (e.g. /236x/, /564x/, /736x/, /236x354/)
    //    to /originals/ and probe .png/.jpg/.webp because originals often differ in format.
    if (isHost(host, "pinimg.com")) {
      const origPath = parsed.pathname.replace(/^\/\d+x(?:\d+)?\//, "/originals/");
      if (origPath !== parsed.pathname || origPath.startsWith("/originals/")) {
        const original = parsed.origin + origPath;
        pushUnique(candidates, seen, original + parsed.hash);
        const ext = origPath.match(/\.[a-zA-Z0-9]+$/)?.[0];
        if (ext) {
          const stem = original.slice(0, -ext.length);
          for (const alt of [".png", ".jpg", ".webp"]) {
            if (alt !== ext.toLowerCase()) pushUnique(candidates, seen, stem + alt + parsed.hash);
          }
        }
      }
    }

    // 2. X / Twitter (pbs.twimg.com): force `name=orig` (supports both query and legacy `:large` syntax)
    //    and strip avatar size suffixes on profile_images.
    else if (isHost(host, "twimg.com")) {
      if (parsed.pathname.includes("/media/")) {
        const orig = new URL(parsed.toString());
        // Handle legacy `/media/AbCd.jpg:small` / `:large` suffix.
        orig.pathname = orig.pathname.replace(/:(thumb|small|medium|large|orig|4096x4096|900x900|360x360|240x240|120x120)$/i, "");
        orig.searchParams.set("name", "orig");
        if (!orig.searchParams.has("format")) {
          const extMatch = orig.pathname.match(/\.([a-zA-Z0-9]+)$/);
          if (extMatch) {
            orig.searchParams.set("format", extMatch[1].toLowerCase());
          }
        }
        pushUnique(candidates, seen, orig.toString());
      } else if (parsed.pathname.includes("/profile_images/")) {
        const orig = new URL(parsed.toString());
        orig.pathname = orig.pathname.replace(/_(normal|bigger|mini|x96|\d+x\d+)(?=\.[a-zA-Z0-9]+$)/i, "");
        pushUnique(candidates, seen, orig.toString());
      }
    }

    // 3. Behance: `/project_modules/<size>/...` -> `/source/` -> `/max_3840/` -> `/fs/`.
    else if (isHost(host, "behance.net")) {
      const m = parsed.pathname.match(/^(\/project_modules\/)[^/]+(\/.+)$/);
      if (m) {
        for (const tier of ["source", "max_3840", "fs"]) {
          const alt = new URL(parsed.toString());
          alt.pathname = `${m[1]}${tier}${m[2]}`;
          pushUnique(candidates, seen, alt.toString());
        }
      }
    }

    // 4. ArtStation: upgrade `/small/`, `/medium/`, `/large/`, `/smaller_square/` -> `/4k/` -> `/large/`.
    else if (isHost(host, "artstation.com")) {
      const m = parsed.pathname.match(/^(.*\/)(small|medium|large|smaller_square|micro_square)(\/.+)$/i);
      if (m) {
        for (const tier of ["4k", "large"]) {
          const alt = new URL(parsed.toString());
          alt.pathname = `${m[1]}${tier}${m[3]}`;
          pushUnique(candidates, seen, alt.toString());
        }
      }
    }

    // 5. Dribbble: remove CDN resize / format compression query parameters.
    else if (isHost(host, "dribbble.com")) {
      stripParams(["resize", "vertical", "format", "compress"]);
    } else if (host === "images.unsplash.com") {
      stripParams(["w", "h", "max-w", "max-h", "q", "dpr", "auto", "fm", "fit"]);
    }

    // 7. Huaban (花瓣网): strip `_fw240webp`, `_fw658`, `_sq236`, etc. suffix.
    else if (isHost(host, "huaban.com") || isHost(host, "huabanimg.com")) {
      const orig = new URL(parsed.toString());
      orig.pathname = orig.pathname.replace(/_(?:fw|sq)\d+(?:webp)?$/i, "");
      orig.search = "";
      pushUnique(candidates, seen, orig.toString());
    }

    // 8. Xiaohongshu (小红书): strip `!nd_dft_...` image-processing style & `imageView2` query.
    else if (isHost(host, "xhscdn.com") || isHost(host, "xiaohongshu.com")) {
      const orig = new URL(parsed.toString());
      orig.pathname = orig.pathname.replace(/![^/]+$/, "");
      orig.searchParams.delete("imageView2");
      orig.searchParams.delete("imageMogr2");
      pushUnique(candidates, seen, orig.toString());
    }

    // 9. Weibo (微博): upgrade thumbnail buckets to `/large/` (and `/oslarge/`).
    else if (isHost(host, "sinaimg.cn")) {
      const tierRe = /^\/(thumb\d+|sq\d+|bmiddle|mw\d+|orj\d+|wap\d+)\//i;
      if (tierRe.test(parsed.pathname)) {
        for (const tier of ["oslarge", "large"]) {
          const alt = new URL(parsed.toString());
          alt.pathname = parsed.pathname.replace(tierRe, `/${tier}/`);
          pushUnique(candidates, seen, alt.toString());
        }
      }
    }

    // 10. Pixiv (i.pximg.net): `/c/.../img-master/..._master1200.jpg` -> `/img-original/...`.
    else if (isHost(host, "pximg.net")) {
      const m = parsed.pathname.match(/^(?:\/c\/[^/]+)?\/img-master(\/.+?)_(?:master|square|custom)1200\.[a-zA-Z0-9]+$/i);
      if (m) {
        for (const ext of ["png", "jpg", "webp"]) {
          const alt = new URL(parsed.toString());
          alt.pathname = `/img-original${m[1]}.${ext}`;
          pushUnique(candidates, seen, alt.toString());
        }
      }
    }

    // 11. Shopify CDN: strip `_400x`, `_1024x1024`, `_small` before extension & remove `width` query.
    else if (isHost(host, "shopify.com")) {
      const orig = new URL(parsed.toString());
      orig.pathname = orig.pathname.replace(/_(?:pico|icon|thumb|small|compact|medium|large|grande|\d*x\d*)(?=\.[a-zA-Z0-9]+$)/i, "");
      orig.searchParams.delete("width");
      orig.searchParams.delete("height");
      pushUnique(candidates, seen, orig.toString());
    }

    // 12. Generic heuristic: WordPress-style `photo-800x600.jpg` -> `photo.jpg` (original remains fallback).
    const wpStripped = parsed.pathname.replace(/-\d{2,5}x\d{2,5}(?=\.(jpe?g|png|webp|avif|gif)$)/i, "");
    if (wpStripped !== parsed.pathname) {
      const alt = new URL(parsed.toString());
      alt.pathname = wpStripped;
      pushUnique(candidates, seen, alt.toString());
    }

    // Always keep the original URL as the final fallback.
    pushUnique(candidates, seen, parsed.toString());
    return candidates;
  }

  function upgradeMediaUrl(rawUrl, baseUrl) {
    return getHighResCandidates(rawUrl, baseUrl)[0] || "";
  }

  function mergeCandidateLists(...lists) {
    const out = [];
    const seen = new Set();
    for (const list of lists) {
      if (!Array.isArray(list)) continue;
      for (const item of list) {
        pushUnique(out, seen, item);
      }
    }
    return out;
  }

  globalThis.__LuminaMedia = {
    siteTag,
    isHost,
    isPinterestHost,
    isXHost,
    parseXStatusAddress,
    isPlatformVideo,
    shareAddress,
    shareTarget,
    selectPostMedia,
    postItems,
    isHttpUrl,
    isLikelyDirectImageUrl,
    isLikelyDirectVideoUrl,
    isLikelyDirectMediaUrl,
    isLikelyThumbnailUrl,
    mediaCandidateQualityScore,
    isLikelyPageUrl,
    cleanCandidateUrls,
    getHighResCandidates,
    upgradeMediaUrl,
    mergeCandidateLists,
  };
})();
