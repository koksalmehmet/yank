// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import {
  Component,
  ElementRef,
  HostListener,
  OnInit,
  ViewChild,
  ViewEncapsulation,
  DestroyRef,
  computed,
  effect,
  inject,
  signal,
  untracked,
  viewChild,
} from '@angular/core';
import { ActivatedRoute } from '@angular/router';
import { takeUntilDestroyed } from '@angular/core/rxjs-interop';
import { AskLibraryComponent } from '../components/ask-library.component';
import { IconComponent, IconName } from '../components/icon.component';
import { MeetingLiveComponent } from '../components/meeting-live.component';
import { ModalDialogDirective } from '../components/modal-dialog.directive';
import { ReadSelectionComponent } from '../components/read-selection.component';
import { SavedFileComponent } from '../components/saved-file.component';
import { SavedMeetingComponent } from '../components/saved-meeting.component';
import { SavedNoteComponent } from '../components/saved-note.component';
import { SavedReaderComponent } from '../components/saved-reader.component';
import { SavedVoiceComponent } from '../components/saved-voice.component';
import { TabsComponent } from '../components/tabs.component';
import { TopbarComponent } from '../components/topbar.component';
import { SavedFile, SavedMeeting, SavedNote, SavedPage, SavedRecordEntry, SavedVoice, formatClock, isWebAddress } from '../models/saved.models';
import { SavedKind, formatByteSize } from '../models/sync.models';
import { AuthService } from '../services/auth.service';
import { ClipStoreService } from '../services/clip-store.service';
import { ClipboardService } from '../services/clipboard.service';
import { DigestService } from '../services/digest.service';
import { LibraryStoreService } from '../services/library-store.service';
import { MeetingRecorderService } from '../services/meeting-recorder.service';
import { PageFetchService } from '../services/page-fetch.service';
import { ProviderService } from '../services/provider.service';
import { hexEncode, randomBytes } from '../crypto/bytes';
import { SavedFormError, SavedRecordsService } from '../services/saved-records.service';
import { VoiceRecorderService } from '../services/voice-recorder.service';
import { isTransientFailure, writeFailureMessage } from '../services/sync-http';

const UNGROUPED_NAME = 'Saved';
const BACK_TODAY_NAME = 'Back today';
const LIVE_KEY = 'live';
const NARROW_VIEWPORT_PX = 768;
const NOTE_ID_BYTES = 16;
const MS_PER_MINUTE = 60_000;
const MS_PER_SECOND = 1_000;

/** A day as the row words write it, such as "7 Nov". */
function shortDay(ms: number): string {
  return new Date(ms).toLocaleDateString(undefined, { day: 'numeric', month: 'short' });
}

type RowKind = SavedKind | SavedRecordEntry['kind'];

const ROW_ICONS: Readonly<Record<RowKind, IconName>> = {
  text: 'text',
  link: 'link',
  note: 'text',
  page: 'link',
  meeting: 'people',
  file: 'file',
  voice: 'mic',
};

interface SavedRow {
  readonly key: string;
  readonly kind: RowKind;
  readonly name: string;
  /** The keyword of a text or link item, or what tells a row apart from the next, such as a page's site. */
  readonly meta: string | null;
  readonly mono: boolean;
  /** What a search looks in, and what Copy copies for a text or link item. */
  readonly text: string;
  readonly sectionName: string;
  /** The item itself when it is one of the newer kinds. */
  readonly entry: SavedRecordEntry | null;
}

interface SavedSection {
  readonly key: string;
  readonly name: string;
  readonly unverified: boolean;
  readonly rows: readonly SavedRow[];
}

