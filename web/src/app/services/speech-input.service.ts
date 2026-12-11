// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, inject, signal } from '@angular/core';
import { SPEECH_LANGUAGE_AUTO, WordReplacement } from '../models/saved.models';
import { SegmentRecorder, canRecordAudio, microphoneErrorMessage, stopStream } from './audio-capture';
import { ProviderService } from './provider.service';
import { SettingsSyncService } from './settings-sync.service';

export type DictationState = 'idle' | 'starting' | 'listening' | 'writing';

function escapePattern(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/** Applies the person's word replacements to dictated text: whole words, ignoring case, in list order. */
export function applyReplacements(text: string, replacements: readonly WordReplacement[]): string {
  let result = text;
  for (const { from, to } of replacements) {
    const pattern = new RegExp(`(?<![\\p{L}\\p{N}_])${escapePattern(from)}(?![\\p{L}\\p{N}_])`, 'giu');
    result = result.replace(pattern, () => to);
  }
  return result;
}

/**
 * Dictation through the provider the person set up. This browser has no speech engine of its own, so the
 * recording goes to that service and comes back as text.
 */
@Injectable({ providedIn: 'root' })
export class SpeechInputService {
  private readonly provider = inject(ProviderService);
  private readonly settings = inject(SettingsSyncService);

  readonly available = computed(() => this.provider.canTranscribe() && canRecordAudio());
  readonly state = signal<DictationState>('idle');
  readonly error = signal<string | null>(null);

  private stream: MediaStream | null = null;
  private recorder: SegmentRecorder | null = null;
  private recorded: Blob | null = null;
  /** Counts starts and cancels, so a microphone that arrives after a cancel is released at once. */
  private attempt = 0;

  /** Starts listening. A second call while one is starting or running does nothing. */
  async begin(): Promise<void> {
    if (this.state() !== 'idle') {
      return;
    }
    this.state.set('starting');
    this.attempt += 1;
    const attempt = this.attempt;
    this.error.set(null);
    let stream: MediaStream;
    try {
      stream = await navigator.mediaDevices.getUserMedia({ audio: true });
    } catch (err) {
      if (attempt === this.attempt) {
        this.error.set(microphoneErrorMessage(err));
        this.state.set('idle');
      }
      return;
    }
    if (attempt !== this.attempt) {
      stopStream(stream);
      return;
    }
    const recorder = new SegmentRecorder(stream, null, (audio) => (this.recorded = audio), Date.now());
    try {
      recorder.start();
    } catch (err) {
      console.warn('Could not start dictation.', err);
      stopStream(stream);
      this.error.set('Could not start the microphone.');
      this.state.set('idle');
      return;
    }
    this.stream = stream;
    this.recorder = recorder;
    this.recorded = null;
    this.state.set('listening');
  }

  /** Stops listening and returns the text, or null when nothing was said or the service could not be reached. */
  async finish(): Promise<string | null> {
    const recorder = this.recorder;
    const stream = this.stream;
    if (this.state() !== 'listening' || recorder === null || stream === null) {
      return null;
    }
    this.state.set('writing');
    await recorder.stop();
    stopStream(stream);
    this.recorder = null;
    this.stream = null;
    const audio = this.recorded;
    this.recorded = null;
    try {
      if (audio === null) {
        return null;
      }
      const view = this.settings.view();
      const text = await this.provider.transcribe(audio, {
        language: view.speechLanguage === SPEECH_LANGUAGE_AUTO ? null : view.speechLanguage,
        vocabulary: view.vocabulary.map((entry) => entry.term),
      });
      const cleaned = applyReplacements(text, view.replacements).trim();
      return cleaned.length > 0 ? cleaned : null;
    } catch (err) {
      console.warn('Could not turn the recording into text.', err);
      this.error.set(err instanceof Error ? err.message : 'Could not turn the recording into text.');
      return null;
    } finally {
      this.state.set('idle');
    }
  }

  /** Stops listening and throws the recording away. Text already on its way back is left to finish. */
  async cancel(): Promise<void> {
    if (this.state() === 'writing') {
      return;
    }
    this.attempt += 1;
    this.error.set(null);
    const recorder = this.recorder;
    const stream = this.stream;
    this.recorder = null;
    this.stream = null;
    this.recorded = null;
    if (recorder) {
      await recorder.stop();
    }
    if (stream) {
      stopStream(stream);
    }
    this.recorded = null;
    this.state.set('idle');
  }
}
