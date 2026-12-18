import * as fields from "./upload-fields.js";

// Resumable Uploads for HTTP, draft 16 (interop version 11).
// https://www.ietf.org/archive/id/draft-ietf-httpbis-resumable-upload-16.html
const INTEROP_HEADERS = { "Upload-Draft-Interop-Version": "11" };
const UPLOAD_URL_PATH = /^\/upload\/[\da-f]{8}(?:-[\da-f]{4}){3}-[\da-f]{12}$/i;
const RETRY_DELAYS = [1_000, 2_000, 5_000, 10_000];
const RETRYABLE_STATUSES = new Set([408, 409, 429, 500, 502, 503, 504]);
const MAX_TIMER_DELAY = 2_147_483_647;
const HASH_BLOCK_SIZE = 4 * 1024 * 1024;
const SHA256_BYTES = 32;
const HASHES_PER_BATCH = 2_048;
let hashQueue = Promise.resolve();

// Share one large block read per tab. Transfers still use every worker.
async function hashBlock(blob, signal) {
  signal.throwIfAborted();
  const data = await blob.arrayBuffer();
  signal.throwIfAborted();
  return new Uint8Array(await crypto.subtle.digest("SHA-256", data));
}

function queueHash(blob, signal) {
  if (blob.size <= 64 * 1024) return hashBlock(blob, signal);
  const pending = hashQueue.then(() => hashBlock(blob, signal));
  hashQueue = pending.then(() => {}, () => {});
  return pending;
}

// Files can share a path and size. Hash in 4 MiB blocks to limit memory use.
async function storageKey({ file, path }, signal) {
  if (!globalThis.crypto?.subtle || !navigator.locks) return null;

  const blocks = Math.ceil(file.size / HASH_BLOCK_SIZE);
  // Keep v2 fingerprints through 8 GiB. Above that, fold each full batch
  // into the first slot so the digest list never exceeds 64 KiB.
  const hashes = new Uint8Array(Math.min(blocks, HASHES_PER_BATCH) * SHA256_BYTES);
  let hashCount = 0;
  for (let block = 0; block < blocks; block++) {
    signal.throwIfAborted();
    if (hashCount === HASHES_PER_BATCH) {
      hashes.set(new Uint8Array(await crypto.subtle.digest("SHA-256", hashes)));
      hashCount = 1;
    }
    const start = block * HASH_BLOCK_SIZE;
    const hash = await queueHash(file.slice(start, start + HASH_BLOCK_SIZE), signal);
    hashes.set(hash, hashCount * SHA256_BYTES);
    hashCount++;
  }
  const batch = hashes.subarray(0, hashCount * SHA256_BYTES);
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", batch));
  const fingerprint = digest.toBase64?.() ??
    btoa(String.fromCharCode(...digest));
  const version = blocks > HASHES_PER_BATCH ? "v3" : "v2";
  return `upload:${version}:${path}:${file.size}:${fingerprint}`;
}

function storedUploadUrl(key) {
  if (!key) return null;
  try {
    const url = localStorage.getItem(key);
    return UPLOAD_URL_PATH.test(url) ? url : null;
  } catch {
    return null;
  }
}

export function hasSavedUploads() {
  if (!globalThis.crypto?.subtle || !navigator.locks) return false;
  try {
    const count = localStorage.length;
    for (let index = 0; index < count; index++) {
      const key = localStorage.key(index);
      if (/^upload:v[23]:/.test(key) && storedUploadUrl(key)) return true;
    }
  } catch {
    // The browser may block access to storage.
  }
  return false;
}

// Keep the URL in memory for retries without localStorage.
function saveUploadUrl(item, url) {
  const previous = item.url;
  item.url = url;
  const key = item.key;
  if (!key) return;
  try {
    if (url) localStorage.setItem(key, url);
    else if (localStorage.getItem(key) === previous) {
      localStorage.removeItem(key);
    }
  } catch (error) {
    console.warn("Couldn’t save upload progress.", error);
  }
}

