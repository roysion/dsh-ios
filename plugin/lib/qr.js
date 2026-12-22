/**
 * Dependency-free QR Code encoder (byte mode, versions 1–10, error correction L
 * and M) plus a compact SVG renderer.
 *
 * The pairing payload is a short `dshios://pair?...` URL, so versions 1–10 cover
 * it with room to spare and keep the tables small enough to audit. The encoder
 * follows ISO/IEC 18004: mode indicator, character count, data codewords,
 * Reed–Solomon blocks over GF(2^8), interleaving, function patterns, format and
 * version information, data placement and the mask penalty score.
 */

/** Error-correction tables: `[ecCodewordsPerBlock, blocks1, data1, blocks2, data2]`. */
const BLOCKS = Object.freeze({
  L: Object.freeze([
    null,
    [7, 1, 19],
    [10, 1, 34],
    [15, 1, 55],
    [20, 1, 80],
    [26, 1, 108],
    [18, 2, 68],
    [20, 2, 78],
    [24, 2, 97],
    [30, 2, 116],
    [18, 2, 68, 2, 69],
  ]),
  M: Object.freeze([
    null,
    [10, 1, 16],
    [16, 1, 28],
    [26, 1, 44],
    [18, 2, 32],
    [24, 2, 43],
    [16, 4, 27],
    [18, 4, 31],
    [22, 2, 38, 2, 39],
    [22, 3, 36, 2, 37],
    [26, 4, 43, 1, 44],
  ]),
})

/** Format-information bits of each supported error-correction level. */
const EC_FORMAT_BITS = Object.freeze({ L: 0b01, M: 0b00 })

/** Alignment-pattern centre coordinates per version. */
const ALIGNMENT = Object.freeze([
  null,
  [],
  [6, 18],
  [6, 22],
  [6, 26],
  [6, 30],
  [6, 34],
  [6, 22, 38],
  [6, 24, 42],
  [6, 26, 46],
  [6, 28, 50],
])

const MAX_VERSION = 10

/**
 * Total data codewords of one version and level.
 * @param {number} version - 1 through 10.
 * @param {'L'|'M'} ec - error-correction level.
 * @returns {number} data codewords.
 */
function dataCodewords(version, ec) {
  const [, blocks1, data1, blocks2 = 0, data2 = 0] = BLOCKS[ec][version]
  return blocks1 * data1 + blocks2 * data2
}

/**
 * Multiply two GF(2^8) elements modulo x^8+x^4+x^3+x^2+1.
 * @param {number} x - left element.
 * @param {number} y - right element.
 * @returns {number} product.
 */
function gfMul(x, y) {
  let z = 0
  for (let i = 7; i >= 0; i -= 1) {
    z = (z << 1) ^ ((z >>> 7) * 0x11d)
    z ^= ((y >>> i) & 1) * x
  }
  return z
}

/**
 * Reed–Solomon generator polynomial of one degree.
 * @param {number} degree - number of error-correction codewords.
 * @returns {number[]} coefficients, highest order first.
 */
function rsDivisor(degree) {
  const result = new Array(degree).fill(0)
  result[degree - 1] = 1
  let root = 1
  for (let i = 0; i < degree; i += 1) {
    for (let j = 0; j < degree; j += 1) {
      result[j] = gfMul(result[j], root)
      if (j + 1 < degree) result[j] ^= result[j + 1]
    }
    root = gfMul(root, 0x02)
  }
  return result
}

/**
 * @param {number[]} data - data codewords of one block.
 * @param {number[]} divisor - generator polynomial.
 * @returns {number[]} the block's error-correction codewords.
 */
function rsRemainder(data, divisor) {
  const result = divisor.map(() => 0)
  for (const byte of data) {
    const factor = byte ^ result.shift()
    result.push(0)
    divisor.forEach((coefficient, index) => { result[index] ^= gfMul(coefficient, factor) })
  }
  return result
}

/**
 * @param {number[]} bits - destination bit list.
 * @param {number} value - value to append.
 * @param {number} length - bit count.
 */
function pushBits(bits, value, length) {
  for (let i = length - 1; i >= 0; i -= 1) bits.push((value >>> i) & 1)
}

/**
 * Encode the payload into interleaved codewords.
 * @param {string} text - payload text, encoded as UTF-8 bytes.
 * @param {number} version - chosen version.
 * @param {'L'|'M'} ec - error-correction level.
 * @returns {number[]} interleaved codewords, data first then error correction.
 */
