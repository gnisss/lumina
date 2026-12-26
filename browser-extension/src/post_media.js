// Runs in the page's main world. Only return media fields from the requested
// post. X's player commonly exposes a blob URL and a JPEG poster in the DOM.
globalThis.__LuminaReadX = function readPostMedia(id) {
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
};

// This function is serialized by chrome.scripting and also runs in WebKit.
// Match the requested record before reading media. Never return page state,
// cookies, unrelated records or scripts to the caller.
globalThis.__LuminaReadPost = async function readSharedPost(expected, site, id, mode, requestMetadata) {
  if (location.href !== expected || !id) return null;
  const items = [];
  const seen = new Set();
  const list = v => Array.isArray(v) ? v : v ? [v] : [];
  const quality = v => (Number(v?.width || v?.Width || v?.video_width || v?.videoWidth || v?.size?.width) || 0)
    * (Number(v?.height || v?.Height || v?.video_height || v?.videoHeight || v?.size?.height) || 1);
  const ranked = values => list(values).slice().sort((a, b) =>
    quality(b) - quality(a) || (b?.bitrate || b?.bitRate || b?.avgBitrate || 0) - (a?.bitrate || a?.bitRate || a?.avgBitrate || 0));
  const urls = v => typeof v === "string" ? [v] : Array.isArray(v) ? v.flatMap(urls)
    : [v?.url, v?.src, v?.cdnUrl, v?.mainUrl, v?.masterUrl, v?.playUrl, v?.baseUrl, v?.urlList, v?.url_list,
       v?.UrlList, v?.backupUrls, v?.backupUrl].flat().filter(u => typeof u === "string");
  function add(type, ...values) {
    if ((mode === "video" && type !== "video") || items.length >= 100) return;
    const links = [...new Set(urls(values).map(s => s.replace(/^\/\//, "https://").replace(/&amp;/g, "&"))
      .filter(s => /^https?:\/\//i.test(s) && s.length <= 8192
        && !/\.(?:m4s|ts|mpd)(?:$|\?)|[?&](?:bytestart|byteend|range)=/i.test(s)))].slice(0, 10);
    if (!links.length || seen.has(links[0])) return;
    seen.add(links[0]);
    items.push({ type, urls: links });
  }
  const image = (...v) => add("image", ...v);
  const video = (...v) => add("video", ...v);
  function xhsVideo(v) {
    const origin = v?.consumer?.originVideoKey;
    const streams = v?.media?.stream || v?.stream || v;
    video(origin && "https://sns-video-bd.xhscdn.com/" + origin, ranked([...(streams?.h264 || []), ...(streams?.h265 || []), ...(streams?.av1 || [])]),
      v?.playUrl, v?.url, v?.playAddr);
  }
  function byteVideo(v) {
    if (!v) return;
    const variants = ranked(v.bit_rate || v.bitRate || v.bitrateInfo || v.bitRateList);
    video(variants.map(a => a.play_addr || a.playAddr || a.PlayAddr), v.play_addr_h264, v.play_addr, v.playAddr);
  }
  const instagram = v => {
    if (!v) return;
    if (v.is_video || v.media_type === 2 || v.video_url || v.video_versions) {
      video(ranked(v.video_versions), v.video_url);
    } else {
      image(ranked(v.image_versions2?.candidates || v.display_resources).map(a => a.url || a.src), v.display_url);
    }
  };
  function weiboPic(p) {
    if (!p) return;
    image(p.largest, p.original, p.large, p.url);
    video(p.video, p.videoSrc, p.livephoto?.url);
  }
  function weiboVideo(v) {
    const info = v?.media_info || v || {};
    video(ranked(list(info.playback_list).map(a => a.play_info || a)), info.mp4_4k_mp4, info.mp4_2k_mp4,
      info.mp4_1080p_mp4, info.mp4_720p_mp4, info.stream_url_hd, info.mp4_hd_url, info.stream_url);
  }
  function record(r) {
    const matches = (...v) => v.some(x => typeof x !== "object" && String(x) === id);
    switch (site) {
      case "Xiaohongshu":
        if (!matches(r.noteId, r.note_id, r.id)) break;
        if (r.type === "video" || r.video?.media?.stream) xhsVideo(r.video);
        else for (const p of list(r.imageList || r.image_list)) {
          image(p.urlDefault, p.url_default, p.url, ranked(p.infoList || p.info_list), p.urlPre);
          xhsVideo(p.livePhoto?.video || p.video || p.stream || p.livePhoto);
        }
        break;
      case "TikTok":
      case "Douyin": {
        if (!matches(r.aweme_id, r.awemeId, r.id, r.itemId)) break;
        const photos = r.images || r.imagePost?.images || r.image_post_info?.images;
        if (photos?.length) {
          for (const p of photos) {
            image(p.imageURL, p.displayImage, p.display_image, p.url_list, p.urlList, p.download_url_list);
            byteVideo(p.video || p.livePhoto?.video);
          }
        } else byteVideo(r.video);
        break;
      }
      case "Kuaishou": {
        if (!matches(r.photoId, r.photo_id, r.id)) break;
        let ext = r.ext_params || r.extParams;
        if (typeof ext === "string") { try { ext = JSON.parse(ext); } catch { ext = null; } }
        let atlas = ext?.atlas || r.atlas || r.photoAtlas;
        if (typeof atlas === "string") { try { atlas = JSON.parse(atlas); } catch { atlas = null; } }
        const photos = r.images || r.imageList || r.atlasList || atlas?.list || atlas?.atlasList || (Array.isArray(atlas) ? atlas : null);
        if (photos?.length) {
          for (const p of photos) {
            const path = typeof p === "string" ? p : p.path;
            const domains = list(atlas?.cdn || atlas?.cdnDomain || atlas?.cdnList || r.atlasCDN || r.atlasCdn);
            const paths = path && !/^https?:/.test(path) ? domains.map(host =>
              "https://" + String(host).replace(/^(https?:)?\/\//, "").replace(/\/$/, "") + "/" + path.replace(/^\//, "")) : [];
            image(p.originUrl, p.imageUrl, p, paths);
            video(p.livePhotoUrl, p.videoUrl);
          }
        } else {
          let manifest = r.manifest || r.videoResource?.manifest || r.videoResource?.h264 || r.video?.manifest;
          if (typeof manifest === "string") { try { manifest = JSON.parse(manifest); } catch { manifest = null; } }
          const versions = list(manifest?.adaptationSet).flatMap(set => set.representation || []);
          video(ranked(versions.filter(a => !a.drm && !a.encrypted && !/audio/i.test(a.mimeType || ""))),
            r.photoUrl, r.photoH265Url, r.playUrl, r.videoUrl, r.mainMvUrls, r.video?.playUrl, r.photoUrls);
        }
        break;
      }
      case "Weibo":
        if (!matches(r.idstr, r.bid, r.mblogid, r.mid, r.id, r.object_id)) break;
        if (r.mix_media_info?.items?.length) {
          for (const m of r.mix_media_info.items) {
            if (m.type === "pic") weiboPic(m.data);
            if (m.type === "video") weiboVideo(m.data);
          }
        } else {
          const pics = r.pic_infos && (r.pic_ids || Object.keys(r.pic_infos)).map(k => r.pic_infos[k]);
          for (const p of list(pics || r.pics)) weiboPic(p);
          weiboVideo(r.page_info || r.media_info);
        }
        break;
      case "Instagram": {
        if (!matches(r.shortcode, r.code)) break;
        const slides = r.carousel_media || r.edge_sidecar_to_children?.edges?.map(e => e.node);
        for (const slide of slides || [r]) instagram(slide);
        break;
      }
      case "Reddit":
        if (!matches(r.id, r.name?.toString().replace(/^t3_/, ""))) break;
        if (r.gallery_data?.items) {
          for (const slide of r.gallery_data.items) {
            const meta = r.media_metadata?.[slide.media_id]?.s;
            if (meta?.gif) image(meta.gif);
            else if (meta?.mp4) video(meta.mp4);
            else image(meta?.u);
          }
        } else if (r.post_hint === "image" || /^https:\/\/i\.redd\.it\//.test(r.url || "")) {
          image(r.url_overridden_by_dest || r.url);
        }
        break;
      case "Facebook": {
        if (!matches(r.post_id, r.story_fbid, r.id, r.legacy_fbid)) break;
        const attachments = r.attachments || r.comet_sections?.content?.story?.attachments;
        const media = a => {
          const v = a?.media || a?.styles?.attachment?.media || a;
          if (v?.__typename === "Photo") image(v.viewer_image?.uri, v.image?.uri, v.photo_image?.uri);
          if (v?.__typename === "Video") video(v.browser_native_hd_url, v.playable_url_quality_hd, v.browser_native_sd_url, v.playable_url);
        };
        for (const a of list(attachments)) {
          const group = a.styles?.attachment?.all_subattachments || a.all_subattachments || a.subattachments;
          if (group?.nodes) group.nodes.forEach(media);
          else media(a);
        }
        if (!attachments) media(r);
        break;
      }
    }
  }
  let budget = 35000;
  const visited = new WeakSet();
  function visit(node, depth = 0) {
    if (!node || typeof node !== "object" || depth > 28 || visited.has(node) || --budget < 0) return;
    visited.add(node);
    if (!Array.isArray(node)) {
      const before = items.length;
      try { record(node); } catch { /* A partial hydration record can lack optional fields. */ }
      if (items.length > before) return;
    }
    for (const key of Object.keys(node)) {
      if (budget <= 0) break;
      if (!/^(?:comments?|recommendations?|related|author|user|ads|suggestions|replies)$/i.test(key)) visit(node[key], depth + 1);
    }
  }
  if (requestMetadata && (site === "Reddit" || site === "Weibo")) {
    const api = site === "Reddit" ? "/comments/" + id + ".json?raw_json=1&limit=1"
      : location.hostname === "m.weibo.cn" ? "/statuses/show?id=" + id : "/ajax/statuses/show?id=" + id;
    try {
      const response = await fetch(api, { credentials: "same-origin", redirect: "error", signal: AbortSignal.timeout(4000) });
      if (response.ok && Number(response.headers.get("Content-Length")) < 8000000) {
        const data = await response.json();
        const post = site === "Reddit" ? data?.[0]?.data?.children?.[0]?.data : (data?.data || data);
        if (post) record(post);
        if (post?.is_video && post.id === id && site === "Reddit") return { items: [], video: true };
      }
    } catch { /* The rendered post may still be available. */ }
    if (location.href !== expected) return null;
    if (items.length) return { items };
  }
  const state = window.__INITIAL_STATE__;
  const apollo = window.__APOLLO_STATE__;
  const note = state?.note?.noteDetailMap?.[id]?.note;
  const photo = apollo?.defaultClient?.["VisionVideoPhoto:" + id];
  const roots = [note && { noteId: id, ...note }, photo && { photoId: id, ...photo },
    window._ROUTER_DATA, window.__UNIVERSAL_DATA_FOR_REHYDRATION__, window.__NEXT_DATA__, apollo, state];
  for (const root of roots) {
    if (root) visit(root);
    if (items.length) break;
  }
  // Parse JSON only. Never evaluate script text from a page. Preserve integer IDs.
  if (!items.length) for (const script of document.querySelectorAll('script[type="application/json"],script#RENDER_DATA,script[type="application/ld+json"],script:not([src]):not([type])')) {
    let raw = script.textContent.trim();
    if (!raw || raw.length > 10000000) continue;
    try {
      if (script.id === "RENDER_DATA") raw = decodeURIComponent(raw);
      if (/^(?:window\.)?(?:__INITIAL_STATE__|__APOLLO_STATE__|_ROUTER_DATA|__NEXT_DATA__)\s*=/.test(raw)) {
        raw = raw.slice(raw.indexOf("=") + 1).trim().replace(/;$/, "").replace(/:\s*undefined(?=\s*[,}])/g, ":null");
      }
      if (!/^[{\[]/.test(raw)) continue;
      const ld = script.type === "application/ld+json";
      if (!ld && !raw.includes(id)) continue;
      const parsed = JSON.parse(raw.replace(/("(?:id|aweme_id|photoId|mid)"\s*:\s*)(\d{16,})(?=\s*[,}])/g, '$1"$2"'));
      visit(parsed);
      if (!items.length && ld && (raw.includes(id) || document.querySelectorAll('script[type="application/ld+json"]').length === 1)) {
        const main = parsed.mainEntity || parsed;
        if (main["@type"] === "VideoObject") video(main.contentUrl);
        if (main["@type"] === "ImageObject" && mode === "post") image(main.contentUrl);
      }
    } catch { /* Not a JSON data block. */ }
    if (items.length) break;
  }
  if (!items.length) {
    const scope = {
      Xiaohongshu: "#noteContainer, .note-detail-mask .note-container, .note-detail",
      Douyin: '[data-e2e="video-detail"],[data-e2e="feed-active-video"]',
      Kuaishou: ".short-video-detail, .photo-detail, .player-container",
      TikTok: '[data-e2e="browse-video"], [data-e2e="photo-mode"], [data-e2e="video-detail"]',
      Instagram: "main article, [role=dialog] article",
      Facebook: '[role=main] [role=article]',
      Weibo: "article, .weibo-main",
      Reddit: 'shreddit-post[id="t3_' + id + '"]',
    }[site];
    const containers = scope ? document.querySelectorAll(scope) : [];
    const root = Array.from(containers).find(c => Array.from(c.querySelectorAll("a[href]")).some(a =>
      a.pathname.split("/").includes(id))) || (containers.length === 1 ? containers[0] : null);
    const meta = key => Array.from(document.querySelectorAll('meta[property="' + key + '"]'), el => el.content);
    const canonical = meta("og:url")[0] || document.querySelector('link[rel="canonical"]')?.href;
    if (canonical && !canonical.includes(id) && !root) return { items: [] };
    const videos = (root || document).querySelectorAll("video");
    const og = [...meta("og:video:secure_url"), ...meta("og:video:url"), ...meta("og:video")].filter(s => /\.(mp4|webm|mov)(\?|$)/i.test(s));
    if (og.length && (!canonical || canonical.includes(id))) video(og);
    if (!items.length && videos.length === 1 && root && !["YouTube", "Bilibili", "Reddit"].includes(site)) {
      const el = videos[0];
      video(el.currentSrc, el.src, [...el.querySelectorAll("source")].map(s => s.src));
    }
    const selector = {
      Xiaohongshu: ".swiper-slide img, .note-slider-img",
      Douyin: ".swiper-slide img, [data-e2e=photo] img",
      TikTok: ".swiper-slide img, [data-e2e=photo] img",
      Kuaishou: ".swiper-slide img, .atlas img",
      Instagram: "img[srcset], img[style*=object-fit]",
      Facebook: 'a[href*="/photo"] img, img[data-visualcompletion="media-vc-image"]',
      Weibo: 'img[src*="sinaimg.cn/"]',
      Reddit: 'img[src*="i.redd.it"], img[src*="preview.redd.it"]',
    }[site];
    if (!root && mode === "post" && !items.length && !videos.length && meta("og:type").includes("image")
        && canonical?.includes(id) && !meta("og:video").length) {
      for (const link of meta("og:image")) image(link);
    }
    if (root && selector && mode !== "video" && !videos.length && !items.length && !meta("og:type").some(t => /video/i.test(t))) {
      for (const img of root.querySelectorAll(selector)) {
        if (img.closest("header, nav, aside, [class*=avatar], [class*=poster], [class*=cover]")) continue;
        if (img.naturalWidth && Math.max(img.naturalWidth, img.naturalHeight) < 260) continue;
        const variants = (img.srcset || "").split(",").map(s => s.trim().split(/\s+/))
          .sort((a,b) => parseFloat(b[1]) - parseFloat(a[1])).map(a => a[0]);
        image(variants, img.currentSrc, img.src);
      }
    }
  }
  return { items };
};