function sleep(ms, signal) {
  signal?.throwIfAborted();
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => {
      signal?.removeEventListener("abort", cancel);
      resolve();
    }, ms);
    function cancel() {
      clearTimeout(timeout);
      reject(signal.reason);
    }
    signal?.addEventListener("abort", cancel, { once: true });
  });
}

class NetworkError extends Error {}
export class RetriesExhausted extends Error {}

class UploadHttpError extends Error {
  constructor(response, message) {
    const messages = {
      413: "File too large.",
      422: "Can’t save this path. Check the file and folder names.",
      507: "Inbox full. Free up space and try again.",
    };
    super(messages[response.status] ?? `${message} (HTTP ${response.status}).`);
    this.response = response;
    this.complete = fields.complete(response) === true;
    this.retryable = RETRYABLE_STATUSES.has(response.status);
  }
}

async function request(url, { headers = {}, ...options }) {
  try {
    return await fetch(url, {
      ...options,
      redirect: "manual",
      headers: { ...INTEROP_HEADERS, ...headers },
    });
  } catch (error) {
    if (!(error instanceof TypeError)) throw error;
    throw new NetworkError(error.message, { cause: error });
  }
}

// A zero minimum uses the normal backoff. A null minimum stops retries.
function minimumRetryDelay(error) {
  if (error instanceof NetworkError) return 0;
  if (!(error instanceof UploadHttpError) || error.complete) return null;
  const { response } = error;
  if (!error.retryable) return null;

  const after = response.headers.get("Retry-After");
  if (!after) return 0;
  const wait = /^\d+$/.test(after)
    ? Number(after) * 1_000
    : Date.parse(after) - Date.now();
  // Never retry sooner than requested if the delay exceeds the timer limit.
  return wait > MAX_TIMER_DELAY ? null : Math.max(0, wait || 0);
}

/** @param {{ signal?: AbortSignal, onRetry?: (delay: number) => void }} [options] */
async function withRetries(operation, options = {}) {
  const { signal, onRetry } = options;
  for (let attempt = 0;; attempt++) {
    signal?.throwIfAborted();
    try {
      return await operation();
    } catch (error) {
      signal?.throwIfAborted();
      const minimum = minimumRetryDelay(error);
      if (minimum === null) throw error;
      if (attempt === RETRY_DELAYS.length) {
        throw new RetriesExhausted(error.message, { cause: error });
      }
      const delay = Math.max(minimum, RETRY_DELAYS[attempt]);
      onRetry?.(delay);
      await sleep(delay, signal);
    }
  }
}

function applyLimits(response, item) {
  const limits = fields.limits(response);
  // A proxy can enforce a smaller append limit than the origin reports on HEAD.
  if (limits["max-append-size"] > item.limits?.["max-append-size"]) {
    delete limits["max-append-size"];
  }
  item.limits = { ...item.limits, ...limits };
  const {
    "max-size": maxSize,
    "min-size": minSize,
    "max-append-size": maxAppend,
    "min-append-size": minAppend,
  } = item.limits;
  if (item.file.size > maxSize) throw new Error("File too large.");
  if (item.file.size < minSize) throw new Error("File too small.");
  if (minAppend > maxAppend) {
    throw new Error("Inconsistent upload limits.");
  }
}

async function createUpload(item, { action, signal }) {
  const response = await request(action, {
    method: "POST",
    headers: {
      "Upload-Complete": "?0",
      "Upload-Length": String(item.file.size),
      "Upload-Path": encodeURIComponent(item.path),
    },
    signal,
  });
  if (!response.ok) {
    throw new UploadHttpError(response, "Couldn’t start the upload");
  }
  if (
    fields.complete(response) !== false || (fields.offset(response) ?? 0) !== 0
  ) {
    throw new Error("Invalid initial upload state.");
  }

  // Only accept Location URLs on this app's upload route.
  const location = response.headers.get("Location");
  const url = URL.parse(location, response.url);
  if (
    !url || url.origin !== globalThis.location.origin ||
    url.username || url.password || url.search || url.hash ||
    !UPLOAD_URL_PATH.test(url.pathname)
  ) {
    throw new Error("Invalid upload location.");
  }
  item.limits = {};
  saveUploadUrl(item, url.pathname);
  applyLimits(response, item);
  return { offset: 0, complete: false };
}

