export function fileItem(file) {
  return { file, path: file.webkitRelativePath || file.name };
}

async function* walkEntry(entry, signal) {
  signal.throwIfAborted();
  if (entry.isFile) {
    const file = await new Promise((resolve, reject) => {
      entry.file(resolve, reject);
    });
    signal.throwIfAborted();
    yield { file, path: entry.fullPath.slice(1) };
    return;
  }

  const reader = entry.createReader();
  // An empty batch marks the end of the directory.
  while (true) {
    signal.throwIfAborted();
    const entries = await new Promise((resolve, reject) => {
      reader.readEntries(resolve, reject);
    });
    signal.throwIfAborted();
    if (!entries.length) return;
    for (const child of entries) yield* walkEntry(child, signal);
  }
}

export async function droppedFiles(dataTransfer, signal) {
  // Capture every item before the browser restricts access after the first await.
  const entries = Array.from(dataTransfer.items, (item) => {
    const entry = item.webkitGetAsEntry?.();
    return entry?.isDirectory ? entry : item.getAsFile() ?? entry;
  }).filter(Boolean);

  if (!entries.length) return Array.from(dataTransfer.files, fileItem);

  const files = [];
  for (const entry of entries) {
    if (entry instanceof File) {
      files.push(fileItem(entry));
    } else {
      for await (const child of walkEntry(entry, signal)) files.push(child);
    }
  }
  return files;
}
