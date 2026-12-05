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
import { handleRadioGroupKeydown } from '../components/radio-group';
import { TopbarComponent } from '../components/topbar.component';
import { detectPasskeySupport } from '../crypto/passkey';
import {
  ClipEntry,
  ShareExpiryChoice,
  formatByteSize,
  formatCompactAge,
} from '../models/sync.models';
import { AuthService } from '../services/auth.service';
import { ClipStoreService, LoadedImageFile } from '../services/clip-store.service';
import { ClipboardService } from '../services/clipboard.service';
import { ApiError } from '../services/sync-api.service';

const inboxIdPrefixChars = 8;
const shareChoices: readonly ShareExpiryChoice[] = ['one-view', '1-day', '7-days'];

interface FileErrorState {
  readonly message: string;
  readonly retryable: boolean;
}

interface SavedClipNotice {
  readonly id: string;
  readonly hiddenBySearch: boolean;
}

@Component({
  selector: 'yank-history',
  standalone: true,
  imports: [ModalDialogDirective, TopbarComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="app-screen">
      <yank-topbar
        [mobileBackLabel]="mobilePreviewOpen() ? 'History' : null"
        (mobileBack)="closeMobilePreview()" />

      @if (auth.suggestPasskey() && passkeySupported()) {
        <div class="inline-banner" role="region" aria-label="Passkey setup">
          <span class="inline-banner-text">Add a passkey so this browser can sign in without a pairing code.</span>
          <div class="inline-banner-actions">
            <button type="button" class="btn primary compact" (click)="startAddPasskey()">Add passkey</button>
            <button type="button" class="btn compact" (click)="dismissPasskeyPrompt()">Not now</button>
          </div>
        </div>
      }

      <h1 class="sr-only">History</h1>
      <div class="split" [class.mobile-preview-open]="mobilePreviewOpen()">
        <aside class="list-pane" aria-label="Clipboard history">
          <div class="search-wrap">
            <div class="search-box">
              <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="var(--secondary)" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <circle cx="7" cy="7" r="4" />
                <path d="m10 10 3.5 3.5" />
              </svg>
              <input
                #searchInput
                id="search-clips-input"
                type="search"
                placeholder="Search clips"
                aria-label="Search clips"
                [value]="query()"
                (input)="onSearchInput($event)" />
              @if (!query()) {
                <span class="kbd">/</span>
              }
            </div>
            <button type="button" class="btn" [class.primary]="store.initialSyncDone() && store.liveClips().length === 0" (click)="openNewClipModal()">New clip</button>
          </div>

          @if (store.syncStatus() === 'error' && (store.liveClips().length > 0 || store.initialSyncDone())) {
            <div class="sync-banner" role="status">
              <span class="sync-banner-text">{{ reconnectingLabel() }}</span>
              <button type="button" class="btn compact" (click)="store.retrySync()">Retry</button>
            </div>
          }

          @if (savedClipNotice(); as notice) {
            <div class="sync-banner" role="status">
              <span class="sync-banner-text">
                {{ notice.hiddenBySearch ? 'Clip saved. Hidden by your current search.' : 'Clip saved.' }}
              </span>
              <div class="inline-banner-actions">
                @if (notice.hiddenBySearch) {
                  <button type="button" class="btn compact" (click)="revealSavedClip(notice.id)">Show clip</button>
                }
                <button type="button" class="link-btn" aria-label="Dismiss saved clip notice" (click)="dismissSavedClipNotice()">Dismiss</button>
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
                    class="btn danger"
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
              @if (pinnedClips().length > 0) {
                <p class="section-label">Pinned</p>
                @for (clip of pinnedClips(); track clip.id) {
                  <button
                    type="button"
                    class="clip-row"
                    role="option"
                    [attr.data-clip-id]="clip.id"
                    [attr.tabindex]="selectedClip()?.id === clip.id ? 0 : -1"
                    [class.selected]="selectedClip()?.id === clip.id"
                    [attr.aria-selected]="selectedClip()?.id === clip.id"
                    (click)="selectClip(clip, true)">
                    @if (clip.displayKind === 'image') {
                      <span class="clip-thumb" aria-hidden="true">
                        @if (imageFor(clip.id); as thumb) {
                          <img [src]="thumb.blobUrl" alt="" />
                        } @else {
                          <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="var(--secondary)" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
                            <rect x="2" y="3" width="12" height="10" rx="1.5" />
                            <circle cx="6" cy="6.5" r="1" />
                            <path d="m3.5 11.5 3-3 2 2 2-2 2 3" />
                          </svg>
                        }
                      </span>
                    } @else if (clip.displayKind === 'color' && clip.swatchColor) {
                      <svg class="clip-swatch" width="22" height="22" viewBox="0 0 22 22" aria-hidden="true">
                        <rect width="22" height="22" [attr.fill]="clip.swatchColor" />
                      </svg>
                    } @else if (clip.displayKind === 'link') {
                      <span class="clip-glyph" aria-hidden="true">
                        <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5">
                          <circle cx="8" cy="8" r="5.5" />
                          <ellipse cx="8" cy="8" rx="2.5" ry="5.5" />
                          <path d="M2.5 8h11" />
                        </svg>
                      </span>
                    } @else if (clip.displayKind === 'code') {
                      <span class="clip-glyph" aria-hidden="true">
                        <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
                          <path d="m4 5.5 3 2.5-3 2.5M8.5 11H12" />
                        </svg>
                      </span>
                    }
                    <span class="clip-body">
                      <span class="clip-title" [class.mono]="clip.displayKind === 'color' || clip.displayKind === 'code'">{{ clip.title }}</span>
                      <span class="clip-sub">{{ rowMeta(clip) }}</span>
                    </span>
                    <span class="clip-meta">{{ rowMeta(clip) }}</span>
                    <svg class="clip-chevron" width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                      <path d="m6 4 4 4-4 4" />
                    </svg>
                  </button>
                }
                @if (recentClips().length > 0) {
                  <div class="group-sep" aria-hidden="true"></div>
                }
              }

              @if (recentClips().length > 0) {
                <p class="section-label">Recent</p>
                @for (clip of recentClips(); track clip.id) {
                  <button
                    type="button"
                    class="clip-row"
                    role="option"
                    [attr.data-clip-id]="clip.id"
                    [attr.tabindex]="selectedClip()?.id === clip.id ? 0 : -1"
                    [class.selected]="selectedClip()?.id === clip.id"
                    [attr.aria-selected]="selectedClip()?.id === clip.id"
                    (click)="selectClip(clip, true)">
                    @if (clip.displayKind === 'image') {
                      <span class="clip-thumb" aria-hidden="true">
                        @if (imageFor(clip.id); as thumb) {
                          <img [src]="thumb.blobUrl" alt="" />
                        } @else {
                          <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="var(--secondary)" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
                            <rect x="2" y="3" width="12" height="10" rx="1.5" />
                            <circle cx="6" cy="6.5" r="1" />
                            <path d="m3.5 11.5 3-3 2 2 2-2 2 3" />
                          </svg>
                        }
                      </span>
                    } @else if (clip.displayKind === 'color' && clip.swatchColor) {
                      <svg class="clip-swatch" width="22" height="22" viewBox="0 0 22 22" aria-hidden="true">
                        <rect width="22" height="22" [attr.fill]="clip.swatchColor" />
                      </svg>
                    } @else if (clip.displayKind === 'link') {
                      <span class="clip-glyph" aria-hidden="true">
                        <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5">
                          <circle cx="8" cy="8" r="5.5" />
                          <ellipse cx="8" cy="8" rx="2.5" ry="5.5" />
                          <path d="M2.5 8h11" />
                        </svg>
                      </span>
                    } @else if (clip.displayKind === 'code') {
                      <span class="clip-glyph" aria-hidden="true">
                        <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
                          <path d="m4 5.5 3 2.5-3 2.5M8.5 11H12" />
                        </svg>
                      </span>
                    }
                    <span class="clip-body">
                      <span class="clip-title" [class.mono]="clip.displayKind === 'color' || clip.displayKind === 'code'">{{ clip.title }}</span>
                      <span class="clip-sub">{{ rowMeta(clip) }}</span>
                    </span>
                    <span class="clip-meta">{{ rowMeta(clip) }}</span>
                    <svg class="clip-chevron" width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                      <path d="m6 4 4 4-4 4" />
                    </svg>
                  </button>
                }
              }

              @if (filteredClips().length === 0) {
                <div class="empty-row">
                  @if (query().trim()) {
                    <p class="empty-list-title">No clips matching “{{ query().trim() }}”</p>
                  } @else {
                    <p class="empty-list-title">No clips yet</p>
                    <p class="empty-note">Copy on a connected device or choose New clip.</p>
                  }
                </div>
              }
            }
          </div>
        </aside>

        <main class="preview-pane" aria-label="Selected clip">
          @if (selectedClip(); as clip) {
            <div class="preview-head">
              <div class="preview-title-block">
                <h2 #previewHeading tabindex="-1">{{ clip.title }}</h2>
                <p class="preview-source">{{ previewSubtitle(clip) }}</p>
              </div>
              <div class="actions">
                <button type="button" class="btn primary" (click)="copySelected()">
                  {{ copiedClipId() === clip.id ? 'Copied' : 'Copy' }}
                </button>
                <button type="button" class="btn" (click)="openShareModal()">Share link</button>
                <button type="button" class="btn danger" (click)="deleteSelected()">Delete</button>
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
              <button type="button" class="btn" (click)="openShareModal()">Share link</button>
              <button type="button" class="btn danger" (click)="deleteSelected()">Delete</button>
            </div>
          }
        </main>
      </div>

      @if (store.latestPendingDelete(); as pending) {
        <div class="undo-bar" role="status" aria-live="polite">
          <span class="undo-text">{{ undoDeleteLabel() }}</span>
          <button type="button" class="btn primary compact" (click)="undoLatestDelete(pending.clip.id)">Undo</button>
        </div>
      }

      @if (shareModalOpen()) {
        <dialog
          class="scrim"
          [yankDialog]="createdShareUrl() ? 'share-result-title' : 'share-dialog-title'"
          (click)="!shareBusy() && closeShareModal()"
          (cancel)="onDialogCancel($event, shareBusy(), 'share')">
          <section class="sheet" (click)="$event.stopPropagation()">
            @if (createdShareUrl(); as shareUrl) {
              <h2 id="share-result-title">Share link created</h2>
              <p class="sheet-note">
                {{ shareLimitSummary(createdShareChoice()) }} · {{ shareCopied() ? 'Copied to clipboard.' : 'Ready to share.' }}
              </p>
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
              <div class="sheet-actions">
                <button type="button" class="btn" (click)="closeShareModal()">Done</button>
              </div>
            } @else {
              <h2 id="share-dialog-title">Share link</h2>
              @if (shareTargetClip(); as target) {
                <p class="sheet-note sheet-target-name">{{ target.title }}</p>
              }
              <div class="field-group">
                <span class="field-label" id="share-expiry-label">Availability</span>
                <div
                  class="segmented three"
                  role="radiogroup"
                  aria-labelledby="share-expiry-label"
                  (keydown)="onShareChoiceKeydown($event)">
                  <button
                    type="button"
                    role="radio"
                    [attr.aria-checked]="shareChoice() === 'one-view'"
                    [attr.tabindex]="shareChoice() === 'one-view' ? 0 : -1"
                    [disabled]="shareBusy()"
                    (click)="shareChoice.set('one-view')">
                    One view
                  </button>
                  <button
                    type="button"
                    role="radio"
                    [attr.aria-checked]="shareChoice() === '1-day'"
                    [attr.tabindex]="shareChoice() === '1-day' ? 0 : -1"
                    [disabled]="shareBusy()"
                    (click)="shareChoice.set('1-day')">
                    1 day
                  </button>
                  <button
                    type="button"
                    role="radio"
                    [attr.aria-checked]="shareChoice() === '7-days'"
                    [attr.tabindex]="shareChoice() === '7-days' ? 0 : -1"
                    [disabled]="shareBusy()"
                    (click)="shareChoice.set('7-days')">
                    7 days
                  </button>
                </div>
                <p class="helper-text">{{ shareLimitSummary(shareChoice()) }}</p>
              </div>
              @if (shareTargetMissing()) {
                <p class="error-text sheet-error" role="alert">This clip was deleted and can no longer be shared.</p>
              } @else if (shareError()) {
                <p class="error-text sheet-error" role="alert">{{ shareError() }}</p>
              }
              <div class="sheet-actions">
                <button type="button" class="btn" [disabled]="shareBusy()" (click)="closeShareModal()">Cancel</button>
                <button type="button" class="btn primary" [disabled]="shareBusy() || shareTargetMissing()" (click)="confirmShare()">
                  {{ shareBusy() ? 'Creating…' : 'Create link' }}
                </button>
              </div>
            }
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
  readonly fileError = signal<FileErrorState | null>(null);
  readonly discardingInboxId = signal<string | null>(null);
  readonly inboxDiscardError = signal<string | null>(null);
  readonly passkeySupported = signal(false);
  readonly savedClipNotice = signal<SavedClipNotice | null>(null);
  readonly announcement = signal('');

  readonly shareModalOpen = signal(false);
  readonly shareTargetClip = signal<ClipEntry | null>(null);
  readonly shareChoice = signal<ShareExpiryChoice>('one-view');
  readonly createdShareChoice = signal<ShareExpiryChoice>('one-view');
  readonly shareBusy = signal(false);
  readonly shareError = signal<string | null>(null);
  readonly createdShareUrl = signal<string | null>(null);
  readonly shareCopied = signal(false);
  readonly shareCopyError = signal<string | null>(null);

  readonly newClipModalOpen = signal(false);
  readonly newClipText = signal('');
  readonly newClipBusy = signal(false);
  readonly newClipError = signal<string | null>(null);

  private pushedMobileHistory = false;
  private mobileOriginClipId: string | null = null;
  private savedNoticeTimer: ReturnType<typeof setTimeout> | null = null;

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

  readonly shareTargetMissing = computed(() => {
    const target = this.shareTargetClip();
    if (!target || this.createdShareUrl() !== null) {
      return false;
    }
    return !this.store.liveClips().some((clip) => clip.id === target.id);
  });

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
    if (this.shareModalOpen() || this.newClipModalOpen()) {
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

    if (event.key === 'n' && !inEditable && !event.metaKey && !event.ctrlKey && !event.altKey) {
      event.preventDefault();
      this.openNewClipModal();
      return;
    }

    if (
      event.key.toLowerCase() === 'z' &&
      (event.metaKey || event.ctrlKey) &&
      !event.shiftKey &&
      !event.altKey &&
      !inEditable
    ) {
      const pending = this.store.latestPendingDelete();
      if (pending) {
        event.preventDefault();
        this.undoLatestDelete(pending.clip.id);
      }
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
    if (this.shareModalOpen() || this.newClipModalOpen()) {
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
    if (openMobile && window.innerWidth < 768) {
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

  undoDeleteLabel(): string {
    const count = this.store.pendingDeletes().length;
    return count > 1 ? `${count} clips deleted` : 'Clip deleted';
  }

  undoLatestDelete(clipId: string): void {
    const restored = this.store.undoDelete(clipId);
    if (restored) {
      this.selectedClipId.set(restored.id);
      this.announcement.set('Clip restored');
    }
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
    return clip.sourceApp ? `${clip.sourceApp} · ${age}` : age;
  }

  previewSubtitle(clip: ClipEntry): string {
    const age = formatCompactAge(clip.timestamp);
    const when = age === 'now' ? 'just now' : `${age} ago`;
    return `Copied ${when}`;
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

  shareLimitSummary(choice: ShareExpiryChoice): string {
    if (choice === 'one-view') {
      return 'Opens once · expires in 7 days';
    }
    if (choice === '1-day') {
      return 'Multiple views · expires in 1 day';
    }
    return 'Multiple views · expires in 7 days';
  }

  onShareChoiceKeydown(event: KeyboardEvent): void {
    if (this.shareBusy()) {
      return;
    }
    handleRadioGroupKeydown(event, shareChoices, this.shareChoice(), (next) => {
      this.shareChoice.set(next);
    });
  }

  onDialogCancel(event: Event, busy: boolean, which: 'share' | 'new-clip'): void {
    event.preventDefault();
    if (busy) {
      return;
    }
    if (which === 'share') {
      this.closeShareModal();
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

  openShareModal(): void {
    const clip = this.selectedClip();
    if (!clip) {
      return;
    }
    this.shareTargetClip.set(clip);
    this.shareChoice.set('one-view');
    this.createdShareChoice.set('one-view');
    this.shareError.set(null);
    this.createdShareUrl.set(null);
    this.shareCopied.set(false);
    this.shareCopyError.set(null);
    this.shareModalOpen.set(true);
  }

  closeShareModal(): void {
    if (this.shareBusy()) {
      return;
    }
    this.shareModalOpen.set(false);
    this.shareTargetClip.set(null);
    this.createdShareUrl.set(null);
    this.shareError.set(null);
    this.shareCopyError.set(null);
  }

  async confirmShare(): Promise<void> {
    const clip = this.shareTargetClip();
    if (!clip || this.shareBusy() || this.shareTargetMissing()) {
      return;
    }
    const choice = this.shareChoice();
    this.shareBusy.set(true);
    this.shareError.set(null);
    this.shareCopyError.set(null);
    try {
      const url = await this.store.createShareLink(clip, choice);
      this.createdShareChoice.set(choice);
      this.createdShareUrl.set(url);
      const copied = await this.clipboard.copyText(url);
      if (copied.ok) {
        this.shareCopied.set(true);
        this.announcement.set('Share link copied');
      } else {
        this.shareCopied.set(false);
      }
    } catch (err) {
      this.shareError.set(err instanceof Error ? err.message : 'Unable to create share link.');
    } finally {
      this.shareBusy.set(false);
    }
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
      this.shareCopyError.set(result.message);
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
      this.newClipError.set(err instanceof Error ? err.message : 'Unable to save clip.');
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
      if (err.status === 404 || err.status === 410) {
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
