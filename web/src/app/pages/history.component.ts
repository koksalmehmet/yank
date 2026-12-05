// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import {
  Component,
  ElementRef,
  HostListener,
  OnInit,
  ViewChild,
  ViewEncapsulation,
  computed,
  effect,
  inject,
  signal,
  untracked,
} from '@angular/core';
import { ModalDialogDirective } from '../components/modal-dialog.directive';
import { TopbarComponent } from '../components/topbar.component';
import {
  ClipEntry,
  ShareExpiryChoice,
  formatByteSize,
  formatCompactAge,
} from '../models/sync.models';
import { AuthService } from '../services/auth.service';
import { ClipStoreService, LoadedImageFile } from '../services/clip-store.service';

const inboxIdPrefixChars = 8;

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
            <button type="button" class="btn" [class.primary]="store.liveClips().length === 0" (click)="openNewClipModal()">New clip</button>
          </div>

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

          <div class="clip-scroll" role="listbox" aria-label="Clips">
            @if (pinnedClips().length > 0) {
              <p class="section-label">Pinned</p>
              @for (clip of pinnedClips(); track clip.id) {
                <button
                  type="button"
                  class="clip-row"
                  role="option"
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
                  } @else {
                    <span class="clip-glyph" aria-hidden="true">
                      <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
                        <path d="M3 4.5h10M3 8h8M3 11.5h6" />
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
                  } @else {
                    <span class="clip-glyph" aria-hidden="true">
                      <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
                        <path d="M3 4.5h10M3 8h8M3 11.5h6" />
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
                  No matching clips
                } @else {
                  No clips yet
                }
              </div>
            }
          </div>
        </aside>

        <main class="preview-pane" aria-label="Selected clip">
          @if (selectedClip(); as clip) {
            <div class="preview-head">
              <div class="preview-title-block">
                <h2>{{ clip.title }}</h2>
                <p class="preview-source">{{ previewSubtitle(clip) }}</p>
              </div>
              <div class="actions">
                <button type="button" class="btn primary" (click)="copySelected()">
                  {{ copiedClipId() === clip.id ? 'Copied' : 'Copy' }}
                </button>
                <button type="button" class="btn" (click)="openShareModal()">Share link</button>
                <button type="button" class="btn danger" [disabled]="deleting()" (click)="deleteSelected()">
                  {{ deleting() ? 'Deleting…' : 'Delete' }}
                </button>
              </div>
            </div>

            @if (deleteErrorClipId() === clip.id) {
              <p class="error-text" role="alert">Could not delete this clip. Try again.</p>
            }

            @if (clip.type === 'image') {
              <div class="image-stage">
                <div class="image-frame">
                  @if (selectedImage(); as img) {
                    <img [src]="img.blobUrl" [alt]="clip.title" />
                  } @else if (fileError()) {
                    <p class="empty-note">{{ fileError() }}</p>
                  } @else {
                    <p class="empty-note">Loading image…</p>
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
                  @if (fileError(); as error) {
                    <p class="error-text" role="alert">{{ error }}</p>
                  } @else if (isLoadingText(clip)) {
                    <p class="empty-note">Loading clip…</p>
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
              <button type="button" class="btn danger" [disabled]="deleting()" (click)="deleteSelected()">
                {{ deleting() ? 'Deleting…' : 'Delete' }}
              </button>
            </div>
          } @else {
            <div class="empty-pane">
              <p class="empty-title">{{ query().trim() ? 'No matching clips' : 'No clips yet' }}</p>
              @if (!query().trim()) {
                <p class="empty-note">Clips synced from your devices appear here.</p>
              }
            </div>
          }
        </main>
      </div>

      @if (shareModalOpen()) {
        <dialog class="scrim" [yankDialog]="createdShareUrl() ? 'share-result-title' : 'share-dialog-title'" (click)="closeShareModal()" (cancel)="closeShareModal()">
          <section class="sheet" (click)="$event.stopPropagation()">
            @if (createdShareUrl(); as shareUrl) {
              <h2 id="share-result-title">Share link created</h2>
              <p class="sheet-note">{{ shareCopied() ? 'Copied to clipboard.' : 'Ready to share.' }}</p>
              <div class="copy-field">
                <span class="copy-label">Link</span>
                <div class="copy-row">
                  <div class="copy-box" tabindex="0" autofocus>{{ shareUrl }}</div>
                  <button type="button" class="btn primary" (click)="copyShareUrl()">
                    {{ shareCopied() ? 'Copied' : 'Copy' }}
                  </button>
                </div>
              </div>
              <div class="sheet-actions">
                <button type="button" class="btn" (click)="closeShareModal()">Done</button>
              </div>
            } @else {
              <h2 id="share-dialog-title">Share link</h2>
              <div class="field-group">
                <span class="field-label" id="share-expiry-label">Availability</span>
                <div class="segmented three" role="radiogroup" aria-labelledby="share-expiry-label">
                  <button
                    type="button"
                    role="radio"
                    [attr.aria-checked]="shareChoice() === 'one-view'"
                    (click)="shareChoice.set('one-view')">
                    One view
                  </button>
                  <button
                    type="button"
                    role="radio"
                    [attr.aria-checked]="shareChoice() === '1-day'"
                    (click)="shareChoice.set('1-day')">
                    1 day
                  </button>
                  <button
                    type="button"
                    role="radio"
                    [attr.aria-checked]="shareChoice() === '7-days'"
                    (click)="shareChoice.set('7-days')">
                    7 days
                  </button>
                </div>
              </div>
              @if (shareError()) {
                <p class="error-text" role="alert">{{ shareError() }}</p>
              }
              <div class="sheet-actions">
                <button type="button" class="btn" (click)="closeShareModal()">Cancel</button>
                <button type="button" class="btn primary" [disabled]="shareBusy()" (click)="confirmShare()">
                  {{ shareBusy() ? 'Creating…' : 'Create link' }}
                </button>
              </div>
            }
          </section>
        </dialog>
      }

      @if (newClipModalOpen()) {
        <dialog class="scrim" yankDialog="new-clip-title" (click)="closeNewClipModal()" (cancel)="closeNewClipModal()">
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
                  [value]="newClipText()"
                  (input)="onNewClipInput($event)"></textarea>
              </div>
              @if (newClipError()) {
                <p class="error-text" role="alert">{{ newClipError() }}</p>
              }
              <div class="sheet-actions">
                <button type="button" class="btn" (click)="closeNewClipModal()">Cancel</button>
                <button type="submit" class="btn primary" [disabled]="newClipBusy()">
                  {{ newClipBusy() ? 'Saving…' : 'Save clip' }}
                </button>
              </div>
            </form>
          </section>
        </dialog>
      }
    </div>
  `,
})
export class HistoryComponent implements OnInit {
  private readonly auth = inject(AuthService);
  private readonly store = inject(ClipStoreService);

  @ViewChild('searchInput') private searchInput?: ElementRef<HTMLInputElement>;

  readonly query = signal('');
  readonly selectedClipId = signal<string | null>(null);
  readonly mobilePreviewOpen = signal(false);
  readonly copiedClipId = signal<string | null>(null);
  readonly deleting = signal(false);
  readonly deleteErrorClipId = signal<string | null>(null);
  readonly fileError = signal<string | null>(null);
  readonly discardingInboxId = signal<string | null>(null);
  readonly inboxDiscardError = signal<string | null>(null);

  readonly shareModalOpen = signal(false);
  readonly shareChoice = signal<ShareExpiryChoice>('one-view');
  readonly shareBusy = signal(false);
  readonly shareError = signal<string | null>(null);
  readonly createdShareUrl = signal<string | null>(null);
  readonly shareCopied = signal(false);

  readonly newClipModalOpen = signal(false);
  readonly newClipText = signal('');
  readonly newClipBusy = signal(false);
  readonly newClipError = signal<string | null>(null);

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

  readonly selectedClip = computed<ClipEntry | null>(() => {
    const list = this.filteredClips();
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
        if (!clip) {
          return;
        }
        if (clip.type === 'image' && clip.files['image'] && !this.store.images().has(clip.id)) {
          void this.store.ensureImageLoaded(clip).catch(() => {
            if (this.selectedClip()?.id === clip.id) {
              this.fileError.set('Unable to decrypt image file.');
            }
          });
        }
        if (clip.type === 'text' && clip.files['text'] && !this.store.fullTexts().has(clip.id)) {
          void this.store.ensureTextLoaded(clip).catch((err: unknown) => {
            if (!this.auth.isSignedIn()) {
              return;
            }
            console.warn('Could not load clip text.', err);
            if (this.selectedClip()?.id === clip.id) {
              this.fileError.set('Unable to decrypt text file.');
            }
          });
        }
      });
    });
  }

  ngOnInit(): void {
    this.store.startSync();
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

    if ((event.key === 'ArrowDown' || event.key === 'ArrowUp') && !event.metaKey && !event.ctrlKey) {
      const list = this.filteredClips();
      if (list.length === 0) {
        return;
      }
      event.preventDefault();
      const current = this.selectedClip();
      const idx = current ? list.findIndex((item) => item.id === current.id) : -1;
      const nextIdx =
        event.key === 'ArrowDown'
          ? Math.min(list.length - 1, idx + 1)
          : Math.max(0, idx <= 0 ? 0 : idx - 1);
      this.selectedClipId.set(list[nextIdx].id);
    }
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
      void this.store.createTextClip(pasted).then((created) => {
        this.selectedClipId.set(created.id);
      });
    }
  }

  onSearchInput(event: Event): void {
    this.query.set((event.target as HTMLInputElement).value);
  }

  selectClip(clip: ClipEntry, openMobile: boolean): void {
    this.selectedClipId.set(clip.id);
    if (openMobile && window.innerWidth < 768) {
      this.mobilePreviewOpen.set(true);
    }
  }

  closeMobilePreview(): void {
    this.mobilePreviewOpen.set(false);
  }

  imageFor(clipId: string): LoadedImageFile | undefined {
    return this.store.images().get(clipId);
  }

  isLoadingText(clip: ClipEntry): boolean {
    return this.store.fileLoading().has(`${clip.id}:text`) && !clip.textContent;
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
    try {
      if (clip.type === 'image') {
        const loaded = await this.store.ensureImageLoaded(clip);
        if (!loaded || this.signedInSession() !== session || typeof ClipboardItem === 'undefined' || !navigator.clipboard.write) {
          return;
        }
        const blob = new Blob([loaded.bytes], { type: loaded.mime });
        if (this.signedInSession() !== session) {
          return;
        }
        await navigator.clipboard.write([new ClipboardItem({ [loaded.mime]: blob })]);
      } else {
        const text = await this.store.ensureTextLoaded(clip);
        if (this.signedInSession() !== session) {
          return;
        }
        await navigator.clipboard.writeText(text);
      }
      this.copiedClipId.set(clip.id);
      setTimeout(() => {
        if (this.copiedClipId() === clip.id) {
          this.copiedClipId.set(null);
        }
      }, 1500);
    } catch (err) {
      console.warn('Could not copy the clip.', err);
    }
  }

  async deleteSelected(): Promise<void> {
    const clip = this.selectedClip();
    if (!clip || this.deleting()) {
      return;
    }
    this.deleteErrorClipId.set(null);
    this.deleting.set(true);
    try {
      await this.store.deleteClip(clip);
      this.mobilePreviewOpen.set(false);
    } catch (error) {
      console.warn('Could not delete the clip.', error);
      this.deleteErrorClipId.set(clip.id);
    } finally {
      this.deleting.set(false);
    }
  }

  openShareModal(): void {
    this.shareChoice.set('one-view');
    this.shareError.set(null);
    this.createdShareUrl.set(null);
    this.shareCopied.set(false);
    this.shareModalOpen.set(true);
  }

  closeShareModal(): void {
    this.shareModalOpen.set(false);
    this.createdShareUrl.set(null);
    this.shareError.set(null);
  }

  async confirmShare(): Promise<void> {
    const clip = this.selectedClip();
    if (!clip || this.shareBusy()) {
      return;
    }
    this.shareBusy.set(true);
    this.shareError.set(null);
    try {
      const url = await this.store.createShareLink(clip, this.shareChoice());
      this.createdShareUrl.set(url);
      try {
        await navigator.clipboard.writeText(url);
        this.shareCopied.set(true);
      } catch {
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
    try {
      await navigator.clipboard.writeText(url);
      this.shareCopied.set(true);
    } catch (err) {
      console.warn('Could not copy the share link.', err);
    }
  }

  openNewClipModal(): void {
    this.newClipText.set('');
    this.newClipError.set(null);
    this.newClipModalOpen.set(true);
  }

  closeNewClipModal(): void {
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
      this.selectedClipId.set(created.id);
      this.newClipModalOpen.set(false);
      this.newClipText.set('');
    } catch (err) {
      this.newClipError.set(err instanceof Error ? err.message : 'Unable to save clip.');
    } finally {
      this.newClipBusy.set(false);
    }
  }
}
