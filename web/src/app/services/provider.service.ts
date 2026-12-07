// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, effect, inject, signal } from '@angular/core';
import { AuthService } from './auth.service';

const ADDRESS_STORAGE_KEY = 'yank.provider.address';
const MODEL_STORAGE_KEY = 'yank.provider.model';
const SPEECH_MODEL_STORAGE_KEY = 'yank.provider.speechModel';
const MAX_HTTP_PORT = 65_535;
const CHAT_TIMEOUT_MS = 120_000;
const SPEECH_TIMEOUT_MS = 180_000;
const LOOPBACK_OCTET_PATTERN = /^(0|[1-9]\d{0,2})$/;

/** A provider setting the person must fix; its message is meant to be shown as it is. */
export class ProviderConfigError extends Error {}

export interface ChatMessage {
  readonly role: 'system' | 'user' | 'assistant';
  readonly content: string;
}

export interface ProviderEndpoint {
  /** The address up to and without a trailing slash, such as https://example.com/v1. */
  readonly base: string;
  readonly host: string;
}

export interface TranscribeOptions {
  /** A BCP 47 tag, or null to let the service decide. */
  readonly language: string | null;
  /** Words the service should prefer. */
  readonly vocabulary: readonly string[];
}

function isLoopbackHost(host: string): boolean {
  if (host === 'localhost' || host === '[::1]') {
    return true;
  }
  const octets = host.split('.');
  return octets.length === 4 && octets[0] === '127' && octets.every((octet) => LOOPBACK_OCTET_PATTERN.test(octet) && Number(octet) <= 255);
}

/** The address of the person's own OpenAI-compatible service, or null when it cannot be used. */
export function parseProviderAddress(address: string): ProviderEndpoint | null {
  let url: URL;
  try {
    url = new URL(address.trim());
  } catch {
    return null;
  }
  const secure = url.protocol === 'https:';
  if (
    (!secure && !(url.protocol === 'http:' && isLoopbackHost(url.hostname))) ||
    url.hostname.length === 0 ||
    url.username !== '' ||
    url.password !== '' ||
    url.search !== '' ||
    url.hash !== '' ||
    (url.port !== '' && Number(url.port) > MAX_HTTP_PORT)
  ) {
    return null;
  }
  return { base: `${url.origin}${url.pathname.replace(/\/+$/, '')}`, host: url.host };
}

function storedValue(key: string): string {
  try {
    return window.localStorage.getItem(key) ?? '';
  } catch {
    return '';
  }
}

function storeValue(key: string, value: string): void {
  try {
    if (value) {
      window.localStorage.setItem(key, value);
    } else {
      window.localStorage.removeItem(key);
    }
  } catch (err) {
    console.warn('Could not keep a provider setting.', err);
  }
}

/**
 * The person's own AI service, used only for what they choose to send it. The address and model names stay in
 * this browser; the key stays in memory and goes when the session ends. Nothing here syncs.
 */
@Injectable({ providedIn: 'root' })
export class ProviderService {
  private readonly auth = inject(AuthService);

  readonly address = signal(storedValue(ADDRESS_STORAGE_KEY));
  readonly model = signal(storedValue(MODEL_STORAGE_KEY));
  readonly speechModel = signal(storedValue(SPEECH_MODEL_STORAGE_KEY));
  readonly apiKey = signal('');

  readonly endpoint = computed<ProviderEndpoint | null>(() => parseProviderAddress(this.address()));
  /** The service host to show beside anything that is about to leave this device. */
  readonly host = computed<string | null>(() => this.endpoint()?.host ?? null);
  readonly canChat = computed(() => this.endpoint() !== null && this.model().trim().length > 0);
  readonly canTranscribe = computed(() => this.endpoint() !== null && this.speechModel().trim().length > 0);

  constructor() {
    effect(() => {
      if (!this.auth.session()) {
        this.apiKey.set('');
      }
    });
  }

