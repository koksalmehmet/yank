// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { utf8Encode } from '../crypto/bytes';

/** A QR symbol: `modules[y][x]` is true for a dark module. */
export interface QrCode {
  readonly size: number;
  readonly modules: readonly (readonly boolean[])[];
}

const MIN_VERSION = 1;
const MAX_VERSION = 40;
const MODE_BYTE = 0b0100;
const MODE_BITS = 4;
const SHORT_COUNT_BITS = 8;
const LONG_COUNT_BITS = 16;
const LONG_COUNT_FROM_VERSION = 10;
const PAD_BYTES: readonly number[] = [0xec, 0x11];
const MASK_COUNT = 8;
const FORMAT_BITS_LEVEL_M = 0;
const FORMAT_MASK = 0x5412;
const FORMAT_GENERATOR = 0x537;
const VERSION_GENERATOR = 0x1f25;
const VERSION_INFO_FROM = 7;
const GF_POLYNOMIAL = 0x11d;
const PENALTY_RUN = 3;
const PENALTY_BLOCK = 3;
const PENALTY_FINDER = 40;
const PENALTY_BALANCE = 10;
const RUN_HISTORY_LENGTH = 7;
const MIN_RUN_PENALTY = 5;

/** Error correction codewords in each block, level M, indexed by version. */
const ECC_CODEWORDS_PER_BLOCK: readonly number[] = [
  -1, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26, 26, 28, 28, 28, 28, 28, 28, 28, 28,
  28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28,
];

/** Number of error correction blocks, level M, indexed by version. */
const ERROR_CORRECTION_BLOCKS: readonly number[] = [
  -1, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10, 11, 13, 14, 16, 17, 17, 18, 20, 21, 23, 25, 26, 28, 29, 31, 33, 35,
  37, 38, 40, 43, 45, 47, 49,
];

function symbolSize(version: number): number {
  return version * 4 + 17;
}

function alignmentPositions(version: number): number[] {
  if (version === 1) {
    return [];
  }
  const count = Math.floor(version / 7) + 2;
  const step = version === 32 ? 26 : Math.ceil((version * 4 + 4) / (count * 2 - 2)) * 2;
  const positions = [6];
  for (let position = symbolSize(version) - 7; positions.length < count; position -= step) {
    positions.splice(1, 0, position);
  }
  return positions;
}

function rawDataModules(version: number): number {
  let modules = (16 * version + 128) * version + 64;
  if (version >= 2) {
    const count = Math.floor(version / 7) + 2;
    modules -= (25 * count - 10) * count - 55;
    if (version >= VERSION_INFO_FROM) {
      modules -= 36;
    }
  }
  return modules;
}

function dataCodewords(version: number): number {
  return Math.floor(rawDataModules(version) / 8) - ECC_CODEWORDS_PER_BLOCK[version] * ERROR_CORRECTION_BLOCKS[version];
}

function bitAt(value: number, index: number): boolean {
  return ((value >>> index) & 1) !== 0;
}

function gfMultiply(x: number, y: number): number {
  let product = 0;
  for (let i = 7; i >= 0; i--) {
    product = (product << 1) ^ ((product >>> 7) * GF_POLYNOMIAL);
    product ^= ((y >>> i) & 1) * x;
  }
  return product;
}

function reedSolomonDivisor(degree: number): number[] {
  const result = new Array<number>(degree).fill(0);
  result[degree - 1] = 1;
  let root = 1;
  for (let i = 0; i < degree; i++) {
    for (let j = 0; j < degree; j++) {
      result[j] = gfMultiply(result[j], root);
      if (j + 1 < degree) {
        result[j] ^= result[j + 1];
      }
    }
    root = gfMultiply(root, 0x02);
  }
  return result;
}

function reedSolomonRemainder(data: readonly number[], divisor: readonly number[]): number[] {
  const result = new Array<number>(divisor.length).fill(0);
  for (const byte of data) {
    const factor = byte ^ (result.shift() ?? 0);
    result.push(0);
    for (let i = 0; i < divisor.length; i++) {
      result[i] ^= gfMultiply(divisor[i], factor);
    }
  }
  return result;
}

