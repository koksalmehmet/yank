// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { base64UrlDecode, base64UrlEncode, equalBytes, frame, randomBytes, utf8Encode } from './bytes';
import { FILE_CHUNK_SIZE, FileDescriptor, GCM_TAG_SIZE, PROTOCOL_VERSION, fileChunkCount, fileChunkNonce } from './protocol';
import { aesGcmOpen, aesGcmSeal } from './primitives';
import { Sha256Stream } from './sha256-stream';

export const SEALED_CHUNK_BYTES = FILE_CHUNK_SIZE + GCM_TAG_SIZE;
const VERSION_BYTES = 1;
const FILE_ID_BYTES = 16;
const FILE_KEY_BYTES = 32;
const SEAL_CHUNKS_PER_READ = 4;
const SEAL_READ_BYTES = FILE_CHUNK_SIZE * SEAL_CHUNKS_PER_READ;
const DOWNLOAD_ATTEMPTS = 4;
const DOWNLOAD_RETRY_BASE_MS = 500;

export interface SealedFileBlob {
  readonly blob: Blob;
  readonly descriptor: FileDescriptor;
}

export function storedFileLength(descriptor: FileDescriptor): number {
  return VERSION_BYTES + descriptor.length + GCM_TAG_SIZE * descriptor.chunks;
}

/** Fetches stored bytes `start` to `endInclusive` of one file. */
export type FileRangeReader = (start: number, endInclusive: number, signal?: AbortSignal) => Promise<Uint8Array<ArrayBuffer>>;

function sealedChunkLength(plainLength: number): number {
  return plainLength + GCM_TAG_SIZE;
}

/**
 * Seals a file of any size the way `sealFile` does, reading the source 4 MiB at a time and sealing 1 MiB chunks, so the
 * page never holds the whole file. The sealed bytes collect in a Blob, which the browser keeps outside the script heap.
 */
export async function sealFileBlob(
  source: Blob,
  onProgress?: (doneBytes: number, totalBytes: number) => void,
  existing?: FileDescriptor,
  fromChunk = 0
): Promise<SealedFileBlob> {
  const fileId = existing ? base64UrlDecode(existing.id) : randomBytes(FILE_ID_BYTES);
  const fileKey = existing ? base64UrlDecode(existing.key) : randomBytes(FILE_KEY_BYTES);
  const aad = frame(utf8Encode('yank-sync/1/file-chunk'), fileId);
  const chunks = fileChunkCount(source.size);
  const first = existing ? fromChunk : 0;
  const hash = new Sha256Stream();
  let stored = first === 0 ? new Blob([new Uint8Array([PROTOCOL_VERSION])]) : new Blob([]);
  let chunkIndex = first;
  let offset = first * FILE_CHUNK_SIZE;
  do {
    const piece = new Uint8Array(await source.slice(offset, offset + SEAL_READ_BYTES).arrayBuffer());
    if (first === 0) {
      hash.update(piece);
    }
    const sealedParts: Uint8Array<ArrayBuffer>[] = [];
    let pieceOffset = 0;
    do {
      const plain = piece.subarray(pieceOffset, pieceOffset + FILE_CHUNK_SIZE);
      sealedParts.push(await aesGcmSeal(fileKey, fileChunkNonce(chunkIndex, chunkIndex === chunks - 1), plain, aad));
      chunkIndex += 1;
      pieceOffset += FILE_CHUNK_SIZE;
    } while (pieceOffset < piece.byteLength);
    stored = new Blob([stored, ...sealedParts]);
    offset += piece.byteLength;
    onProgress?.(offset, source.size);
  } while (offset < source.size);
  return {
    blob: stored,
    descriptor:
      existing !== undefined && first > 0
        ? existing
        : {
            id: base64UrlEncode(fileId),
            key: base64UrlEncode(fileKey),
            length: source.size,
            chunks,
            sha256: base64UrlEncode(hash.digest()),
          },
  };
}

