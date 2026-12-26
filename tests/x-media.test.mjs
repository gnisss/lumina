import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import vm from "node:vm";
import "../browser-extension/src/media_candidates.js";
import { findXMedia, selectPostMedia } from "../browser-extension/src/x_media.js";

const media = globalThis.__LuminaMedia;
const status = "https://x.com/example/status/1234567890123456789";
const video = status + "/video/2?s=20";
const photo = "https://pbs.twimg.com/media/example?format=jpg&name=small";
const mp4 = "https://video.twimg.com/ext_tw_video/321/vid/1920x1080/movie.mp4";
const entries = [
  { type: "photo", index: 1, urls: [photo] },
  { type: "video", index: 2, urls: ["blob:test", photo, "https://video.twimg.com/part.ts", mp4] },
];

test("preserves exact status ID, attachment ordinal and kind", () => {
  assert.equal(media.parseXStatusAddress(video).id, "1234567890123456789");
  assert.equal(media.parseXStatusAddress(status.replace("x.com", "fake-x.com")), null);
  assert.equal(media.parseXStatusAddress(status + "/video/0"), null);
  const pick = suffix => selectPostMedia(entries, media.parseXStatusAddress(status + suffix));
  assert.equal(pick("").length, 2);
  assert.equal(pick("/video/2")[0].media_url, mp4);
  assert.match(pick("/photo/1")[0].media_url, /name=orig/);
  assert.deepEqual(pick("/video/1"), []);
  assert.deepEqual(pick("/photo/2"), []);
  assert.deepEqual(selectPostMedia([{ type: "video", index: 2, urls: [photo] }], media.parseXStatusAddress(video)), []);
});

test("matching tab uses only the linked post and the highest MP4 bitrate", async () => {
  const target = media.parseXStatusAddress(video);
  const tweet = { id_str: target.id, extended_entities: { media: [
    { type: "photo", media_url_https: photo },
    { type: "video", video_info: { variants: [
      { url: "https://video.twimg.com/low.mp4", bitrate: 80 },
      { url: mp4, bitrate: 5000 },
    ] } },
  ] } };
  const link = (id, data) => ({
    href: status.replace(target.id, id),
    closest: () => ({ __reactFiber$test: { memoizedProps: { tweet: data } } }),
  });
  globalThis.location = new URL(status);
  globalThis.document = { querySelectorAll: () => [link("999", { id_str: "999" }), link(target.id, tweet)] };
  globalThis.chrome = { scripting: { executeScript: async ({ func, args }) => [{ result: func(...args) }] } };
  const result = await findXMedia(target, [{ id: 7, title: "post" }]);
  assert.deepEqual(result.items.map(item => item.media_url), [mp4]);
});

test("unopened post uses the public embed and cleans up the temporary tab", async () => {
  let created, removed;
  globalThis.chrome = {
    tabs: {
      async create(params) { created = { id: 11, ...params }; return created; },
      async get() { return created; },
      async remove(id) { removed = id; },
    },
    scripting: { executeScript: async () => [{ result: entries }] },
  };
  const result = await findXMedia(media.parseXStatusAddress(video), []);
  assert.equal(created.active, false);
  assert.equal(new URL(created.url).hostname, "platform.twitter.com");
  assert.equal(removed, 11);
  assert.deepEqual(result.items.map(item => item.media_url), [mp4]);
});

test("popup resolves X before server fallback, never scans the feed, and skips lookup for direct images", async () => {
  let responses = [{ ok: true, found: true, items: [{ media_url: mp4 }] }, { ok: true, found: false }];
  const context = vm.createContext({
    URL, __LuminaMedia: media,
    document: { getElementById: () => ({ addEventListener() {} }) },
    chrome: {
      storage: { local: { get: () => new Promise(() => {}) } },
      runtime: { sendMessage: async msg => {
        assert.equal(msg.type, "LUMINA_FIND_PAGE_MEDIA");
        return responses.shift();
      } },
    },
  });
  vm.runInContext(readFileSync(new URL("../browser-extension/popup/popup.js", import.meta.url), "utf8"), context);
  const resolve = async raw => (await context.resolveManualMediaItems(new URL(raw), { id: 8, url: status }))[0];
  assert.match((await resolve(photo)).media_url, /name=orig/);
  assert.equal(responses.length, 2);
  assert.equal((await resolve(video)).media_url, mp4);
  assert.equal((await resolve(video)).media_url, video);
  assert.equal(responses.length, 0);
});

