// AI Usage Menu listing kit: every image a directory or launch site needs, rendered from markup so it
// can be rebuilt after any UI change. Real app UI comes from the app's own 2x captures (shots/, cut by
// prep.py from `TEST_RUNNER_RECORD_SITE=1 ./app/build.sh test`); logos come from brand/. Each page is
// laid out at its target size, captured by headless Chrome at 2x, then scaled to the exact size, so
// text and edges stay sharp. Backgrounds are always solid or designed, never transparent, except the
// files named *-transparent.
//   python3 marketing/listing-kit/prep.py && node marketing/listing-kit/build.mjs [filter]
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { createRequire } from "node:module";

const root = new URL("./", import.meta.url).pathname;
const repo = new URL("../../", import.meta.url).pathname;
const require = createRequire(`${repo}site/package.json`);
const puppeteer = require("puppeteer-core");
const only = process.argv[2] ?? "";
const url = (p) => `file://${repo}${p}`;
const shot = (n) => `file://${root}shots/${n}.png`;
const svg = (p) => readFileSync(`${repo}${p}`, "utf8");

const ICON = svg("brand/03-macos-app-icons/app-icon-dark.svg");
// The same icon full-bleed: its own background fills the square (no rounded corners, no rim), with the
// gauge a little larger, for sites that crop their own circle or rounded square.
const ICON_FULL = ICON.replaceAll('x="4.4" y="4.4" width="91.2" height="91.2" rx="24.5"', 'x="0" y="0" width="100" height="100" rx="0"')
  .replace(/<rect x="4.8"[^>]*\/>/, "").replace("scale(.76)", "scale(.68)");
const MARK = svg("brand/02-logos/mark/mark-gradient.svg");

const CSS = `
@font-face { font-family: "Inter"; font-weight: 100 900; src: url("${url("site/node_modules/@fontsource-variable/inter/files/inter-latin-wght-normal.woff2")}"); }
* { box-sizing: border-box; margin: 0; }
html, body { width: var(--w); height: var(--h); overflow: hidden; }
body { font-family: "Inter", sans-serif; position: relative; -webkit-font-smoothing: antialiased; }
body.transparent { background: transparent; }
body.dark { --ink: #f6f7ff; --ink-2: #c9cbe3; --violet: #b9a6ff; --pill: #7c5cff33; --chip: #ffffff12; --line: #ffffff1f; color: var(--ink);
  background: radial-gradient(70% 90% at 85% 40%, #3a1a5e66, transparent 70%), radial-gradient(60% 80% at 10% 100%, #1c2a6b88, transparent 70%), linear-gradient(125deg, #171842 0%, #0b0e20 54%, #2a1240 100%); }
body.light { --ink: #141629; --ink-2: #4a4d69; --violet: #6340d2; --pill: #7c5cff1f; --chip: #ffffffcc; --line: #e2e3f0; color: var(--ink);
  background: radial-gradient(60% 80% at 88% 20%, #b9a6ff55, transparent 70%), radial-gradient(55% 70% at 8% 100%, #7fc8ff40, transparent 70%), linear-gradient(135deg, #fbfbff 0%, #f1f1fb 55%, #f7f0fb 100%); }
.logo { display: inline-flex; align-items: center; gap: .5em; font-weight: 650; letter-spacing: -.01em; white-space: nowrap; }
.logo .m { width: 1.6em; height: 1.6em; display: inline-block; flex: none; }
.logo .m svg { width: 100%; height: 100%; display: block; }
.pill { display: inline-block; padding: .45em .95em; border-radius: 999px; background: var(--pill); color: var(--violet); font-weight: 650; letter-spacing: .06em; text-transform: uppercase; }
.chip { display: inline-flex; align-items: center; gap: .55em; padding: .55em 1em; border-radius: 999px; background: var(--chip); border: 1px solid var(--line); font-weight: 600; color: var(--ink-2); white-space: nowrap; }
.chip i { width: .5em; height: .5em; border-radius: 50%; background: var(--violet); display: inline-block; }
h1 { font-weight: 750; letter-spacing: -.035em; line-height: 1.05; text-wrap: balance; }
h1 em { font-style: normal; color: var(--violet); }
.sub { color: var(--ink-2); line-height: 1.42; text-wrap: pretty; }
.abs { position: absolute; }
.win { display: block; border-radius: 22px; overflow: hidden; }
body.dark .win { box-shadow: 0 0 0 1px #ffffff24, 0 40px 90px -20px #000000c0; }
body.light .win { box-shadow: 0 0 0 1px #d9dbec, 0 40px 80px -30px #3b2a8a55; }
.tile { display: block; filter: drop-shadow(0 26px 34px #00000055); }
body.light .tile { filter: drop-shadow(0 22px 30px #3b2a8a40); }
.bar { display: flex; align-items: center; justify-content: flex-end; gap: 22px; padding: 0 26px; border-radius: 14px; font-weight: 600; }
body.dark .bar { background: #0e1026e6; color: #fff; box-shadow: 0 0 0 1px #ffffff1c; }
body.light .bar { background: #ffffffd9; color: #141629; box-shadow: 0 0 0 1px #dcdded; }
.bar .dim { opacity: .35; }
.gauge { display: inline-flex; align-items: center; gap: .45em; }
.gauge .n { display: grid; line-height: 1.02; font-size: .78em; font-variant-numeric: tabular-nums; text-align: center; }
`;

