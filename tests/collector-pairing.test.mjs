import { test } from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";

test("pairing migrates matching settings only, isolates folder choices and rejects stale writes", async t => {
  const event = { addListener() {} };
  const popup = "chrome-extension://collector/popup/popup.html";
  const baseUrl = "http://127.0.0.1:41590";
  const stored = { baseUrl, token: "legacy", defaultFolder: "old", autoTag: false };
  const hash = value => createHash("sha256").update(value).digest("hex");
  let service = "a", library = "a", token = "other", connected = true;
  let listener, posts = 0, queries = 0;
  globalThis.chrome = {
    runtime: {
      getURL: () => popup, onInstalled: event, onMessage: { addListener(fn) { listener = fn; } },
      sendNativeMessage: async () => {
        if (!connected) throw new Error("offline");
        queries++;
        return { baseUrl, token, libraryID: library, rootHash: hash(library), mode: "本机", label: library };
      },
    },
    contextMenus: { onClicked: event },
    storage: { local: {
      get: async defaults => ({ ...defaults, ...stored }),
      set: async values => Object.assign(stored, values),
    } },
  };
  t.mock.method(globalThis, "fetch", async (url, options) => {
    if (options.method === "POST") posts++;
    if (options.headers["X-Lumina-Library"]) assert.equal(options.headers["X-Lumina-Library"], hash(library));
    return Response.json({ ok: true, service: "lumina-server", library_root: service, total_assets: 10 });
  });
  await import("../browser-extension/src/background.js");
  const request = (type, data = {}) => new Promise(resolve => listener({type, ...data}, { url: popup }, resolve));
  assert.equal(listener({ type: "LUMINA_PAIR" }, { url: "https://example.org" }, () => {}), undefined);
  assert.equal(queries, 0);
  assert.equal((await request("LUMINA_HEALTH")).libraryID, undefined);
  assert.equal(stored.followApp, undefined);
  token = stored.token;
  const first = await request("LUMINA_HEALTH");
  assert.equal(first.folder, "old");
  assert.equal(first.token, undefined);
  assert.equal(stored.followApp, true);
  service = library = "b";
  token = "new";
  assert.equal((await request("LUMINA_INGEST", {libraryID:"a"})).reason, "changed");
  assert.equal(posts, 0);
  assert.equal((await request("LUMINA_LIST_FOLDERS")).folder, "");
  assert.equal(stored.token, "legacy");
  assert.equal(stored.autoTag, false);
  service = library = "a";
  assert.equal((await request("LUMINA_HEALTH")).folder, "old");
  service = "wrong";
  assert.equal((await request("LUMINA_PAIR")).reason, "changed");
  connected = false;
  assert.equal((await request("LUMINA_INGEST", {libraryID:"a"})).reason, "pairing");
  assert.equal(posts, 0);
  stored.followApp = false;
  assert.equal((await request("LUMINA_HEALTH")).ok, true);
});