function pickVersion(byteLength: number): number {
  for (let version = MIN_VERSION; version <= MAX_VERSION; version++) {
    const countBits = version < LONG_COUNT_FROM_VERSION ? SHORT_COUNT_BITS : LONG_COUNT_BITS;
    if (MODE_BITS + countBits + byteLength * 8 <= dataCodewords(version) * 8) {
      return version;
    }
  }
  throw new Error('The text is too long for a QR code');
}

function dataBytes(payload: Uint8Array, version: number): number[] {
  const bits: number[] = [];
  const append = (value: number, length: number): void => {
    for (let i = length - 1; i >= 0; i--) {
      bits.push((value >>> i) & 1);
    }
  };
  append(MODE_BYTE, MODE_BITS);
  append(payload.byteLength, version < LONG_COUNT_FROM_VERSION ? SHORT_COUNT_BITS : LONG_COUNT_BITS);
  for (const byte of payload) {
    append(byte, 8);
  }
  const capacityBits = dataCodewords(version) * 8;
  append(0, Math.min(4, capacityBits - bits.length));
  append(0, (8 - (bits.length % 8)) % 8);
  const bytes: number[] = [];
  for (let i = 0; i < bits.length; i += 8) {
    bytes.push(bits.slice(i, i + 8).reduce((acc, bit) => (acc << 1) | bit, 0));
  }
  for (let pad = 0; bytes.length < dataCodewords(version); pad++) {
    bytes.push(PAD_BYTES[pad % PAD_BYTES.length]);
  }
  return bytes;
}

function interleaveWithErrorCorrection(data: readonly number[], version: number): number[] {
  const blockCount = ERROR_CORRECTION_BLOCKS[version];
  const eccLength = ECC_CODEWORDS_PER_BLOCK[version];
  const rawCodewords = Math.floor(rawDataModules(version) / 8);
  const shortBlocks = blockCount - (rawCodewords % blockCount);
  const shortBlockLength = Math.floor(rawCodewords / blockCount);
  const divisor = reedSolomonDivisor(eccLength);
  const blocks: number[][] = [];
  const eccBlocks: number[][] = [];
  for (let i = 0, offset = 0; i < blockCount; i++) {
    const length = shortBlockLength - eccLength + (i < shortBlocks ? 0 : 1);
    const block = data.slice(offset, offset + length);
    offset += length;
    blocks.push(block);
    eccBlocks.push(reedSolomonRemainder(block, divisor));
  }
  const result: number[] = [];
  const longest = shortBlockLength - eccLength + 1;
  for (let i = 0; i < longest; i++) {
    for (const block of blocks) {
      if (i < block.length) {
        result.push(block[i]);
      }
    }
  }
  for (let i = 0; i < eccLength; i++) {
    for (const block of eccBlocks) {
      result.push(block[i]);
    }
  }
  return result;
}

class Grid {
  readonly modules: boolean[][];
  private readonly reserved: boolean[][];

  constructor(readonly size: number) {
    this.modules = Array.from({ length: size }, () => new Array<boolean>(size).fill(false));
    this.reserved = Array.from({ length: size }, () => new Array<boolean>(size).fill(false));
  }

  setFunction(x: number, y: number, dark: boolean): void {
    this.modules[y][x] = dark;
    this.reserved[y][x] = true;
  }

  isFunction(x: number, y: number): boolean {
    return this.reserved[y][x];
  }

  drawFunctionPatterns(version: number): void {
    const size = this.size;
    for (let i = 0; i < size; i++) {
      this.setFunction(6, i, i % 2 === 0);
      this.setFunction(i, 6, i % 2 === 0);
    }
    this.drawFinder(3, 3);
    this.drawFinder(size - 4, 3);
    this.drawFinder(3, size - 4);
    const positions = alignmentPositions(version);
    const last = positions.length - 1;
    for (let i = 0; i < positions.length; i++) {
      for (let j = 0; j < positions.length; j++) {
        if ((i === 0 && j === 0) || (i === 0 && j === last) || (i === last && j === 0)) {
          continue;
        }
        this.drawAlignment(positions[i], positions[j]);
      }
    }
    this.drawFormat(0);
    this.drawVersion(version);
  }

