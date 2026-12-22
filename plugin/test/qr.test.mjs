import assert from 'node:assert/strict'
import { test } from 'node:test'

import { encodeQr, qrSvg } from '../lib/qr.js'

/**
 * Reference matrix for `dshios://pair?o=x&i=y&k=dsh1.y.z`, error correction M,
 * version 3, mask 3. Derived from an independent encoder (`qrencode -l M -8`)
 * and confirmed module-for-module against this encoder with the mask forced.
 */
const VECTOR_TEXT = 'dshios://pair?o=x&i=y&k=dsh1.y.z'
const VECTOR = [
  '#######.########.####.#######',
  '#.....#.####.#..#...#.#.....#',
  '#.###.#....#....#.#.#.#.###.#',
  '#.###.#.###.#.##.##...#.###.#',
  '#.###.#..#..#.#.#.###.#.###.#',
  '#.....#...#..#.##.###.#.....#',
  '#######.#.#.#.#.#.#.#.#######',
  '........###....####.#........',
  '#.##.###....##.#.##.#.#..#.##',
  '....#....##..###..###.###.###',
  '#.....####..##..###......###.',
  '#......####.....#..##...#...#',
  '.#..###..#.#..##.#.###....###',
  '##..##.....#..#.#######..#..#',
  '.##.#####.####.###.###.#..###',
  '#....#.##...#.#.#.....#.##..#',
  '#.##.##.#.##..##..####.###...',
  '..#.##.#.#.##.#.##..#..#.#.#.',
  '#.....#..##.####..#...#.###..',
  '...##..##.#.####.#.#.###..#..',
  '.#....#.##.#.###.#.######.###',
  '........#.###...#...#...#.###',
  '#######.#####.#..#.##.#.#..#.',
  '#.....#.#....###..###...##..#',
  '#.###.#..####....##.#####.##.',
  '#.###.#.#..##..#....#...##..#',
  '#.###.#.##..###..#####.#..#.#',
  '#.....#..##.#..#..###.##...#.',
  '#######.###..#.##.####..#..#.',
]

test('the encoder reproduces the reference matrix for a known payload', () => {
  const { size, modules, version, mask, ec } = encodeQr(VECTOR_TEXT, { ec: 'M', mask: 3 })
  assert.equal(size, 29)
  assert.equal(version, 3)
  assert.equal(ec, 'M')
  assert.equal(mask, 3)
  const actual = modules.map(row => row.map(dark => (dark ? '#' : '.')).join(''))
  assert.deepEqual(actual, VECTOR)
})

test('the symbol size is always 17 + 4 * version', () => {
  for (const text of ['A', 'x'.repeat(20), 'x'.repeat(60), 'x'.repeat(120), 'x'.repeat(213)]) {
    const { size, version } = encodeQr(text, { ec: 'M' })
    assert.equal(size, 17 + version * 4)
    assert.ok(version >= 1 && version <= 10)
  }
})

test('version selection uses the smallest version that fits', () => {
  // Version 1-M holds 16 data codewords: 4 mode bits + 8 count bits leaves 14 bytes.
  assert.equal(encodeQr('x'.repeat(14), { ec: 'M' }).version, 1)
  assert.equal(encodeQr('x'.repeat(15), { ec: 'M' }).version, 2)
  assert.equal(encodeQr('x'.repeat(14), { ec: 'L' }).version, 1)
  assert.equal(encodeQr('x'.repeat(18), { ec: 'L' }).version, 2)
  assert.throws(() => encodeQr('x'.repeat(272), { ec: 'L' }), /does not fit/u)
})

test('finder, timing and dark-module patterns are in place', () => {
  const { size, modules } = encodeQr(VECTOR_TEXT, { ec: 'M' })
  const dark = (x, y) => modules[y][x]
  for (const [originX, originY] of [[0, 0], [size - 7, 0], [0, size - 7]]) {
    assert.equal(dark(originX, originY), true)
    assert.equal(dark(originX + 1, originY + 1), false)
    assert.equal(dark(originX + 3, originY + 3), true)
    assert.equal(dark(originX + 6, originY + 6), true)
  }
  for (let i = 8; i < size - 8; i += 1) {
    assert.equal(dark(i, 6), i % 2 === 0, `horizontal timing at ${String(i)}`)
    assert.equal(dark(6, i), i % 2 === 0, `vertical timing at ${String(i)}`)
  }
  assert.equal(dark(8, size - 8), true, 'the always-dark module')
})

test('the SVG is fluid by default and carries a four-module quiet zone and one path', () => {
  const { size } = encodeQr(VECTOR_TEXT, { ec: 'M' })
  const svg = qrSvg(VECTOR_TEXT, { ec: 'M', margin: 4 })
  assert.match(svg, /^<svg xmlns="http:\/\/www\.w3\.org\/2000\/svg" viewBox="0 0 37 37"/u)
  // Fluid: the embedding box owns the size, so a 180 px card cannot be
  // overflowed by a fixed 222 px code.
  assert.match(svg, /preserveAspectRatio="xMidYMid meet"/u)
  assert.match(svg, /width="100%" height="100%"/u)
  assert.equal(svg.includes('style="display:block;width:100%;height:100%"'), true)
  assert.equal(svg.includes(`viewBox="0 0 ${String(size + 8)} ${String(size + 8)}"`), true)
  assert.equal((svg.match(/<path /gu) ?? []).length, 1)
  assert.equal(svg.includes('<rect width="37" height="37"'), true)
  // Every dark module lies inside the quiet zone.
  const coordinates = [...svg.matchAll(/M(\d+) (\d+)/gu)].map(match => [Number(match[1]), Number(match[2])])
  for (const [x, y] of coordinates) {
    assert.ok(x >= 4 && y >= 4 && x < size + 4 && y < size + 4)
  }
})

test('a fixed pixel size is still available when a square is wanted', () => {
  const svg = qrSvg(VECTOR_TEXT, { ec: 'M', size: 240 })
  assert.match(svg, /width="240" height="240"/u)
  assert.equal(svg.includes('width="100%"'), false)
})

test('the SVG escapes an injected title', () => {
  const svg = qrSvg(VECTOR_TEXT, { title: '<script>&"' })
  assert.equal(svg.includes('<script>'), false)
  assert.equal(svg.includes('&lt;script&gt;'), true)
})
