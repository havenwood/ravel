import assert from "node:assert/strict";
import test from "node:test";

const saved = new Map();
const url = "/upload/00000000-0000-4000-8000-000000000001";
const sample = new File(["abc"], "example.txt");

test.beforeEach(() => saved.clear());

globalThis.addEventListener = () => {};
globalThis.location = { origin: "https://upload.invalid" };
Object.defineProperty(globalThis, "localStorage", {
  value: {
    get length() { return saved.size; },
    key: (index) => [...saved.keys()][index] ?? null,
    getItem: (key) => saved.get(key) ?? null,
    setItem: (key, value) => saved.set(key, value),
    removeItem: (key) => saved.delete(key),
  },
});

function element() {
  return {
    dataset: {},
    disabled: false,
    webkitdirectory: false,
    handlers: {},
    setAttribute(name, value) {
      this[name] = value;
    },
    removeAttribute(name) {
      delete this[name];
    },
    append() {},
    focus() {
      document.activeElement = this;
    },
    remove() {
      this.removed = true;
    },
    addEventListener(name, callback) {
      this.handlers[name] = callback;
    },
    emit(name) {
      return this.handlers[name]({ preventDefault() {} });
    },
  };
}

// Tabs share saved progress but keep separate queues.
async function tab(name, files = [sample], concurrency = 16) {
  const nodes = {};
  globalThis.document = {
    getElementById: (id) => nodes[id] ??= element(),
    createDocumentFragment: element,
    createElement: (tag) => nodes[tag] = element(),
  };
  document.getElementById("upload-form").dataset.concurrency = String(concurrency);
  document.getElementById("pause-hint").hidden = true;
  await import(`../public/js/app.js?tab=${name}`);
  nodes["file-input"].files = files;
  nodes["file-input"].emit("change");
  return {
    addFile: () => nodes["file-input"].emit("change"),
    count: nodes["file-count"],
    dropZone: nodes["drop-zone"],
    uploadHint: nodes["upload-hint"],
    clearHint: nodes["clear-hint"],
    pauseHint: nodes["pause-hint"],
    preview: nodes.preview,
    uploadButton: nodes["upload-btn"],
    submit: () => nodes["upload-form"].emit("submit"),
    clear: () => nodes["clear-btn"].emit("click"),
    row: nodes.li,
    status: nodes.span,
    announcement: nodes["upload-status"],
  };
}

function startUpload(locationPath = url) {
  return {
    ok: true,
    url: location.origin + "/upload",
    headers: new Headers({ "Upload-Complete": "?0", Location: locationPath }),
  };
}

function finishUpload(size) {
  return new Response(null, {
    status: 201,
    headers: { "Upload-Complete": "?1", "Upload-Offset": String(size) },
  });
}

test("only an empty selection with saved progress needs the interruption hint", async () => {
  const fresh = await tab("fresh", []);
  assert.equal(fresh.uploadHint.hidden, true);
  saved.set("unrelated", url);
  saved.set("upload:v2:bad", "/invalid");
  const unrelated = await tab("unrelated", []);
  assert.equal(unrelated.uploadHint.hidden, true);
  saved.set("upload:v3:video:100:hash", url);
  const returning = await tab("returning", []);
  assert.equal(returning.uploadHint.hidden, false);
  assert.equal(returning.dropZone["aria-describedby"], "upload-hint");
  const selected = await tab("selected");
  assert.equal(selected.uploadHint.hidden, true);
  assert.equal(selected.dropZone["aria-describedby"], undefined);
});

test("the queue offers Upload again when a new file is added", async () => {
  const page = await tab("complete");
  globalThis.fetch = (_path, { method, body }) =>
    method === "POST" ? startUpload() : finishUpload(body.size);
  assert.equal(page.status.textContent, "Ready");
  assert.equal(page.row.dataset.state, "queued");
  assert.equal(page.count.hidden, true);
  assert.equal(page.clearHint.hidden, true);
  page.uploadButton.focus();
  const transfer = page.submit();
  assert.equal(page.clearHint.hidden, false);
  await transfer;
  assert.equal(page.clearHint.hidden, true);
  assert.equal(document.activeElement, page.preview);
  assert.equal(page.count.textContent, "1 file uploaded");
  assert.equal(page.uploadButton.hidden, true);
  page.addFile();
  assert.equal(page.count.hidden, false);
  assert.equal(page.count.textContent, "2 files");
  assert.equal(page.uploadButton.hidden, false);
  assert.equal(page.uploadButton.disabled, false);
  assert.equal(page.announcement.value, "1 file added.");
});