async function fetchUploadState(item, signal) {
  const response = await request(item.url, {
    method: "HEAD",
    cache: "no-store",
    signal,
  });
  if (response.status === 404 || response.status === 410) {
    saveUploadUrl(item, null);
    return null;
  }
  if (!response.ok) {
    throw new UploadHttpError(response, "Couldn’t check progress");
  }

  const offset = fields.offset(response);
  const complete = fields.complete(response);
  const size = item.file.size;
  if (
    offset === null || offset > size || (complete && offset !== size) ||
    (fields.length(response) ?? size) !== size
  ) {
    if (complete) saveUploadUrl(item, null);
    throw new Error("Invalid upload progress.");
  }
  if (!complete) applyLimits(response, item);
  return { offset, complete };
}

async function resumeOrCreateUpload(item, options) {
  // Another tab may have replaced an expired URL since our last attempt.
  const previousUrl = item.url;
  if (previousUrl) {
    const state = await fetchUploadState(item, options.signal);
    if (state) return state;
  }
  const savedUrl = storedUploadUrl(item.key);
  if (savedUrl && savedUrl !== previousUrl) {
    item.url = savedUrl;
    item.limits = {};
    const state = await fetchUploadState(item, options.signal);
    if (state) return state;
  }
  return createUpload(item, options);
}

// The server may need an empty final PATCH after the last byte.
async function appendUpload(item, { offset, signal }) {
  const size = item.file.size;
  while (true) {
    const end = Math.min(size, offset + (item.limits["max-append-size"] ?? size));
    const final = end === size;
    const response = await request(item.url, {
      method: "PATCH",
      headers: {
        "Content-Type": "application/partial-upload",
        "Upload-Complete": final ? "?1" : "?0",
        "Upload-Offset": String(offset),
      },
      body: item.file.slice(offset, end),
      signal,
    });
    if (!response.ok) {
      const error = new UploadHttpError(response, "Couldn’t send the file");
      if (response.status === 413 && !error.complete) {
        // A rejected request can still advance the offset. Retry through HEAD.
        error.retryable = fields.limits(response)["max-append-size"] < end - offset;
      }
      throw error;
    }
    const complete = fields.complete(response);
    if (complete !== final || (fields.offset(response) ?? end) !== end) {
      if (complete) saveUploadUrl(item, null);
      throw new Error("Invalid upload progress.");
    }
    if (final) return;
    applyLimits(response, item);
    offset = end;
  }
}

// Hold the lock across retries so another tab can't resume or cancel mid-transfer.
function withUploadLock(key, operation, options) {
  const run = () => withRetries(operation, options);
  if (!key) return run();
  return navigator.locks.request(key, { ifAvailable: true }, (lock) => {
    if (!lock) throw new Error("Uploading in another tab.");
    return run();
  });
}

async function transfer(item, options) {
  try {
    const { offset, complete } = await resumeOrCreateUpload(item, options);
    if (!complete) {
      options.onProgress?.(offset);
      await appendUpload(item, { offset, signal: options.signal });
    }
    saveUploadUrl(item, null);
  } catch (error) {
    if (error instanceof UploadHttpError) {
      if (error.complete) saveUploadUrl(item, null);
      else if (item.url) applyLimits(error.response, item);
    }
    throw error;
  }
}

export async function uploadFile(item, options) {
  const { signal } = options;
  item.path ??= item.file.name;
  if (item.key === undefined) {
    try {
      item.key = await storageKey(item, signal);
    } catch (error) {
      signal.throwIfAborted();
      throw new Error("Couldn’t read the file. Choose it again.", {
        cause: error,
      });
    }
  }
  signal.throwIfAborted();
  return withUploadLock(item.key, () => transfer(item, options), options);
}

export function cancelUpload(item) {
  return withUploadLock(item.key, async () => {
    const response = await request(`${item.url}/partial`, { method: "DELETE" });
    if (response.status !== 204) {
      throw new UploadHttpError(response, "Couldn’t cancel the upload");
    }
    saveUploadUrl(item, null);
  });
}