  save(address: string, model: string, speechModel: string, apiKey: string): void {
    const trimmed = address.trim();
    if (trimmed && parseProviderAddress(trimmed) === null) {
      throw new ProviderConfigError('Use an https address, or http for this computer.');
    }
    const key = apiKey.trim();
    if (!/^[\x21-\x7e]*$/.test(key)) {
      throw new ProviderConfigError('Enter an API key without spaces or line breaks.');
    }
    this.address.set(trimmed);
    this.model.set(model.trim());
    this.speechModel.set(speechModel.trim());
    this.apiKey.set(key);
    storeValue(ADDRESS_STORAGE_KEY, trimmed);
    storeValue(MODEL_STORAGE_KEY, model.trim());
    storeValue(SPEECH_MODEL_STORAGE_KEY, speechModel.trim());
  }

  /** One chat answer. The messages are sent to the service the person set up, and nowhere else. */
  async complete(messages: readonly ChatMessage[], signal?: AbortSignal): Promise<string> {
    const endpoint = this.requireEndpoint();
    const model = this.model().trim();
    if (!model) {
      throw new ProviderConfigError('Add a model name in the provider settings.');
    }
    const response = await this.send(
      `${endpoint.base}/chat/completions`,
      { 'Content-Type': 'application/json' },
      JSON.stringify({ model, messages, stream: false }),
      endpoint,
      CHAT_TIMEOUT_MS,
      signal
    );
    const body: unknown = await response.json();
    const choices = typeof body === 'object' && body !== null ? (body as { choices?: unknown }).choices : undefined;
    const first: unknown = Array.isArray(choices) ? choices[0] : undefined;
    const message = typeof first === 'object' && first !== null ? (first as { message?: unknown }).message : undefined;
    const content = typeof message === 'object' && message !== null ? (message as { content?: unknown }).content : undefined;
    if (typeof content !== 'string' || content.trim().length === 0) {
      throw new Error(`${endpoint.host} sent an empty answer.`);
    }
    return content.trim();
  }

  /** The text of one recording. The audio goes to the service the person set up, and nowhere else. */
  async transcribe(audio: Blob, options: TranscribeOptions, signal?: AbortSignal): Promise<string> {
    const endpoint = this.requireEndpoint();
    const model = this.speechModel().trim();
    if (!model) {
      throw new ProviderConfigError('Add a speech model name in the provider settings.');
    }
    const form = new FormData();
    form.set('file', audio, `speech.${audio.type.includes('mp4') ? 'm4a' : 'webm'}`);
    form.set('model', model);
    if (options.language) {
      form.set('language', options.language.split('-')[0].toLowerCase());
    }
    if (options.vocabulary.length > 0) {
      form.set('prompt', options.vocabulary.join(', '));
    }
    const response = await this.send(`${endpoint.base}/audio/transcriptions`, {}, form, endpoint, SPEECH_TIMEOUT_MS, signal);
    const body: unknown = await response.json();
    const text = typeof body === 'object' && body !== null ? (body as { text?: unknown }).text : undefined;
    if (typeof text !== 'string') {
      throw new Error(`${endpoint.host} sent no text.`);
    }
    return text.trim();
  }

  private requireEndpoint(): ProviderEndpoint {
    const endpoint = this.endpoint();
    if (!endpoint) {
      throw new ProviderConfigError('Add your provider address in the provider settings.');
    }
    return endpoint;
  }

  private async send(
    url: string,
    headers: Record<string, string>,
    body: string | FormData,
    endpoint: ProviderEndpoint,
    timeoutMs: number,
    signal?: AbortSignal
  ): Promise<Response> {
    const allHeaders = { ...headers };
    const key = this.apiKey();
    if (key) {
      allHeaders['Authorization'] = `Bearer ${key}`;
    }
    const timeout = AbortSignal.timeout(timeoutMs);
    let response: Response;
    try {
      response = await fetch(url, {
        method: 'POST',
        headers: allHeaders,
        body,
        credentials: 'omit',
        cache: 'no-store',
        referrerPolicy: 'no-referrer',
        redirect: 'error',
        signal: signal ? AbortSignal.any([signal, timeout]) : timeout,
      });
    } catch (err) {
      if (signal?.aborted) {
        throw err;
      }
      throw new Error(`Could not reach ${endpoint.host}.`);
    }
    if (response.status === 401 || response.status === 403) {
      throw new Error(`${endpoint.host} did not accept the API key.`);
    }
    if (!response.ok) {
      throw new Error(`${endpoint.host} could not answer (${response.status}).`);
    }
    return response;
  }
}
