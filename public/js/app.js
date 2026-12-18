import { droppedFiles, fileItem } from "./files.js";
import { cancelUpload, hasSavedUploads, RetriesExhausted, uploadFile } from "./uploads.js";

const dropZone = document.getElementById("drop-zone");
const queueList = document.getElementById("preview");
const fileInput = /** @type {HTMLInputElement} */ (document.getElementById("file-input"));
const folderInput = /** @type {HTMLInputElement} */ (document.getElementById("folder-input"));
const uploadStatus = /** @type {HTMLOutputElement} */ (document.getElementById("upload-status"));
const dropError = document.getElementById("drop-error");
const clearButton = /** @type {HTMLButtonElement} */ (document.getElementById("clear-btn"));
const uploadButton = /** @type {HTMLButtonElement} */ (document.getElementById("upload-btn"));
const fileCountLabel = document.getElementById("file-count");
const uploadForm = /** @type {HTMLFormElement} */ (document.getElementById("upload-form"));

const QUEUE_CONCURRENCY = Number(uploadForm.dataset.concurrency);

const queue = [];
let queueController = new AbortController();
let activeBatch = null;

function setStatus(item, state, message) {
  item.row.dataset.state = state;
  item.statusElement.textContent = message;
}

function fileCount(count) {
  return count === 1 ? "1 file" : `${count} files`;
}

function showHint(control, id, visible) {
  document.getElementById(id).hidden = !visible;
  if (visible) control.setAttribute("aria-describedby", id);
  else control.removeAttribute("aria-describedby");
}

function updateQueue() {
  const count = queue.length;
  const complete = count > 0 && queue.every((item) => item.done);
  fileCountLabel.hidden = count < 2;
  fileCountLabel.textContent = complete ? `${fileCount(count)} uploaded` : fileCount(count);
  uploadButton.hidden = complete;
  showHint(dropZone, "upload-hint", !count && hasSavedUploads());
  showHint(clearButton, "clear-hint", !!activeBatch || queue.some((item) => !item.done && item.upload.url));
}

function createQueueItem({ file, path }) {
  const row = document.createElement("li");
  const pathLabel = document.createElement("bdi");
  const statusElement = document.createElement("span");
  row.dataset.state = "queued";
  pathLabel.textContent = path;
  statusElement.className = "status";
  statusElement.textContent = "Ready";
  row.append(pathLabel, " ", statusElement);

  const upload = {
    file,
    path,
    key: undefined,
    url: null,
    limits: {},
  };
  return { upload, row, statusElement, done: false };
}

function addFiles(files) {
  if (!files.length) return;
  dropError.textContent = "";
  const rows = document.createDocumentFragment();
  for (const file of files) {
    const item = createQueueItem(file);
    rows.append(item.row);
    queue.push(item);
  }
  queueList.append(rows);
  updateQueue();
  uploadStatus.value = `${fileCount(files.length)} added.`;
}

async function handleDrop(event) {
  event.preventDefault();
  dropZone.classList.remove("drag-active");
  const { dataTransfer } = event;
  const { signal } = queueController;

  try {
    const files = await droppedFiles(dataTransfer, signal);
    if (!signal.aborted) addFiles(files);
  } catch (error) {
    if (signal.aborted) return;
    console.error(error);
    dropError.textContent =
      "Couldn’t read those files. Use “Choose files” to try again.";
  }
}

function highlightDropZone(event) {
  if (!event.dataTransfer.types.includes("Files")) return;
  event.preventDefault();
  event.dataTransfer.dropEffect = "copy";
  dropZone.classList.add("drag-active");
}

function preventFileNavigation(event) {
  if (!event.defaultPrevented && event.dataTransfer.types.includes("Files")) {
    event.preventDefault();
  }
}

function markDone(item) {
  item.done = true;
  item.upload.file = null;
  item.upload.key = null;
  setStatus(item, "done", "Uploaded");
}

async function uploadItem(item, signal) {
  const { upload } = item;
  const { size } = upload.file;
  const { maxBytes } = uploadForm.dataset;
  if (maxBytes && size > Number(maxBytes)) {
    setStatus(item, "error", "File too large.");
    return;
  }

  setStatus(item, "checking", "Checking file…");
  try {
    await uploadFile(upload, {
      action: uploadForm.action,
      signal,
      onProgress(offset) {
        const status = offset
          ? `Resuming at ${offset.toLocaleString()} of ${size.toLocaleString()} bytes`
          : "Uploading…";
        setStatus(item, "uploading", status);
      },
      onRetry(delay) {
        const seconds = Math.ceil(delay / 1_000);
        const unit = seconds === 1 ? "second" : "seconds";
        setStatus(item, "retrying", `Retrying in ${seconds} ${unit}…`);
      },
    });
    markDone(item);
  } catch (error) {
    signal.throwIfAborted();
    if (error instanceof RetriesExhausted) {
      setStatus(item, "paused", "Paused");
      throw error;
    }
    setStatus(item, "error", error.message);
  }
}

