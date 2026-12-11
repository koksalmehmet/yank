// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable, computed, effect, inject, signal } from '@angular/core';
import { randomBytes, hexEncode } from '../crypto/bytes';
import { SPEECH_LANGUAGE_AUTO, SavedMeeting, SavedSpeaker, TranscriptSegment, YOUR_SPEAKER_ID } from '../models/saved.models';
import { AuthService } from './auth.service';
import { SegmentRecorder, canRecordAudio, microphoneErrorMessage, stopStream } from './audio-capture';
import { LibraryAiService } from './library-ai.service';
import { ProviderService } from './provider.service';
import { SavedFormError, SavedRecordsService } from './saved-records.service';
import { SettingsSyncService } from './settings-sync.service';
import { writeFailureMessage } from './sync-http';
import { applyReplacements } from './speech-input.service';

const SEGMENT_MS = 20_000;
const CLOCK_TICK_MS = 1_000;
const TODO_ID_BYTES = 8;
const YOU: SavedSpeaker = { id: YOUR_SPEAKER_ID, name: 'You' };
const THEM: SavedSpeaker = { id: 'S2', name: 'Them' };

/** `unsaved`: the recording has ended but could not be saved yet; its transcript is kept for another try. */
export type MeetingPhase = 'idle' | 'recording' | 'writing' | 'unsaved';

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
 * The audio is never kept: only the transcript and the notes are saved. The meeting is saved with its transcript
 * first and the notes are added after, so a failed note-writing step never costs the recording.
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
  /** What went wrong while starting or while recording; shown in the Start dialog and the live pane. */
  readonly error = signal<string | null>(null);
  /** How the last recording ended, when the person needs to know: nothing said, not saved, or no notes. */
  readonly notice = signal<string | null>(null);
  /** True from pressing Start until the recording runs or fails to start. */
  readonly starting = signal(false);
  readonly hasCallAudio = signal(false);

  private lanes: Lane[] = [];
  private startedAt = 0;
  private clock: ReturnType<typeof setInterval> | null = null;
  private pending = new Set<Promise<void>>();
  private failed = false;
  private endedAt = 0;
  /** Counts recordings, so a transcription that finishes after its recording was thrown away is ignored. */
  private recording = 0;

  constructor() {
    effect(() => {
      if (!this.auth.session() && (this.phase() === 'recording' || this.phase() === 'unsaved')) {
        void this.discard();
      }
    });
  }

  /** Starts recording. `withCallAudio` asks the browser for a tab whose sound is the other side of a call. */
  async start(withCallAudio: boolean): Promise<void> {
    if (this.phase() !== 'idle' || this.starting()) {
      return;
    }
    this.starting.set(true);
    try {
      await this.begin(withCallAudio);
    } finally {
      this.starting.set(false);
    }
  }

  private async begin(withCallAudio: boolean): Promise<void> {
    this.error.set(null);
    this.notice.set(null);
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
    this.recording += 1;
    this.startedAt = Date.now();
    try {
      this.lanes = [this.lane(YOU, mic)];
      if (call) {
        this.lanes.push(this.lane(THEM, call));
      }
      for (const lane of this.lanes) {
        lane.recorder.start();
      }
    } catch (err) {
      console.warn('Could not start recording.', err);
      await this.stopLanes();
      this.error.set('Could not start recording.');
      return;
    }
    this.hasCallAudio.set(call !== null);
    this.elapsedSeconds.set(0);
    this.clock = setInterval(() => this.elapsedSeconds.set(Math.floor((Date.now() - this.startedAt) / 1000)), CLOCK_TICK_MS);
    this.phase.set('recording');
  }

  /**
   * Stops, saves the meeting with its transcript and then adds the notes. Resolves with the saved meeting, or null
   * when nothing was said or the meeting could not be saved yet (see `retry`).
   */
  async finish(): Promise<SavedMeeting | null> {
    if (this.phase() !== 'recording') {
      return null;
    }
    this.phase.set('writing');
    this.endedAt = Date.now();
    await this.stopLanes();
    await Promise.all([...this.pending]);
    if (this.segments().length === 0) {
      this.notice.set(this.failed ? this.error() : 'Nothing was said.');
      this.phase.set('idle');
      return null;
    }
    return this.save();
  }

  /** Tries again to save a recording that could not be saved. */
  async retry(): Promise<SavedMeeting | null> {
    if (this.phase() !== 'unsaved') {
      return null;
    }
    this.phase.set('writing');
    return this.save();
  }

  /** Stops and throws the recording away. */
  async discard(): Promise<void> {
    this.recording += 1;
    await this.stopLanes();
    this.segments.set([]);
    this.notice.set(null);
    this.phase.set('idle');
  }

  private async save(): Promise<SavedMeeting | null> {
    const segments = [...this.segments()];
    const speakers = this.hasCallAudio() ? [YOU, THEM] : [YOU];
    let meeting: SavedMeeting;
    try {
      meeting = await this.saved.saveMeeting({
        name: defaultMeetingName(this.startedAt),
        startedAt: this.startedAt,
        endedAt: this.endedAt,
        speakers,
        summary: '',
        decisions: [],
        todos: [],
        segments,
      });
    } catch (err) {
      console.warn('Could not save the meeting.', err);
      this.notice.set(err instanceof SavedFormError ? err.message : writeFailureMessage(err, 'Could not save the meeting.'));
      this.phase.set('unsaved');
      return null;
    }
    this.segments.set([]);
    this.notice.set(null);
    if (this.provider.canChat()) {
      await this.addNotes(meeting, segments, speakers);
    }
    this.phase.set('idle');
    return meeting;
  }

  private async addNotes(meeting: SavedMeeting, segments: readonly TranscriptSegment[], speakers: readonly SavedSpeaker[]): Promise<void> {
    try {
      const notes = await this.writeNotes(segments, speakers);
      await this.saved.setMeetingNotes(meeting, {
        summary: notes.summary,
        decisions: notes.decisions,
        todos: notes.todos.map((todo) => ({
          id: hexEncode(randomBytes(TODO_ID_BYTES)),
          text: todo.text,
          done: false,
          owner: todo.owner,
          due: todo.due,
        })),
      });
    } catch (err) {
      console.warn('Could not write the meeting notes.', err);
      this.notice.set('The notes could not be written.');
    }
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
    const recording = this.recording;
    const job: Promise<void> = this.provider
      .transcribe(audio, {
        language: view.speechLanguage === SPEECH_LANGUAGE_AUTO ? null : view.speechLanguage,
        vocabulary: view.vocabulary.map((entry) => entry.term),
      })
      .then((text) => {
        if (recording !== this.recording) {
          return;
        }
        const cleaned = applyReplacements(text, view.replacements).trim();
        if (cleaned.length > 0) {
          const segment: TranscriptSegment = { speaker: speaker.id, start: offsetMs, end: Math.min(Date.now() - this.startedAt, offsetMs + SEGMENT_MS), text: cleaned };
          this.segments.update((all) => [...all, segment].sort((a, b) => a.start - b.start));
        }
      })
      .catch((err: unknown) => {
        console.warn('Could not transcribe part of the meeting.', err);
        if (recording !== this.recording) {
          return;
        }
        this.failed = true;
        this.error.set(err instanceof Error ? err.message : 'Could not transcribe part of the meeting.');
      })
      .finally(() => this.pending.delete(job));
    this.pending.add(job);
  }

  private writeNotes(segments: readonly TranscriptSegment[], speakers: readonly SavedSpeaker[]): ReturnType<LibraryAiService['meetingNotes']> {
    const names = new Map(speakers.map((speaker) => [speaker.id, speaker.name]));
    const transcript = segments.map((segment) => `${names.get(segment.speaker) ?? segment.speaker}: ${segment.text}`).join('\n');
    return this.ai.meetingNotes(transcript, this.startedAt);
  }
}
