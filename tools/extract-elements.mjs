#!/usr/bin/env node
// Extract static SVG artwork and pin geometry from @wokwi/elements.
//
// The Emacs package renders circuits natively as SVG, but the Wokwi part
// artwork lives in Lit web components that need a JS runtime to render.
// This script runs once, offline, and writes a plain JSON catalog that
// Emacs reads directly -- so the package itself has no Node dependency.
//
// Usage:
//   npm install                        (in this directory)
//   node extract-elements.mjs [OUT]    (default: ../wokwi-elements.json)
//
// @wokwi/elements is MIT licensed; see LICENSE-elements in the output dir.

import { createRequire } from 'node:module';
import { readdirSync, readFileSync, writeFileSync, existsSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { render } from '@lit-labs/ssr';
import { collectResultSync } from '@lit-labs/ssr/lib/render-result.js';

// Minimal browser shims.  A few elements allocate framebuffers or touch
// the DOM in their constructor; they only need these to exist, since we
// render through Lit's server-side path rather than a real document.
if (typeof globalThis.ImageData === 'undefined') {
  globalThis.ImageData = class ImageData {
    constructor(width, height) {
      this.width = width | 0;
      this.height = height | 0;
      this.data = new Uint8ClampedArray(this.width * this.height * 4);
    }
  };
}
if (typeof globalThis.requestAnimationFrame === 'undefined') {
  globalThis.requestAnimationFrame = () => 0;
  globalThis.cancelAnimationFrame = () => {};
}
if (typeof globalThis.ResizeObserver === 'undefined') {
  globalThis.ResizeObserver = class ResizeObserver {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
}

const require = createRequire(import.meta.url);
const here = dirname(fileURLToPath(import.meta.url));
const outFile = resolve(process.argv[2] ?? join(here, '..', 'wokwi-elements.json'));

const pkgDir = join(here, 'node_modules', '@wokwi', 'elements');
const cjsDir = join(pkgDir, 'dist', 'cjs');
if (!existsSync(cjsDir)) {
  console.error(`Cannot find ${cjsDir}. Run "npm install" in ${here} first.`);
  process.exit(1);
}
const elementsVersion = JSON.parse(readFileSync(join(pkgDir, 'package.json'), 'utf8')).version;

// Wokwi lays parts out in millimetres in some elements and CSS pixels in
// others.  pinInfo coordinates are always CSS pixels, so millimetre sizes
// are converted at the CSS 96dpi ratio.  Verified against wokwi-pushbutton:
// 17.802mm * 3.7795 = 67.28px, and its "1.r" pin sits at x=67.
const PX_PER_MM = 3.779527559055;

// Alternate renderings of a part, keyed by variant name.  Two kinds live
// here and are treated identically:
//
//   * simulation state -- an LED that is lit, a button that is held down;
//   * configuration    -- attrs from diagram.json that change the part,
//                         such as an LCD wired for I2C rather than in
//                         parallel, which exposes 4 pins instead of 16.
//
// Each variant records its own pin geometry and size; identical values are
// dropped at write time and inherited from the base entry.  Dynamic
// displays (LCD content, OLED, NeoPixel) are filled in at runtime from the
// MCP framebuffer screenshot instead of being baked here.
const LED_COLORS = ['red', 'green', 'blue', 'yellow', 'orange', 'white', 'purple'];
const VARIANTS = {
  'wokwi-lcd1602': [['i2c', { pins: 'i2c' }]],
  'wokwi-lcd2004': [['i2c', { pins: 'i2c' }]],
  'wokwi-ssd1306': [['spi', { pins: 'spi' }]],
  'wokwi-led': LED_COLORS.flatMap((color) => [
    [`${color}:off`, { color, value: false }],
    [`${color}:on`, { color, value: true }],
  ]),
  'wokwi-pushbutton': ['green', 'red', 'blue', 'yellow', 'white', 'black'].flatMap((color) => [
    [`${color}:up`, { color, pressed: false }],
    [`${color}:down`, { color, pressed: true }],
  ]),
  'wokwi-pushbutton-6mm': [
    ['up', { pressed: false }],
    ['down', { pressed: true }],
  ],
  'wokwi-slide-switch': [
    ['off', { value: 0 }],
    ['on', { value: 1 }],
  ],
  'wokwi-buzzer': [
    ['off', { hasSignal: false }],
    ['on', { hasSignal: true }],
  ],
  'wokwi-rgb-led': [
    ['off', { ledRed: false, ledGreen: false, ledBlue: false }],
    ['red', { ledRed: true, ledGreen: false, ledBlue: false }],
    ['green', { ledRed: false, ledGreen: true, ledBlue: false }],
    ['blue', { ledRed: false, ledGreen: false, ledBlue: true }],
    ['white', { ledRed: true, ledGreen: true, ledBlue: true }],
  ],
};

/** Strip the comment markers Lit emits for its binding positions. */
function stripLitMarkers(html) {
  return html
    .replace(/<!--\?lit\$[^]*?\$-->/g, '')
    .replace(/<!--\/?lit-part[^>]*-->/g, '')
    .replace(/<!---->/g, '');
}

/** Return the first complete <svg>...</svg> element in HTML, or null. */
function extractSvg(html) {
  const start = html.search(/<svg[\s>]/);
  if (start < 0) return null;
  let depth = 0;
  const tag = /<(\/?)svg[\s>/]/g;
  tag.lastIndex = start;
  let match;
  while ((match = tag.exec(html)) !== null) {
    if (match[1] === '/') {
      if (--depth === 0) {
        const end = html.indexOf('>', match.index);
        return html.slice(start, end + 1);
      }
    } else {
      // A self-closing <svg .../> would be empty artwork; treat it as open.
      depth++;
    }
  }
  return null;
}

/** Parse an SVG length such as "40", "12mm" or "17.802mm" into pixels. */
function lengthToPx(value) {
  if (value == null) return null;
  const match = String(value).trim().match(/^([\d.]+)\s*(mm|px|)$/);
  if (!match) return null;
  const number = parseFloat(match[1]);
  return match[2] === 'mm' ? number * PX_PER_MM : number;
}

function svgSize(svg) {
  const width = lengthToPx((svg.match(/\bwidth="([^"]+)"/) || [])[1]);
  const height = lengthToPx((svg.match(/\bheight="([^"]+)"/) || [])[1]);
  if (width != null && height != null) return { w: width, h: height };
  // Fall back to the viewBox extent when the size is given in odd units.
  const box = (svg.match(/\bviewBox="([^"]+)"/) || [])[1];
  if (box) {
    const [, , w, h] = box.trim().split(/[\s,]+/).map(Number);
    if (Number.isFinite(w) && Number.isFinite(h)) return { w, h };
  }
  return { w: width ?? 0, h: height ?? 0 };
}

/**
 * Render one element instance to a standalone SVG string.
 *
 * Element CSS is inlined as an SVG <style> block when the artwork actually
 * uses classes, since librsvg has no access to the shadow-root stylesheet.
 */
function renderElement(Cls, props, css) {
  let html, pins;
  try {
    const el = new Cls();
    Object.assign(el, props);
    html = collectResultSync(render(el.render()));
    pins = pinList(el);
  } catch (error) {
    return { error: error.message };
  }
  let svg = extractSvg(stripLitMarkers(html));
  if (!svg) return { error: 'no <svg> in rendered output' };
  if (css && /\sclass="/.test(svg)) {
    svg = svg.replace(/>/, `><style>${css}</style>`);
  }
  // Collapse the whitespace Lit's pretty template literals leave behind.
  svg = svg.replace(/\s+/g, ' ').replace(/>\s+</g, '><').trim();
  return { svg, pins, ...svgSize(svg) };
}

/** Read the element's `static styles` as a plain CSS string. */
function elementCss(Cls) {
  const styles = Cls.styles;
  if (!styles) return '';
  const list = Array.isArray(styles) ? styles.flat(Infinity) : [styles];
  return list
    .map((s) => (s && typeof s.cssText === 'string' ? s.cssText : ''))
    .join('\n')
    .replace(/\s+/g, ' ')
    .trim();
}

/** Pin geometry, normalised to [name, x, y] triples. */
function pinList(el) {
  let info;
  try {
    info = el.pinInfo;
  } catch {
    return [];
  }
  if (!Array.isArray(info)) return [];
  return info
    .filter((p) => p && typeof p.name === 'string')
    .map((p) => [p.name, Math.round((p.x ?? 0) * 100) / 100, Math.round((p.y ?? 0) * 100) / 100]);
}

const catalog = {};
const skipped = [];

for (const file of readdirSync(cjsDir).sort()) {
  if (!file.endsWith('-element.js') || file.includes('.spec.')) continue;
  const source = readFileSync(join(cjsDir, file), 'utf8');
  const tag = (source.match(/customElement\)?\(\s*['"]([^'"]+)['"]\s*\)/) || [])[1];
  if (!tag) continue;

  let module;
  try {
    module = require(join(cjsDir, file));
  } catch (error) {
    skipped.push(`${tag}: require failed (${error.message})`);
    continue;
  }
  const Cls = Object.values(module).find(
    (v) => typeof v === 'function' && typeof v.prototype?.render === 'function',
  );
  if (!Cls) {
    skipped.push(`${tag}: no element class export`);
    continue;
  }

  const css = elementCss(Cls);
  const base = renderElement(Cls, {}, css);
  if (base.error) {
    skipped.push(`${tag}: ${base.error}`);
    continue;
  }

  const round = (n) => Math.round(n * 100) / 100;
  const entry = {
    w: round(base.w),
    h: round(base.h),
    pins: base.pins,
    svg: base.svg,
  };

  const variants = VARIANTS[tag];
  if (variants) {
    entry.variants = {};
    for (const [key, props] of variants) {
      const rendered = renderElement(Cls, props, css);
      if (rendered.error) {
        skipped.push(`${tag} variant ${key}: ${rendered.error}`);
        continue;
      }
      // Record only what actually differs from the base entry; the reader
      // inherits the rest.  Most state variants change artwork alone.
      const variant = { svg: rendered.svg };
      if (JSON.stringify(rendered.pins) !== JSON.stringify(entry.pins)) {
        variant.pins = rendered.pins;
      }
      if (round(rendered.w) !== entry.w) variant.w = round(rendered.w);
      if (round(rendered.h) !== entry.h) variant.h = round(rendered.h);
      entry.variants[key] = variant;
    }
    if (Object.keys(entry.variants).length === 0) delete entry.variants;
  }

  catalog[tag] = entry;
}

const output = {
  generator: 'tools/extract-elements.mjs',
  elementsVersion,
  elementsLicense: 'MIT (https://github.com/wokwi/wokwi-elements)',
  pxPerMm: PX_PER_MM,
  parts: catalog,
};

writeFileSync(outFile, JSON.stringify(output));

const partCount = Object.keys(catalog).length;
const variantCount = Object.values(catalog).reduce(
  (n, p) => n + Object.keys(p.variants ?? {}).length,
  0,
);
const bytes = readFileSync(outFile).length;
console.log(
  `Wrote ${outFile}\n  @wokwi/elements ${elementsVersion}\n` +
    `  ${partCount} parts, ${variantCount} state variants, ${(bytes / 1024).toFixed(0)} KiB`,
);
if (skipped.length) {
  console.log(`  skipped ${skipped.length}:`);
  for (const s of skipped) console.log(`    - ${s}`);
}
