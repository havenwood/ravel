import assert from "node:assert/strict";
import test from "node:test";
import { cancelUpload, uploadFile } from "../public/js/uploads.js";

const url = "/upload/00000000-0000-4000-8000-000000000001";

function pendingUpload() {
  return { file: new File(["abc"], "file.txt"), key: null, url };
}

test("the resume key uses the same fallback filename as the upload path", async (context) => {
  context.mock.getter(globalThis, "localStorage", () => ({ getItem: () => null }));
  const items = ["first.txt", "second.txt"].map((name) => ({
    file: new File(["same bytes"], name),
  }));
  const paths = [];
  context.mock.method(globalThis, "fetch", (_url, { headers }) => {
    paths.push(headers["Upload-Path"]);
    return new Response(null, { status: 412 });
  });
  for (const item of items) {
    await assert.rejects(uploadFile(item, { signal: new AbortController().signal }), /HTTP 412/);
  }
  assert.deepEqual(paths, ["first.txt", "second.txt"]);
  assert.notEqual(items[0].key, items[1].key);
});

test("creation sends the encoded relative path and explains a full inbox", async (context) => {
  const item = {
    ...pendingUpload(),
    url: null,
    path: "trip photos/café+%.jpg",
  };
  const request = context.mock.method(
    globalThis,
    "fetch",
    () => new Response(null, { status: 507 }),
  );
  await assert.rejects(
    uploadFile(item, {
      action: "/upload",
      signal: new AbortController().signal,
    }),
    /Inbox full/,
  );
  const [call] = request.mock.calls;
  const [path, options] = call.arguments;
  assert.equal(path, "/upload");
  assert.equal(options.method, "POST");
  assert.equal(options.headers["Upload-Draft-Interop-Version"], "11");
  assert.equal(
    options.headers["Upload-Path"],
    "trip%20photos%2Fcaf%C3%A9%2B%25.jpg",
  );
  assert.equal(request.mock.callCount(), 1);
});

test("large block reads take turns across concurrent fingerprints", async (context) => {
  const block = 4 * 1024 * 1024;
  let active = 0;
  let peak = 0;
  const sizes = [];
  const read = Blob.prototype.arrayBuffer;
  context.mock.method(Blob.prototype, "arrayBuffer", async function () {
    sizes.push(this.size);
    peak = Math.max(peak, ++active);
    try {
      return await read.call(this);
    } finally {
      active--;
    }
  });
  context.mock.method(
    globalThis,
    "fetch",
    () => new Response(null, { status: 412 }),
  );
  const file = new File([new Uint8Array(block * 2)], "example");
  await Promise.all(["first", "second"].map(async (path) => {
    const item = { file, path, url };
    await assert.rejects(
      uploadFile(item, { signal: new AbortController().signal }),
      /HTTP 412/,
    );
    assert.match(item.key, /^upload:v2:/);
  }));
  assert.deepEqual(sizes, Array(4).fill(block));
  assert.equal(peak, 1);
});

test("very large fingerprints fold the digest list at 64 KiB", async (context) => {
  const block = 4 * 1024 * 1024;
  const sizes = [];
  // Model the file geometry without allocating a multi-gigabyte fixture.
  const file = {
    size: 2_049 * block,
    slice: () => ({ size: block, arrayBuffer: () => new ArrayBuffer(1) }),
  };
  context.mock.method(crypto.subtle, "digest", (_algorithm, data) => {
    if (data.byteLength > 1) sizes.push(data.byteLength);
    return new ArrayBuffer(32);
  });
  context.mock.method(
    globalThis,
    "fetch",
    () => new Response(null, { status: 412 }),
  );
  const item = { file, path: "large", url };
  await assert.rejects(
    uploadFile(item, { signal: new AbortController().signal }),
    /HTTP 412/,
  );
  assert.match(item.key, /^upload:v3:/);
  assert.deepEqual(sizes, [65_536, 64]);
});

test("a callback error cannot discard progress using an unrelated response", async (context) => {
  const item = pendingUpload();
  const error = new Error("Progress callback failed");
  error.response = new Response(null, { headers: { "Upload-Complete": "?1" } });
  context.mock.method(globalThis, "fetch", () =>
    new Response(null, {
      headers: { "Upload-Offset": "1", "Upload-Complete": "?0" },
    }));

  const pending = uploadFile(item, {
    signal: new AbortController().signal,
    onProgress() {
      throw error;
    },
  });
  await assert.rejects(pending, (reason) => reason === error);
  assert.equal(item.url, url);
});

test("an HTTP error reporting completion clears progress without retrying", async (context) => {
  const item = pendingUpload();
  const request = context.mock.method(
    globalThis,
    "fetch",
    () =>
      new Response(null, {
        status: 409,
        headers: { "Upload-Complete": "?1" },
      }),
  );

  await assert.rejects(
    uploadFile(item, { signal: new AbortController().signal }),
    /HTTP 409/,
  );
  assert.equal(request.mock.callCount(), 1);
  assert.equal(item.url, null);
});

test("cancellation honors Retry-After and keeps the URL until success", async (context) => {
  const item = pendingUpload();
  const requests = [];
  const waits = [];
  context.mock.method(globalThis, "setTimeout", (callback, delay) => {
    waits.push(delay);
    queueMicrotask(callback);
  });
  context.mock.method(globalThis, "fetch", (path, { method }) => {
    requests.push([method, path]);
    if (requests.length === 1) {
      return new Response(null, {
        status: 503,
        headers: { "Retry-After": "7" },
      });
    }
    return new Response(null, { status: 204 });
  });

  await cancelUpload(item);
  assert.deepEqual(waits, [7_000]);
  assert.deepEqual(requests, Array(2).fill(["DELETE", `${url}/partial`]));
  assert.equal(item.url, null);
});