const page = (w, h, body, cls) => `<!doctype html><html><head><meta charset="utf-8"><style>${CSS}</style></head><body class="${cls}" style="--w:${w}px;--h:${h}px">${body}</body></html>`;
const logo = (size, cls = "") => `<span class="logo ${cls}" style="font-size:${size}px"><span class="m">${MARK}</span>AI Usage Menu</span>`;

/** The menu bar item as the app draws it (1.1.1): a level bar beside each number, session on top. */
const levelBar = v => `<svg viewBox="0 0 16 4" width=".95em" height=".26em" style="display:block"><rect width="16" height="4" rx="2" fill="currentColor" opacity=".3"/><rect width="${Math.max(4, 16 * v / 100)}" height="4" rx="2" fill="currentColor"/></svg>`;
const gaugeSvg = `<span style="display:grid;gap:.32em">${levelBar(30)}${levelBar(57)}</span>`;
const menuBar = (width, size) => `<div class="bar" style="width:${width}px;height:${size * 2.1}px;font-size:${size}px">
  <span class="gauge">${gaugeSvg}<span class="n"><span>30%</span><span>57%</span></span></span><span class="dim">Fri 9:41 AM</span></div>`;

// ---- art for each product moment, sized to a box (aw x ah) ----
const ART = {
  menubar: (t, aw, ah) => `<div style="position:relative;width:${aw}px;height:${ah}px">
      <div class="abs" style="right:0;top:0">${menuBar(Math.min(aw, ah * 0.62), Math.max(15, ah * 0.04))}</div>
      <img class="win abs" src="${shot(`panel-${t}`)}" style="height:${ah * 0.86}px;right:${ah * 0.04}px;top:${ah * 0.13}px">
    </div>`,
  dock: (t, aw, ah) => {
    const tiles = t === "dark" ? ["usage-30", "two-numbers-dark", "usage-94"] : ["light-37", "two-numbers-light", "usage-72"];
    const s = Math.min(aw / 3.4, ah * 0.62);
    return `<div style="width:${aw}px;height:${ah}px;display:flex;align-items:center;justify-content:center;gap:${s * 0.14}px">${tiles.map((n, i) => `<img class="tile" src="${shot(`dock-${n}`)}" style="width:${i === 1 ? s * 1.18 : s}px">`).join("")}</div>`;
  },
  claude: (t, aw, ah) => `<div style="width:${aw}px;height:${ah}px;display:grid;place-items:center"><img class="win" src="${shot(`claude-${t}`)}" style="max-width:${aw}px;max-height:${ah}px"></div>`,
  codex: (t, aw, ah) => `<div style="width:${aw}px;height:${ah}px;display:grid;place-items:center"><img class="win" src="${shot(`codex-${t}`)}" style="max-width:${aw}px;max-height:${ah}px"></div>`,
  contrib: (t, aw, ah) => `<div style="width:${aw}px;height:${ah}px;display:grid;place-items:center"><img class="win" src="${shot(`contrib-${t}`)}" style="max-width:${aw}px;max-height:${ah}px"></div>`,
  privacy: (t, aw, ah) => `<div style="width:${aw}px;height:${ah}px;display:grid;place-items:center"><img class="win" src="${url("site/public/art/privacy.svg")}" style="max-width:${aw}px;max-height:${ah}px"></div>`,
};

