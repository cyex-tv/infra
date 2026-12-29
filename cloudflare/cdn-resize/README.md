# cdn.cyex.tv resize Worker

Resizes emote, badge and paint pictures on request: `https://cdn.cyex.tv/emotes/<sha256>/4x.webp?w=48&format=auto`.
The decision is platform ADR 0037; the owner's steps to enable it are in
[`docs/setup/owner-steps.md`](https://github.com/cyex-tv/platform/blob/main/docs/setup/owner-steps.md) in cyex-tv/platform.

- Without a query a request passes through untouched: the fixed files (`1x.webp`, `128.webp`, …) work as before.
- `w`: one of 16, 18, 20, 24, 28, 32, 36, 40, 48, 56, 64, 72, 80, 96, 112, 128, 144, 160, 192, 224, 256, 320, 384, 448, 512, 640, 768, 1024. Never scaled up.
- `format`, next to `w`: `webp`, `avif` or `auto` (AVIF when `Accept` has `image/avif`, else WebP; the answer then varies by `Accept`). Default: the file's own.
- Whichever file of a picture is named, its sizes are made from one: `4x.webp` of an emote, `512.webp` of a badge or paint. A `_static` name gives a still frame. So a picture has at most 28 widths × 2 formats, and as many still ones, to be billed.
- When no size can be made (the month's transformations are used up, the picture lacks that file), the answer is the named file as it is, cached for 5 minutes.
- Only `/emotes/<sha256>/<name>.(webp|avif)` and `/cosmetics/(badges|paints)/<sha256>/<name>.(webp|avif)`, only `GET` and `HEAD`. Any other query is a 400: the file would be kept under a second address that a takedown doesn't clear. The origin is always `cdn.cyex.tv` plus the checked path, so a client can't point it elsewhere.
- Cached at the edge for a year (`immutable`), one entry per picture, width and format: the sha in the path means the pixels never change.

Tests (Node 20 or later, no packages): `cd cloudflare/cdn-resize && npm test`.