function codewords(text, version, ec) {
  const bytes = Buffer.from(text, 'utf8')
  const capacityBits = dataCodewords(version, ec) * 8
  const bits = []
  pushBits(bits, 0b0100, 4)
  pushBits(bits, bytes.length, version <= 9 ? 8 : 16)
  for (const byte of bytes) pushBits(bits, byte, 8)
  if (bits.length > capacityBits) throw new Error('payload does not fit the chosen version')
  pushBits(bits, 0, Math.min(4, capacityBits - bits.length))
  while (bits.length % 8 !== 0) bits.push(0)
  for (let pad = 0xec; bits.length < capacityBits; pad ^= 0xec ^ 0x11) pushBits(bits, pad, 8)

  const data = []
  for (let i = 0; i < bits.length; i += 8) {
    let value = 0
    for (let j = 0; j < 8; j += 1) value = (value << 1) | bits[i + j]
    data.push(value)
  }

  const [ecPerBlock, blocks1, data1, blocks2 = 0, data2 = 0] = BLOCKS[ec][version]
  const divisor = rsDivisor(ecPerBlock)
  const blocks = []
  let offset = 0
  for (let i = 0; i < blocks1; i += 1) {
    blocks.push(data.slice(offset, offset + data1))
    offset += data1
  }
  for (let i = 0; i < blocks2; i += 1) {
    blocks.push(data.slice(offset, offset + data2))
    offset += data2
  }

  const result = []
  const longest = Math.max(...blocks.map(block => block.length))
  for (let i = 0; i < longest; i += 1) {
    for (const block of blocks) if (i < block.length) result.push(block[i])
  }
  const corrections = blocks.map(block => rsRemainder(block, divisor))
  for (let i = 0; i < ecPerBlock; i += 1) {
    for (const block of corrections) result.push(block[i])
  }
  return result
}

/**
 * Format information: five data bits plus a BCH(15,5) check, masked.
 * @param {'L'|'M'} ec - error-correction level.
 * @param {number} mask - mask pattern 0–7.
 * @returns {number} 15-bit value.
 */
function formatBits(ec, mask) {
  const data = (EC_FORMAT_BITS[ec] << 3) | mask
  let remainder = data
  for (let i = 0; i < 10; i += 1) remainder = (remainder << 1) ^ ((remainder >>> 9) * 0x537)
  return ((data << 10) | remainder) ^ 0x5412
}

/**
 * Version information for versions 7 and up.
 * @param {number} version - version number.
 * @returns {number} 18-bit value.
 */
function versionInfoBits(version) {
  let remainder = version
  for (let i = 0; i < 12; i += 1) remainder = (remainder << 1) ^ ((remainder >>> 11) * 0x1f25)
  return (version << 12) | remainder
}

/**
 * Whether a mask pattern inverts one module.
 * @param {number} mask - mask pattern 0–7.
 * @param {number} x - column.
 * @param {number} y - row.
 * @returns {boolean} true when the module is inverted.
 */
function maskBit(mask, x, y) {
  switch (mask) {
    case 0: return (x + y) % 2 === 0
    case 1: return y % 2 === 0
    case 2: return x % 3 === 0
    case 3: return (x + y) % 3 === 0
    case 4: return (Math.floor(y / 2) + Math.floor(x / 3)) % 2 === 0
    case 5: return ((x * y) % 2) + ((x * y) % 3) === 0
    case 6: return (((x * y) % 2) + ((x * y) % 3)) % 2 === 0
    default: return (((x + y) % 2) + ((x * y) % 3)) % 2 === 0
  }
}

/**
 * Build one version's module matrix for a fixed mask.
 * @param {number} version - version number.
 * @param {'L'|'M'} ec - error-correction level.
 * @param {string} text - payload text.
 * @param {number} mask - mask pattern 0–7.
 * @returns {{size: number, modules: boolean[][]}} the matrix.
 */
