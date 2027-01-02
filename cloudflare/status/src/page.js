// The status page as one HTML string: no script, nothing loaded from elsewhere, all text escaped.
//
// renderPage(status, notes): `status` as readStatus answers it (store.js), `notes` the content of
// notes.json, newest first as written: [{ "at": ISO time, "title": optional, "text": "..." }].
//
// STYLE is exactly the text of the one <style> element, for its CSP hash. The page needs
// style-src for that hash and img-src data: for the icon, nothing else.

/** A day shows as slow from this many slow minutes; one slow answer alone doesn't mark it. */
const SLOW_DAY_MINUTES = 5;
/** A day shows as down from this many down minutes; fewer (a redeploy can cost one) show as slow. */
const DOWN_DAY_MINUTES = 3;

export const STYLE = `
:root { color-scheme: dark light;
  --bg: #08090c; --surface: #101217; --border: rgb(255 255 255 / .08); --strong: rgb(255 255 255 / .16);
  --text: #eceef3; --muted: #9ba1ad; --dim: #868c98; --accent: #145aff; --accent-text: #b4c2e2;
  --ink: #e8e8ea; --lit: #cfdcff; --core: transparent; --none: #6b717d;
  --up: #33d68f; --slow: #ffb545; --down: #ff6b6b; --pad: max(20px, env(safe-area-inset-left, 0px), env(safe-area-inset-right, 0px)); }
@media (prefers-color-scheme: light) { :root {
  --bg: #ffffff; --surface: #f6f7f9; --border: rgb(13 15 20 / .1); --strong: rgb(13 15 20 / .2);
  --text: #0d0f14; --muted: #555b66; --dim: #636975; --accent: #14e6ff; --accent-text: #2f4f63;
  --ink: #1b1c20; --lit: #c8f8ff; --core: #0e9fb3; --none: #80868f;
  --up: #0a6b41; --slow: #844e00; --down: #a82b26; } }
@media (prefers-contrast: more) { :root { --border: var(--strong); --dim: var(--muted); } .halo, .inkglow, .midfill { display: none; } }
*, *::before, *::after { box-sizing: border-box; }
html { background: var(--bg); -webkit-text-size-adjust: 100%; scrollbar-gutter: stable; }
body { margin: 0; min-height: 100svh; display: flex; flex-direction: column; color: var(--text); background: var(--bg);
  font: 400 15px/1.5 'Geist', system-ui, 'Segoe UI', sans-serif; overflow-wrap: anywhere; -webkit-font-smoothing: antialiased; }
a { color: inherit; text-decoration: none; }
:focus-visible { outline: 2px solid var(--text); outline-offset: 2px; }
.sr { position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0 0 0 0); white-space: nowrap; }
.wrap { width: 100%; padding-inline: var(--pad); }
.top { position: sticky; top: 0; z-index: 1; background: var(--bg); border-bottom: 1px solid var(--border); padding-top: env(safe-area-inset-top, 0px); }
.top .wrap { display: flex; align-items: center; justify-content: space-between; gap: 16px; height: 56px; }
.start { display: flex; align-items: center; gap: 20px; }
.brand { display: inline-flex; align-items: center; gap: 9px; min-height: 44px; font-size: 16px; font-weight: 600; letter-spacing: -.01em; }
.wm { display: inline-flex; align-items: flex-start; line-height: 1; white-space: nowrap; }
.tv { margin: -.04em 0 0 .05em; font-size: .62em; font-weight: 700; letter-spacing: 0; color: var(--accent-text); }
.here { font-size: 14px; font-weight: 700; }
.site { display: inline-flex; align-items: center; min-height: 44px; font-size: 14px; font-weight: 500; color: var(--muted); }
.mark { display: block; flex: none; overflow: visible; }
.mark rect { fill: none; }
.mark .ink { stroke: var(--ink); }
.mark .mid, .mark .halo { stroke: var(--accent); }
.mark .halo { opacity: .9; }
.mark .inkglow { fill: var(--ink); opacity: .2; }
.mark .midfill { fill: var(--lit); opacity: .85; }
.mark .core { stroke: var(--core); }
@media (prefers-color-scheme: light) { .mark .inkglow { display: none; } .mark .halo { opacity: .75; } }
main { flex: 1; padding-block: 20px 48px; }
h1, h2, h3 { margin: 0; font-weight: 600; line-height: 1.25; letter-spacing: -.02em; text-wrap: balance; }
h1 { font-size: clamp(24px, 1.2vw + 18px, 28px); }
h2 { font-size: 22px; margin: 40px 0 12px; }
h3 { font-size: 16px; }
p { margin: 0; }
.overall { display: flex; gap: 14px; align-items: flex-start; padding: 16px; border: 1px solid var(--border); border-radius: 6px;
  background: color-mix(in srgb, var(--tone) 12%, var(--bg)); }
.overall .icon { width: 28px; height: 28px; margin-top: 2px; }
.overall p { margin-top: 4px; color: var(--muted); }
.up { --tone: var(--up); } .slow { --tone: var(--slow); } .down { --tone: var(--down); } .unknown { --tone: var(--none); }
.icon { flex: none; width: 16px; height: 16px; fill: none; stroke: var(--tone); stroke-width: 2; stroke-linecap: round; stroke-linejoin: round; }
.sheet { margin: 0; padding: 0; list-style: none; border: 1px solid var(--border); border-radius: 6px; background: var(--surface); }
.sheet > li { padding: 14px 16px; min-width: 0; }
.sheet > li + li { border-top: 1px solid var(--border); }
.head { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 4px 16px; }
.state { display: inline-flex; align-items: center; gap: 6px; font-weight: 500; }
.days { display: grid; grid-template-columns: repeat(90, minmax(0, 1fr)); gap: 1px; height: 32px; margin: 10px 0 6px; padding: 0; list-style: none; }
@media (min-width: 720px) { .days { gap: 2px; } }
.days li { position: relative; min-width: 0; }
.days li::before, .days li::after { position: absolute; left: 0; right: 0; bottom: 0; background: var(--tone); }
.days li::after { content: ''; top: 0; }
.days li.slow::after { top: 35%; }
.days li.down::before { content: ''; top: 0; bottom: 62%; }
.days li.down::after { top: 62%; }
.days li.unknown::after { top: auto; height: 4px; }
.days li.partial::before, .days li.partial::after, .legend span span.partial::after {
  background: repeating-linear-gradient(to top, var(--tone) 0 3px, transparent 3px 6px); }
.scale { display: flex; flex-wrap: wrap; justify-content: space-between; gap: 0 12px; font-size: 13px; color: var(--dim); font-variant-numeric: tabular-nums; }
@media (max-width: 479.98px) { .scale span:nth-child(2) { order: 1; width: 100%; } }
.legend { display: flex; flex-wrap: wrap; gap: 4px 20px; margin: 10px 0 0; padding: 0; list-style: none; font-size: 13px; color: var(--muted); }
.legend li { display: inline-flex; align-items: center; gap: 8px; }
.legend .days { display: block; width: 6px; height: 16px; margin: 0; }
.legend .days span { display: block; position: relative; height: 100%; }
.legend span span::before, .legend span span::after { position: absolute; left: 0; right: 0; bottom: 0; background: var(--tone); }
.legend span span::after { content: ''; top: 0; }
.legend .slow::after { top: 35%; }
.legend .down::before { content: ''; top: 0; bottom: 62%; }
.legend .down::after { top: 62%; }
.legend .unknown::after { top: auto; height: 4px; }
.text { max-width: 820px; margin-top: 4px; white-space: pre-line; }
.when { font-size: 13px; color: var(--dim); font-variant-numeric: tabular-nums; }
.empty { color: var(--muted); }
footer { border-top: 1px solid var(--border); padding-block: 8px calc(16px + env(safe-area-inset-bottom, 0px)); font-size: 13px; color: var(--muted); }
footer nav { display: flex; flex-wrap: wrap; gap: 0 24px; }
footer a { display: inline-flex; align-items: center; min-height: 44px; }
footer p { color: var(--dim); }
@media (hover: hover) { .site:hover, footer a:hover { color: var(--text); } }
@media (forced-colors: active) {
  .days { forced-color-adjust: none; }
  .days li, .days span { --tone: CanvasText; }
  .days li.unknown, .days span.unknown { --tone: GrayText; }
  .icon { stroke: CanvasText; }
  .mark .ink, .mark .mid { stroke: CanvasText; }
  .halo, .inkglow, .midfill, .core { display: none; }
}
`;

