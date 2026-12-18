# Ravel

Drag and drop files or folders. Resume interrupted uploads, even after a reload.
Built with [Roda](https://roda.jeremyevans.net/) and JavaScript.

## Run locally

```sh
bundle install
bundle exec falcon serve --bind http://localhost:9292
```

Open [localhost:9292](http://localhost:9292), drop files or folders and select
**Upload**. To resume after a reload, add the same files and select **Upload**
again. **Clear** cancels unfinished uploads and keeps completed files.

**Keep Ravel on localhost.** There’s no authentication. Anyone with an upload
URL can delete the file.

## Draft compatibility

Ravel implements [Resumable Uploads for HTTP, draft 16][draft] (interop version 11).
It adds `Upload-Path` for relative paths and `DELETE /upload/:id/partial` to
cancel an upload without risking a completed file.

### Departures from draft recommendations

- A busy upload returns `503` with `Retry-After: 1`. The active request continues.
- After a `413`, the browser retries only if the server advertises a smaller append limit.
- Ravel pauses after four retries. Even when it can’t resume, it keeps
  partial uploads until you clear them or they expire.
- A random URL grants access to each upload. The browser accepts only same-origin URLs.

## Configuration

| Environment variable | Default | Purpose |
| --- | --- | --- |
| `UPLOAD_DIR` | `uploads/` | Private inbox outside `public/` |
| `UPLOAD_CONCURRENCY` | 16 | Simultaneous uploads per tab |
| `UPLOAD_MAX_AGE` | 86400 | Seconds before an idle partial upload expires |
| `UPLOAD_MAX_BYTES` | 999,999,999,999,999 | Maximum bytes per file |
| `UPLOAD_MAX_TOTAL_BYTES` | Unlimited | Maximum bytes across the inbox |

Ravel preserves folder paths and numbers duplicate filenames. The inbox
must support hard links. Leave `.partial/` in place for resumable uploads.

## Development

```sh
bundle exec standardrb
bundle exec rake
deno lint public/js test/*.mjs
node --test test/*.mjs
```

The upload form adapts [MDN’s file drag-and-drop example][mdn].
The idea for Ravel came from [simonneutert/roda-drag-and-drop][inspiration].

[draft]: https://www.ietf.org/archive/id/draft-ietf-httpbis-resumable-upload-16.html
[mdn]: https://developer.mozilla.org/en-US/docs/Web/API/HTML_Drag_and_Drop_API/File_drag_and_drop
[inspiration]: https://github.com/simonneutert/roda-drag-and-drop