function buildMatrix(version, ec, text, mask) {
  const size = version * 4 + 17
  const modules = Array.from({ length: size }, () => new Array(size).fill(false))
  const reserved = Array.from({ length: size }, () => new Array(size).fill(false))

  /** @param {number} x - column. @param {number} y - row. @param {boolean} dark - module value. */
  const setFunction = (x, y, dark) => {
    if (x < 0 || y < 0 || x >= size || y >= size) return
    modules[y][x] = dark
    reserved[y][x] = true
  }

  // Timing patterns first: the three finder patterns overwrite their ends, which
  // is exactly the precedence the specification gives them.
  for (let i = 0; i < size; i += 1) {
    setFunction(6, i, i % 2 === 0)
    setFunction(i, 6, i % 2 === 0)
  }
  // Finder patterns with their separators.
  for (const [centreX, centreY] of [[3, 3], [size - 4, 3], [3, size - 4]]) {
    for (let dy = -4; dy <= 4; dy += 1) {
      for (let dx = -4; dx <= 4; dx += 1) {
        const distance = Math.max(Math.abs(dx), Math.abs(dy))
        setFunction(centreX + dx, centreY + dy, distance !== 2 && distance !== 4)
      }
    }
  }

  // Alignment patterns, skipping the three that would overlap a finder.
  const centres = ALIGNMENT[version]
  for (const centreY of centres) {
    for (const centreX of centres) {
      if ((centreX === 6 && centreY === 6) || (centreX === 6 && centreY === size - 7) || (centreX === size - 7 && centreY === 6)) continue
      for (let dy = -2; dy <= 2; dy += 1) {
        for (let dx = -2; dx <= 2; dx += 1) {
          setFunction(centreX + dx, centreY + dy, Math.max(Math.abs(dx), Math.abs(dy)) !== 1)
        }
      }
    }
  }

  // Format information (both copies) and the always-dark module.
  const format = formatBits(ec, mask)
  const formatBit = index => ((format >>> index) & 1) !== 0
  for (let i = 0; i <= 5; i += 1) setFunction(8, i, formatBit(i))
  setFunction(8, 7, formatBit(6))
  setFunction(8, 8, formatBit(7))
  setFunction(7, 8, formatBit(8))
  for (let i = 9; i < 15; i += 1) setFunction(14 - i, 8, formatBit(i))
  for (let i = 0; i < 8; i += 1) setFunction(size - 1 - i, 8, formatBit(i))
  for (let i = 8; i < 15; i += 1) setFunction(8, size - 15 + i, formatBit(i))
  setFunction(8, size - 8, true)

  // Version information (versions 7 and up), both copies.
  if (version >= 7) {
    const info = versionInfoBits(version)
    for (let i = 0; i < 18; i += 1) {
      const bit = ((info >>> i) & 1) !== 0
      const a = size - 11 + (i % 3)
      const b = Math.floor(i / 3)
      setFunction(a, b, bit)
      setFunction(b, a, bit)
    }
  }

  // Data placement: two-module columns right to left, alternating direction.
  const bits = []
  for (const codeword of codewords(text, version, ec)) pushBits(bits, codeword, 8)
  let index = 0
  for (let right = size - 1; right >= 1; right -= 2) {
    if (right === 6) right = 5
    for (let vertical = 0; vertical < size; vertical += 1) {
      for (let j = 0; j < 2; j += 1) {
        const x = right - j
        const upward = ((right + 1) & 2) === 0
        const y = upward ? size - 1 - vertical : vertical
        if (reserved[y][x]) continue
        modules[y][x] = index < bits.length && bits[index] === 1
        index += 1
      }
    }
  }

  // Mask the data modules.
  for (let y = 0; y < size; y += 1) {
    for (let x = 0; x < size; x += 1) {
      if (!reserved[y][x] && maskBit(mask, x, y)) modules[y][x] = !modules[y][x]
    }
  }
  return { size, modules }
}

/**
 * Mask penalty score (rules N1–N4 of the specification).
 * @param {boolean[][]} modules - candidate matrix.
 * @param {number} size - module count per side.
 * @returns {number} the penalty; lower is better.
 */
function penalty(modules, size) {
  let score = 0
  const lines = []
  for (let y = 0; y < size; y += 1) lines.push(modules[y].map(dark => (dark ? '1' : '0')).join(''))
  for (let x = 0; x < size; x += 1) {
    let column = ''
    for (let y = 0; y < size; y += 1) column += modules[y][x] ? '1' : '0'
    lines.push(column)
  }
  for (const line of lines) {
    // N1: runs of five or more.
    let run = 1
    for (let i = 1; i < line.length; i += 1) {
      if (line[i] === line[i - 1]) run += 1
      else {
        if (run >= 5) score += 3 + (run - 5)
        run = 1
      }
    }
    if (run >= 5) score += 3 + (run - 5)
    // N3: finder-like patterns with four light modules on either side.
    for (const pattern of ['10111010000', '00001011101']) {
      let at = line.indexOf(pattern)
      while (at !== -1) {
        score += 40
        at = line.indexOf(pattern, at + 1)
      }
    }
  }
  // N2: 2x2 blocks of one colour.
  for (let y = 0; y < size - 1; y += 1) {
    for (let x = 0; x < size - 1; x += 1) {
      const dark = modules[y][x]
      if (dark === modules[y][x + 1] && dark === modules[y + 1][x] && dark === modules[y + 1][x + 1]) score += 3
    }
  }
  // N4: deviation from the 50% dark ratio.
  let dark = 0
  for (const row of modules) for (const module of row) if (module) dark += 1
  const total = size * size
  const deviation = Math.abs(dark * 20 - total * 10)
  score += Math.floor(deviation / total) * 10
  return score
}

