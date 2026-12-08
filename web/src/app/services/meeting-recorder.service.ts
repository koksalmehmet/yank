// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, effect, inject, signal } from '@angular/core';
import { randomBytes, hexEncode } from '../crypto/bytes';
import { SPEECH_LANGUAGE_AUTO, SavedMeeting, SavedSpeaker, TranscriptSegment } from '../models/saved.models';
import { AuthService } from './auth.service';
import { SegmentRecorder, canRecordAudio, microphoneErrorMessage, stopStream } from './audio-capture';
import { LibraryAiService } from './library-ai.service';
import { ProviderService } from './provider.service';
import { SavedRecordsService } from './saved-records.service';
import { SettingsSyncService } from './settings-sync.service';
import { applyReplacements } from './speech-input.service';

const SEGMENT_MS = 20_000;
const CLOCK_TICK_MS = 1_000;
const TODO_ID_BYTES = 8;
const YOU: SavedSpeaker = { id: 'S1', name: 'You' };
const THEM: SavedSpeaker = { id: 'S2', name: 'Them' };

export type MeetingPhase = 'idle' | 'recording' | 'writing';

interface Lane {
  readonly speaker: SavedSpeaker;
  readonly stream: MediaStream;
  readonly recorder: SegmentRecorder;
}

function defaultMeetingName(startedAt: number): string {
  const day = new Intl.DateTimeFormat('en', { weekday: 'short', day: 'numeric', month: 'short' }).format(startedAt);
  return `Meeting · ${day}`;
}

/**
 * Records a meeting in this browser. The microphone is "You". A shared tab's sound, when the person picks one, is
 * "Them". Each lane goes to the provider in short pieces so the transcript grows while the meeting runs.
 * The audio is never kept: only the transcript and the notes are saved.
 */
@Injectable({ providedIn: 'root' })
export class MeetingRecorderService {
  private readonly auth = inject(AuthService);
  private readonly provider = inject(ProviderService);
  private readonly ai = inject(LibraryAiService);
  private readonly saved = inject(SavedRecordsService);
  private readonly settings = inject(SettingsSyncService);

  readonly available = computed(() => this.provider.canTranscribe() && canRecordAudio());
  readonly phase = signal<MeetingPhase>('idle');
  readonly segments = signal<readonly TranscriptSegment[]>([]);
  readonly elapsedSeconds = signal(0);
  readonly error = signal<string | null>(null);
  readonly hasCallAudio = signal(false);

  private lanes: Lane[] = [];
  private startedAt = 0;
  private clock: ReturnType<typeof setInterval> | null = null;
  private pending = new Set<Promise<void>>();
  private failed = false;

  constructor() {
    effect(() => {
      if (!this.auth.session() && this.phase() === 'recording') {
        void this.discard();
      }
    });
  }

  /** Starts recording. `withCallAudio` asks the browser for a tab whose sound is the other side of a call. */
  async start(withCallAudio: boolean): Promise<void> {
    if (this.phase() !== 'idle') {
      return;
    }
    this.error.set(null);
    this.segments.set([]);
    this.failed = false;
    let mic: MediaStream;
    try {
      mic = await navigator.mediaDevices.getUserMedia({ audio: true });
    } catch (err) {
      this.error.set(microphoneErrorMessage(err));
      return;
    }
    let call: MediaStream | null = null;
    if (withCallAudio) {
      try {
        call = await this.captureCallAudio();
      } catch (err) {
        stopStream(mic);
        this.error.set(err instanceof Error ? err.message : 'Could not capture the call.');
        return;
      }
    }
    this.startedAt = Date.now();
    this.lanes = [this.lane(YOU, mic)];
    if (call) {
      this.lanes.push(this.lane(THEM, call));
    }
    this.hasCallAudio.set(call !== null);
    for (const lane of this.lanes) {
      lane.recorder.start();
    }
    this.elapsedSeconds.set(0);
    this.clock = setInterval(() => this.elapsedSeconds.set(Math.floor((Date.now() - this.startedAt) / 1000)), CLOCK_TICK_MS);
    this.phase.set('recording');
  }

