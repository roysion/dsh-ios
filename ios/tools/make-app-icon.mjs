#!/usr/bin/env node
//
// make-app-icon.mjs — generates the DSH iOS app icon.
//
// The build host is a NAS with NO image libraries (no ImageMagick, no PIL, no
// `unzip`, no network image services). This script therefore does everything
// by hand with Node's stdlib only:
//
//   1. Rasterises the artwork into a Uint8 RGB buffer at 4x supersampling,
//      using signed-distance fields (SDF) for every primitive so every edge is
//      anti-aliased, then box-filters (averages) down to the target size.
//   2. Composes a valid PNG by hand: 8-byte signature, IHDR (8-bit, colour
//      type 2 = truecolour RGB, opaque), one IDAT made of zlib.deflateSync of
//      scanlines each prefixed with filter byte 0, then IEND. A table-driven
//      CRC32 (~15 lines) checksums every chunk.
//
// There are NO third-party dependencies (package.json has no dependencies).
// Run:  node ios/tools/make-app-icon.mjs
// It writes DshIOS/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png and a
// 60x60 small-size preview at ios/tools/icon-preview-60.png (the preview is
// deliberately NOT in the asset catalog; it exists only to check legibility).
//
// Design: a full-bleed deep-navy gradient with a soft accent-blue halo, and one
// filled, rounded speech bubble in a blue->violet accent gradient carrying a
// bold near-white terminal prompt `>_`. The bubble says "conversation"; the
// caret and underscore say "code". Both glyph strokes are >= 56 px at 1024 so
// the mark still reads at the ~40 px home-screen size.
//
// IMPORTANT: iOS rejects app icons that carry an alpha channel, so we write
// colour type 2 (RGB, fully opaque). The whole 1024 canvas is filled; iOS masks
// the corners itself, so there is no transparent "outside".