/**
 * Encode a payload.
 * @param {string} text - payload text.
 * @param {object} [options] - encoding options.
 * @param {'L'|'M'} [options.ec] - error-correction level, default `M`.
 * @param {number} [options.version] - force one version instead of choosing the smallest.
 * @param {number} [options.mask] - force one mask pattern instead of the best-scoring one.
 * @returns {{size: number, version: number, ec: 'L'|'M', mask: number, modules: boolean[][]}} the matrix.
 */
export function encodeQr(text, { ec = 'M', version, mask } = {}) {
  if (typeof text !== 'string' || text === '') throw new Error('QR payload must be a non-empty string')
  if (EC_FORMAT_BITS[ec] === undefined) throw new Error('QR error correction must be "L" or "M"')
  const byteLength = Buffer.byteLength(text, 'utf8')
  let chosen = version
  if (chosen === undefined) {
    for (let candidate = 1; candidate <= MAX_VERSION; candidate += 1) {
      const countBits = candidate <= 9 ? 8 : 16
      if (4 + countBits + byteLength * 8 <= dataCodewords(candidate, ec) * 8) {
        chosen = candidate
        break
      }
    }
  }
  if (chosen === undefined || chosen < 1 || chosen > MAX_VERSION || !Number.isInteger(chosen)) {
    throw new Error(`QR payload of ${String(byteLength)} bytes does not fit versions 1-${String(MAX_VERSION)}`)
  }
  if (mask !== undefined) {
    const matrix = buildMatrix(chosen, ec, text, mask)
    return { ...matrix, version: chosen, ec, mask }
  }
  let best
  for (let candidate = 0; candidate < 8; candidate += 1) {
    const matrix = buildMatrix(chosen, ec, text, candidate)
    const score = penalty(matrix.modules, matrix.size)
    if (best === undefined || score < best.score) best = { ...matrix, score, mask: candidate }
  }
  return { size: best.size, modules: best.modules, version: chosen, ec, mask: best.mask }
}

/**
 * Escape the five XML metacharacters.
 * @param {string} text - raw text.
 * @returns {string} escaped text.
 */
function xml(text) {
  return text
    .replace(/&/gu, '&amp;')
    .replace(/</gu, '&lt;')
    .replace(/>/gu, '&gt;')
    .replace(/"/gu, '&quot;')
    .replace(/'/gu, '&apos;')
}

/**
 * Render a payload as a self-contained SVG with a quiet zone.
 *
 * Sizing: the SVG is *fluid* by default — `width="100%" height="100%"` plus
 * `preserveAspectRatio` — so the element that embeds it owns the size. A fixed
 * pixel size larger than its container used to overflow the settings card and
 * paint over the neighbouring text; the page now just sizes the box. Pass
 * `size` when a fixed pixel square is genuinely wanted (docs, screenshots,
 * tests).
 * @param {string} text - payload text.
 * @param {object} [options] - rendering options.
 * @param {'L'|'M'} [options.ec] - error-correction level.
 * @param {number} [options.margin] - quiet-zone width in modules, default 4.
 * @param {number} [options.size] - fixed pixel width and height; fluid when omitted.
 * @param {string} [options.dark] - dark module colour.
 * @param {string} [options.light] - background colour.
 * @param {string} [options.title] - accessible title.
 * @returns {string} an `<svg>` document fragment.
 */
export function qrSvg(text, { ec = 'M', margin = 4, size, dark = '#000000', light = '#ffffff', title } = {}) {
  const { size: modulesAcross, modules } = encodeQr(text, { ec })
  const extent = modulesAcross + margin * 2
  const runs = []
  for (let y = 0; y < modulesAcross; y += 1) {
    let x = 0
    while (x < modulesAcross) {
      if (!modules[y][x]) {
        x += 1
        continue
      }
      let width = 1
      while (x + width < modulesAcross && modules[y][x + width]) width += 1
      runs.push(`M${String(x + margin)} ${String(y + margin)}h${String(width)}v1h-${String(width)}z`)
      x += width
    }
  }
  const label = title === undefined ? '' : `<title>${xml(title)}</title>`
  const fixed = typeof size === 'number' && Number.isFinite(size) && size > 0
  // The inline `style` as well as the attributes: an embedding page cannot
  // stretch the code, and `display:block` removes the inline-baseline gap.
  const dimensions = fixed
    ? ` width="${String(Math.round(size))}" height="${String(Math.round(size))}"`
    : ' width="100%" height="100%" style="display:block;width:100%;height:100%"'
  return [
    `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${String(extent)} ${String(extent)}"`,
    ' preserveAspectRatio="xMidYMid meet"',
    dimensions,
    ' role="img" shape-rendering="crispEdges">',
    label,
    `<rect width="${String(extent)}" height="${String(extent)}" fill="${xml(light)}"/>`,
    `<path fill="${xml(dark)}" d="${runs.join('')}"/>`,
    '</svg>',
  ].join('')
}