// Several rows can refer to the same resumable upload.
async function cancelPendingUploads(items) {
  const uploadsByUrl = new Map();
  for (const item of items) {
    if (item.done || !item.upload.url) continue;
    setStatus(item, "cancelling", "Cancelling…");
    uploadsByUrl.set(item.upload.url, item);
  }

  const failedUrls = new Set();
  await runQueue(uploadsByUrl, async ({ upload }) => {
    try {
      await cancelUpload(upload);
    } catch {
      failedUrls.add(upload.url);
    }
  });
  return failedUrls;
}

async function clearQueue() {
  const pending = queue.splice(0);
  queueController.abort();
  queueController = new AbortController();

  // Wait for aborted transfers to release their Web Locks.
  await activeBatch;
  const failedUrls = await cancelPendingUploads(pending);
  let failedRows = 0;
  for (const item of pending) {
    if (failedUrls.has(item.upload.url)) {
      failedRows++;
      queue.push(item);
      setStatus(item, "error", "Couldn’t cancel. Select “Clear” to retry.");
    } else {
      item.row.remove();
    }
  }
  if (failedRows) {
    uploadStatus.value = `Couldn’t cancel ${fileCount(failedRows)}. Select “Clear” to retry.`;
  } else if (!queue.length) {
    uploadStatus.value = "Selection cleared.";
  }
}

async function handleClear() {
  clearButton.disabled = true;
  uploadButton.disabled = true;
  showHint(uploadButton, "pause-hint", false);
  dropError.textContent = "";
  try {
    await clearQueue();
    fileInput.focus();
  } finally {
    clearButton.disabled = false;
    uploadButton.disabled = false;
    updateQueue();
  }
}

async function runQueue(items, processItem, signal) {
  // Workers share a single pass. A busy path's worker takes its later rows
  // in order, leaving other workers free to start unrelated files.
  const pending = items.values();
  const activePaths = new Map();
  let failure;

  async function worker() {
    for (const item of pending) {
      if (signal?.aborted || failure) return;
      const { path } = item.upload;
      const waiting = activePaths.get(path);
      if (waiting) {
        waiting.push(item);
        continue;
      }

      const group = [item];
      activePaths.set(path, group);
      try {
        for (const row of group) {
          if (signal?.aborted || failure) return;
          await processItem(row);
        }
      } catch (error) {
        failure ??= error;
        return;
      } finally {
        activePaths.delete(path);
      }
    }
  }

  const workerCount = Math.min(items.size ?? items.length, QUEUE_CONCURRENCY);
  await Promise.all(Array.from({ length: workerCount }, worker));
  if (failure) throw failure;
}

async function uploadQueue(signal) {
  const pending = queue.filter((item) => !item.done);
  let uploaded = 0;
  let failed = 0;
  let paused = false;
  uploadStatus.value = `Uploading ${fileCount(pending.length)}.`;
  try {
    await runQueue(pending, async (item) => {
      await uploadItem(item, signal);
      if (item.done) uploaded++;
      else failed++;
    }, signal);
  } catch (error) {
    if (signal.aborted) return;
    paused = true;
    console.error(error);
  }
  if (signal.aborted) return;

  const summary = [];
  if (uploaded) summary.push(`${fileCount(uploaded)} uploaded.`);
  if (failed) summary.push(`${fileCount(failed)} failed. Check the file list for details.`);
  if (paused) {
    showHint(uploadButton, "pause-hint", true);
    summary.push("Paused. Select “Upload” to resume.");
  }
  uploadStatus.value = summary.join(" ");
}

async function handleSubmit(event) {
  event.preventDefault();
  if (activeBatch || clearButton.disabled || !queue.length) return;

  const { signal } = queueController;
  if (document.activeElement === uploadButton) queueList.focus();
  uploadButton.disabled = true;
  showHint(uploadButton, "pause-hint", false);
  showHint(clearButton, "clear-hint", true);
  try {
    activeBatch = uploadQueue(signal);
    await activeBatch;
  } finally {
    activeBatch = null;
    uploadButton.disabled = clearButton.disabled;
    updateQueue();
  }
}

dropZone.addEventListener("dragenter", highlightDropZone);
dropZone.addEventListener("dragover", highlightDropZone);
dropZone.addEventListener("dragleave", (event) => {
  if (!(event.relatedTarget instanceof Node && dropZone.contains(event.relatedTarget))) {
    dropZone.classList.remove("drag-active");
  }
});
dropZone.addEventListener("drop", handleDrop);

addEventListener("dragover", preventFileNavigation);
addEventListener("drop", preventFileNavigation);

if (typeof folderInput.webkitdirectory === "boolean") {
  folderInput.webkitdirectory = true;
} else {
  folderInput.closest("label").hidden = true;
}

// Reset the input so selecting the same file fires another change event.
for (const input of [fileInput, folderInput]) {
  input.addEventListener("change", () => {
    addFiles(Array.from(input.files, fileItem));
    input.value = "";
  });
}

clearButton.addEventListener("click", handleClear);
uploadForm.addEventListener("submit", handleSubmit);
updateQueue();
uploadForm.inert = false;
document.getElementById("upload-fallback").hidden = true;
