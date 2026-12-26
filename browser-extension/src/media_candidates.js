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

  // Keep direct media and mixed X posts in the existing image/video collector.
  function isPlatformVideo(raw) {
    const url = parseHttpUrl(raw);
    if (!url || url.username || url.password || url.port || MEDIA_EXT_RE.test(url.pathname)) return false;
    const host = url.hostname.replace(/^www\./, "");
    const path = url.pathname.replace(/\/+$/, "");
    if (!path) return false;
    if (isXHost(host)) return parseXStatusAddress(url)?.type === "video";
    if (["youtube.com", "m.youtube.com", "music.youtube.com"].includes(host)) {
      return (path === "/watch" && !!url.searchParams.get("v")) || /^\/(shorts|embed|live)\/[^/]+$/.test(path);
    }
    if (["youtu.be", "b23.tv", "vm.tiktok.com", "vt.tiktok.com", "fb.watch"].includes(host)) return /^\/[^/]+$/.test(path);
    if (["bilibili.com", "m.bilibili.com"].includes(host)) return /^\/(?:[^/]+\/)?video\/[^/]+$/.test(path);
    if (["tiktok.com", "m.tiktok.com"].includes(host)) return /^\/(?:[^/]+\/video|t)\/[^/]+$/.test(path);
    if (host === "instagram.com") return /^\/(?:reels?|tv|p|[^/]+\/reel)\/[^/]+$/.test(path);
    if (["facebook.com", "m.facebook.com", "web.facebook.com"].includes(host)) {
      return /^\/(?:reel|share\/[rv]|[^/]+\/videos)\//.test(path)
        || (["/watch", "/video.php"].includes(path) && !!url.searchParams.get("v"));
    }
    return false;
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
        && !isLikelyDirectImageUrl(parsed)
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
