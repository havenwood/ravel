import assert from "node:assert/strict";
import test from "node:test";
import { droppedFiles } from "../public/js/files.js";

function directory(...batches) {
  return {
    isDirectory: true,
    createReader: () => ({
      readEntries: (resolve) => resolve(batches.shift() ?? []),
    }),
  };
}

function entry(fullPath) {
  const file = new File([], fullPath.split("/").at(-1));
  return { isFile: true, fullPath, file: (resolve) => resolve(file) };
}

test("a mixed drop captures all items before walking nested directory batches", async () => {
  const folder = directory(
    [directory([entry("/photos/trip/sunset.jpg")])],
    [entry("/photos/map.png")],
  );
  let readable = true;
  const items = [
    { webkitGetAsEntry: () => folder },
    { getAsFile: () => readable ? new File([], "note.txt") : null },
  ];
  const pending = droppedFiles({ items }, new AbortController().signal);
  readable = false;
  const files = await pending;
  assert.deepEqual(files.map(({ path }) => path), [
    "photos/trip/sunset.jpg",
    "photos/map.png",
    "note.txt",
  ]);
});

test("aborting a drop stops traversal during a pending read", async () => {
  const controller = new AbortController();
  const read = Promise.withResolvers();
  const folder = directory();
  folder.createReader = () => ({ readEntries: (resolve) => read.promise.then(resolve) });
  const items = [{ webkitGetAsEntry: () => folder }];
  const pending = droppedFiles({ items }, controller.signal);
  controller.abort();
  read.resolve([]);
  await assert.rejects(pending, { name: "AbortError" });
});

test("the file list fallback keeps folder-relative paths", async () => {
  const file = new File([], "cat.jpg");
  file.webkitRelativePath = "photos/cat.jpg";
  const drop = { items: [], files: [file] };
  const files = await droppedFiles(drop, new AbortController().signal);
  assert.deepEqual(files, [{ file, path: "photos/cat.jpg" }]);
});