test("route video shares without sending still images, feeds or lookalike hosts to the downloader", () => {
  for (const url of [
    video, "https://youtu.be/abc", "https://www.youtube.com/watch?v=abc",
    "https://www.bilibili.com/video/BV123", "https://b23.tv/abc",
    "https://www.tiktok.com/@example/video/123", "https://vm.tiktok.com/abc",
    "https://www.instagram.com/reel/abc/", "https://www.facebook.com/share/v/abc/",
  ]) assert.equal(media.isPlatformVideo(url), true, url);
  for (const url of [
    status, status + "/photo/1", photo, mp4, "https://www.youtube.com/feed",
    "https://fake-youtube.com/watch?v=abc", "https://www.youtube.com/watch?list=abc",
    "https://www.youtube.com:8888/watch?v=abc", "https://www.instagram.com/user/",
  ]) assert.equal(media.isPlatformVideo(url), false, url);
});

test("failed video resolution never saves a poster and old services retain X fallback", async () => {
  const nodes = new Map();
  const element = id => {
    if (!nodes.has(id)) nodes.set(id, {
      value: "", classList: { toggle() {} }, addEventListener() {}, removeAttribute() {},
    });
    return nodes.get(id);
  };
  const messages = [];
  let legacy = false;
  const context = vm.createContext({
    URL, __LuminaMedia: media, document: { getElementById: element },
    chrome: {
      tabs: { query: async () => [] },
      storage: {
        local: { get: async defaults => defaults },
        session: { get: async () => ({}) },
      },
      runtime: { sendMessage: async msg => {
        messages.push(msg.type);
        switch (msg.type) {
          case "LUMINA_VIDEO_START": return legacy ? { ok: false, reason: "http_404" }
            : { ok: true, task: { id: "1", folder: "", baseUrl: "http://127.0.0.1:41590" } };
          case "LUMINA_VIDEO_STATUS": return { ok: true, progress: { stage: "failed", error: "不可用" } };
          case "LUMINA_FIND_PAGE_MEDIA": return { ok: true, found: true, items: [{ media_url: legacy ? mp4 : photo }] };
          case "LUMINA_INGEST":
            assert.equal(msg.payload.media_url, mp4);
            return { ok: true, data: { status: "imported" } };
        }
      } },
    },
  });
  vm.runInContext(readFileSync(new URL("../browser-extension/popup/popup.js", import.meta.url), "utf8"), context);
  element("video-url").value = "https://www.youtube.com/watch?v=abc";
  await context.collectManual();
  assert.equal(messages.includes("LUMINA_INGEST"), false);
  assert.match(element("video-url-result").textContent, /不可用/);
  legacy = true;
  element("video-url").value = video;
  await context.collectManual();
  assert.equal(messages.filter(m => m === "LUMINA_INGEST").length, 1);
});

test("a blocked X embed falls back to the original status and leaves a repurposed tab alone", async () => {
  const target = media.parseXStatusAddress(video);
  const tabs = [], removed = [];
  globalThis.chrome = {
    tabs: {
      async create(params) {
        const tab = { id: tabs.length, ...params };
        tabs.push(tab);
        return tab;
      },
      async get(id) { return id === 0 ? { url: "https://example.org/" } : { url: status }; },
      async remove(id) { removed.push(id); },
    },
    scripting: { executeScript: async () => [{ result: entries }] },
  };
  const result = await findXMedia(target, [], true);
  assert.deepEqual(tabs.map(t => new URL(t.url).hostname), ["platform.twitter.com", "x.com"]);
  assert.equal(tabs[1].url, "https://x.com/i/status/" + target.id);
  assert.deepEqual(removed, [1]);
  assert.deepEqual(result.items.map(item => item.media_url), [mp4]);
});