const STORIES = [
  { slug: "menu-bar", art: "menubar", kicker: "Menu bar", h: "Your AI limits, <em>always in sight.</em>", sub: "Claude Code and Codex session and weekly limits, one click away in your menu bar.", chips: ["5-hour session", "Weekly limits"] },
  { slug: "dock", art: "dock", kicker: "Dock gauge", h: "Your usage, <em>right in the Dock.</em>", sub: "Rings fill as you use each limit and turn red near the top. At a limit, they count down to the reset.", chips: ["One or two numbers", "Light or dark"] },
  { slug: "claude-code", art: "claude", kicker: "Claude Code", h: "Know when each <em>limit resets.</em>", sub: "Your session, the week and per-model weekly limits, with a pace line that says if you'll run out first.", chips: ["Reset times", "Pace line"] },
  { slug: "codex", art: "codex", kicker: "Codex", h: "Codex limits, <em>side by side.</em>", sub: "The 5-hour window and the week, read from Codex's own session logs on your Mac.", chips: ["5-hour window", "Weekly cap"] },
  { slug: "whats-contributing", art: "contrib", kicker: "What's contributing", h: "See what's <em>filling the window.</em>", sub: "Your activity ranked by share of requests, with a tip for each.", chips: ["Last 24 hours", "Last 7 days"] },
  { slug: "privacy", art: "privacy", kicker: "Private by design", h: "Nothing leaves <em>your Mac.</em>", sub: "Nothing to paste: no cookie, no API key, no sign-in and no telemetry. It reads what Claude Code and Codex already show you.", chips: ["Free", "Open source, MIT"] },
];

/** A gallery slide. Wide: copy left, art right. Square: copy on top, art below. */
function slide(s, t, w, h) {
  const wide = w / h > 1.25;
  if (wide) {
    const pad = w * 0.055;
    return page(w, h, `<div class="abs" style="left:${pad}px;top:${h * 0.08}px">${logo(w * 0.019)}</div>
      <div class="abs" style="left:${pad}px;top:50%;transform:translateY(-44%);width:${w * 0.4}px">
        <span class="pill" style="font-size:${w * 0.0115}px">${s.kicker}</span>
        <h1 style="font-size:${w * 0.044}px;margin-top:${h * 0.035}px">${s.h}</h1>
        <p class="sub" style="font-size:${w * 0.0168}px;margin-top:${h * 0.03}px">${s.sub}</p>
        <div style="display:flex;flex-wrap:wrap;gap:12px;margin-top:${h * 0.045}px;font-size:${w * 0.0118}px">${s.chips.map((c) => `<span class="chip"><i></i>${c}</span>`).join("")}</div>
      </div>
      <div class="abs" style="right:${pad * 0.8}px;top:${h * 0.09}px">${ART[s.art](t, w * 0.47, h * 0.82)}</div>`, t);
  }
  const pad = w * 0.07;
  return page(w, h, `<div class="abs" style="left:${pad}px;top:${h * 0.06}px;right:${pad}px">
      <div style="display:flex;justify-content:space-between;align-items:center">${logo(w * 0.026)}<span class="pill" style="font-size:${w * 0.015}px">${s.kicker}</span></div>
      <h1 style="font-size:${w * 0.062}px;margin-top:${h * 0.05}px">${s.h}</h1>
      <p class="sub" style="font-size:${w * 0.024}px;margin-top:${h * 0.02}px;max-width:34ch">${s.sub}</p>
    </div>
    <div class="abs" style="left:${pad}px;right:${pad}px;bottom:${h * 0.04}px;display:grid;place-items:center">${ART[s.art](t, w - pad * 2, h * (s.art === "menubar" ? 0.6 : 0.54))}</div>`, t);
}

/** Covers: the promise, the window, the Dock tile and the menu bar item, on the site's dark background. */
function cover(w, h) {
  const portrait = h > w * 1.1, square = !portrait && h > w * 0.9;
  if (portrait || square) {
    const pad = w * 0.08;
    return page(w, h, `<div class="abs" style="left:${pad}px;right:${pad}px;top:${h * 0.07}px">
        ${logo(w * 0.032)}
        <h1 style="font-size:${w * 0.083}px;margin-top:${h * 0.04}px">Your Claude Code and Codex limits, <em>at a glance.</em></h1>
        <p class="sub" style="font-size:${w * 0.03}px;margin-top:${h * 0.025}px">A free Mac menu bar and Dock app. Nothing to paste.</p>
      </div>
      <img class="win abs" src="${shot("panel-dark")}" style="height:${h * (portrait ? 0.5 : 0.44)}px;right:${pad}px;bottom:${h * 0.06}px">
      <img class="tile abs" src="${shot("dock-usage-30")}" style="width:${w * 0.3}px;left:${pad * 0.7}px;bottom:${h * 0.08}px">`, "dark");
  }
  const pad = w * 0.06, ph = h * 0.8, pw = ph * 760 / 1070, tile = h * 0.3;
  return page(w, h, `<div class="abs" style="left:${pad}px;top:${h * 0.1}px">${logo(w * 0.022)}</div>
    <div class="abs" style="left:${pad}px;top:${h * 0.22}px;width:${w * 0.46}px">
      <h1 style="font-size:${w * 0.05}px">Your Claude Code and Codex limits, <em>at a glance.</em></h1>
      <p class="sub" style="font-size:${w * 0.0185}px;margin-top:${h * 0.04}px">A free Mac menu bar and Dock app. No cookie, no API key, nothing to paste.</p>
      <img class="tile" src="${shot("dock-usage-30")}" style="width:${h * 0.24}px;margin-top:${h * 0.05}px;margin-left:-${h * 0.012}px">
    </div>
    <div class="abs" style="right:${pad * 0.7}px;top:${h * 0.035}px">${menuBar(pw * 1.05, h * 0.03)}</div>
    <img class="win abs" src="${shot("panel-dark")}" style="height:${ph}px;right:${pad * 0.7 + pw * 0.05}px;top:${h * 0.15}px">`, "dark");
}