  drawFormat(mask: number): void {
    const size = this.size;
    const data = (FORMAT_BITS_LEVEL_M << 3) | mask;
    let remainder = data;
    for (let i = 0; i < 10; i++) {
      remainder = (remainder << 1) ^ ((remainder >>> 9) * FORMAT_GENERATOR);
    }
    const bits = ((data << 10) | remainder) ^ FORMAT_MASK;
    for (let i = 0; i <= 5; i++) {
      this.setFunction(8, i, bitAt(bits, i));
    }
    this.setFunction(8, 7, bitAt(bits, 6));
    this.setFunction(8, 8, bitAt(bits, 7));
    this.setFunction(7, 8, bitAt(bits, 8));
    for (let i = 9; i < 15; i++) {
      this.setFunction(14 - i, 8, bitAt(bits, i));
    }
    for (let i = 0; i < 8; i++) {
      this.setFunction(size - 1 - i, 8, bitAt(bits, i));
    }
    for (let i = 8; i < 15; i++) {
      this.setFunction(8, size - 15 + i, bitAt(bits, i));
    }
    this.setFunction(8, size - 8, true);
  }

  placeData(codewords: readonly number[]): void {
    const size = this.size;
    let bitIndex = 0;
    for (let right = size - 1; right >= 1; right -= 2) {
      if (right === 6) {
        right = 5;
      }
      for (let vertical = 0; vertical < size; vertical++) {
        for (let j = 0; j < 2; j++) {
          const x = right - j;
          const upward = ((right + 1) & 2) === 0;
          const y = upward ? size - 1 - vertical : vertical;
          if (!this.isFunction(x, y) && bitIndex < codewords.length * 8) {
            this.modules[y][x] = bitAt(codewords[bitIndex >>> 3], 7 - (bitIndex & 7));
            bitIndex++;
          }
        }
      }
    }
  }

  applyMask(mask: number): void {
    for (let y = 0; y < this.size; y++) {
      for (let x = 0; x < this.size; x++) {
        if (!this.isFunction(x, y) && maskApplies(mask, x, y)) {
          this.modules[y][x] = !this.modules[y][x];
        }
      }
    }
  }

  penalty(): number {
    const size = this.size;
    let result = 0;
    for (let y = 0; y < size; y++) {
      result += this.linePenalty((i) => this.modules[y][i]);
    }
    for (let x = 0; x < size; x++) {
      result += this.linePenalty((i) => this.modules[i][x]);
    }
    for (let y = 0; y < size - 1; y++) {
      for (let x = 0; x < size - 1; x++) {
        const color = this.modules[y][x];
        if (color === this.modules[y][x + 1] && color === this.modules[y + 1][x] && color === this.modules[y + 1][x + 1]) {
          result += PENALTY_BLOCK;
        }
      }
    }
    let dark = 0;
    for (const row of this.modules) {
      for (const module of row) {
        if (module) {
          dark++;
        }
      }
    }
    const total = size * size;
    const steps = Math.ceil(Math.abs(dark * 20 - total * 10) / total) - 1;
    return result + steps * PENALTY_BALANCE;
  }

  private linePenalty(read: (index: number) => boolean): number {
    let result = 0;
    let runColor = false;
    let runLength = 0;
    const history = new Array<number>(RUN_HISTORY_LENGTH).fill(0);
    for (let i = 0; i < this.size; i++) {
      const color = read(i);
      if (color === runColor) {
        runLength++;
        if (runLength === MIN_RUN_PENALTY) {
          result += PENALTY_RUN;
        } else if (runLength > MIN_RUN_PENALTY) {
          result++;
        }
      } else {
        this.addRun(runLength, history);
        if (!runColor) {
          result += this.finderPatterns(history) * PENALTY_FINDER;
        }
        runColor = color;
        runLength = 1;
      }
    }
    if (runColor) {
      this.addRun(runLength, history);
      runLength = 0;
    }
    runLength += this.size;
    this.addRun(runLength, history);
    return result + this.finderPatterns(history) * PENALTY_FINDER;
  }

