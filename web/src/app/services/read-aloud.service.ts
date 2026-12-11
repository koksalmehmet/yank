// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, effect, inject, signal } from '@angular/core';
import { Sentence, splitSentences } from '../models/saved.models';
import { AuthService } from './auth.service';

const SAVE_DELAY_MS = 2_000;
/** How much of a page the language guess reads. */
const LANGUAGE_SAMPLE_CHARS = 1_000;
/** The least sure a language guess may be to pick a voice by it. */
const LANGUAGE_MIN_CONFIDENCE = 0.5;
const VOICES_WAIT_MS = 1_000;
const LANGUAGE_WAIT_MS = 300;
export const SELECTION_ITEM_ID = 'selection';
const NO_VOICE_MESSAGE = 'This browser has no voice that works on this device.';

interface LanguageGuess {
  readonly detectedLanguage: string | null;
  readonly confidence: number;
}

interface LanguageDetectorLike {
  detect(text: string): Promise<readonly LanguageGuess[]>;
}

interface LanguageDetectorFactory {
  create(): Promise<LanguageDetectorLike>;
}

/** The browser's built-in language detector, where it has one. It is not in every browser. */
function isLanguageDetectorFactory(value: unknown): value is LanguageDetectorFactory {
  return typeof value === 'function' && 'create' in value && typeof value.create === 'function';
}

/** The language a text is written in, as a tag such as "tr", or null when the browser cannot tell. */
export async function languageOfText(text: string): Promise<string | null> {
  const factory: unknown = Reflect.get(globalThis, 'LanguageDetector');
  if (!isLanguageDetectorFactory(factory)) {
    return null;
  }
  try {
    const detector = await factory.create();
    const [best] = await detector.detect(text.slice(0, LANGUAGE_SAMPLE_CHARS));
    return best !== undefined && best.detectedLanguage !== null && best.confidence >= LANGUAGE_MIN_CONFIDENCE ? best.detectedLanguage : null;
  } catch (err) {
    console.warn('Could not tell the language of the page.', err);
    return null;
  }
}

export function languageOfTextSoon(text: string): Promise<string | null> {
  return Promise.race([languageOfText(text), new Promise<null>((resolve) => setTimeout(() => resolve(null), LANGUAGE_WAIT_MS))]);
}

export type ReadAloudState = 'idle' | 'playing' | 'paused';

export interface ReadAloudSession {
  readonly itemId: string;
  readonly sentences: readonly Sentence[];
  readonly startIndex: number;
  /** The language of the text as a tag, or null to use the browser's own voice. */
  readonly language: string | null;
  /** Called with the sentence to continue from, shortly after it changes and when reading stops. */
  readonly onProgress: (index: number) => Promise<void>;
}

/** Reads text with the browser's own voices, one sentence at a time, and remembers the sentence it reached. */
@Injectable({ providedIn: 'root' })
export class ReadAloudService {
  private readonly auth = inject(AuthService);

  readonly supported = typeof window !== 'undefined' && 'speechSynthesis' in window && 'SpeechSynthesisUtterance' in window;
  readonly itemId = signal<string | null>(null);
  readonly state = signal<ReadAloudState>('idle');
  readonly sentenceIndex = signal(0);
  readonly error = signal<string | null>(null);

  private session: ReadAloudSession | null = null;
  private run = 0;
  private saveTimer: ReturnType<typeof setTimeout> | null = null;
  private savedIndex = -1;
  private pending: number | null = null;
  private voice: SpeechSynthesisVoice | null = null;

  constructor() {
    effect(() => {
      if (!this.auth.session()) {
        this.stop();
      }
    });
  }

  start(session: ReadAloudSession): void {
    if (!this.supported) {
      return;
    }
    this.stop();
    this.session = session;
    this.itemId.set(session.itemId);
    this.error.set(null);
    this.savedIndex = session.startIndex;
    this.sentenceIndex.set(session.startIndex);
    void this.begin(session);
  }

  async readSelection(text: string): Promise<void> {
    const language = await languageOfTextSoon(text);
    this.start({
      itemId: SELECTION_ITEM_ID,
      sentences: splitSentences(text),
      startIndex: 0,
      language,
      onProgress: () => Promise.resolve(),
    });
  }

