// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import {
  Component,
  ElementRef,
  HostListener,
  OnDestroy,
  OnInit,
  ViewChild,
  ViewEncapsulation,
  computed,
  effect,
  inject,
  signal,
  untracked,
  viewChild,
} from '@angular/core';
import { Router } from '@angular/router';
import { ModalDialogDirective } from '../components/modal-dialog.directive';
import { DigestCardComponent } from '../components/digest-card.component';
import { IconComponent, IconName } from '../components/icon.component';
import { TabsComponent } from '../components/tabs.component';
import { TopbarComponent } from '../components/topbar.component';
import { detectPasskeySupport } from '../crypto/passkey';
import {
  ClipEntry,
  formatByteSize,
  formatCompactAge,
  formatShortDate,
} from '../models/sync.models';
import { AuthService } from '../services/auth.service';
import { ClipStoreService, LoadedImageFile, SavedFormError } from '../services/clip-store.service';
import { ClipboardService } from '../services/clipboard.service';
import { ApiError } from '../services/sync-api.service';
import { writeFailureMessage } from '../services/sync-http';

const inboxIdPrefixChars = 8;
const SHARE_TOAST_MS = 4000;
const SHARE_COPY_FAILED = 'Could not copy the link';
const NARROW_VIEWPORT_PX = 768;
const MS_PER_DAY = 86_400_000;

interface FileErrorState {
  readonly message: string;
  readonly retryable: boolean;
}

function dayLabel(timestamp: number, daysAgo: number): string {
  if (daysAgo === 0) {
    return 'Today';
  }
  if (daysAgo === 1) {
    return 'Yesterday';
  }
  return new Date(timestamp).toLocaleDateString(undefined, { day: 'numeric', month: 'short' });
}

interface ClipGroup {
  readonly key: string;
  readonly label: string;
  readonly clips: readonly ClipEntry[];
}

interface SavedClipNotice {
  readonly id: string;
  readonly hiddenBySearch: boolean;
}