test("aborting a retry wait stops further requests", async (context) => {
  const controller = new AbortController();
  const waiting = Promise.withResolvers();
  const request = context.mock.method(globalThis, "fetch", () => {
    throw new TypeError("Offline");
  });

  const pending = uploadFile(pendingUpload(), {
    signal: controller.signal,
    onRetry: waiting.resolve,
  });
  assert.equal(await waiting.promise, 1_000);
  controller.abort();
  await assert.rejects(pending, { name: "AbortError" });
  assert.equal(request.mock.callCount(), 1);
});

test("a smaller append limit resends the same offset in smaller chunks", async (context) => {
  const item = pendingUpload();
  const chunks = [];
  context.mock.method(globalThis, "setTimeout", (callback) => queueMicrotask(callback));
  context.mock.method(
    globalThis,
    "fetch",
    (_path, { method, headers, body }) => {
      if (method === "HEAD") {
        return new Response(null, {
          headers: { "Upload-Offset": "0", "Upload-Complete": "?0" },
        });
      }
      chunks.push([
        headers["Upload-Offset"],
        body.size,
        headers["Upload-Complete"],
      ]);
      if (chunks.length === 1) {
        return new Response(null, {
          status: 413,
          headers: { "Upload-Limit": "max-append-size=2" },
        });
      }
      return new Response(null, {
        headers: { "Upload-Complete": headers["Upload-Complete"] },
      });
    },
  );
  await uploadFile(item, { signal: new AbortController().signal });
  assert.deepEqual(chunks, [["0", 3, "?1"], ["0", 2, "?0"], ["2", 1, "?1"]]);
  assert.equal(item.url, null);
});

test("a retry honors limits learned from a conflict even if HEAD omits them", async (context) => {
  const item = pendingUpload();
  const chunks = [];
  context.mock.method(globalThis, "setTimeout", (callback) => queueMicrotask(callback));
  context.mock.method(globalThis, "fetch", (_path, { method, headers, body }) => {
    assert.equal(headers["Upload-Draft-Interop-Version"], "11");
    if (method === "HEAD") {
      return new Response(null, { headers: { "Upload-Offset": "0", "Upload-Complete": "?0" } });
    }
    chunks.push(body.size);
    if (chunks.length === 1) {
      return new Response(null, {
        status: 409,
        headers: { "Upload-Complete": "?0", "Upload-Limit": "min-append-size=2, max-append-size=2" },
      });
    }
    return new Response(null, { headers: { "Upload-Complete": headers["Upload-Complete"] } });
  });
  await uploadFile(item, { signal: new AbortController().signal });
  assert.deepEqual(chunks, [3, 2, 1]);
});

test("a 413 can acknowledge bytes before reducing the append limit", async (context) => {
  const item = pendingUpload();
  const offsets = [];
  context.mock.method(globalThis, "setTimeout", (callback) => queueMicrotask(callback));
  context.mock.method(globalThis, "fetch", (_path, { method, headers }) => {
    if (method === "HEAD") {
      return new Response(null, { headers: { "Upload-Offset": offsets.length ? "1" : "0" } });
    }
    offsets.push(headers["Upload-Offset"]);
    if (offsets.length === 1) {
      return new Response(null, {
        status: 413,
        headers: { "Upload-Complete": "?0", "Upload-Offset": "1", "Upload-Limit": "max-append-size=2" },
      });
    }
    return new Response(null, { headers: { "Upload-Complete": headers["Upload-Complete"] } });
  });
  await uploadFile(item, { signal: new AbortController().signal });
  assert.deepEqual(offsets, ["0", "1"]);
});

test("a larger HEAD limit cannot undo a 413 reduction or reset the retry budget", async (context) => {
  const item = { ...pendingUpload(), file: new File(["abcdef"], "file.txt") };
  const waits = [];
  const sizes = [];
  context.mock.method(globalThis, "setTimeout", (callback, delay) => {
    waits.push(delay);
    queueMicrotask(callback);
  });
  context.mock.method(globalThis, "fetch", (_path, { method, body }) => {
    if (method === "HEAD") {
      return new Response(null, { headers: { "Upload-Offset": "0", "Upload-Limit": "max-append-size=6" } });
    }
    sizes.push(body.size);
    return new Response(null, {
      status: 413,
      headers: { "Upload-Limit": `max-append-size=${body.size - 1}`, "Retry-After": "3" },
    });
  });
  await assert.rejects(uploadFile(item, { signal: new AbortController().signal }), /File too large/);
  assert.deepEqual(sizes, [6, 5, 4, 3, 2]);
  assert.deepEqual(waits, [3_000, 3_000, 5_000, 10_000]);
});

test("a completed response to a nonfinal PATCH never resumes that URL", async (context) => {
  const item = pendingUpload();
  const request = context.mock.method(globalThis, "fetch", (_path, { method }) =>
    new Response(null, {
      headers: method === "HEAD"
        ? { "Upload-Offset": "0", "Upload-Limit": "max-append-size=1" }
        : { "Upload-Complete": "?1" },
    }));
  await assert.rejects(uploadFile(item, { signal: new AbortController().signal }), /progress/);
  assert.equal(request.mock.callCount(), 2);
  assert.equal(item.url, null);
});