function delay(ms: number, signal?: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(new DOMException('Aborted', 'AbortError'));
      return;
    }
    const timer = setTimeout(resolve, ms);
    signal?.addEventListener(
      'abort',
      () => {
        clearTimeout(timer);
        reject(new DOMException('Aborted', 'AbortError'));
      },
      { once: true }
    );
  });
}

/**
 * Downloads and opens a sealed file four chunks per request. A request that fails is asked for again from the
 * same chunk, so a dropped connection resumes where it stopped. The hash and length are checked at the end.
 */
export async function openFileBlob(
  descriptor: FileDescriptor,
  readRange: FileRangeReader,
  mime: string,
  onProgress?: (doneBytes: number, totalBytes: number) => void,
  signal?: AbortSignal
): Promise<Blob> {
  if (descriptor.chunks !== fileChunkCount(descriptor.length)) {
    throw new Error('Invalid file chunk count');
  }
  const fileId = base64UrlDecode(descriptor.id);
  const fileKey = base64UrlDecode(descriptor.key);
  const expectedHash = base64UrlDecode(descriptor.sha256);
  if (fileId.byteLength !== FILE_ID_BYTES || fileKey.byteLength !== FILE_KEY_BYTES || expectedHash.byteLength !== 32) {
    throw new Error('Invalid file descriptor');
  }
  const aad = frame(utf8Encode('yank-sync/1/file-chunk'), fileId);
  const hash = new Sha256Stream();
  let output = new Blob([], { type: mime });
  let chunkIndex = 0;
  let plainOffset = 0;
  while (chunkIndex < descriptor.chunks) {
    const lastChunk = Math.min(chunkIndex + SEAL_CHUNKS_PER_READ, descriptor.chunks) - 1;
    const start = 1 + chunkIndex * sealedChunkLength(FILE_CHUNK_SIZE);
    const lastPlain = Math.min(FILE_CHUNK_SIZE, descriptor.length - lastChunk * FILE_CHUNK_SIZE);
    const end = 1 + lastChunk * sealedChunkLength(FILE_CHUNK_SIZE) + sealedChunkLength(lastPlain) - 1;
    const stored = await readWithRetry(readRange, start, end, signal);
    if (stored.byteLength !== end - start + 1) {
      throw new Error('Truncated encrypted file');
    }
    const plainParts: Uint8Array<ArrayBuffer>[] = [];
    let storedOffset = 0;
    for (let index = chunkIndex; index <= lastChunk; index++) {
      const plainLength = Math.min(FILE_CHUNK_SIZE, descriptor.length - index * FILE_CHUNK_SIZE);
      const sealed = stored.subarray(storedOffset, storedOffset + sealedChunkLength(plainLength));
      const plain = await aesGcmOpen(fileKey, fileChunkNonce(index, index === descriptor.chunks - 1), sealed, aad);
      if (plain.byteLength !== plainLength) {
        throw new Error('Unexpected decrypted chunk size');
      }
      hash.update(plain);
      plainParts.push(plain);
      storedOffset += sealedChunkLength(plainLength);
      plainOffset += plainLength;
    }
    output = new Blob([output, ...plainParts], { type: mime });
    chunkIndex = lastChunk + 1;
    onProgress?.(plainOffset, descriptor.length);
  }
  if (plainOffset !== descriptor.length || !equalBytes(hash.digest(), expectedHash)) {
    throw new Error('File hash mismatch');
  }
  return output;
}

async function readWithRetry(
  readRange: FileRangeReader,
  start: number,
  endInclusive: number,
  signal?: AbortSignal
): Promise<Uint8Array<ArrayBuffer>> {
  let failure: unknown = new Error('Download failed');
  for (let attempt = 0; attempt < DOWNLOAD_ATTEMPTS; attempt++) {
    try {
      return await readRange(start, endInclusive, signal);
    } catch (err) {
      if (signal?.aborted) {
        throw err;
      }
      failure = err;
      await delay(DOWNLOAD_RETRY_BASE_MS * 2 ** attempt, signal);
    }
  }
  throw failure;
}