test("announcements cover the submitted batch and leave later additions queued", async () => {
  const page = await tab("announcements", [sample, new File(["abc"], "second.txt")]);
  const messages = [];
  Object.defineProperty(page.announcement, "value", {
    set(message) { messages.push(message); },
  });
  globalThis.fetch = (_path, { method, body }) =>
    method === "POST" ? startUpload(`/upload/${crypto.randomUUID()}`) : finishUpload(body.size);
  const transfer = page.submit();
  page.addFile();
  await transfer;
  assert.deepEqual(messages, [
    "Uploading 2 files.",
    "2 files added.",
    "2 files uploaded.",
  ]);
  assert.equal(page.count.textContent, "4 files");
  assert.equal(page.uploadButton.hidden, false);
});

test("a lower limit still refills slots around large files and repeated paths", { timeout: 3000 }, async () => {
  const large = 4 * 1024 * 1024 + 1;
  // Use size to identify each PATCH. The two- and three-byte files share a path.
  const files = [large, 2, 3, 4, 5, 6, 7].map((size) =>
    new File([new Uint8Array(size)], [2, 3].includes(size) ? "same.txt" : String(size))
  );
  const page = await tab("rolling", files, 5);
  const started = new Map(files.map((file) => [file.size, Promise.withResolvers()]));
  const finish = new Map(files.map((file) => [file.size, Promise.withResolvers()]));
  const active = new Set();
  let peak = 0;
  globalThis.fetch = async (_path, { method, body }) => {
    if (method === "POST") return startUpload(`/upload/${crypto.randomUUID()}`);
    active.add(body.size);
    peak = Math.max(peak, active.size);
    started.get(body.size).resolve();
    await finish.get(body.size).promise;
    active.delete(body.size);
    return finishUpload(body.size);
  };

  const transfer = page.submit();
  await Promise.all([large, 2, 4, 5, 6].map((size) => started.get(size).promise));
  assert.deepEqual(active, new Set([large, 2, 4, 5, 6]));
  finish.get(4).resolve();
  await started.get(7).promise;
  assert.deepEqual(active, new Set([large, 2, 5, 6, 7]));
  finish.get(2).resolve();
  await started.get(3).promise;
  assert.deepEqual(active, new Set([large, 3, 5, 6, 7]));
  for (const slot of finish.values()) slot.resolve();
  await transfer;
  assert.equal(peak, 5);
  assert.equal(page.count.textContent, "7 files uploaded");
  assert.equal(saved.size, 0);
});

test("repeated paths keep their order while independent rows finish", { timeout: 3000 }, async () => {
  const files = Array.from({ length: 64 }, (_, index) =>
    new File([new Uint8Array(index + 1)], index < 60 ? "same" : String(index))
  );
  const page = await tab("repeated", files, 3);
  const release = Promise.withResolvers();
  const repeated = [];
  const independent = [];
  globalThis.fetch = async (_path, { method, body }) => {
    if (method === "POST") return startUpload(`/upload/${crypto.randomUUID()}`);
    if (body.size <= 60) {
      repeated.push(body.size);
      if (body.size === 1) await release.promise;
    } else {
      independent.push(body.size);
      if (independent.length === 4) release.resolve();
    }
    return finishUpload(body.size);
  };
  await page.submit();
  assert.deepEqual(repeated, files.slice(0, 60).map((file) => file.size));
  assert.deepEqual(independent.sort(), [61, 62, 63, 64]);
  assert.equal(page.count.textContent, "64 files uploaded");
});

test("exhausted retries pause the queue until the next submission", async (context) => {
  const files = Array.from({ length: 6 }, (_, index) => new File(["abc"], String(index)));
  const page = await tab("offline", files, 5);
  context.mock.method(globalThis, "setTimeout", (callback) => queueMicrotask(callback));
  context.mock.method(console, "error", () => {});
  let attempts = 0;
  globalThis.fetch = () => {
    attempts++;
    throw new TypeError("Offline");
  };
  await page.submit();
  assert.equal(attempts, 5 * 5); // Five workers, each with four retries.
  assert.equal(page.announcement.value, "Paused. Select “Upload” to resume.");
  assert.equal(page.status.textContent, "Ready");
  assert.equal(page.uploadButton.disabled, false);

  globalThis.fetch = (_path, { method, body }) => {
    if (method === "POST") return startUpload(`/upload/${crypto.randomUUID()}`);
    return finishUpload(body.size);
  };
  await page.submit();
  assert.equal(page.count.textContent, "6 files uploaded");
  assert.equal(page.announcement.value, "6 files uploaded.");
});