test("manual video fallback excludes posters, partial tracks and duplicate candidates", () => {
  const context = vm.createContext({
    URL, __LuminaMedia: media, document: { getElementById: () => ({ addEventListener() {} }) },
    chrome: { storage: { local: { get: () => new Promise(() => {}) } } },
  });
  vm.runInContext(readFileSync(new URL("../browser-extension/popup/popup.js", import.meta.url), "utf8"), context);
  const candidates = [photo, "https://example.org/part.ts", "https://example.org/segment2.mp4",
    "https://example.org/audio.mp4", mp4 + "?range=0-50", mp4];
  const result = context.videoCandidates([{ media_url: photo, candidate_urls: candidates }, { media_url: mp4 }]);
  assert.equal(result.length, 1);
  assert.equal(result[0].media_url, mp4);
  assert.deepEqual([...result[0].candidate_urls], [mp4]);
  assert.equal(context.videoCandidates([{ candidate_urls: [mp4, "https://example.org/second.mp4"] }]).length, 2);
});

test("progress reconnects to the same task and a lost POST response is not retried", async t => {
  let listener;
  const event = { addListener() {} };
  const session = {};
  const sendMessage = msg => new Promise(resolve => listener(msg, {}, resolve));
  globalThis.chrome = {
    runtime: { onInstalled: event, onMessage: { addListener(fn) { listener = fn; } }, sendMessage },
    contextMenus: { onClicked: event }, tabs: { query: async () => [] },
    storage: {
      local: { get: async defaults => ({ ...defaults, token: "test" }) },
      session: {
        get: async () => session, set: async data => Object.assign(session, data),
        remove: async key => delete session[key],
      },
    },
  };
  await import("../browser-extension/src/background.js");
  const id = "A".repeat(26);
  let posts = 0, reads = 0;
  t.mock.method(globalThis, "fetch", async (url, options) => {
    if (options.method === "POST") {
      if (++posts === 1) throw new DOMException("signal timed out", "TimeoutError");
      return Response.json({ id });
    }
    if (url.includes("/videos/")) {
      assert.ok(url.endsWith("/videos/" + id));
      if (++reads === 1) throw new DOMException("signal timed out", "TimeoutError");
      return Response.json({ stage: "done", data: { width: 1280, height: 720 } });
    }
    return Response.json({});
  });
  const start = { type: "LUMINA_VIDEO_START", url: video };
  assert.equal((await sendMessage(start)).reason, "uncertain");
  assert.equal(posts, 1);
  const task = (await sendMessage(start)).task;
  assert.equal((await sendMessage(start)).task.id, task.id);
  const el = { addEventListener() {}, classList: { toggle() {} }, value: "busy" };
  const context = vm.createContext({
    URL, chrome, __LuminaMedia: media, document: { getElementById: () => el },
    setTimeout: fn => fn(),
  });
  vm.runInContext(readFileSync(new URL("../browser-extension/popup/popup.js", import.meta.url), "utf8"), context);
  assert.equal((await context.followVideo(task)).stage, "done");
  assert.equal(posts, 2);
  assert.equal(reads, 2);
  assert.equal(session.videoTask, undefined);
});

test("page scan preserves originals behind placeholders and suppresses icons and stale requests", async () => {
  globalThis.window = globalThis;
  globalThis.location = new URL("https://example.org/");
  await import("../browser-extension/src/site_adapters.js");
  const img = (name, size, original) => ({
    tagName: "IMG", src: location + name, naturalWidth: size, naturalHeight: size,
    getAttribute: key => key === "data-original" ? original : null,
  });
  const full = location + "full.jpg";
  const images = [img("icon.png", 24), img("placeholder.png", 1, full), img("photo.jpg", 1080)];
  globalThis.document = { baseURI: location.href, images, querySelectorAll: () => images };
  const adapters = globalThis.__LuminaAdapters;
  assert.deepEqual(adapters.collectPageMedia().map(x => x.candidates[0]), [full, location + "photo.jpg"]);
  const entry = (name, startTime) => ({ name: location + name, startTime, initiatorType: "fetch" });
  assert.deepEqual(adapters.resourceMedia([entry("old.mp4", 1), entry("part.ts", 20),
    entry("icon.png", 22), entry("asset.mp4", 30)], 10), [location + "asset.mp4"]);
  assert.doesNotThrow(() => media.mediaCandidateQualityScore(location + "%FF.jpg"));
});