  private addRun(runLength: number, history: number[]): void {
    const length = history[0] === 0 ? runLength + this.size : runLength;
    history.pop();
    history.unshift(length);
  }

  private finderPatterns(history: readonly number[]): number {
    const n = history[1];
    const core = n > 0 && history[2] === n && history[3] === n * 3 && history[4] === n && history[5] === n;
    return (core && history[0] >= n * 4 && history[6] >= n ? 1 : 0) + (core && history[6] >= n * 4 && history[0] >= n ? 1 : 0);
  }

  private drawFinder(centerX: number, centerY: number): void {
    for (let dy = -4; dy <= 4; dy++) {
      for (let dx = -4; dx <= 4; dx++) {
        const distance = Math.max(Math.abs(dx), Math.abs(dy));
        const x = centerX + dx;
        const y = centerY + dy;
        if (x >= 0 && x < this.size && y >= 0 && y < this.size) {
          this.setFunction(x, y, distance !== 2 && distance !== 4);
        }
      }
    }
  }

  private drawAlignment(centerX: number, centerY: number): void {
    for (let dy = -2; dy <= 2; dy++) {
      for (let dx = -2; dx <= 2; dx++) {
        this.setFunction(centerX + dx, centerY + dy, Math.max(Math.abs(dx), Math.abs(dy)) !== 1);
      }
    }
  }

  private drawVersion(version: number): void {
    if (version < VERSION_INFO_FROM) {
      return;
    }
    let remainder = version;
    for (let i = 0; i < 12; i++) {
      remainder = (remainder << 1) ^ ((remainder >>> 11) * VERSION_GENERATOR);
    }
    const bits = (version << 12) | remainder;
    for (let i = 0; i < 18; i++) {
      const dark = bitAt(bits, i);
      const a = this.size - 11 + (i % 3);
      const b = Math.floor(i / 3);
      this.setFunction(a, b, dark);
      this.setFunction(b, a, dark);
    }
  }
}

function maskApplies(mask: number, x: number, y: number): boolean {
  switch (mask) {
    case 0:
      return (x + y) % 2 === 0;
    case 1:
      return y % 2 === 0;
    case 2:
      return x % 3 === 0;
    case 3:
      return (x + y) % 3 === 0;
    case 4:
      return (Math.floor(x / 3) + Math.floor(y / 2)) % 2 === 0;
    case 5:
      return ((x * y) % 2) + ((x * y) % 3) === 0;
    case 6:
      return (((x * y) % 2) + ((x * y) % 3)) % 2 === 0;
    default:
      return (((x + y) % 2) + ((x * y) % 3)) % 2 === 0;
  }
}

/** Encodes text as a byte-mode QR symbol with error correction level M, using the smallest version that fits. */
export function encodeQr(text: string): QrCode {
  const payload = utf8Encode(text);
  const version = pickVersion(payload.byteLength);
  const codewords = interleaveWithErrorCorrection(dataBytes(payload, version), version);
  const grid = new Grid(symbolSize(version));
  grid.drawFunctionPatterns(version);
  grid.placeData(codewords);
  let bestMask = 0;
  let bestPenalty = Number.POSITIVE_INFINITY;
  for (let mask = 0; mask < MASK_COUNT; mask++) {
    grid.applyMask(mask);
    grid.drawFormat(mask);
    const penalty = grid.penalty();
    if (penalty < bestPenalty) {
      bestMask = mask;
      bestPenalty = penalty;
    }
    grid.applyMask(mask);
  }
  grid.applyMask(bestMask);
  grid.drawFormat(bestMask);
  return { size: grid.size, modules: grid.modules };
}