test("a paused row reflects each stage of resuming", async (context) => {
  const page = await tab("resume-paused");
  context.mock.method(globalThis, "setTimeout", (callback) => queueMicrotask(callback));
  context.mock.method(console, "error", () => {});
  globalThis.fetch = () => new Response(null, { status: 503 });
  await page.submit();
  assert.equal(page.row.dataset.state, "paused");
  assert.equal(page.status.textContent, "Paused");
  assert.equal(page.pauseHint.hidden, false);
  assert.equal(page.uploadButton["aria-describedby"], "pause-hint");

  const states = [];
  globalThis.fetch = (_path, { method }) => {
    states.push(page.row.dataset.state);
    return method === "POST" ? startUpload() : finishUpload(sample.size);
  };
  await page.submit();
  assert.deepEqual(states, ["checking", "uploading"]);
  assert.equal(page.row.dataset.state, "done");
  assert.equal(page.pauseHint.hidden, true);
});

test("a local TypeError fails one file without retrying or pausing the queue", async (context) => {
  const broken = new File(["bad"], "broken.txt");
  const page = await tab("local-error", [broken, sample], 1);
  const requests = [];
  context.mock.method(globalThis, "setTimeout", (callback) => queueMicrotask(callback));
  globalThis.fetch = (_path, { method, body }) => {
    requests.push(method);
    if (method === "POST") {
      // Fingerprinting succeeded, but the local read for PATCH fails.
      broken.slice = () => { throw new TypeError("Cannot slice file"); };
      return startUpload(`/upload/${crypto.randomUUID()}`);
    }
    if (method === "HEAD") {
      return new Response(null, { headers: { "Upload-Offset": "0", "Upload-Complete": "?0" } });
    }
    return finishUpload(body.size);
  };
  await page.submit();
  assert.deepEqual(requests, ["POST", "POST", "PATCH"]);
  assert.equal(page.announcement.value, "1 file uploaded. 1 file failed. Check the file list for details.");
  assert.equal(page.status.textContent, "Uploaded");
  assert.equal(saved.size, 1);
});

test("a saved v2 fingerprint resumes at the server offset", async () => {
  const page = await tab("fingerprint");
  saved.set("upload:v2:example.txt:3:T4tCwi3TcptRm6b2jS2nzFstYG0F2u1a1RKMwD5sY1g=", url);
  const requests = [];
  globalThis.fetch = (path, { method, body }) => {
    requests.push([method, path, body?.size]);
    if (method === "HEAD") {
      return new Response(null, { headers: { "Upload-Offset": "2", "Upload-Complete": "?0" } });
    }
    return finishUpload(3);
  };
  await page.submit();
  assert.deepEqual(requests, [["HEAD", url, undefined], ["PATCH", url, 1]]);
  assert.equal(page.row.dataset.state, "done");
  assert.equal(saved.size, 0);
});

test("an expired upload in one tab resumes its replacement from another tab", async () => {
  const first = await tab("expired");
  const second = await tab("replacement");
  const replacement = `/upload/${crypto.randomUUID()}`;
  const requests = [];
  globalThis.fetch = (path, { method, body }) => {
    requests.push([method, path, body?.size]);
    if (method === "POST") return startUpload(requests.length === 1 ? url : replacement);
    if (method === "PATCH") return new Response(null, { status: 412 });
    if (path === url) return new Response(null, { status: 410 });
    return new Response(null, { headers: { "Upload-Offset": "2", "Upload-Complete": "?0" } });
  };
  await first.submit();
  await second.submit();
  assert.deepEqual([...saved.values()], [replacement]);
  requests.length = 0;
  await first.submit();
  assert.deepEqual(requests, [
    ["HEAD", url, undefined],
    ["HEAD", replacement, undefined],
    ["PATCH", replacement, 1],
  ]);
  assert.deepEqual([...saved.values()], [replacement]);
});

test("clearing failed uploads honors the concurrency limit", async () => {
  const files = Array.from({ length: 8 }, (_, index) => new File(["abc"], String(index)));
  const page = await tab("cancel-limit", files, 2);
  let active = 0;
  let peak = 0;
  let cancelled = 0;
  globalThis.fetch = async (_path, { method }) => {
    if (method === "POST") return startUpload(`/upload/${crypto.randomUUID()}`);
    if (method === "PATCH") return new Response(null, { status: 412 });
    peak = Math.max(peak, ++active);
    await new Promise((resolve) => setImmediate(resolve));
    active--;
    cancelled++;
    return new Response(null, { status: 204 });
  };
  await page.submit();
  await page.clear();
  assert.equal(peak, 2);
  assert.equal(cancelled, files.length);
  assert.equal(saved.size, 0);
});

