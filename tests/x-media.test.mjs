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