const ESCAPES = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' };
const esc = (value) => String(value ?? '').replace(/[&<>"']/g, (c) => ESCAPES[c]);

const iso = (value) => {
  const date = new Date(value ?? NaN);
  return Number.isNaN(date.getTime()) ? null : date.toISOString();
};
const dayText = (value) => String(value ?? '').replaceAll('-', '/');
const timeText = (value) => {
  const at = iso(value);
  return at ? `${dayText(at.slice(0, 10))} ${at.slice(11, 16)} UTC` : '';
};
const time = (value) => {
  const at = iso(value);
  return at ? `<time datetime="${at}">${timeText(at)}</time>` : '';
};
const count = (n) => String(n).replace(/\B(?=(\d{3})+(?!\d))/g, '.');
const minutes = (n) => `${count(n)} ${n === 1 ? 'minute' : 'minutes'}`;

// Rounded down, and 100 only without a single down minute.
const uptimeText = (uptime, days) => {
  if (typeof uptime !== 'number' || !Number.isFinite(uptime)) return 'No uptime yet';
  const most = days.some((d) => d.down > 0) ? 9999 : 10000;
  const text = (Math.min(Math.floor(uptime * 100 + 1e-7), most) / 100).toFixed(2).replace('.', ',');
  return `${text === '100,00' ? '100' : text} % uptime`;
};

const WORDS = { up: 'Up', slow: 'Slow', down: 'Down', unknown: 'Unknown' };
const SHAPES = {
  up: '<circle cx="12" cy="12" r="9"/><path d="m8 12.5 2.8 2.8L16.5 9.5"/>',
  slow: '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3.5 2"/>',
  down: '<path d="M8 3h8l5 5v8l-5 5H8l-5-5V8z"/><path d="m9 9 6 6m0-6-6 6"/>',
  unknown: '<circle cx="12" cy="12" r="9" stroke-dasharray="3.5 3.5"/><path d="M12 8v5m0 3v.01"/>',
};
const icon = (state) => `<svg class="icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false">${SHAPES[state]}</svg>`;

// The site's mark (three hollow square bars, the middle one lit), as the web app draws it.
const MARK = `<svg class="mark" viewBox="1 3 29 26" width="24" height="22" aria-hidden="true" focusable="false">
<defs><filter id="halo" filterUnits="userSpaceOnUse" x="0" y="2" width="32" height="28"><feGaussianBlur stdDeviation="1.1"/></filter><filter id="soft" filterUnits="userSpaceOnUse" x="0" y="2" width="32" height="28"><feGaussianBlur stdDeviation=".75"/></filter></defs>
<rect class="inkglow" x="4.8" y="6.8" width="11.4" height="2.4" filter="url(#soft)"/><rect class="ink" x="3.7" y="5.7" width="13.6" height="4.6" stroke-width="1.4"/>
<rect class="inkglow" x="4.8" y="22.8" width="11.4" height="2.4" filter="url(#soft)"/><rect class="ink" x="3.7" y="21.7" width="13.6" height="4.6" stroke-width="1.4"/>
<rect class="halo" x="10.7" y="13.7" width="16.6" height="4.6" stroke-width="2" filter="url(#halo)"/><rect class="midfill" x="11.9" y="14.9" width="14.2" height="2.2" filter="url(#soft)"/>
<rect class="mid" x="10.7" y="13.7" width="16.6" height="4.6" stroke-width="1.4"/><rect class="core" x="10.7" y="13.7" width="16.6" height="4.6" stroke-width=".48"/></svg>`;

const FAVICON = "data:image/svg+xml," + encodeURIComponent(
  '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32" fill="none" stroke-width="2">' +
    '<style>.i{stroke:#1b1c20}.m{stroke:#14e6ff}@media (prefers-color-scheme:dark){.i{stroke:#e8e8ea}.m{stroke:#145aff}}</style>' +
    '<path class="i" d="M4 6h13v4H4zM4 22h13v4H4z"/><path class="m" d="M11 14h16v4H11z"/></svg>',
);

const WORDMARK = '<span class="wm">cyex<span class="sr">.</span><span class="tv">tv</span></span>';

const stateOf = (status, service) => (!status.stale && Object.hasOwn(WORDS, service.state) ? service.state : 'unknown');

function overall(status) {
  const checked = timeText(status.updatedAt);
  if (!checked) return ['unknown', 'No data yet', 'There are no checks to show.'];
  if (status.stale) {
    return ['unknown', 'No fresh data', `The last check was at ${checked}. How the services are doing now is not known.`];
  }
  const line = `Last checked ${checked}.`;
  const named = (state) => status.services.filter((s) => stateOf(status, s) === state);
  const title = (list, word) => (list.length === 1 ? `${list[0].name} is ${word}` : `${list.length} services are ${word}`);
  const down = named('down');
  if (down.length) return ['down', title(down, 'down'), line];
  if (!status.services.length || named('unknown').length) return ['unknown', 'Not every service could be checked', line];
  const slow = named('slow');
  if (slow.length) return ['slow', title(slow, 'slow'), line];
  return ['up', 'All services are up', line];
}

function day({ day: date, ok = 0, slow = 0, down = 0, partial = false }) {
  let state = 'up';
  if (down >= DOWN_DAY_MINUTES) state = 'down';
  else if (down > 0 || slow >= SLOW_DAY_MINUTES) state = 'slow';
  else if (!(ok + slow > 0)) state = 'unknown';
  const parts = [down > 0 && `down ${minutes(down)}`, slow > 0 && `slow ${minutes(slow)}`].filter(Boolean);
  let seen = parts.join(', ') || 'up';
  let look = state;
  if (state === 'unknown') seen = 'no data';
  else if (partial) {
    seen += ', only part of the day was checked';
    look += ' partial';
  }
  const text = esc(`${dayText(date)}: ${seen}`);
  return `<li class="${look}" title="${text}"><span class="sr">${text}</span></li>`;
}

function service(status, s) {
  const state = stateOf(status, s);
  const days = s.days ?? [];
  return `<li>
<div class="head"><h3>${esc(s.name)}</h3><p class="state ${state}">${icon(state)}${WORDS[state]}</p></div>
<ol class="days" aria-label="${esc(s.name)}, last ${days.length} days, oldest first">${days.map(day).join('')}</ol>
<div class="scale"><span>${esc(dayText(days[0]?.day))}</span><span>${uptimeText(s.uptime, days)}</span><span>${esc(dayText(days.at(-1)?.day))}</span></div>
</li>`;
}

function duration(from, to) {
  const total = Math.max(1, Math.round((new Date(to) - new Date(from)) / 60_000));
  const hours = Math.floor(total / 60);
  if (!hours) return `${total} min`;
  return total % 60 ? `${count(hours)} h ${total % 60} min` : `${count(hours)} h`;
}

function incident(status, i) {
  const name = status.services.find((s) => s.id === i.service)?.name ?? i.service;
  const kind = i.kind === 'slow' ? 'slow' : 'down';
  const open = i.to == null;
  const title = `${name} ${open ? 'is' : 'was'} ${kind}`;
  const span = open ? `Since ${time(i.from)} · ongoing` : `${time(i.from)} to ${time(i.to)} · ${duration(i.from, i.to)}`;
  return `<li><div class="head"><h3>${esc(title)}</h3></div><p class="when">${span}</p></li>`;
}

function note(n) {
  const at = time(n.at);
  return `<li>${n.title ? `<h3>${esc(n.title)}</h3>` : ''}${at ? `<p class="when">${at}</p>` : ''}<p class="text">${esc(n.text)}</p></li>`;
}

const LEGEND = [['up', 'Up'], ['slow', 'Slow or briefly down'], ['down', 'Down'], ['unknown', 'No data'], ['up partial', 'Only part of the day checked']]
  .map(([state, word]) => `<li><span class="days" aria-hidden="true"><span class="${state}"></span></span>${word}</li>`)
  .join('');

export function renderPage(status, notes) {
  const [tone, title, line] = overall(status);
  const written = (Array.isArray(notes) ? notes : []).filter((n) => n && n.text);
  const incidents = status.incidents ?? [];
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="dark light">
<meta name="theme-color" content="#08090c" media="(prefers-color-scheme: dark)">
<meta name="theme-color" content="#ffffff" media="(prefers-color-scheme: light)">
<title>Status - cyex.tv</title>
<link rel="icon" href="${FAVICON}">
<style>${STYLE}</style>
</head>
<body>
<header class="top"><div class="wrap">
<div class="start"><a class="brand" href="https://cyex.tv/" aria-label="cyex.tv home">${MARK}${WORDMARK}</a><span class="here">Status</span></div>
<a class="site" href="https://cyex.tv/">Go to cyex.tv</a>
</div></header>
<main class="wrap">
<div class="overall ${tone}">${icon(tone)}<div><h1>${esc(title)}</h1><p>${esc(line)}</p></div></div>
${written.length ? `<h2>Notes</h2>\n<ul class="sheet">${written.map(note).join('')}</ul>` : ''}
<h2>Services</h2>
<ul class="sheet">${status.services.map((s) => service(status, s)).join('\n')}</ul>
<ul class="legend" aria-label="Day marks">${LEGEND}</ul>
<h2>Past incidents</h2>
${incidents.length ? `<ul class="sheet">${incidents.map((i) => incident(status, i)).join('')}</ul>` : '<p class="empty">No incidents in the last 90 days.</p>'}
</main>
<footer><div class="wrap">
<nav aria-label="Footer"><a href="https://cyex.tv/help">Help</a><a href="/api/status.json">Status as JSON</a></nav>
<p>All times are UTC. Not affiliated with, endorsed by, or sponsored by Twitch or Kick.</p>
</div></footer>
</body>
</html>
`;
}
