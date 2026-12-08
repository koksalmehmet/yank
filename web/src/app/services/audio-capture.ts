// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

const PREFERRED_MIME_TYPES = ['audio/webm;codecs=opus', 'audio/webm', 'audio/mp4'] as const;

/** Whether this browser can record the microphone at all. */
export function canRecordAudio(): boolean {
  return (
    typeof navigator !== 'undefined' &&
    navigator.mediaDevices !== undefined &&
    typeof navigator.mediaDevices.getUserMedia === 'function' &&
    typeof MediaRecorder !== 'undefined'
  );
}

function recorderMimeType(): string | undefined {
  return PREFERRED_MIME_TYPES.find((type) => MediaRecorder.isTypeSupported(type));
}

/** Stops every track of a stream, which also turns off the browser's recording sign for it. */
export function stopStream(stream: MediaStream): void {
  for (const track of stream.getTracks()) {
    track.stop();
  }
}

export function microphoneErrorMessage(err: unknown): string {
  if (err instanceof DOMException && (err.name === 'NotAllowedError' || err.name === 'SecurityError')) {
    return 'This browser did not give Yank the microphone.';
  }
  if (err instanceof DOMException && err.name === 'NotFoundError') {
    return 'No microphone was found.';
  }
  return 'Could not start the microphone.';
}

/**
 * Records one stream as a run of separate audio files. Each file opens on its own, so each can be sent to a speech
 * service as it ends. With no `segmentMs` the whole recording is one file.
 */
export class SegmentRecorder {
  private recorder: MediaRecorder | null = null;
  private chunks: Blob[] = [];
  private segmentStart = 0;
  private timer: ReturnType<typeof setTimeout> | null = null;
  private stopping = false;
  /** True between a segment's `stop()` call and its `onstop`, while its last audio is still on the way. */
  private segmentEnding = false;
  private stopped: (() => void) | null = null;

  constructor(
    private readonly stream: MediaStream,
    private readonly segmentMs: number | null,
    /** Called for each finished file with the time its audio began, in milliseconds after `startedAt`. */
    private readonly onSegment: (audio: Blob, offsetMs: number) => void,
    private readonly startedAt: number
  ) {}

  start(): void {
    this.beginSegment();
  }

  /** Ends the recording and resolves once the last file has been handed on. */
  stop(): Promise<void> {
    this.stopping = true;
    if (this.timer !== null) {
      clearTimeout(this.timer);
      this.timer = null;
    }
    const recorder = this.recorder;
    if (recorder === null || (recorder.state === 'inactive' && !this.segmentEnding)) {
      return Promise.resolve();
    }
    return new Promise((resolve) => {
      this.stopped = resolve;
      // A segment that has just ended on its timer still hands on its audio in `onstop`, which resolves this.
      if (recorder.state !== 'inactive') {
        this.segmentEnding = true;
        recorder.stop();
      }
    });
  }

  private beginSegment(): void {
    const mimeType = recorderMimeType();
    const recorder = new MediaRecorder(this.stream, mimeType ? { mimeType } : undefined);
    this.recorder = recorder;
    this.chunks = [];
    this.segmentStart = Date.now() - this.startedAt;
    recorder.ondataavailable = (event) => {
      if (event.data.size > 0) {
        this.chunks.push(event.data);
      }
    };
    recorder.onstop = () => {
      this.segmentEnding = false;
      if (this.chunks.length > 0) {
        this.onSegment(new Blob(this.chunks, { type: recorder.mimeType }), this.segmentStart);
      }
      if (this.stopping) {
        this.stopped?.();
        this.stopped = null;
      } else {
        this.beginSegment();
      }
    };
    recorder.start();
    if (this.segmentMs !== null) {
      this.timer = setTimeout(() => {
        if (recorder.state === 'recording') {
          this.segmentEnding = true;
          recorder.stop();
        }
      }, this.segmentMs);
    }
  }
}