  /** Stops, writes the notes and saves the meeting. Resolves with the saved meeting, or null when nothing was said. */
  async finish(): Promise<SavedMeeting | null> {
    if (this.phase() !== 'recording') {
      return null;
    }
    this.phase.set('writing');
    const endedAt = Date.now();
    await this.stopLanes();
    await Promise.all([...this.pending]);
    const segments = [...this.segments()];
    try {
      if (segments.length === 0) {
        this.error.set(this.failed ? this.error() : 'Nothing was said.');
        return null;
      }
      const speakers = this.hasCallAudio() ? [YOU, THEM] : [YOU];
      const notes = this.provider.canChat()
        ? await this.writeNotes(segments, speakers)
        : { summary: '', decisions: [], todos: [] };
      return await this.saved.saveMeeting({
        name: defaultMeetingName(this.startedAt),
        startedAt: this.startedAt,
        endedAt,
        speakers,
        summary: notes.summary,
        decisions: notes.decisions,
        todos: notes.todos.map((todo) => ({
          id: hexEncode(randomBytes(TODO_ID_BYTES)),
          text: todo.text,
          done: false,
          owner: todo.owner,
          due: null,
        })),
        segments,
      });
    } catch (err) {
      console.warn('Could not save the meeting.', err);
      this.error.set(err instanceof Error ? err.message : 'Could not save the meeting.');
      return null;
    } finally {
      this.segments.set([]);
      this.phase.set('idle');
    }
  }

  /** Stops and throws the recording away. */
  async discard(): Promise<void> {
    await this.stopLanes();
    this.segments.set([]);
    this.phase.set('idle');
  }

  private lane(speaker: SavedSpeaker, stream: MediaStream): Lane {
    return {
      speaker,
      stream,
      recorder: new SegmentRecorder(stream, SEGMENT_MS, (audio, offsetMs) => this.transcribeSegment(speaker, audio, offsetMs), this.startedAt),
    };
  }

  private async captureCallAudio(): Promise<MediaStream> {
    const display = await navigator.mediaDevices.getDisplayMedia({ audio: true, video: true });
    for (const track of display.getVideoTracks()) {
      track.stop();
      display.removeTrack(track);
    }
    if (display.getAudioTracks().length === 0) {
      stopStream(display);
      throw new Error('Pick a tab and turn on Share tab audio.');
    }
    return display;
  }

  private async stopLanes(): Promise<void> {
    if (this.clock !== null) {
      clearInterval(this.clock);
      this.clock = null;
    }
    const lanes = this.lanes;
    this.lanes = [];
    await Promise.all(lanes.map((lane) => lane.recorder.stop()));
    for (const lane of lanes) {
      stopStream(lane.stream);
    }
  }

  private transcribeSegment(speaker: SavedSpeaker, audio: Blob, offsetMs: number): void {
    const view = this.settings.view();
    const job: Promise<void> = this.provider
      .transcribe(audio, {
        language: view.speechLanguage === SPEECH_LANGUAGE_AUTO ? null : view.speechLanguage,
        vocabulary: view.vocabulary.map((entry) => entry.term),
      })
      .then((text) => {
        const cleaned = applyReplacements(text, view.replacements).trim();
        if (cleaned.length > 0) {
          const segment: TranscriptSegment = { speaker: speaker.id, start: offsetMs, end: Math.min(Date.now() - this.startedAt, offsetMs + SEGMENT_MS), text: cleaned };
          this.segments.update((all) => [...all, segment].sort((a, b) => a.start - b.start));
        }
      })
      .catch((err: unknown) => {
        console.warn('Could not transcribe part of the meeting.', err);
        this.failed = true;
        this.error.set(err instanceof Error ? err.message : 'Could not transcribe part of the meeting.');
      })
      .finally(() => this.pending.delete(job));
    this.pending.add(job);
  }

  private writeNotes(segments: readonly TranscriptSegment[], speakers: readonly SavedSpeaker[]): ReturnType<LibraryAiService['meetingNotes']> {
    const names = new Map(speakers.map((speaker) => [speaker.id, speaker.name]));
    const transcript = segments.map((segment) => `${names.get(segment.speaker) ?? segment.speaker}: ${segment.text}`).join('\n');
    return this.ai.meetingNotes(transcript);
  }
}
