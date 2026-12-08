// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, effect, inject, signal } from '@angular/core';
import { SPEECH_LANGUAGE_AUTO, Sentence } from '../models/saved.models';
import { AuthService } from './auth.service';

const SAVE_DELAY_MS = 2_000;

export type ReadAloudState = 'idle' | 'playing' | 'paused';

export interface ReadAloudSession {
  readonly itemId: string;
  readonly sentences: readonly Sentence[];
  readonly startIndex: number;
  readonly language: string;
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
    this.speakFrom(session.startIndex >= session.sentences.length ? 0 : session.startIndex);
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
    window.speechSynthesis.cancel();
    this.flush();
    this.session = null;
    this.itemId.set(null);
    this.state.set('idle');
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
    const voice = this.voiceFor(session.language);
    if (voice) {
      utterance.voice = voice;
      utterance.lang = voice.lang;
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

  private voiceFor(language: string): SpeechSynthesisVoice | null {
    if (language === SPEECH_LANGUAGE_AUTO) {
      return null;
    }
    const wanted = language.toLowerCase();
    const voices = window.speechSynthesis.getVoices();
    return (
      voices.find((voice) => voice.lang.toLowerCase() === wanted) ??
      voices.find((voice) => voice.lang.toLowerCase().startsWith(wanted.split('-')[0])) ??
      null
    );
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