@Component({
  selector: 'yank-saved',
  standalone: true,
  imports: [
    AskLibraryComponent,
    IconComponent,
    MeetingLiveComponent,
    ModalDialogDirective,
    ReadSelectionComponent,
    SavedFileComponent,
    SavedMeetingComponent,
    SavedNoteComponent,
    SavedReaderComponent,
    SavedVoiceComponent,
    TabsComponent,
    TopbarComponent,
  ],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="app-screen">
      <yank-topbar
        [mobileBackLabel]="mobilePreviewOpen() ? 'Saved' : null"
        (mobileBack)="closeMobilePreview()">
        <div slot-search class="topbar-search" [class.is-hidden]="mobilePreviewOpen()">
          <yank-icon name="search" />
          <input
            #searchInput
            id="search-snippets-input"
            type="search"
            placeholder="Search"
            aria-label="Search saved"
            [value]="query()"
            (input)="onSearchInput($event)" />
        </div>
        <yank-tabs slot-tabs class="tabs-top" />
      </yank-topbar>
      @if (!mobilePreviewOpen()) {
        <yank-tabs class="tabs-row" />
      }

      <h1 class="sr-only">Saved</h1>
      <div class="split" [class.mobile-preview-open]="mobilePreviewOpen()">
        <aside class="list-pane" aria-label="Saved">
          <div class="list-tools">
            <button type="button" class="btn primary" (click)="openDraft()">New note</button>
            <div class="menu-wrap">
              <button
                type="button"
                class="btn"
                aria-label="More"
                aria-haspopup="menu"
                [attr.aria-expanded]="addMenuOpen()"
                (click)="toggleAddMenu($event)">
                <yank-icon name="more" />
              </button>
              @if (addMenuOpen()) {
                <div class="menu-pop" role="menu" aria-label="Add" (click)="$event.stopPropagation()">
                  <button type="button" class="menu-item" role="menuitem" (click)="openLinkDialog()">Save a link</button>
                  <button type="button" class="menu-item" role="menuitem" (click)="pickFile()">Add a file</button>
                  @if (provider.canChat()) {
                    <button type="button" class="menu-item" role="menuitem" (click)="openAskDialog()">Ask Saved</button>
                  }
                  @if (voices.available && meetings.phase() === 'idle') {
                    <button type="button" class="menu-item" role="menuitem" (click)="openVoiceDialog()">Record a voice memo</button>
                  }
                  @if (meetings.available() && meetings.phase() === 'idle') {
                    <button type="button" class="menu-item" role="menuitem" (click)="openMeetingDialog()">Record a meeting</button>
                  }
                </div>
              }
            </div>
            <input #filePicker type="file" class="sr-only" tabindex="-1" aria-hidden="true" (change)="onFilePicked($event)" />
          </div>
          @if (statusLine(); as status) {
            <div class="sync-banner" role="status">
              <span class="sync-banner-text">{{ status }}</span>
            </div>
          }
          @if (records.uploadStatus(); as status) {
            <div class="sync-banner" role="status">
              <span class="sync-banner-text">{{ status }}</span>
            </div>
          }
          @if (records.uploadFailure(); as message) {
            <div class="sync-banner" role="alert">
              <span class="error-text">{{ message }}</span>
              <button type="button" class="link-btn" aria-label="Dismiss error" (click)="records.uploadFailure.set(null)">Dismiss</button>
            </div>
          }
          @if (actionError(); as message) {
            <div class="sync-banner" role="alert">
              <span class="error-text">{{ message }}</span>
              <button type="button" class="link-btn" aria-label="Dismiss error" (click)="actionError.set(null)">Dismiss</button>
            </div>
          }
          @if (records.backgroundError(); as failure) {
            <div class="sync-banner" role="alert">
              <span class="error-text">{{ failure.message }}</span>
              <button type="button" class="link-btn" (click)="openUnsavedNote(failure.noteKey)">Open note</button>
              <button type="button" class="link-btn" aria-label="Dismiss error" (click)="records.backgroundError.set(null)">Dismiss</button>
            </div>
          }
          <div
            #snippetList
            class="clip-scroll"
            role="listbox"
            aria-label="Saved items"
            (keydown)="onListKeydown($event)">
            @if (store.error(); as err) {
              <div class="list-state list-state-column" role="alert">
                <p class="error-text">{{ err }}</p>
                <button type="button" class="btn" (click)="store.refresh()">Retry</button>
              </div>
            }
            @if (clips.syncError(); as err) {
              <div class="list-state list-state-column" role="alert">
                <p class="error-text">{{ err }}</p>
              </div>
            }
            @if (sections().length === 0 && !liveRowShown()) {
              @if (!store.error() && !clips.syncError()) {
                @if (!clips.initialSyncDone() || store.loading()) {
                  <div class="list-state" role="status">
                    <span class="spinner" aria-hidden="true"></span>
                    <span>Loading saved items…</span>
                  </div>
                } @else {
                  <div class="empty-row">
                    @if (query().trim()) {
                      <p class="empty-list-title">No saved items match “{{ query().trim() }}”.</p>
                    } @else {
                      <p class="empty-list-title">Save a clip. It shows up here.</p>
                    }
                  </div>
                }
              }
            }
            @if (liveRowShown()) {
              <p class="section-label">Recording</p>
              <div class="clip-line" role="presentation" [class.selected]="selectedKey() === liveKey">
                <button
                  type="button"
                  class="clip-row"
                  role="option"
                  [attr.data-snippet-key]="liveKey"
                  [attr.aria-selected]="selectedKey() === liveKey"
                  (click)="selectLive()">
                  <span class="clip-glyph" aria-hidden="true"><yank-icon name="mic" /></span>
                  <span class="clip-title">Meeting</span>
                </button>
              </div>
            }
            @for (section of sections(); track section.key) {
              <p class="section-label">{{ section.name }}</p>
              @if (section.unverified) {
                <p class="library-closure" role="status">Library updates couldn’t be verified.</p>
              }
              @if (section.rows.length === 0 && !section.unverified) {
                <div class="empty-row">No saved items</div>
              } @else {
                @for (row of section.rows; track row.key) {
                  <div class="clip-line" role="presentation" [class.selected]="selectedKey() === row.key">
                    <button
                      type="button"
                      class="clip-row"
                      role="option"
                      [attr.data-snippet-key]="row.key"
                      [attr.tabindex]="selectedRow()?.key === row.key ? 0 : -1"
                      [attr.aria-selected]="selectedKey() === row.key"
                      (click)="selectRow(row, true)">
                      <span class="clip-glyph" aria-hidden="true">
                        <yank-icon [name]="rowIcon(row.kind)" />
                      </span>
                      <span class="clip-title">{{ row.name }}</span>
                      @if (row.meta) {
                        <span class="clip-meta" [class.mono]="row.mono">{{ row.meta }}</span>
                      }
                    </button>
                  </div>
                }
              }
            }
          </div>
        </aside>

        <main class="preview-pane" aria-label="Saved preview">
          @if (showLive()) {
            <yank-meeting-live />
          } @else if (draftOpen()) {
            <yank-saved-note [note]="null" [group]="null" [draftId]="draftId()" (created)="onNoteCreated($event)" />
          } @else if (selectedNote(); as note) {
            <yank-saved-note [note]="note" (removed)="onRemoved()" />
          } @else if (selectedPage(); as page) {
            <yank-saved-reader [page]="page" (removed)="onRemoved()" />
          } @else if (selectedMeeting(); as meeting) {
            <yank-saved-meeting [meeting]="meeting" (removed)="onRemoved()" />
          } @else if (selectedFile(); as file) {
            <yank-saved-file [file]="file" (removed)="onRemoved()" />
          } @else if (selectedVoice(); as voice) {
            <yank-saved-voice [voice]="voice" (removed)="onRemoved()" />
          } @else if (selectedRow(); as row) {
            <div class="preview-head">
              <p class="preview-source">
                {{ row.sectionName }}@if (row.meta) { · {{ row.meta }} }
              </p>
              <h2 #previewHeading tabindex="-1">{{ row.name }}</h2>
              <div class="actions">
                <button type="button" class="btn hl" (click)="copyRow(row)">
                  <yank-icon name="copy" />
                  {{ copiedKey() === row.key ? 'Copied' : 'Copy' }}
                </button>
              </div>
            </div>

            @if (copyError(); as err) {
              <p class="error-text" role="alert">{{ err }}</p>
            }

            <div class="preview-content">
              <p class="preview-text">{{ row.text }}</p>
            </div>

            <div class="mobile-actions">
              <button type="button" class="btn hl" (click)="copyRow(row)">
                {{ copiedKey() === row.key ? 'Copied' : 'Copy' }}
              </button>
            </div>
          }
        </main>
      </div>

      @if (linkDialogOpen()) {
        <dialog class="scrim" yankDialog="save-link-title" (click)="!linkBusy() && closeLinkDialog()" (cancel)="onDialogCancel($event, linkBusy(), 'link')">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="save-link-title">Save a link</h2>
            <form (submit)="submitLink($event)">
              <div class="field-group">
                <label class="field-label" for="save-link-address">Address</label>
                <input
                  id="save-link-address"
                  class="text-input"
                  type="url"
                  autofocus
                  autocomplete="off"
                  placeholder="https://"
                  [disabled]="linkBusy()"
                  [value]="linkAddress()"
                  (input)="onLinkInput($event)" />
              </div>
              @if (linkError(); as message) {
                <p class="error-text sheet-error" role="alert">{{ message }}</p>
              }
              <div class="sheet-actions">
                <button type="button" class="btn" [disabled]="linkBusy()" (click)="closeLinkDialog()">Cancel</button>
                <button type="submit" class="btn primary" [disabled]="linkBusy()">{{ linkBusy() ? 'Saving…' : 'Save' }}</button>
              </div>
            </form>
          </section>
        </dialog>
      }

      @if (meetingDialogOpen()) {
        <dialog class="scrim" yankDialog="record-meeting-title" (click)="closeMeetingDialog()" (cancel)="onDialogCancel($event, false, 'meeting')">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="record-meeting-title">Record a meeting</h2>
            <form (submit)="submitMeeting($event)">
              <label class="check-row">
                <input type="checkbox" [checked]="includeCall()" (change)="onIncludeCall($event)" />
                <span>Include the sound of a tab</span>
              </label>
              <p class="sheet-note">The audio goes to {{ provider.host() }}. It is not kept.</p>
              @if (meetings.error(); as message) {
                <p class="error-text sheet-error" role="alert">{{ message }}</p>
              }
              <div class="sheet-actions">
                <button type="button" class="btn" (click)="closeMeetingDialog()">Cancel</button>
                <button type="submit" class="btn primary" autofocus [disabled]="meetings.starting()">Start</button>
              </div>
            </form>
          </section>
        </dialog>
      }

      <yank-read-selection />

      @if (askDialogOpen()) {
        <yank-ask-library (closed)="askDialogOpen.set(false)" />
      }

      @if (voiceDialogOpen()) {
        <dialog class="scrim" yankDialog="record-voice-title" (click)="closeVoiceDialog()" (cancel)="onVoiceCancel($event)">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="record-voice-title">Record a voice memo</h2>
            @switch (voices.phase()) {
              @case ('recording') {
                <p class="sheet-note" role="timer">{{ clock(voices.elapsedSeconds()) }}</p>
              }
              @case ('saving') {
                <p class="sheet-note" role="status">Saving · {{ voices.percent() }}%</p>
              }
            }
            @if (voices.error(); as message) {
              <p class="error-text sheet-error" role="alert">{{ message }}</p>
            }
            <div class="sheet-actions">
              @switch (voices.phase()) {
                @case ('idle') {
                  <button type="button" class="btn" (click)="closeVoiceDialog()">Cancel</button>
                  <button type="button" class="btn primary" autofocus (click)="startVoice()">Start</button>
                }
                @case ('recording') {
                  <button type="button" class="btn" (click)="discardVoice()">Discard</button>
                  <button type="button" class="btn primary" autofocus (click)="stopVoice()">Stop and save</button>
                }
                @case ('saving') {
                  <button type="button" class="btn" (click)="discardVoice()">Cancel</button>
                }
                @case ('unsaved') {
                  <button type="button" class="btn" (click)="discardVoice()">Discard</button>
                  <button type="button" class="btn primary" autofocus (click)="retryVoice()">Save again</button>
                }
              }
            </div>
          </section>
        </dialog>
      }

      <span class="sr-only" role="status" aria-live="polite">{{ announcement() }}</span>
    </div>
  `,
})
export class SavedComponent implements OnInit {
  private readonly auth = inject(AuthService);
  private readonly clipboard = inject(ClipboardService);
  private readonly route = inject(ActivatedRoute);
  private readonly pages = inject(PageFetchService);
  private readonly digest = inject(DigestService);
  readonly clips = inject(ClipStoreService);
  readonly store = inject(LibraryStoreService);
  readonly records = inject(SavedRecordsService);
  readonly meetings = inject(MeetingRecorderService);
  readonly voices = inject(VoiceRecorderService);
  readonly provider = inject(ProviderService);

  @ViewChild('searchInput') private searchInput?: ElementRef<HTMLInputElement>;
  private readonly filePicker = viewChild<ElementRef<HTMLInputElement>>('filePicker');
  private readonly snippetList = viewChild<ElementRef<HTMLDivElement>>('snippetList');
  private readonly previewHeading = viewChild<ElementRef<HTMLHeadingElement>>('previewHeading');

  readonly query = signal('');
  readonly selectedKey = signal<string | null>(null);
  readonly mobilePreviewOpen = signal(false);
  readonly copiedKey = signal<string | null>(null);
  readonly copyError = signal<string | null>(null);
  readonly announcement = signal('');
  readonly liveKey = LIVE_KEY;
  readonly addMenuOpen = signal(false);
  readonly draftOpen = signal(false);
  /** The id the open new note will be created with. */
  readonly draftId = signal<string | null>(null);
  readonly statusLine = signal<string | null>(null);
  readonly actionError = signal<string | null>(null);
  readonly linkDialogOpen = signal(false);
  readonly linkAddress = signal('');
  readonly linkBusy = signal(false);
  readonly linkError = signal<string | null>(null);
  readonly meetingDialogOpen = signal(false);
  readonly askDialogOpen = signal(false);
  readonly includeCall = signal(false);
  readonly voiceDialogOpen = signal(this.voices.phase() !== 'idle');
  private readonly pendingOpen = signal<string | null>(null);

  private readonly destroyRef = inject(DestroyRef);
  private pushedMobileHistory = false;
  private mobileOriginKey: string | null = null;

  private readonly ownRows = computed<readonly SavedRow[]>(() => [
    ...this.clips.savedItems().map<SavedRow>((item) => ({
      key: `own:${item.id}`,
      kind: item.kind,
      name: item.name,
      meta: item.keyword,
      mono: true,
      text: item.content,
      sectionName: item.group ?? UNGROUPED_NAME,
      entry: null,
    })),
    ...this.records.library().map<SavedRow>((entry) => ({
      key: `saved:${entry.id}`,
      kind: entry.kind,
      name: entry.name,
      meta: this.metaOf(entry),
      mono: false,
      text: this.searchTextOf(entry),
      sectionName: entry.group ?? UNGROUPED_NAME,
      entry,
    })),
  ]);

  /** Saved things the "This morning" card brings back today; they sit under their own heading. */
  private readonly backIds = computed<ReadonlySet<string>>(
    () => {
      const ids = new Set<string>();
      for (const row of this.digest.rows()) {
        if ((row.kind === 'back' || row.kind === 'related') && row.savedId !== null) {
          ids.add(row.savedId);
        }
      }
      return ids;
    }
  );

  readonly sections = computed<readonly SavedSection[]>(() => {
    const q = this.query().trim().toLowerCase();
    const matches = (row: SavedRow): boolean =>
      !q ||
      row.name.toLowerCase().includes(q) ||
      (row.meta?.toLowerCase().includes(q) ?? false) ||
      row.text.toLowerCase().includes(q);
    const result: SavedSection[] = [];
    const back = this.backIds();
    const byGroup = new Map<string, SavedRow[]>();
    const backRows: SavedRow[] = [];
    for (const row of this.ownRows()) {
      if (!matches(row)) {
        continue;
      }
      if (row.entry !== null && back.has(row.entry.id)) {
        backRows.push(row);
        continue;
      }
      const rows = byGroup.get(row.sectionName);
      if (rows) {
        rows.push(row);
      } else {
        byGroup.set(row.sectionName, [row]);
      }
    }
    if (backRows.length > 0) {
      result.push({ key: 'back', name: BACK_TODAY_NAME, unverified: false, rows: backRows });
    }
    for (const [name, rows] of byGroup) {
      result.push({ key: `own:${name}`, name, unverified: false, rows });
    }
    for (const lib of this.store.libraries()) {
      const libMatch = lib.name.toLowerCase().includes(q);
      const rows = lib.snippets
        .map<SavedRow>((sn) => ({
          key: `${sn.libraryId}:${sn.id}`,
          kind: 'text',
          name: sn.name,
          meta: sn.keyword,
          mono: true,
          text: sn.text,
          sectionName: lib.name,
          entry: null,
        }))
        .filter((row) => libMatch || matches(row));
      if (rows.length > 0 || (libMatch && lib.updatesUnverified) || !q) {
        result.push({
          key: `lib:${lib.id}`,
          name: lib.name,
          unverified: lib.updatesUnverified,
          rows,
        });
      }
    }
    return result;
  });

  readonly flatRows = computed<readonly SavedRow[]>(() => this.sections().flatMap((section) => section.rows));

  readonly liveRowShown = computed(() => this.meetings.phase() !== 'idle');
  readonly showLive = computed(() => this.liveRowShown() && this.selectedKey() === LIVE_KEY);

  readonly selectedRow = computed<SavedRow | null>(() => {
    const list = this.flatRows();
    if (list.length === 0) {
      return null;
    }
    const key = this.selectedKey();
    return list.find((item) => item.key === key) ?? list[0];
  });

  private readonly selectedEntry = computed<SavedRecordEntry | null>(() =>
    this.draftOpen() || this.showLive() ? null : (this.selectedRow()?.entry ?? null)
  );
  readonly selectedNote = computed<SavedNote | null>(() => {
    const entry = this.selectedEntry();
    return entry?.kind === 'note' ? entry : null;
  });
  readonly selectedPage = computed<SavedPage | null>(() => {
    const entry = this.selectedEntry();
    return entry?.kind === 'page' ? entry : null;
  });
  readonly selectedMeeting = computed<SavedMeeting | null>(() => {
    const entry = this.selectedEntry();
    return entry?.kind === 'meeting' ? entry : null;
  });
  readonly selectedFile = computed<SavedFile | null>(() => {
    const entry = this.selectedEntry();
    return entry?.kind === 'file' ? entry : null;
  });
  readonly selectedVoice = computed<SavedVoice | null>(() => {
    const entry = this.selectedEntry();
    return entry?.kind === 'voice' ? entry : null;
  });

  constructor() {
    effect(() => {
      const session = this.auth.session();
      untracked(() => {
        this.query.set('');
        this.selectedKey.set(null);
        this.mobilePreviewOpen.set(false);
        this.copiedKey.set(null);
        this.copyError.set(null);
        this.draftOpen.set(false);
        if (!session) {
          this.store.clear();
        }
      });
    });

    effect(() => {
      const list = this.flatRows();
      const live = this.liveRowShown();
      const current = untracked(() => this.selectedKey());
      if (current === LIVE_KEY && live) {
        return;
      }
      if (untracked(() => this.draftOpen())) {
        return;
      }
      if (list.length === 0) {
        this.selectedKey.set(null);
        this.mobilePreviewOpen.set(false);
      } else if (!current || !list.some((item) => item.key === current)) {
        this.selectedKey.set(list[0].key);
      }
    });

    effect(() => {
      const id = this.pendingOpen();
      const row = id === null ? undefined : this.flatRows().find((item) => item.key === `saved:${id}`);
      if (row) {
        untracked(() => {
          this.pendingOpen.set(null);
          this.selectRow(row, true);
        });
      }
    });

    effect(() => {
      if (this.meetings.phase() === 'recording') {
        untracked(() => this.selectLive());
      }
    });

    effect(() => {
      this.selectedKey();
      untracked(() => {
        this.copyError.set(null);
      });
    });
  }

  ngOnInit(): void {
    void this.store.refresh();
    this.route.queryParamMap.pipe(takeUntilDestroyed(this.destroyRef)).subscribe((params) => {
      this.pendingOpen.set(params.get('open'));
    });
  }

  @HostListener('window:popstate')
  onPopState(): void {
    if (this.mobilePreviewOpen()) {
      this.pushedMobileHistory = false;
      this.mobilePreviewOpen.set(false);
      this.restoreOriginRowFocus();
    }
  }

  onSearchInput(event: Event): void {
    this.query.set((event.target as HTMLInputElement).value);
  }

  selectRow(row: SavedRow, openMobile = false): void {
    const key = row.key;
    this.draftOpen.set(false);
    this.selectedKey.set(key);
    this.markOpened(row.entry);
    if (openMobile && window.innerWidth < NARROW_VIEWPORT_PX) {
      this.mobileOriginKey = key;
      if (!this.mobilePreviewOpen()) {
        window.history.pushState({ yankMobilePreview: true }, '');
        this.pushedMobileHistory = true;
      }
      this.mobilePreviewOpen.set(true);
      setTimeout(() => {
        this.previewHeading()?.nativeElement.focus();
      }, 0);
    }
  }

  closeMobilePreview(): void {
    if (!this.mobilePreviewOpen()) {
      return;
    }
    if (this.pushedMobileHistory) {
      this.pushedMobileHistory = false;
      window.history.back();
      return;
    }
    this.mobilePreviewOpen.set(false);
    this.restoreOriginRowFocus();
  }

  async copyRow(row: SavedRow): Promise<void> {
    const key = row.key;
    this.copyError.set(null);
    const result = await this.clipboard.copyText(row.text);
    if (result.ok) {
      this.copiedKey.set(key);
      this.announcement.set('Copied');
      setTimeout(() => {
        if (this.copiedKey() === key) {
          this.copiedKey.set(null);
        }
      }, 1500);
    } else {
      this.copiedKey.set(null);
      this.copyError.set(result.message);
    }
  }

  onListKeydown(event: KeyboardEvent): void {
    const list = this.flatRows();
    if (list.length === 0) {
      return;
    }
    const currentIdx = list.findIndex((item) => item.key === this.selectedKey());
    let nextIdx = -1;
    if (event.key === 'ArrowDown') {
      nextIdx = Math.min(list.length - 1, currentIdx + 1);
    } else if (event.key === 'ArrowUp') {
      nextIdx = Math.max(0, currentIdx <= 0 ? 0 : currentIdx - 1);
    } else if (event.key === 'Home') {
      nextIdx = 0;
    } else if (event.key === 'End') {
      nextIdx = list.length - 1;
    }
    if (nextIdx < 0) {
      return;
    }
    event.preventDefault();
    const next = list[nextIdx];
    this.selectedKey.set(next.key);
    this.focusRow(next.key);
  }

  @HostListener('document:keydown', ['$event'])
  onKeyDown(event: KeyboardEvent): void {
    if (event.defaultPrevented) {
      return;
    }
    if (typeof document !== 'undefined' && document.querySelector('dialog[open]')) {
      return;
    }
    const target = event.target instanceof HTMLElement ? event.target : null;
    const isInput = target?.tagName === 'INPUT' || target?.tagName === 'TEXTAREA' || target?.isContentEditable;

    if (event.key === '/' && !isInput && !event.metaKey && !event.ctrlKey && !event.altKey) {
      event.preventDefault();
      this.searchInput?.nativeElement.focus();
      return;
    }
    if (
      event.key === 'Enter' &&
      !isInput &&
      !event.metaKey &&
      !event.ctrlKey &&
      !event.altKey &&
      !event.shiftKey &&
      !target?.closest('button, a, [role="button"], [role="menuitem"], summary')
    ) {
      const row = this.selectedRow();
      if (row && row.entry === null && !this.showLive() && !this.draftOpen()) {
        event.preventDefault();
        void this.copyRow(row);
      }
    }
  }

  rowIcon(kind: RowKind): IconName {
    return ROW_ICONS[kind];
  }

  /** Opens a new note. Giving an id reopens the draft of a new note whose text could not be saved. */
  openDraft(id: string = hexEncode(randomBytes(NOTE_ID_BYTES))): void {
    this.draftId.set(id);
    this.draftOpen.set(true);
    this.selectedKey.set(null);
    this.addMenuOpen.set(false);
    this.openPreviewOnNarrow();
  }

  /** Opens a note whose text could not be saved; the editor restores the text and shows the error. */
  openUnsavedNote(key: string): void {
    this.records.backgroundError.set(null);
    this.query.set('');
    const row = this.flatRows().find((item) => item.key === `saved:${key}`);
    if (row) {
      this.selectRow(row, true);
    } else {
      this.openDraft(key);
    }
  }

  selectLive(): void {
    this.draftOpen.set(false);
    this.selectedKey.set(LIVE_KEY);
    this.openPreviewOnNarrow();
  }

  onNoteCreated(note: SavedNote): void {
    this.draftOpen.set(false);
    this.selectedKey.set(`saved:${note.id}`);
  }

  /** The open item was deleted: the list moves on to the next one, or back to the list on a narrow screen. */
  onRemoved(): void {
    this.selectedKey.set(null);
    this.closeMobilePreview();
  }

  @HostListener('document:click')
  closeAddMenu(): void {
    this.addMenuOpen.set(false);
  }

  toggleAddMenu(event: Event): void {
    event.stopPropagation();
    this.addMenuOpen.update((open) => !open);
  }

  pickFile(): void {
    this.addMenuOpen.set(false);
    this.filePicker()?.nativeElement.click();
  }

  async onFilePicked(event: Event): Promise<void> {
    const input = event.target as HTMLInputElement;
    const file = input.files?.[0];
    input.value = '';
    if (!file) {
      return;
    }
    this.actionError.set(null);
    this.statusLine.set(`Adding ${file.name}…`);
    try {
      const added = await this.records.saveFile(file, null, (done, total) =>
        this.statusLine.set(`Adding ${file.name} · ${total === 0 ? 100 : Math.floor((done / total) * 100)}%`)
      );
      this.selectedKey.set(`saved:${added.id}`);
      this.draftOpen.set(false);
    } catch (err) {
      if (err instanceof SavedFormError) {
        this.actionError.set(err.message);
      } else {
        console.warn('Could not add the file.', err);
        this.actionError.set(
          isTransientFailure(err)
            ? `Adding ${file.name} stopped. Add it again to continue.`
            : writeFailureMessage(err, `Could not add ${file.name}. Try again.`)
        );
      }
    } finally {
      this.statusLine.set(null);
    }
  }

  openLinkDialog(): void {
    this.addMenuOpen.set(false);
    this.linkAddress.set('');
    this.linkError.set(null);
    this.linkDialogOpen.set(true);
  }

  closeLinkDialog(): void {
    this.linkDialogOpen.set(false);
  }

  onLinkInput(event: Event): void {
    this.linkAddress.set((event.target as HTMLInputElement).value);
  }

  async submitLink(event: Event): Promise<void> {
    event.preventDefault();
    if (this.linkBusy()) {
      return;
    }
    const address = this.linkAddress().trim();
    if (!isWebAddress(address)) {
      this.linkError.set('Enter an address that starts with http:// or https://.');
      return;
    }
    this.linkBusy.set(true);
    this.linkError.set(null);
    try {
      const content = await this.pages.read(address);
      const page = await this.records.savePage(address, content.title, content.text, null);
      this.selectedKey.set(`saved:${page.id}`);
      this.draftOpen.set(false);
      this.linkDialogOpen.set(false);
      this.announcement.set('Saved');
    } catch (err) {
      if (err instanceof SavedFormError) {
        this.linkError.set(err.message);
      } else {
        console.warn('Could not save the link.', err);
        this.linkError.set(writeFailureMessage(err, 'Could not save this link. Try again.'));
      }
    } finally {
      this.linkBusy.set(false);
    }
  }

  openAskDialog(): void {
    this.addMenuOpen.set(false);
    this.askDialogOpen.set(true);
  }

  openVoiceDialog(): void {
    this.addMenuOpen.set(false);
    this.voices.error.set(null);
    this.voiceDialogOpen.set(true);
  }

  closeVoiceDialog(): void {
    if (this.voices.phase() === 'idle') {
      this.voiceDialogOpen.set(false);
    }
  }

  onVoiceCancel(event: Event): void {
    event.preventDefault();
    this.closeVoiceDialog();
  }

  async startVoice(): Promise<void> {
    await this.voices.start();
  }

  async stopVoice(): Promise<void> {
    this.showSavedVoice(await this.voices.stop());
  }

  async retryVoice(): Promise<void> {
    this.showSavedVoice(await this.voices.save());
  }

  async discardVoice(): Promise<void> {
    await this.voices.discard();
    this.voiceDialogOpen.set(false);
  }

  clock(seconds: number): string {
    return formatClock(seconds * MS_PER_SECOND);
  }

  openMeetingDialog(): void {
    this.addMenuOpen.set(false);
    this.includeCall.set(false);
    this.meetingDialogOpen.set(true);
  }

  closeMeetingDialog(): void {
    this.meetingDialogOpen.set(false);
  }

  onIncludeCall(event: Event): void {
    this.includeCall.set((event.target as HTMLInputElement).checked);
  }

  async submitMeeting(event: Event): Promise<void> {
    event.preventDefault();
    await this.meetings.start(this.includeCall());
    if (this.meetings.phase() === 'recording') {
      this.meetingDialogOpen.set(false);
    }
  }

  onDialogCancel(event: Event, busy: boolean, dialog: 'link' | 'meeting'): void {
    event.preventDefault();
    if (busy) {
      return;
    }
    if (dialog === 'link') {
      this.closeLinkDialog();
    } else {
      this.closeMeetingDialog();
    }
  }

  private showSavedVoice(item: SavedVoice | null): void {
    if (item === null) {
      return;
    }
    this.selectedKey.set(`saved:${item.id}`);
    this.draftOpen.set(false);
    this.voiceDialogOpen.set(false);
    this.announcement.set('Saved');
  }

  private markOpened(entry: SavedRecordEntry | null): void {
    if (entry !== null) {
      this.records.markOpened(entry).catch((err: unknown) => {
        console.warn('Could not remember that the item was opened.', err);
      });
    }
  }

  private openPreviewOnNarrow(): void {
    if (window.innerWidth < NARROW_VIEWPORT_PX && !this.mobilePreviewOpen()) {
      window.history.pushState({ yankMobilePreview: true }, '');
      this.pushedMobileHistory = true;
      this.mobilePreviewOpen.set(true);
    }
  }

  /** The words under a row's name, the same table as the Mac and the iPhone. */
  private metaOf(entry: SavedRecordEntry): string | null {
    switch (entry.kind) {
      case 'note':
        return 'note';
      case 'page':
        return `saved ${shortDay(entry.createdAt)}`;
      case 'file':
        return formatByteSize(entry.size);
      case 'voice':
        return `voice · ${formatClock(entry.durationMs)}`;
      case 'meeting': {
        if (entry.endedAt === null) {
          return `meeting · ${shortDay(entry.startedAt)}`;
        }
        const minutes = Math.max(1, Math.floor((entry.endedAt - entry.startedAt) / MS_PER_MINUTE));
        return `meeting · ${minutes} min`;
      }
    }
  }

  private searchTextOf(entry: SavedRecordEntry): string {
    switch (entry.kind) {
      case 'note':
        return entry.text;
      case 'page':
        return `${entry.title} ${entry.address}`;
      case 'meeting':
        return `${entry.summary} ${entry.decisions.join(' ')}`;
      case 'file':
        return entry.fileName;
      case 'voice':
        return entry.transcript ?? '';
    }
  }

  private focusRow(key: string): void {
    const container = this.snippetList()?.nativeElement;
    if (!container) {
      return;
    }
    const row = container.querySelector<HTMLButtonElement>(`[data-snippet-key="${key}"]`);
    row?.focus();
    row?.scrollIntoView({ block: 'nearest' });
  }

  private restoreOriginRowFocus(): void {
    const key = this.mobileOriginKey ?? this.selectedKey();
    if (!key) {
      return;
    }
    setTimeout(() => {
      this.focusRow(key);
    }, 0);
  }
}
