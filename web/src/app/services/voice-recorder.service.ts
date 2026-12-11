// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, effect, inject, signal } from '@angular/core';
import { SavedVoice } from '../models/saved.models';
import { AuthService } from './auth.service';
import { SegmentRecorder, canRecordAudio, microphoneErrorMessage, stopStream } from './audio-capture';
import { SavedFormError, SavedRecordsService, VoiceRecording } from './saved-records.service';
import { isTransientFailure, writeFailureMessage } from './sync-http';

const CLOCK_TICK_MS = 1_000;
const PERCENT = 100;

export type VoicePhase = 'idle' | 'recording' | 'saving' | 'unsaved';

@Injectable({ providedIn: 'root' })
export class VoiceRecorderService {
  private readonly auth = inject(AuthService);
  private readonly saved = inject(SavedRecordsService);

  readonly available = canRecordAudio();
  readonly phase = signal<VoicePhase>('idle');
  readonly elapsedSeconds = signal(0);
  readonly percent = signal(0);
  readonly error = signal<string | null>(null);

  private stream: MediaStream | null = null;
  private recorder: SegmentRecorder | null = null;
  private clock: ReturnType<typeof setInterval> | null = null;
  private startedAt = 0;
  private audio: Blob | null = null;
  private recording: VoiceRecording | null = null;

  constructor() {
    effect(() => {
      if (!this.auth.session() && this.phase() !== 'idle') {
        void this.discard();
      }
    });
  }

  async start(): Promise<void> {
    if (this.phase() !== 'idle') {
      return;
    }
    this.error.set(null);
    let stream: MediaStream;
    try {
      stream = await navigator.mediaDevices.getUserMedia({ audio: true });
    } catch (err) {
      this.error.set(microphoneErrorMessage(err));
      return;
    }
    this.startedAt = Date.now();
    this.audio = null;
    try {
      this.recorder = new SegmentRecorder(stream, null, (audio) => {
        this.audio = audio;
      }, this.startedAt);
      this.recorder.start();
    } catch (err) {
      console.warn('Could not start recording.', err);
      stopStream(stream);
      this.recorder = null;
      this.error.set('Could not start recording.');
      return;
    }
    this.stream = stream;
    this.elapsedSeconds.set(0);
    this.clock = setInterval(() => this.elapsedSeconds.set(Math.floor((Date.now() - this.startedAt) / CLOCK_TICK_MS)), CLOCK_TICK_MS);
    this.phase.set('recording');
  }

  async stop(): Promise<SavedVoice | null> {
    const recorder = this.recorder;
    if (this.phase() !== 'recording' || recorder === null) {
      return null;
    }
    const durationMs = Date.now() - this.startedAt;
    this.stopClock();
    await recorder.stop();
    this.releaseMicrophone();
    const audio = this.audio;
    this.audio = null;
    if (audio === null || audio.size === 0) {
      this.error.set('Nothing was recorded.');
      this.phase.set('idle');
      return null;
    }
    this.recording = { audio, durationMs, startedAt: this.startedAt };
    return this.save();
  }

  async save(): Promise<SavedVoice | null> {
    const recording = this.recording;
    if (recording === null || this.phase() === 'saving') {
      return null;
    }
    this.phase.set('saving');
    this.percent.set(0);
    this.error.set(null);
    try {
      const item = await this.saved.saveVoice(recording, null, (done, total) =>
        this.percent.set(total === 0 ? PERCENT : Math.floor((done / total) * PERCENT))
      );
      this.recording = null;
      this.phase.set('idle');
      return item;
    } catch (err) {
      if (this.recording !== recording) {
        return null;
      }
      if (err instanceof SavedFormError) {
        this.error.set(err.message);
      } else {
        console.warn('Could not save the voice memo.', err);
        this.error.set(
          isTransientFailure(err) ? 'Saving stopped. Try again to continue.' : writeFailureMessage(err, 'Could not save this voice memo. Try again.')
        );
      }
      this.phase.set('unsaved');
      return null;
    }
  }

  async discard(): Promise<void> {
    this.stopClock();
    if (this.recorder !== null) {
      await this.recorder.stop();
    }
    this.releaseMicrophone();
    this.audio = null;
    const recording = this.recording;
    this.recording = null;
    if (recording !== null) {
      await this.saved.abandonVoice(recording);
    }
    this.error.set(null);
    this.phase.set('idle');
  }

  private stopClock(): void {
    if (this.clock !== null) {
      clearInterval(this.clock);
      this.clock = null;
    }
  }

  private releaseMicrophone(): void {
    if (this.stream !== null) {
      stopStream(this.stream);
      this.stream = null;
    }
    this.recorder = null;
  }
}
