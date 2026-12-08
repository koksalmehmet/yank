// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

const BLOCK_BYTES = 64;
const DIGEST_BYTES = 32;
const LENGTH_FIELD_BYTES = 8;
const WORD_ROUNDS = 64;
const UINT32_RANGE = 0x1_0000_0000;

const ROUND_CONSTANTS = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);

function rotateRight(value: number, bits: number): number {
  return (value >>> bits) | (value << (32 - bits));
}

/**
 * A running SHA-256. WebCrypto can only hash a whole buffer, so a file sealed or opened piece by piece
 * keeps its hash here instead of holding every byte in memory.
 */
export class Sha256Stream {
  private readonly state = new Uint32Array([
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ]);
  private readonly pending = new Uint8Array(BLOCK_BYTES);
  private readonly schedule = new Uint32Array(WORD_ROUNDS);
  private pendingLength = 0;
  private totalLength = 0;
  private finished = false;

  update(data: Uint8Array): void {
    if (this.finished) {
      throw new Error('The hash is already finished');
    }
    this.totalLength += data.byteLength;
    let offset = 0;
    if (this.pendingLength > 0) {
      const take = Math.min(BLOCK_BYTES - this.pendingLength, data.byteLength);
      this.pending.set(data.subarray(0, take), this.pendingLength);
      this.pendingLength += take;
      offset = take;
      if (this.pendingLength < BLOCK_BYTES) {
        return;
      }
      this.compress(this.pending, 0);
      this.pendingLength = 0;
    }
    while (offset + BLOCK_BYTES <= data.byteLength) {
      this.compress(data, offset);
      offset += BLOCK_BYTES;
    }
    if (offset < data.byteLength) {
      this.pending.set(data.subarray(offset), 0);
      this.pendingLength = data.byteLength - offset;
    }
  }

  digest(): Uint8Array<ArrayBuffer> {
    if (this.finished) {
      throw new Error('The hash is already finished');
    }
    this.finished = true;
    const bitLength = this.totalLength * 8;
    const padded = new Uint8Array(BLOCK_BYTES * 2);
    padded.set(this.pending.subarray(0, this.pendingLength), 0);
    padded[this.pendingLength] = 0x80;
    const paddedLength = this.pendingLength + 1 + LENGTH_FIELD_BYTES <= BLOCK_BYTES ? BLOCK_BYTES : BLOCK_BYTES * 2;
    const view = new DataView(padded.buffer);
    view.setUint32(paddedLength - 8, Math.floor(bitLength / UINT32_RANGE));
    view.setUint32(paddedLength - 4, bitLength % UINT32_RANGE);
    for (let offset = 0; offset < paddedLength; offset += BLOCK_BYTES) {
      this.compress(padded, offset);
    }
    const out = new Uint8Array(new ArrayBuffer(DIGEST_BYTES));
    const outView = new DataView(out.buffer);
    for (let i = 0; i < this.state.length; i++) {
      outView.setUint32(i * 4, this.state[i]);
    }
    return out;
  }

  private compress(block: Uint8Array, offset: number): void {
    const w = this.schedule;
    const view = new DataView(block.buffer, block.byteOffset + offset, BLOCK_BYTES);
    for (let i = 0; i < 16; i++) {
      w[i] = view.getUint32(i * 4);
    }
    for (let i = 16; i < WORD_ROUNDS; i++) {
      const s0 = rotateRight(w[i - 15], 7) ^ rotateRight(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      const s1 = rotateRight(w[i - 2], 17) ^ rotateRight(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) | 0;
    }
    let a = this.state[0];
    let b = this.state[1];
    let c = this.state[2];
    let d = this.state[3];
    let e = this.state[4];
    let f = this.state[5];
    let g = this.state[6];
    let h = this.state[7];
    for (let i = 0; i < WORD_ROUNDS; i++) {
      const sum1 = rotateRight(e, 6) ^ rotateRight(e, 11) ^ rotateRight(e, 25);
      const choose = (e & f) ^ (~e & g);
      const temp1 = (h + sum1 + choose + ROUND_CONSTANTS[i] + w[i]) | 0;
      const sum0 = rotateRight(a, 2) ^ rotateRight(a, 13) ^ rotateRight(a, 22);
      const majority = (a & b) ^ (a & c) ^ (b & c);
      const temp2 = (sum0 + majority) | 0;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) | 0;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) | 0;
    }
    this.state[0] += a;
    this.state[1] += b;
    this.state[2] += c;
    this.state[3] += d;
    this.state[4] += e;
    this.state[5] += f;
    this.state[6] += g;
    this.state[7] += h;
  }
}
