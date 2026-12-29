// What the cdn.cyex.tv Worker does with one request (platform ADR 0037), as a pure function so
// it can be tested without Cloudflare: pass it on untouched, refuse it, or resize a picture.
//
// Only our own picture files are resized, only at listed widths, only to WebP or AVIF, and the
// origin request is built from the checked path on our own host: a client can't name another
// host, another bucket folder or a file outside the picture folders (no SSRF), and can't make
// unbounded variants (no cache or bill explosion).

/** The widths a picture can be asked for (`?w=`), in px. Smaller originals are never scaled up. */
export const WIDTHS = Object.freeze([
  16, 18, 20, 24, 28, 32, 36, 40, 48, 56, 64, 72, 80, 96, 112, 128, 144, 160, 192, 224, 256, 320,
  384, 448, 512, 640, 768, 1024,
]);

/** `?format=`: a fixed format, or `auto` (AVIF when the browser says it takes it, else WebP). */
export const FORMATS = Object.freeze(['webp', 'avif', 'auto']);

/** The query parameters this Worker reads. Any other one is refused. */
const PARAMS = new Set(['w', 'format']);

/**
 * A picture file the CDN serves: an emote's or a badge's or paint's, under its 64-hex sha256
 * folder, by its plain file name (`2x.webp`, `128_static.avif`, `original.webp`).
 */
const PICTURE = /^\/(emotes|cosmetics\/badges|cosmetics\/paints)\/([0-9a-f]{64})\/([0-9A-Za-z_]{1,32})\.(webp|avif)$/;

/**
 * The one file of a picture that every size of it is made from, whichever file was named: each
 * source, width and format is billed, and a picture has over a dozen files. `4x.webp` is the
 * largest every emote has; a badge or paint without its 512 px file is served as it is.
 */
export const SOURCES = Object.freeze({
  emotes: '4x.webp',
  'cosmetics/badges': '512.webp',
  'cosmetics/paints': '512.webp',
});

/** A long, immutable cache: the path is content-addressed and a width never changes its pixels. */
export const IMMUTABLE = 'public, max-age=31536000, immutable';

/**
 * Decides what to do.
 * @param {string} rawUrl the request URL
 * @param {string} method the request method
 * @param {(name: string) => string | null} header a request header, by lower-case name
 * @param {string} host our CDN host (`cdn.cyex.tv`): the only origin ever fetched
 * @returns {{ action: 'pass' }
 *   | { action: 'refuse', status: number, message: string }
 *   | { action: 'resize', origin: string, file: string, cacheKey: string, width: number, format: 'webp' | 'avif', still: boolean, varyAccept: boolean }}
 */
export function plan(rawUrl, method, header, host) {
  // The resizer fetches the original through this zone; that request must go straight to the
  // origin, or it would loop through this Worker.
  if (/image-resizing/i.test(header('via') ?? '')) return { action: 'pass' };
  // No query: exactly what the CDN did before this Worker. With one that isn't ours the file would
  // be kept under a second address, which nothing clears when the picture is removed.
  if (!rawUrl.includes('?')) return { action: 'pass' };
  let url;
  try {
    url = new URL(rawUrl);
  } catch {
    return { action: 'refuse', status: 400, message: 'bad url' };
  }
  if (method !== 'GET' && method !== 'HEAD') return { action: 'refuse', status: 405, message: 'method not allowed' };
  if (url.hostname !== host) return { action: 'refuse', status: 400, message: 'wrong host' };
  const keys = [...url.searchParams.keys()];
  if (keys.some((k) => !PARAMS.has(k))) return { action: 'refuse', status: 400, message: 'unknown parameter: only w and format' };
  if (keys.filter((k) => k === 'w').length > 1 || keys.filter((k) => k === 'format').length > 1)
    return { action: 'refuse', status: 400, message: 'repeated parameter' };
  // `pathname` is already normalised by URL (no `..`); the pattern takes only plain names anyway.
  const picture = PICTURE.exec(url.pathname);
  if (!picture) return { action: 'refuse', status: 400, message: 'only picture files can be resized' };
  const [, folder, sha, name, extension] = picture;

  const rawW = url.searchParams.get('w');
  if (rawW === null) return { action: 'refuse', status: 400, message: 'w is missing' };
  if (!/^[1-9][0-9]{0,3}$/.test(rawW)) return { action: 'refuse', status: 400, message: 'w is a whole number of px' };
  const width = Number(rawW);
  if (!WIDTHS.includes(width)) return { action: 'refuse', status: 400, message: `w is one of ${WIDTHS.join(', ')}` };
  const rawFormat = url.searchParams.get('format') ?? extension;
  if (!FORMATS.includes(rawFormat)) return { action: 'refuse', status: 400, message: 'format is webp, avif or auto' };
  const varyAccept = rawFormat === 'auto';
  const format = varyAccept ? (/\bimage\/avif\b/i.test(header('accept') ?? '') ? 'avif' : 'webp') : rawFormat;
  const still = name.endsWith('_static');
  const origin = `https://${host}/${folder}/${sha}/${SOURCES[folder]}`;
  // One cache entry per picture, width, resolved format and still frame: the sha in the path makes
  // it immutable.
  const cacheKey = `${origin}?w=${width}&format=${format}${still ? '&still=1' : ''}`;
  return { action: 'resize', origin, file: `https://${host}${url.pathname}`, cacheKey, width, format, still, varyAccept };
}