// Icons: the macOS app icon on a transparent background (clean anti-aliased edge, no shadow), and the
// same icon centered on the site's solid dark background, edge to edge, for sites that mask their own shape.
const iconT = (s) => page(s, s, `<div style="width:${s}px;height:${s}px">${ICON.replace("<svg ", '<svg width="100%" height="100%" ')}</div>`, "transparent");
const iconBrand = (s) => page(s, s, `<div style="width:${s}px;height:${s}px">${ICON_FULL.replace("<svg ", '<svg width="100%" height="100%" ')}</div>`, "dark");
const markT = (s) => page(s, s, `<div style="width:${s}px;height:${s}px;padding:${s * 0.04}px">${MARK.replace("<svg ", '<svg width="100%" height="100%" ')}</div>`, "transparent");
const lockup = (w, h, dark, transparent) => page(w, h, `<div style="width:${w}px;height:${h}px;display:grid;place-items:center;${transparent ? "" : `background:${dark ? "#0b0e20" : "#ffffff"}`}">${logo(h * 0.25).replace('class="logo ', `style="color:${dark ? "#f6f7ff" : "#141629"};font-size:${h * 0.25}px" class="logo `)}</div>`, transparent ? "transparent" : dark ? "dark" : "light");

const JOBS = [];
for (const s of [240, 512, 1024]) {
  JOBS.push([`icon-${s}-transparent`, s, s, iconT(s), true]);
  JOBS.push([`icon-${s}`, s, s, iconBrand(s)]);
}
JOBS.push(["producthunt-thumb-240", 240, 240, iconBrand(240)]);
for (const s of [512, 1024]) JOBS.push([`mark-${s}-transparent`, s, s, markT(s), true]);
JOBS.push(["logo-light-bg-1200x300", 1200, 300, lockup(1200, 300, false, false)]);
JOBS.push(["logo-dark-bg-1200x300", 1200, 300, lockup(1200, 300, true, false)]);
JOBS.push(["logo-ink-1200x300-transparent", 1200, 300, lockup(1200, 300, false, true), true]);
JOBS.push(["logo-white-1200x300-transparent", 1200, 300, lockup(1200, 300, true, true), true]);
for (const [w, h] of [[1200, 630], [2400, 1260], [1270, 760], [1600, 900], [1080, 1080], [1080, 1350]]) {
  const css = w === 2400 ? [1200, 630] : [w, h];
  JOBS.push([`cover-${w}x${h}`, ...css, cover(...css), false, [w, h]]);
}
STORIES.forEach((s, i) => {
  for (const t of ["dark", "light"]) for (const [w, h] of [[1280, 800], [1920, 1080], [1080, 1080]]) {
    JOBS.push([`shot-${i + 1}-${s.slug}-${t}-${w}x${h}`, w, h, slide(s, t, w, h)]);
  }
});

mkdirSync(`${root}src`, { recursive: true });
mkdirSync(`${root}out`, { recursive: true });
const browser = await puppeteer.launch({ executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", headless: true, args: ["--no-first-run", "--disable-background-networking", "--allow-file-access-from-files"] });
try {
  for (const [name, w, h, html, transparent, outSize] of JOBS) {
    if (only && !name.includes(only)) continue;
    const [ow, oh] = outSize ?? [w, h];
    writeFileSync(`${root}src/${name}.html`, html);
    const pg = await browser.newPage();
    await pg.setViewport({ width: w, height: h, deviceScaleFactor: 2 });
    await pg.goto(`file://${root}src/${name}.html`, { waitUntil: "networkidle0" });
    await pg.evaluate(() => document.fonts.ready);
    const file = `${root}out/${name}.png`;
    await pg.screenshot({ path: file, clip: { x: 0, y: 0, width: w, height: h }, omitBackground: !!transparent });
    if (ow !== w * 2 || oh !== h * 2) execFileSync("sips", ["-z", String(oh), String(ow), file], { stdio: "ignore" });
    await pg.close();
    console.log("ok", name);
  }
} finally {
  await browser.close();
}