import { deflateSync } from 'node:zlib';
import { writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

const HERE = dirname(fileURLToPath(import.meta.url));      // ios/tools
const IOS = join(HERE, '..');                              // ios
const SS = 4;                                              // supersample factor per axis
const SIZE = 1024;                                         // design space (and master size)

// Palette (0..1 RGB), derived from the app's design tokens (Theme.swift /
// AccentColor.colorset: a blue/violet accent on dark surfaces).
const C = {
  bgTop: [0.039, 0.051, 0.113],      // deep navy at the top
  bgBottom: [0.006, 0.008, 0.024],   // near-black at the bottom
  glow: [0.165, 0.392, 0.941],       // accent-blue halo behind the bubble
  bubbleTop: [0.420, 0.490, 1.000],  // #6B7DFF periwinkle-blue
  bubbleBottom: [0.325, 0.263, 0.890], // #5343E3 indigo-violet
  sheen: [0.850, 0.900, 1.000],      // soft highlight inside the bubble
  mark: [0.980, 0.985, 1.000],       // near-white prompt
};

// ---------------------------------------------------------------------------
// Small vector / SDF helpers
// ---------------------------------------------------------------------------

const clamp = (v, lo, hi) => (v < lo ? lo : v > hi ? hi : v);
const mix = (a, b, t) => a + (b - a) * t;
const mixRGB = (a, b, t) => [mix(a[0], b[0], t), mix(a[1], b[1], t), mix(a[2], b[2], t)];
const smoothstep = (e0, e1, x) => {
  const t = clamp((x - e0) / (e1 - e0), 0, 1);
  return t * t * (3 - 2 * t);
};

// Signed distance to a rounded box centred at the origin, half-extents (bx,by),
// corner radius r. Negative inside.
function sdRoundBox(px, py, bx, by, r) {
  const qx = Math.abs(px) - bx + r;
  const qy = Math.abs(py) - by + r;
  const ax = Math.max(qx, 0), ay = Math.max(qy, 0);
  return Math.min(Math.max(qx, qy), 0) + Math.hypot(ax, ay) - r;
}

// Signed distance to a capsule (thick line segment) from a->b with radius r.
function sdCapsule(px, py, ax, ay, bx, by, r) {
  const pax = px - ax, pay = py - ay;
  const bax = bx - ax, bay = by - ay;
  const h = clamp((pax * bax + pay * bay) / (bax * bax + bay * bay), 0, 1);
  return Math.hypot(pax - bax * h, pay - bay * h) - r;
}

// ---------------------------------------------------------------------------
// Geometry — all coordinates in the 1024x1024 design space, centre = 512
// ---------------------------------------------------------------------------

// Filled rounded speech bubble.
const BUBBLE = { cx: 512, cy: 490, hx: 316, hy: 272, r: 142 };
// Speech tail, built as the union of three shrinking circles so it tapers
// smoothly and merges with the bubble's bottom edge without a seam.
const TAIL = [
  [406, 744, 68],
  [376, 796, 48],
  [350, 832, 26],
];
// The terminal prompt `>_`, as bold round-capped strokes. Round caps extend the
// strokes by half their width, so the real ink spans roughly x[-218,+214] —
// about 68% of the bubble's inner width, which is what makes it hold up at 40px.
const CARET = { tipX: -52, tipY: 0, topX: -182, topY: -120, botX: -182, botY: 120, width: 72 };
const UNDERSCORE = { x0: 18, x1: 182, y: 108, width: 64 };

// Signed distance to the bubble body (rounded box) — used for fill + halo.
function sdBubble(px, py) {
  return sdRoundBox(px - BUBBLE.cx, py - BUBBLE.cy, BUBBLE.hx, BUBBLE.hy, BUBBLE.r);
}

// Signed distance to the whole bubble silhouette (body + tail).
function sdBubbleAndTail(x, y) {
  let d = sdBubble(x, y);
  for (const [tx, ty, tr] of TAIL) {
    d = Math.min(d, Math.hypot(x - tx, y - ty) - tr);
  }
  return d;
}

// Coverage of the `>_` prompt (0..1), in glyph-local coordinates.
function promptCoverage(lx, ly) {
  const dCaret = Math.min(
    sdCapsule(lx, ly, CARET.topX, CARET.topY, CARET.tipX, CARET.tipY, CARET.width / 2),
    sdCapsule(lx, ly, CARET.tipX, CARET.tipY, CARET.botX, CARET.botY, CARET.width / 2),
  );
  const dUnder = sdCapsule(lx, ly, UNDERSCORE.x0, UNDERSCORE.y, UNDERSCORE.x1, UNDERSCORE.y, UNDERSCORE.width / 2);
  const aa = 1.8;
  return Math.max(smoothstep(aa, -aa, dCaret), smoothstep(aa, -aa, dUnder));
}

// Background colour at design point (x,y): vertical gradient + big soft accent
// halo + a subtle vignette, so the bright bubble sits on a lit stage.
function background(x, y) {
  const t = clamp(y / SIZE, 0, 1);
  let col = mixRGB(C.bgTop, C.bgBottom, smoothstep(0, 1, t)); // brighter at the top
  // A WIDE, LOW halo only: it must tint the far field without lifting the
  // background right at the bubble's edge, or the silhouette loses contrast.
  const dx = x - 512, dy = y - 470;
  const halo = Math.exp(-(dx * dx + dy * dy) / (2 * 300 * 300)) * 0.16;
  col = mixRGB(col, C.glow, clamp(halo, 0, 1));
  // Gentle vignette toward the corners.
  const nx = (x - 512) / 512, ny = (y - 512) / 512;
  const vig = 1 - 0.26 * Math.min(1, (nx * nx + ny * ny) * 0.9);
  return [col[0] * vig, col[1] * vig, col[2] * vig];
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

function render(size) {
  // Work in display pixels but sample in design space, so one code path serves
  // the 1024 master and the 60 px preview.
  const scale = SIZE / (size * SS);
  const px = size * size * 3;
  const acc = new Float64Array(px);
  const inv = 1 / (SS * SS);

  for (let sy = 0; sy < size; sy++) {
    for (let sx = 0; sx < size; sx++) {
      let r = 0, g = 0, b = 0;
      for (let oy = 0; oy < SS; oy++) {
        for (let ox = 0; ox < SS; ox++) {
          const x = (sx * SS + ox + 0.5) * scale;
          const y = (sy * SS + oy + 0.5) * scale;

          // 1) background
          let col = background(x, y);

          // 2) a faint accent bloom hugging the silhouette — kept very weak so
          //    it reads as light spill, not as a glowing outline
          const dShape = sdBubbleAndTail(x, y);
          if (dShape > 0) {
            const bloom = Math.exp(-(dShape * dShape) / (2 * 34 * 34)) * 0.16;
            col = mixRGB(col, C.glow, clamp(bloom, 0, 1));
          }

          // 3) bubble body + tail, filled with a diagonal accent gradient
          const cover = smoothstep(1.8, -1.8, dShape);
          if (cover > 0) {
            const gt = clamp((y - (BUBBLE.cy - BUBBLE.hy)) / (2 * BUBBLE.hy), 0, 1);
            let fill = mixRGB(C.bubbleTop, C.bubbleBottom, smoothstep(0, 1, gt));
            // Soft sheen highlight in the upper-left of the bubble. Kept low so
            // the fill stays even (an uneven fill hurts small-size legibility).
            const hx = x - (BUBBLE.cx - 120), hy = y - (BUBBLE.cy - 160);
            const sheen = Math.exp(-(hx * hx + hy * hy) / (2 * 250 * 250)) * 0.12;
            fill = mixRGB(fill, C.sheen, clamp(sheen, 0, 1));
            col = mixRGB(col, fill, cover);
          }

          // 4) the prompt glyph, near-white, centred in the bubble
          // Glyph-local coordinates. The prompt spans y=[-116,+134] locally
          // (its geometric centre is +9), so anchor at 478 to sit it optically
          // just above the bubble's centre.
          const lx = x - 512, ly = y - 478;
          const ink = promptCoverage(lx, ly);
          if (ink > 0) col = mixRGB(col, C.mark, ink * cover);

          r += col[0]; g += col[1]; b += col[2];
        }
      }
      const i = (sy * size + sx) * 3;
      acc[i] = r * inv;
      acc[i + 1] = g * inv;
      acc[i + 2] = b * inv;
    }
  }
  return acc;
}

// ---------------------------------------------------------------------------
// PNG encoder (RGB, 8-bit, colour type 2, no alpha)
// ---------------------------------------------------------------------------

const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c >>> 0;
  }
  return t;
})();

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

function chunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const typeBuf = Buffer.from(type, 'ascii');
  const crcBuf = Buffer.alloc(4);
  crcBuf.writeUInt32BE(crc32(Buffer.concat([typeBuf, data])), 0);
  return Buffer.concat([len, typeBuf, data, crcBuf]);
}

function encodePNG(rgb, width, height) {
  const sig = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8;   // bit depth
  ihdr[9] = 2;   // colour type: 2 = truecolour RGB (opaque, no alpha)
  ihdr[10] = 0;  // compression: deflate
  ihdr[11] = 0;  // filter method
  ihdr[12] = 0;  // interlace: none

  // Raw scanlines, each prefixed with filter byte 0 (None).
  const stride = width * 3;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let y = 0; y < height; y++) {
    raw[y * (stride + 1)] = 0;
    rgb.copy(raw, y * (stride + 1) + 1, y * stride, (y + 1) * stride);
  }
  const idat = deflateSync(raw, { level: 9 });
  return Buffer.concat([sig, chunk('IHDR', ihdr), chunk('IDAT', idat), chunk('IEND', Buffer.alloc(0))]);
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

function toUint8(acc) {
  const out = Buffer.alloc(acc.length);
  for (let i = 0; i < acc.length; i++) {
    out[i] = clamp(Math.round(acc[i] * 255), 0, 255);
  }
  return out;
}

function main() {
  const iconDir = join(IOS, 'DshIOS', 'Assets.xcassets', 'AppIcon.appiconset');
  mkdirSync(iconDir, { recursive: true });

  const png = encodePNG(toUint8(render(1024)), 1024, 1024);
  writeFileSync(join(iconDir, 'AppIcon-1024.png'), png);
  console.log(`wrote AppIcon-1024.png  ${png.length} bytes  (1024x1024, RGB, opaque)`);

  const small = encodePNG(toUint8(render(60)), 60, 60);
  writeFileSync(join(HERE, 'icon-preview-60.png'), small);
  console.log(`wrote icon-preview-60.png  ${small.length} bytes  (60x60, RGB, opaque)`);
}

main();
