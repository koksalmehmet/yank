// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { RemoteRecord } from '../models/sync.models';

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function readConflict(value: unknown): RemoteRecord | null | undefined {
  if (value === null || value === undefined) {
    return value;
  }
  if (!isRecord(value)) {
    return undefined;
  }
  const collection = value['collection'];
  const id = value['id'];
  const position = value['position'];
  const salt = value['salt'];
  const ciphertext = value['ciphertext'];
  if (
    typeof collection !== 'string' ||
    typeof id !== 'string' ||
    typeof position !== 'number' ||
    !Number.isFinite(position) ||
    typeof salt !== 'string' ||
    typeof ciphertext !== 'string'
  ) {
    return undefined;
  }
  return { collection, id, position, salt, ciphertext };
}

const maxRetryAfterSeconds = 60;

export class ApiError extends Error {
  constructor(
    public readonly status: number,
    public readonly code: string,
    public readonly conflictRecord?: RemoteRecord | null,
    public readonly retryAfter?: number
  ) {
    super(code);
  }
}

const TRANSIENT_STATUSES: ReadonlySet<number> = new Set([404, 408, 429]);
const SERVER_ERROR_FROM = 500;

export function isTransientFailure(err: unknown): boolean {
  if (err instanceof ApiError) {
    return TRANSIENT_STATUSES.has(err.status) || err.status >= SERVER_ERROR_FROM;
  }
  return err instanceof TypeError;
}

export const OUT_OF_SPACE_MESSAGE = 'Your server is out of space.';

/** The words for a failed write: a full account says so, anything else uses the caller's own line. */
export function writeFailureMessage(err: unknown, fallback: string): string {
  return err instanceof ApiError && err.status === 413 && err.code === 'quota-exceeded' ? OUT_OF_SPACE_MESSAGE : fallback;
}

export function formBody(fields: readonly (readonly [string, string])[]): string {
  return fields.map(([name, value]) => `${encodeURIComponent(name)}=${encodeURIComponent(value)}`).join('&');
}

export function retryDelayMs(header: string | null): number | null {
  if (!header) {
    return null;
  }
  const text = header.trim();
  if (!/^\d+$/.test(text)) {
    return null;
  }
  const seconds = Number.parseInt(text, 10);
  if (!Number.isFinite(seconds)) {
    return null;
  }
  return Math.min(seconds, maxRetryAfterSeconds) * 1000;
}

export function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => {
    setTimeout(resolve, ms);
  });
}

export async function syncFetch(url: string, expectedOrigin: string, init: RequestInit): Promise<Response> {
  const response = await fetch(url, {
    ...init,
    credentials: 'omit',
    cache: 'no-store',
    referrerPolicy: 'no-referrer',
    redirect: 'error',
  });
  if (response.redirected) {
    throw new Error('The sync server attempted an unexpected redirect.');
  }
  if (response.url) {
    let actualOrigin: string;
    try {
      actualOrigin = new URL(response.url).origin;
    } catch {
      throw new Error('The sync server returned an unexpected response origin.');
    }
    if (actualOrigin !== expectedOrigin) {
      throw new Error('The sync server attempted an unexpected redirect.');
    }
  }
  return response;
}

export async function readApiError(response: Response): Promise<ApiError> {
  const retryHeader = response.headers.get('Retry-After');
  const retryParsed = retryHeader ? Number.parseInt(retryHeader, 10) : undefined;
  const retryAfter = Number.isFinite(retryParsed) ? retryParsed : undefined;
  try {
    const parsed: unknown = await response.json();
    if (!isRecord(parsed) || typeof parsed['error'] !== 'string') {
      return new ApiError(response.status, 'unknown', undefined, retryAfter);
    }
    return new ApiError(response.status, parsed['error'], readConflict(parsed['record']), retryAfter);
  } catch (err) {
    if (err instanceof ApiError) {
      throw err;
    }
    return new ApiError(response.status, 'unknown', undefined, retryAfter);
  }
}

export async function errorCode(response: Response): Promise<string> {
  try {
    const parsed = (await response.json()) as { readonly error?: unknown };
    return typeof parsed.error === 'string' ? parsed.error : '';
  } catch {
    return '';
  }
}