test("rows sharing an upload cancel once and stay together on failure", async () => {
  const page = await tab("duplicate-cancel", [sample, sample]);
  let deletes = 0;
  globalThis.fetch = (_path, { method }) => {
    if (method === "POST") return startUpload();
    if (method === "HEAD") {
      return new Response(null, { headers: { "Upload-Offset": "1", "Upload-Complete": "?0" } });
    }
    if (method === "PATCH") return new Response(null, { status: 412 });
    return new Response(null, { status: ++deletes === 1 ? 403 : 204 });
  };
  await page.submit();
  await page.clear();
  assert.equal(deletes, 1);
  assert.equal(page.count.textContent, "2 files");
  await page.clear();
  assert.equal(deletes, 2);
  assert.equal(page.announcement.value, "Selection cleared.");
  assert.equal(saved.size, 0);
});

test("a failed cancellation keeps the row and URL for retry", async () => {
  const page = await tab("retry");
  const deletes = [];
  globalThis.fetch = (path, { method }) => {
    if (method === "POST") return startUpload();
    if (method === "PATCH") return new Response(null, { status: 412 });
    deletes.push([method, path]);
    return new Response(null, { status: deletes.length === 1 ? 403 : 204 });
  };
  await page.submit();
  assert.equal(page.row.dataset.state, "error");
  await page.clear();
  assert.equal(page.row.dataset.state, "error");
  assert.deepEqual([...saved.values()], [url]);
  assert.match(page.status.textContent, /“Clear” to retry/);
  assert.equal(page.announcement.value, "Couldn’t cancel 1 file. Select “Clear” to retry.");
  assert.ok(!page.row.removed);
  await page.clear();
  assert.deepEqual(deletes, Array(2).fill(["DELETE", `${url}/partial`]));
  assert.equal(saved.size, 0);
  assert.ok(page.row.removed);
  assert.equal(page.announcement.value, "Selection cleared.");
});

test("clearing a stale queue preserves newer progress for the same file", async () => {
  const first = await tab("stale");
  const second = await tab("resume");
  const deletes = [];
  let paused = true;
  globalThis.fetch = (path, { method }) => {
    if (method === "POST") return startUpload();
    if (method === "DELETE") {
      deletes.push(path);
      return new Response(null, { status: 204 });
    }
    if (paused) return new Response(null, { status: 412 });
    const complete = method === "PATCH";
    return new Response(null, {
      status: complete ? 201 : 204,
      headers: {
        "Upload-Complete": complete ? "?1" : "?0",
        "Upload-Offset": complete ? "3" : "0",
      },
    });
  };
  await first.submit();
  const [key] = saved.keys();
  assert.ok(key);
  paused = false;
  await second.submit();
  assert.equal(second.status.textContent, "Uploaded");
  assert.equal(saved.size, 0);
  const next = "/upload/00000000-0000-4000-8000-000000000002";
  saved.set(key, next);
  await first.clear();
  assert.deepEqual(deletes, [`${url}/partial`]);
  assert.equal(saved.get(key), next);
});

test("clearing a queue skips uploads locked by another tab", async () => {
  const page = await tab("locked");
  const requests = [];
  globalThis.fetch = (_path, { method }) => {
    requests.push(method);
    if (method === "POST") return startUpload();
    return new Response(null, { status: 412 });
  };
  await page.submit();
  const [key] = saved.keys();
  await navigator.locks.request(key, () => page.clear());
  assert.deepEqual(requests, ["POST", "PATCH"]);
  assert.equal(saved.get(key), url);
  assert.match(page.status.textContent, /“Clear” to retry/);
});

for (const concurrency of [16, 32]) {
  test(`clearing stops ${concurrency} uploads without starting the next file`, { timeout: 3000 }, async () => {
    const files = Array.from({ length: concurrency + 1 }, (_, index) => new File(["abc"], String(index)));
    const page = await tab(`active-${concurrency}`, files, concurrency);
    const started = Promise.withResolvers();
    const uploads = [];
    const deletes = [];
    globalThis.fetch = (path, { method, signal }) => {
      if (method === "POST") return startUpload(`/upload/${crypto.randomUUID()}`);
      if (method === "PATCH") {
        uploads.push(path);
        if (uploads.length === concurrency) started.resolve();
        return new Promise((_resolve, reject) => {
          signal.addEventListener("abort", () => reject(signal.reason));
        });
      }
      if (method === "DELETE") deletes.push(path);
      return new Response(null, { status: 204 });
    };
    const transfer = page.submit();
    await started.promise;
    assert.equal(page.uploadButton.disabled, true);
    assert.equal(page.status.textContent, "Ready");
    await page.clear();
    await transfer;
    assert.equal(page.announcement.value, "Selection cleared.");
    assert.equal(page.uploadButton.disabled, false);
    assert.equal(uploads.length, concurrency);
    assert.deepEqual(deletes.sort(), uploads.map((path) => `${path}/partial`).sort());
    assert.equal(saved.size, 0);
    assert.ok(page.row.removed);
  });
}