test("page scan refreshes decoded media and resolves nested roots in document order", async () => {
  globalThis.window = globalThis;
  globalThis.location = new URL("https://example.org/");
  await import("../browser-extension/src/site_adapters.js");
  const img = (src, srcset) => ({ tagName: "IMG", src, getAttribute: name => name === "srcset" ? srcset : null });
  const lazy = img(location + "asset/123");
  const root = (...children) => ({ baseURI: location + "frame/", querySelectorAll: () => children });
  globalThis.document = root(lazy,
    { tagName: "IFRAME", get contentDocument() { throw Error("unavailable"); } },
    { shadowRoot: root(img(location + "shadow.jpg")) },
    { tagName: "IFRAME", contentDocument: root(img("", "small.jpg 100w, full.jpg 1500w")) });
  document.baseURI = location.href;
  const scan = () => __LuminaAdapters.collectPageMedia().map(item => item.candidates[0]);
  const nested = [location + "shadow.jpg", location + "frame/full.jpg"];
  assert.deepEqual(scan(), nested);
  lazy.naturalWidth = lazy.naturalHeight = 800;
  assert.deepEqual(scan(), [lazy.src, ...nested]);
});

test("Pinterest uses the original, deduplicates pages and stops at the board count", async () => {
  const location = new URL("https://www.pinterest.com/example/board/");
  const pin = id => ({ type: "pin", id, images: { "236x": { url: "https://i.pinimg.com/236x/" + id + ".jpg" } } });
  const calls = [];
  const board = { initialReduxState: {
    boards: { 42: { pin_count: 3 } },
    pins: { 1: pin("1") },
    resources: { BoardFeedResource: {
      '[["board_id","42"],["add_vase",true]]': { data: [pin("1")], nextBookmark: "two" },
    } },
  } };
  const script = { textContent: JSON.stringify(board) };
  const document = { baseURI: location.href, querySelector: () => script, querySelectorAll: () => [script],
    documentElement: { innerHTML: "boardId=123456789012" } };
  const context = { URL, document, location, __LuminaMedia: media, fetch: async url => {
    const options = JSON.parse(new URL(url, location).searchParams.get("data")).options;
    calls.push(options);
    const data = options.bookmarks ? [pin("1"), pin("2"), pin("3"), pin("4")] : [pin("1")];
    return { ok: true, json: async () => ({ resource_response: { data, bookmark: "two" } }) };
  } };
  context.window = context;
  vm.runInNewContext(readFileSync("browser-extension/src/site_adapters.js", "utf8"), context);
  const api = context.__LuminaAdapters;
  const originals = [1, 2, 3].map(id => "https://i.pinimg.com/originals/" + id + ".jpg");
  assert.deepEqual(Array.from(await api.collectPinterestPageItems(), x => x.media_url), originals);
  assert.equal(api.completePinterestBoard(), null);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].add_vase, undefined);
  assert.deepEqual(Array.from(await api.collectPinterestBoardFeedById(location.href, 3), x => x.media_url), originals);
  assert.equal(calls.length, 3);
  assert.equal(calls[1].add_vase, true);
  assert.deepEqual(Array.from(api.extractEmbeddedMediaUrls()), [pin("1").images["236x"].url]);
  const feed = Object.values(board.initialReduxState.resources.BoardFeedResource)[0];
  feed.nextBookmark = "";
  feed.data = originals.map((url, i) => ({ ...pin(String(i + 1)), images: { orig: { url } } }));
  script.textContent = JSON.stringify(board);
  assert.deepEqual(api.completePinterestBoard(), await api.collectPinterestPageItems());
  assert.equal(api.completePinterestBoard().length, 3);
  feed.data[1].id = "1";
  script.textContent = JSON.stringify(board);
  assert.equal(api.completePinterestBoard(), null);
});