  pause(): void {
    if (this.state() === 'playing') {
      window.speechSynthesis.pause();
      this.state.set('paused');
      this.flush();
    }
  }

  resume(): void {
    if (this.state() === 'paused') {
      window.speechSynthesis.resume();
      this.state.set('playing');
    }
  }

  /** Stops reading. The sentence it reached is kept. */
  stop(): void {
    if (this.session === null) {
      return;
    }
    this.run += 1;
    this.voice = null;
    window.speechSynthesis.cancel();
    // Some browsers keep the queue paused after a cancel, so the next start would show playing and stay silent.
    window.speechSynthesis.resume();
    this.flush();
    this.session = null;
    this.itemId.set(null);
    this.state.set('idle');
  }

  private async begin(session: ReadAloudSession): Promise<void> {
    const voice = await this.onDeviceVoice(session.language);
    if (this.session !== session) {
      return;
    }
    if (voice === null) {
      this.error.set(NO_VOICE_MESSAGE);
      this.stop();
      return;
    }
    this.voice = voice;
    this.speakFrom(session.startIndex >= session.sentences.length ? 0 : session.startIndex);
  }

  private speakFrom(index: number): void {
    const session = this.session;
    if (session === null) {
      return;
    }
    if (index >= session.sentences.length) {
      // A finished page keeps the sentence count, so every device knows it was read to the end.
      this.stop();
      return;
    }
    const run = ++this.run;
    this.sentenceIndex.set(index);
    this.state.set('playing');
    const utterance = new SpeechSynthesisUtterance(session.sentences[index].text);
    if (this.voice !== null) {
      utterance.voice = this.voice;
      utterance.lang = this.voice.lang;
    }
    utterance.onend = () => {
      if (run === this.run) {
        this.queueSave(index + 1);
        this.speakFrom(index + 1);
      }
    };
    utterance.onerror = (event) => {
      if (run === this.run) {
        console.warn('Read aloud stopped.', event.error);
        this.error.set('This browser could not read the text aloud.');
        this.stop();
      }
    };
    window.speechSynthesis.speak(utterance);
  }

  private async onDeviceVoice(language: string | null): Promise<SpeechSynthesisVoice | null> {
    const local = (await this.listedVoices()).filter((voice) => voice.localService);
    if (language !== null) {
      const wanted = language.toLowerCase();
      const match =
        local.find((voice) => voice.lang.toLowerCase() === wanted) ??
        local.find((voice) => voice.lang.toLowerCase().startsWith(wanted.split('-')[0]));
      if (match) {
        return match;
      }
    }
    return local.find((voice) => voice.default) ?? local[0] ?? null;
  }

  private listedVoices(): Promise<readonly SpeechSynthesisVoice[]> {
    const listed = window.speechSynthesis.getVoices();
    if (listed.length > 0) {
      return Promise.resolve(listed);
    }
    return new Promise((resolve) => {
      const finish = (): void => {
        clearTimeout(timer);
        window.speechSynthesis.removeEventListener('voiceschanged', finish);
        resolve(window.speechSynthesis.getVoices());
      };
      const timer = setTimeout(finish, VOICES_WAIT_MS);
      window.speechSynthesis.addEventListener('voiceschanged', finish);
    });
  }

  private queueSave(index: number): void {
    if (this.saveTimer !== null) {
      clearTimeout(this.saveTimer);
    }
    this.pending = index;
    this.saveTimer = setTimeout(() => this.flush(), SAVE_DELAY_MS);
  }

  private flush(): void {
    if (this.saveTimer !== null) {
      clearTimeout(this.saveTimer);
      this.saveTimer = null;
    }
    const session = this.session;
    const index = this.pending ?? (session ? this.sentenceIndex() : null);
    this.pending = null;
    if (session === null || index === null || index === this.savedIndex) {
      return;
    }
    this.savedIndex = index;
    session.onProgress(index).catch((err: unknown) => {
      console.warn('Could not keep the place where reading stopped.', err);
    });
  }
}