@Component({
  selector: 'yank-history',
  standalone: true,
  imports: [DigestCardComponent, IconComponent, ModalDialogDirective, TabsComponent, TopbarComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="app-screen">
      <yank-topbar
        [mobileBackLabel]="mobilePreviewOpen() ? 'Recent' : null"
        (mobileBack)="closeMobilePreview()">
        <div slot-search class="topbar-search" [class.is-hidden]="mobilePreviewOpen()">
          <yank-icon name="search" />
          <input
            #searchInput
            id="search-clips-input"
            type="search"
            placeholder="Search"
            aria-label="Search clips"
            [value]="query()"
            (input)="onSearchInput($event)" />
        </div>
        <yank-tabs slot-tabs class="tabs-top" />
      </yank-topbar>
      @if (!mobilePreviewOpen()) {
        <yank-tabs class="tabs-row" />
      }

      @if (auth.suggestPasskey() && passkeySupported()) {
        <div class="inline-banner" role="region" aria-label="Passkey setup">
          <span class="inline-banner-text">Add a passkey to sign in on this browser without your phone.</span>
          <div class="inline-banner-actions">
            <button type="button" class="btn primary compact" (click)="startAddPasskey()">Add passkey</button>
            <button type="button" class="btn compact" (click)="dismissPasskeyPrompt()">Not now</button>
          </div>
        </div>
      }

      <h1 class="sr-only">Recent</h1>
      <div class="split" [class.mobile-preview-open]="mobilePreviewOpen()">
        <aside class="list-pane" aria-label="Clips">
          <yank-digest-card />
          @if (store.syncStatus() === 'error' && (store.liveClips().length > 0 || store.initialSyncDone())) {
            <div class="sync-banner" role="status">
              <span class="sync-banner-text">{{ reconnectingLabel() }}</span>
              <button type="button" class="btn compact" (click)="store.retrySync()">Retry</button>
            </div>
          }

          @if (savedClipNotice(); as notice) {
            <div class="sync-banner" role="status">
              <span class="sync-banner-text">
                {{ notice.hiddenBySearch ? 'Clip added. Hidden by your current search.' : 'Clip added.' }}
              </span>
              <div class="inline-banner-actions">
                @if (notice.hiddenBySearch) {
                  <button type="button" class="btn compact" (click)="revealSavedClip(notice.id)">Show clip</button>
                }
                <button type="button" class="link-btn" aria-label="Dismiss notice" (click)="dismissSavedClipNotice()">Dismiss</button>
              </div>
            </div>
          }

          @if (store.deleteError(); as delErr) {
            <div class="sync-banner" role="alert">
              <span class="error-text">{{ delErr.message }}</span>
              <button type="button" class="link-btn" aria-label="Dismiss delete error" (click)="store.dismissDeleteError()">Dismiss</button>
            </div>
          }

          @if (store.unreadableInbox().length > 0 || store.inboxWaitingOnAnotherDevice()) {
            <div class="inbox-failures" role="status">
              @if (store.inboxWaitingOnAnotherDevice()) {
                <p class="inbox-waiting-note">Another device can import some inbox items. Yank left them waiting.</p>
              }
              @for (item of store.unreadableInbox(); track item.id) {
                <div class="inbox-failure-row">
                  <span class="inbox-failure-label">{{ unreadableInboxLabel(item.id) }}</span>
                  <button
                    type="button"
                    class="btn"
                    [attr.aria-label]="'Discard ' + unreadableInboxLabel(item.id)"
                    [disabled]="discardingInboxId() === item.id"
                    (click)="discardInboxItem(item.id)">
                    {{ discardingInboxId() === item.id ? 'Discarding…' : 'Discard' }}
                  </button>
                </div>
              }
              @if (inboxDiscardError()) {
                <p class="error-text" role="alert">{{ inboxDiscardError() }}</p>
              }
            </div>
          }

          <div
            #clipList
            class="clip-scroll"
            role="listbox"
            aria-label="Clips"
            (keydown)="onListKeydown($event)">
            @if (isInitialLoading()) {
              <div class="list-state" role="status">
                <span class="spinner" aria-hidden="true"></span>
                <span>Loading clips…</span>
              </div>
            } @else if (isInitialError()) {
              <div class="list-state list-state-column" role="alert">
                <p class="error-text">Could not load clips from the sync server.</p>
                <button type="button" class="btn compact" (click)="store.retrySync()">Retry</button>
              </div>
            } @else {
              @for (group of groups(); track group.key) {
                <p class="section-label">{{ group.label }}</p>
                @for (clip of group.clips; track clip.id) {
                  <div class="clip-line" role="presentation" [class.selected]="selectedClip()?.id === clip.id">
                    <button
                      type="button"
                      class="clip-row"
                      role="option"
                      [attr.data-clip-id]="clip.id"
                      [attr.tabindex]="selectedClip()?.id === clip.id ? 0 : -1"
                      [attr.aria-selected]="selectedClip()?.id === clip.id"
                      (click)="activateRow(clip)">
                      @if (clip.displayKind === 'image') {
                        <span class="clip-thumb" aria-hidden="true">
                          @if (imageFor(clip.id); as thumb) {
                            <img [src]="thumb.blobUrl" alt="" />
                          } @else {
                            <yank-icon name="image" />
                          }
                        </span>
                      } @else if (clip.displayKind === 'color' && clip.swatchColor) {
                        <span class="clip-glyph" aria-hidden="true">
                          <svg class="clip-swatch" width="14" height="14" viewBox="0 0 14 14">
                            <rect width="14" height="14" [attr.fill]="clip.swatchColor" />
                          </svg>
                        </span>
                      } @else {
                        <span class="clip-glyph" aria-hidden="true">
                          <yank-icon [name]="glyphFor(clip)" />
                        </span>
                      }
                      <span class="clip-title" [class.mono]="clip.displayKind === 'color' || clip.displayKind === 'code'">{{ clip.title }}</span>
                      <span class="clip-meta">{{ rowMeta(clip) }}</span>
                    </button>
                    <button
                      type="button"
                      class="clip-more"
                      [attr.aria-label]="'More for ' + clip.title"
                      (click)="openRowActions(clip)">
                      <yank-icon name="more" />
                    </button>
                  </div>
                }
              }

              @if (filteredClips().length === 0) {
                <div class="empty-row">
                  @if (query().trim()) {
                    <p class="empty-list-title">No clips match “{{ query().trim() }}”.</p>
                  } @else {
                    <p class="empty-list-title">Copy something. It shows up here.</p>
                  }
                </div>
              }
            }
          </div>
        </aside>

        <main class="preview-pane" aria-label="Selected clip">
          @if (selectedClip(); as clip) {
            <div class="preview-head">
              <p class="preview-source">{{ previewSubtitle(clip) }}</p>
              <h2 #previewHeading tabindex="-1">{{ clip.title }}</h2>
              <div class="actions">
                <button type="button" class="btn primary" (click)="copySelected()">
                  <yank-icon name="copy" />
                  {{ copiedClipId() === clip.id ? 'Copied' : 'Copy' }}
                </button>
                @if (clip.type === 'text') {
                  <button type="button" class="btn" [disabled]="savedClipIds().has(clip.id)" (click)="saveSelected()">
                    {{ savedClipIds().has(clip.id) ? 'Saved' : 'Save' }}
                  </button>
                }
                <button type="button" class="btn" [disabled]="shareBusy()" (click)="shareSelected()">Share link</button>
                <button type="button" class="btn ghost" (click)="deleteSelected()">Delete</button>
              </div>
            </div>

            @if (copyError(); as err) {
              <p class="error-text" role="alert">{{ err }}</p>
            }

            @if (clip.type === 'image') {
              <div class="image-stage">
                <div class="image-frame">
                  @if (selectedImage(); as img) {
                    <img [src]="img.blobUrl" [alt]="clip.title" />
                  } @else if (fileError(); as err) {
                    <div class="file-error-box">
                      <p class="error-text" role="alert">{{ err.message }}</p>
                      @if (err.retryable) {
                        <button type="button" class="btn compact" (click)="retryLoadFile(clip)">Retry</button>
                      }
                    </div>
                  } @else if (isLoadingImage(clip)) {
                    <div class="list-state" role="status">
                      <span class="spinner" aria-hidden="true"></span>
                      <span>Loading image…</span>
                    </div>
                  } @else {
                    <p class="empty-note">Image file is missing from this clip.</p>
                  }
                </div>
                <div class="preview-facts">
                  <div>
                    <span class="fact-label">Kind</span>
                    <span class="fact-val">{{ selectedImage()?.label ?? 'Image' }}</span>
                  </div>
                  @if (selectedImage()?.width && selectedImage()?.height) {
                    <div>
                      <span class="fact-label">Dimensions</span>
                      <span class="fact-val">{{ selectedImage()!.width }} × {{ selectedImage()!.height }}</span>
                    </div>
                  }
                  @if (imageByteSize(clip); as sizeLabel) {
                    <div>
                      <span class="fact-label">Size</span>
                      <span class="fact-val">{{ sizeLabel }}</span>
                    </div>
                  }
                </div>
              </div>
            } @else {
              @if (fileError() || isLoadingText(clip) || selectedText() !== clip.title) {
                <div class="preview-content">
                  @if (fileError(); as err) {
                    <div class="file-error-box">
                      <p class="error-text" role="alert">{{ err.message }}</p>
                      @if (err.retryable) {
                        <button type="button" class="btn compact" (click)="retryLoadFile(clip)">Retry</button>
                      }
                    </div>
                  } @else if (isLoadingText(clip)) {
                    <div class="list-state" role="status">
                      <span class="spinner" aria-hidden="true"></span>
                      <span>Loading clip…</span>
                    </div>
                  } @else if (clip.displayKind === 'link' || clip.displayKind === 'code' || clip.displayKind === 'color') {
                    <p class="preview-url">{{ selectedText() }}</p>
                  } @else {
                    <p class="preview-text">{{ selectedText() }}</p>
                  }
                </div>
              }
              <div class="preview-facts">
                <div>
                  <span class="fact-label">Kind</span>
                  <span class="fact-val">{{ kindLabel(clip) }}</span>
                </div>
                <div>
                  <span class="fact-label">Source</span>
                  <span class="fact-val">{{ sourceFact(clip) }}</span>
                </div>
                <div>
                  <span class="fact-label">Length</span>
                  <span class="fact-val">{{ lengthFact() }}</span>
                </div>
              </div>
            }

            <div class="mobile-actions">
              <button type="button" class="btn primary" (click)="copySelected()">
                {{ copiedClipId() === clip.id ? 'Copied' : 'Copy' }}
              </button>
              @if (clip.type === 'text') {
                <button type="button" class="btn" [disabled]="savedClipIds().has(clip.id)" (click)="saveSelected()">
                  {{ savedClipIds().has(clip.id) ? 'Saved' : 'Save' }}
                </button>
              }
              <button type="button" class="btn" [disabled]="shareBusy()" (click)="shareSelected()">Share link</button>
              <button type="button" class="btn ghost" (click)="deleteSelected()">Delete</button>
            </div>
          }
        </main>
      </div>

      @if (copiedClipId()) {
        <div class="toast" aria-hidden="true">
          <yank-icon name="check" />
          Copied
        </div>
      }

      @if (shareToast(); as note) {
        <div class="hud-note" role="status">{{ note }}</div>
      }

      @if (shareModalOpen()) {
        <dialog
          class="scrim"
          yankDialog="share-result-title"
          (click)="closeShareModal()"
          (cancel)="onDialogCancel($event, false, 'share')">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="share-result-title">Share link</h2>
            @if (createdShareUrl(); as shareUrl) {
              <p class="sheet-note">{{ shareExpiryNote() }} Copy it from here.</p>
              <div class="copy-field">
                <span class="copy-label">Link</span>
                <div class="copy-row">
                  <div class="copy-box" tabindex="0" autofocus>{{ shareUrl }}</div>
                  <button type="button" class="btn primary" (click)="copyShareUrl()">
                    {{ shareCopied() ? 'Copied' : 'Copy' }}
                  </button>
                </div>
              </div>
              @if (shareCopyError(); as copyErr) {
                <p class="error-text sheet-error" role="alert">{{ copyErr }}</p>
              }
            } @else if (shareError(); as shareErr) {
              <p class="error-text sheet-error" role="alert">{{ shareErr }}</p>
            }
            <div class="sheet-actions">
              <button type="button" class="btn" autofocus (click)="closeShareModal()">Done</button>
            </div>
          </section>
        </dialog>
      }

      @if (saveClipTarget()) {
        <dialog
          class="scrim"
          yankDialog="save-clip-title"
          (click)="!saveClipBusy() && closeSaveClip()"
          (cancel)="onDialogCancel($event, saveClipBusy(), 'save-clip')">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="save-clip-title">Save clip</h2>
            <form (submit)="submitSaveClip($event)">
              <div class="field-group">
                <label class="field-label" for="save-clip-name">Name</label>
                <input
                  id="save-clip-name"
                  autofocus
                  type="text"
                  class="text-input"
                  [disabled]="saveClipBusy()"
                  autocomplete="off"
                  [value]="saveClipName()"
                  (input)="onSaveClipNameInput($event)" />
              </div>
              <div class="field-group">
                <label class="field-label" for="save-clip-keyword">Keyword</label>
                <input
                  id="save-clip-keyword"
                  type="text"
                  class="text-input"
                  [disabled]="saveClipBusy()"
                  autocomplete="off"
                  autocapitalize="off"
                  spellcheck="false"
                  placeholder=";addr"
                  [value]="saveClipKeyword()"
                  (input)="onSaveClipKeywordInput($event)" />
              </div>
              @if (saveClipError()) {
                <p class="error-text sheet-error" role="alert">{{ saveClipError() }}</p>
              }
              <div class="sheet-actions">
                <button type="button" class="btn" [disabled]="saveClipBusy()" (click)="closeSaveClip()">Cancel</button>
                <button type="submit" class="btn primary" [disabled]="saveClipBusy()">
                  {{ saveClipBusy() ? 'Saving…' : 'Save' }}
                </button>
              </div>
            </form>
          </section>
        </dialog>
      }

      @if (newClipModalOpen()) {
        <dialog
          class="scrim"
          yankDialog="new-clip-title"
          (click)="!newClipBusy() && closeNewClipModal()"
          (cancel)="onDialogCancel($event, newClipBusy(), 'new-clip')">
          <section class="sheet" (click)="$event.stopPropagation()">
            <h2 id="new-clip-title">New clip</h2>
            <form (submit)="submitNewClip($event)">
              <div class="field-group">
                <label class="field-label" for="new-clip-text">Text</label>
                <textarea
                  id="new-clip-text"
                  autofocus
                  class="clip-textarea"
                  placeholder="Paste or type text"
                  [disabled]="newClipBusy()"
                  [value]="newClipText()"
                  (input)="onNewClipInput($event)"></textarea>
              </div>
              @if (newClipError()) {
                <p class="error-text sheet-error" role="alert">{{ newClipError() }}</p>
              }
              <div class="sheet-actions">
                <button type="button" class="btn" [disabled]="newClipBusy()" (click)="closeNewClipModal()">Cancel</button>
                <button type="submit" class="btn primary" [disabled]="newClipBusy()">
                  {{ newClipBusy() ? 'Saving…' : 'Save clip' }}
                </button>
              </div>
            </form>
          </section>
        </dialog>
      }

      <span class="sr-only" role="status" aria-live="polite">{{ announcement() }}</span>
    </div>
  `,
})
export class HistoryComponent implements OnInit, OnDestroy {
  readonly auth = inject(AuthService);
  readonly store = inject(ClipStoreService);
  private readonly clipboard = inject(ClipboardService);
  private readonly router = inject(Router);

  @ViewChild('searchInput') private searchInput?: ElementRef<HTMLInputElement>;
  private readonly clipList = viewChild<ElementRef<HTMLDivElement>>('clipList');
  private readonly previewHeading = viewChild<ElementRef<HTMLHeadingElement>>('previewHeading');

  readonly query = signal('');
  readonly selectedClipId = signal<string | null>(null);
  readonly mobilePreviewOpen = signal(false);
  readonly copiedClipId = signal<string | null>(null);
  readonly copyError = signal<string | null>(null);
  readonly savedClipIds = signal<ReadonlySet<string>>(new Set());
  readonly fileError = signal<FileErrorState | null>(null);
  readonly discardingInboxId = signal<string | null>(null);
  readonly inboxDiscardError = signal<string | null>(null);
  readonly passkeySupported = signal(false);
  readonly savedClipNotice = signal<SavedClipNotice | null>(null);
  readonly announcement = signal('');

  readonly shareModalOpen = signal(false);
  readonly shareExpiresAt = signal(0);
  readonly shareToast = signal<string | null>(null);
  readonly shareBusy = signal(false);
  readonly shareError = signal<string | null>(null);
  readonly createdShareUrl = signal<string | null>(null);
  readonly shareCopied = signal(false);
  readonly shareCopyError = signal<string | null>(null);

  readonly saveClipTarget = signal<ClipEntry | null>(null);
  readonly saveClipName = signal('');
  readonly saveClipKeyword = signal('');
  readonly saveClipBusy = signal(false);
  readonly saveClipError = signal<string | null>(null);

  readonly newClipModalOpen = signal(false);
  readonly newClipText = signal('');
  readonly newClipBusy = signal(false);
  readonly newClipError = signal<string | null>(null);

  private pushedMobileHistory = false;
  private mobileOriginClipId: string | null = null;
  private savedNoticeTimer: ReturnType<typeof setTimeout> | null = null;
  private shareToastTimer: ReturnType<typeof setTimeout> | null = null;

  readonly isInitialLoading = computed(
    () => !this.store.initialSyncDone() && this.store.syncStatus() !== 'error' && this.store.liveClips().length === 0
  );

  readonly isInitialError = computed(
    () => !this.store.initialSyncDone() && this.store.syncStatus() === 'error' && this.store.liveClips().length === 0
  );

  readonly filteredClips = computed<readonly ClipEntry[]>(() => {
    const q = this.query().trim().toLowerCase();
    const all = this.store.liveClips();
    if (!q) {
      return all;
    }
    return all.filter((clip) => {
      if (clip.title.toLowerCase().includes(q)) {
        return true;
      }
      if (clip.textContent?.toLowerCase().includes(q)) {
        return true;
      }
      if (clip.searchIndex?.toLowerCase().includes(q)) {
        return true;
      }
      if (clip.ocrText?.toLowerCase().includes(q)) {
        return true;
      }
      if (clip.sourceApp?.toLowerCase().includes(q)) {
        return true;
      }
      if (clip.tags.some((t) => t.toLowerCase().includes(q))) {
        return true;
      }
      if (clip.aiTags.some((t) => t.toLowerCase().includes(q))) {
        return true;
      }
      return false;
    });
  });

  readonly pinnedClips = computed(() => this.filteredClips().filter((clip) => clip.isPinned));
  readonly recentClips = computed(() => this.filteredClips().filter((clip) => !clip.isPinned));
  readonly orderedClips = computed<readonly ClipEntry[]>(() => [...this.pinnedClips(), ...this.recentClips()]);

  readonly groups = computed<readonly ClipGroup[]>(() => {
    const result: ClipGroup[] = [];
    const pinned = this.pinnedClips();
    if (pinned.length > 0) {
      result.push({ key: 'pinned', label: 'Pinned', clips: pinned });
    }
    const startOfToday = new Date().setHours(0, 0, 0, 0);
    const byDay = new Map<number, ClipEntry[]>();
    for (const clip of this.recentClips()) {
      const daysAgo = Math.max(0, Math.ceil((startOfToday - clip.timestamp) / MS_PER_DAY));
      const bucket = byDay.get(daysAgo);
      if (bucket) {
        bucket.push(clip);
      } else {
        byDay.set(daysAgo, [clip]);
      }
    }
    for (const [daysAgo, clips] of byDay) {
      result.push({ key: `day-${daysAgo}`, label: dayLabel(clips[0].timestamp, daysAgo), clips });
    }
    return result;
  });

  readonly selectedClip = computed<ClipEntry | null>(() => {
    const list = this.orderedClips();
    if (list.length === 0) {
      return null;
    }
    const id = this.selectedClipId();
    if (id) {
      const match = list.find((clip) => clip.id === id);
      if (match) {
        return match;
      }
    }
    return list[0];
  });

  readonly shareExpiryNote = computed(() => `Opens once, expires ${formatShortDate(this.shareExpiresAt())}.`);

  readonly selectedImage = computed<LoadedImageFile | null>(() => {
    const clip = this.selectedClip();
    if (!clip || clip.type !== 'image') {
      return null;
    }
    return this.store.images().get(clip.id) ?? null;
  });

  readonly selectedText = computed<string>(() => {
    const clip = this.selectedClip();
    if (!clip) {
      return '';
    }
    return this.store.fullTexts().get(clip.id) ?? clip.textContent ?? '';
  });

  constructor() {
    effect(() => {
      const clip = this.selectedClip();
      untracked(() => {
        this.fileError.set(null);
        this.copyError.set(null);
        if (!clip) {
          return;
        }
        this.loadClipFileIfNeeded(clip);
      });
    });

    effect(() => {
      const restoredId = this.store.lastRestoredClipId();
      if (!restoredId) {
        return;
      }
      untracked(() => {
        this.selectedClipId.set(restoredId);
        this.store.clearLastRestoredClipId();
      });
    });
  }

  ngOnInit(): void {
    this.store.startSync();
    void detectPasskeySupport().then((caps) => {
      this.passkeySupported.set(caps.supported);
    });
  }

  ngOnDestroy(): void {
    if (this.savedNoticeTimer !== null) {
      clearTimeout(this.savedNoticeTimer);
      this.savedNoticeTimer = null;
    }
    if (this.shareToastTimer !== null) {
      clearTimeout(this.shareToastTimer);
      this.shareToastTimer = null;
    }
  }

  @HostListener('window:popstate')
  onPopState(): void {
    if (this.mobilePreviewOpen()) {
      this.pushedMobileHistory = false;
      this.mobilePreviewOpen.set(false);
      this.restoreOriginRowFocus();
    }
  }

  @HostListener('document:keydown', ['$event'])
  onKeydown(event: KeyboardEvent): void {
    if (this.shareModalOpen() || this.newClipModalOpen() || this.saveClipTarget() !== null) {
      return;
    }
    if (event.defaultPrevented) {
      return;
    }
    const target = event.target as HTMLElement | null;
    const inEditable =
      target !== null &&
      (target.tagName === 'INPUT' || target.tagName === 'TEXTAREA' || target.isContentEditable);

    if (event.key === '/' && !inEditable && !event.metaKey && !event.ctrlKey && !event.altKey) {
      event.preventDefault();
      this.searchInput?.nativeElement.focus();
      return;
    }

  }

  onListKeydown(event: KeyboardEvent): void {
    const list = this.orderedClips();
    if (list.length === 0) {
      return;
    }
    const current = this.selectedClip();
    const idx = current ? list.findIndex((item) => item.id === current.id) : -1;
    let nextIdx = -1;
    if (event.key === 'ArrowDown') {
      nextIdx = Math.min(list.length - 1, idx + 1);
    } else if (event.key === 'ArrowUp') {
      nextIdx = Math.max(0, idx <= 0 ? 0 : idx - 1);
    } else if (event.key === 'Home') {
      nextIdx = 0;
    } else if (event.key === 'End') {
      nextIdx = list.length - 1;
    }
    if (nextIdx < 0) {
      return;
    }
    event.preventDefault();
    const nextClip = list[nextIdx];
    this.selectedClipId.set(nextClip.id);
    this.focusClipRow(nextClip.id);
  }

  @HostListener('document:paste', ['$event'])
  onPaste(event: ClipboardEvent): void {
    if (this.shareModalOpen() || this.newClipModalOpen() || this.saveClipTarget() !== null) {
      return;
    }
    const target = event.target as HTMLElement | null;
    if (target && (target.tagName === 'INPUT' || target.tagName === 'TEXTAREA' || target.isContentEditable)) {
      return;
    }
    const pasted = event.clipboardData?.getData('text/plain');
    if (pasted && pasted.trim().length > 0) {
      event.preventDefault();
      this.openNewClipModal(pasted);
    }
  }

  onSearchInput(event: Event): void {
    this.query.set((event.target as HTMLInputElement).value);
  }

  selectClip(clip: ClipEntry, openMobile: boolean): void {
    this.selectedClipId.set(clip.id);
    if (openMobile && window.innerWidth < NARROW_VIEWPORT_PX) {
      this.mobileOriginClipId = clip.id;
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

  startAddPasskey(): void {
    this.auth.dismissPasskeySuggestion();
    void this.router.navigate(['/devices'], { state: { openPasskey: true } });
  }

  dismissPasskeyPrompt(): void {
    this.auth.dismissPasskeySuggestion();
  }

  reconnectingLabel(): string {
    if (typeof navigator !== 'undefined' && navigator.onLine === false) {
      return 'Offline · showing saved clips.';
    }
    const last = this.store.lastSyncedAt();
    if (last !== null) {
      const age = formatCompactAge(last);
      const when = age === 'now' ? 'just now' : `${age} ago`;
      return `Reconnecting · showing clips from ${when}.`;
    }
    return 'Reconnecting to sync server…';
  }

  revealSavedClip(clipId: string): void {
    this.query.set('');
    this.selectedClipId.set(clipId);
    this.dismissSavedClipNotice();
    setTimeout(() => {
      this.focusClipRow(clipId);
    }, 0);
  }

  dismissSavedClipNotice(): void {
    if (this.savedNoticeTimer !== null) {
      clearTimeout(this.savedNoticeTimer);
      this.savedNoticeTimer = null;
    }
    this.savedClipNotice.set(null);
  }

  imageFor(clipId: string): LoadedImageFile | undefined {
    return this.store.images().get(clipId);
  }

  isLoadingImage(clip: ClipEntry): boolean {
    return this.store.fileLoading().has(`${clip.id}:image`);
  }

  isLoadingText(clip: ClipEntry): boolean {
    return this.store.fileLoading().has(`${clip.id}:text`) && !clip.textContent;
  }

  retryLoadFile(clip: ClipEntry): void {
    this.fileError.set(null);
    this.loadClipFileIfNeeded(clip);
  }

  rowMeta(clip: ClipEntry): string {
    const age = formatCompactAge(clip.timestamp);
    return clip.deviceName ? `${clip.deviceName} · ${age}` : age;
  }

  previewSubtitle(clip: ClipEntry): string {
    return `From ${clip.deviceName ?? 'another device'} · ${formatCompactAge(clip.timestamp)}`;
  }

  glyphFor(clip: ClipEntry): IconName {
    switch (clip.displayKind) {
      case 'link':
        return 'link';
      case 'code':
        return 'code';
      default:
        return 'text';
    }
  }

  activateRow(clip: ClipEntry): void {
    this.selectClip(clip, false);
    if (window.innerWidth < NARROW_VIEWPORT_PX) {
      void this.copySelected();
    }
  }

  openRowActions(clip: ClipEntry): void {
    this.selectClip(clip, true);
  }

  kindLabel(clip: ClipEntry): string {
    switch (clip.displayKind) {
      case 'link':
        return 'Link';
      case 'color':
        return 'Colour';
      case 'code':
        return 'Code';
      case 'image':
        return 'Image';
      default:
        return 'Text';
    }
  }

  sourceFact(clip: ClipEntry): string {
    const parts: string[] = [];
    if (clip.sourceApp) {
      parts.push(clip.sourceApp);
    }
    if (clip.deviceOrigin && clip.deviceOrigin !== clip.sourceApp) {
      parts.push(clip.deviceOrigin);
    }
    return parts.length > 0 ? parts.join(' · ') : 'Yank';
  }

  lengthFact(): string {
    const text = this.selectedText();
    const count = text.length;
    return count === 1 ? '1 character' : `${count.toLocaleString('en-US')} characters`;
  }

  imageByteSize(clip: ClipEntry): string | null {
    const loaded = this.selectedImage();
    if (loaded) {
      return formatByteSize(loaded.sizeBytes);
    }
    const descriptor = clip.files['image'];
    if (descriptor) {
      return formatByteSize(descriptor.length);
    }
    return null;
  }

  unreadableInboxLabel(id: string): string {
    if (this.store.unreadableInbox().length < 2) {
      return 'Could not save inbox item';
    }
    return `Could not save inbox item ${id.slice(0, inboxIdPrefixChars)}`;
  }

  onDialogCancel(event: Event, busy: boolean, which: 'share' | 'new-clip' | 'save-clip'): void {
    event.preventDefault();
    if (busy) {
      return;
    }
    if (which === 'share') {
      this.closeShareModal();
    } else if (which === 'save-clip') {
      this.closeSaveClip();
    } else {
      this.closeNewClipModal();
    }
  }

  private signedInSession(): string | null {
    const session = this.auth.session();
    if (!session) {
      return null;
    }
    return `${session.serverOrigin}:${session.keys.accountHeader}`;
  }

  async discardInboxItem(id: string): Promise<void> {
    if (this.discardingInboxId() === id) {
      return;
    }
    this.discardingInboxId.set(id);
    this.inboxDiscardError.set(null);
    try {
      await this.store.discardUnreadableInboxItem(id);
    } catch (err) {
      console.warn('Could not discard an inbox item.', err);
      this.inboxDiscardError.set(err instanceof Error ? err.message : 'Could not discard the inbox item.');
    } finally {
      if (this.discardingInboxId() === id) {
        this.discardingInboxId.set(null);
      }
    }
  }

  async copySelected(): Promise<void> {
    const clip = this.selectedClip();
    const session = this.signedInSession();
    if (!clip || !session) {
      return;
    }
    this.copyError.set(null);
    try {
      if (clip.type === 'image') {
        const loaded = await this.store.ensureImageLoaded(clip);
        if (this.signedInSession() !== session) {
          return;
        }
        if (!loaded) {
          this.copyError.set('Image file is not available to copy.');
          return;
        }
        const result = await this.clipboard.copyImage(loaded.bytes, loaded.mime);
        if (!result.ok) {
          this.copyError.set(result.message);
          return;
        }
      } else {
        const text = await this.store.ensureTextLoaded(clip);
        if (this.signedInSession() !== session) {
          return;
        }
        const result = await this.clipboard.copyText(text);
        if (!result.ok) {
          this.copyError.set(result.message);
          return;
        }
      }
      this.copiedClipId.set(clip.id);
      this.announcement.set('Copied');
      setTimeout(() => {
        if (this.copiedClipId() === clip.id) {
          this.copiedClipId.set(null);
        }
      }, 1500);
    } catch (err) {
      console.warn('Could not copy the clip.', err);
      this.copyError.set('Could not copy this clip. Try again.');
    }
  }

  /** Opens the form that names the clip and gives it an optional keyword. */
  saveSelected(): void {
    const clip = this.selectedClip();
    if (!clip || clip.type !== 'text' || this.saveClipTarget() !== null) {
      return;
    }
    this.copyError.set(null);
    this.saveClipName.set(clip.title);
    this.saveClipKeyword.set('');
    this.saveClipError.set(null);
    this.saveClipTarget.set(clip);
  }

  closeSaveClip(): void {
    if (this.saveClipBusy()) {
      return;
    }
    this.saveClipTarget.set(null);
    this.saveClipError.set(null);
  }

  onSaveClipNameInput(event: Event): void {
    this.saveClipName.set((event.target as HTMLInputElement).value);
    this.saveClipError.set(null);
  }

  onSaveClipKeywordInput(event: Event): void {
    this.saveClipKeyword.set((event.target as HTMLInputElement).value);
    this.saveClipError.set(null);
  }

  async submitSaveClip(event: Event): Promise<void> {
    event.preventDefault();
    const clip = this.saveClipTarget();
    if (!clip || this.saveClipBusy()) {
      return;
    }
    this.saveClipBusy.set(true);
    this.saveClipError.set(null);
    try {
      await this.store.saveClipText(clip, this.saveClipName(), this.saveClipKeyword());
      this.savedClipIds.update((ids) => new Set(ids).add(clip.id));
      this.announcement.set('Saved');
      this.saveClipTarget.set(null);
    } catch (err) {
      if (err instanceof SavedFormError) {
        this.saveClipError.set(err.message);
      } else {
        console.warn('Could not save the clip.', err);
        this.saveClipError.set(writeFailureMessage(err, 'Could not save this clip. Try again.'));
      }
    } finally {
      this.saveClipBusy.set(false);
    }
  }

  deleteSelected(): void {
    const clip = this.selectedClip();
    if (!clip) {
      return;
    }
    this.store.scheduleDelete(clip);
    if (this.mobilePreviewOpen()) {
      this.closeMobilePreview();
    }
  }

  /** One tap: makes the link, copies it and says when it expires. The dialog opens only when the link could not be copied or made. */
  async shareSelected(): Promise<void> {
    const clip = this.selectedClip();
    if (!clip || this.shareBusy()) {
      return;
    }
    this.shareBusy.set(true);
    this.shareError.set(null);
    this.shareCopyError.set(null);
    this.shareCopied.set(false);
    this.createdShareUrl.set(null);
    try {
      const link = await this.store.createShareLink(clip);
      const copied = await this.clipboard.copyText(link.url);
      if (copied.ok) {
        this.showShareToast(`Link copied · opens once, expires ${formatShortDate(link.expiresAt)}`);
      } else {
        this.shareExpiresAt.set(link.expiresAt);
        this.createdShareUrl.set(link.url);
        this.shareCopyError.set(SHARE_COPY_FAILED);
        this.shareModalOpen.set(true);
      }
    } catch (err) {
      console.warn('Could not create the share link.', err);
      this.shareError.set(err instanceof Error ? err.message : 'Could not create the share link.');
      this.shareModalOpen.set(true);
    } finally {
      this.shareBusy.set(false);
    }
  }

  private showShareToast(text: string): void {
    this.shareToast.set(text);
    this.announcement.set(text);
    if (this.shareToastTimer !== null) {
      clearTimeout(this.shareToastTimer);
    }
    this.shareToastTimer = setTimeout(() => {
      this.shareToast.set(null);
      this.shareToastTimer = null;
    }, SHARE_TOAST_MS);
  }

  closeShareModal(): void {
    this.shareModalOpen.set(false);
    this.createdShareUrl.set(null);
    this.shareError.set(null);
    this.shareCopyError.set(null);
  }

  async copyShareUrl(): Promise<void> {
    const url = this.createdShareUrl();
    if (!url) {
      return;
    }
    this.shareCopyError.set(null);
    const result = await this.clipboard.copyText(url);
    if (result.ok) {
      this.shareCopied.set(true);
      this.announcement.set('Copied');
    } else {
      this.shareCopied.set(false);
      this.shareCopyError.set(SHARE_COPY_FAILED);
    }
  }

  openNewClipModal(initialText = ''): void {
    this.newClipText.set(initialText);
    this.newClipError.set(null);
    this.newClipModalOpen.set(true);
  }

  closeNewClipModal(): void {
    if (this.newClipBusy()) {
      return;
    }
    this.newClipModalOpen.set(false);
    this.newClipError.set(null);
  }

  onNewClipInput(event: Event): void {
    this.newClipText.set((event.target as HTMLTextAreaElement).value);
    if (this.newClipError()) {
      this.newClipError.set(null);
    }
  }

  async submitNewClip(event: Event): Promise<void> {
    event.preventDefault();
    if (this.newClipBusy()) {
      return;
    }
    const text = this.newClipText();
    if (!text.trim()) {
      this.newClipError.set('Enter some text to save.');
      return;
    }
    this.newClipBusy.set(true);
    this.newClipError.set(null);
    try {
      const created = await this.store.createTextClip(text);
      const visibleInSearch = this.filteredClips().some((item) => item.id === created.id);
      if (visibleInSearch) {
        this.selectedClipId.set(created.id);
      }
      this.newClipModalOpen.set(false);
      this.newClipText.set('');
      this.showSavedClipNotice({ id: created.id, hiddenBySearch: !visibleInSearch });
    } catch (err) {
      this.newClipError.set(writeFailureMessage(err, err instanceof Error ? err.message : 'Unable to save clip.'));
    } finally {
      this.newClipBusy.set(false);
    }
  }

  private showSavedClipNotice(notice: SavedClipNotice): void {
    if (this.savedNoticeTimer !== null) {
      clearTimeout(this.savedNoticeTimer);
      this.savedNoticeTimer = null;
    }
    this.savedClipNotice.set(notice);
    if (!notice.hiddenBySearch) {
      this.savedNoticeTimer = setTimeout(() => {
        this.savedNoticeTimer = null;
        if (this.savedClipNotice()?.id === notice.id) {
          this.savedClipNotice.set(null);
        }
      }, 4000);
    }
  }

  private loadClipFileIfNeeded(clip: ClipEntry): void {
    if (clip.type === 'image') {
      if (this.store.images().has(clip.id)) {
        return;
      }
      if (!clip.files['image']) {
        this.fileError.set({ message: 'Image file is missing from this clip.', retryable: false });
        return;
      }
      void this.store.ensureImageLoaded(clip).catch((err: unknown) => {
        if (!this.auth.isSignedIn() || this.selectedClip()?.id !== clip.id) {
          return;
        }
        this.fileError.set(this.classifyFileError(err, 'image'));
      });
      return;
    }
    if (clip.type === 'text' && clip.files['text'] && !this.store.fullTexts().has(clip.id)) {
      void this.store.ensureTextLoaded(clip).catch((err: unknown) => {
        if (!this.auth.isSignedIn() || this.selectedClip()?.id !== clip.id) {
          return;
        }
        console.warn('Could not load clip text.', err);
        this.fileError.set(this.classifyFileError(err, 'text'));
      });
    }
  }

  private classifyFileError(err: unknown, kind: 'image' | 'text'): FileErrorState {
    const noun = kind === 'image' ? 'Image' : 'Text';
    if (err instanceof ApiError) {
      if (err.status === 404) {
        return { message: `${noun} file is no longer available on the server.`, retryable: false };
      }
      return { message: `Could not reach the sync server to load this ${kind}.`, retryable: true };
    }
    if (err instanceof TypeError) {
      return { message: `Could not reach the sync server to load this ${kind}.`, retryable: true };
    }
    return { message: `Could not decrypt this ${kind} file.`, retryable: true };
  }

  private focusClipRow(clipId: string): void {
    const container = this.clipList()?.nativeElement;
    if (!container) {
      return;
    }
    const row = container.querySelector<HTMLButtonElement>(`[data-clip-id="${clipId}"]`);
    row?.focus();
    row?.scrollIntoView({ block: 'nearest' });
  }

  private restoreOriginRowFocus(): void {
    const targetId = this.mobileOriginClipId ?? this.selectedClip()?.id ?? null;
    if (!targetId) {
      return;
    }
    setTimeout(() => {
      this.focusClipRow(targetId);
    }, 0);
  }
}
