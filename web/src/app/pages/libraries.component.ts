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
  viewChild,
} from '@angular/core';
import { TopbarComponent } from '../components/topbar.component';
import { LibrarySnippetItem, LoadedLibrary } from '../models/sync.models';
import { AuthService } from '../services/auth.service';
import { ClipboardService } from '../services/clipboard.service';
import { LibraryStoreService } from '../services/library-store.service';

const millisecondsPerSecond = 1000;

@Component({
  selector: 'yank-libraries',
  standalone: true,
  imports: [TopbarComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="app-screen">
      <yank-topbar
        [mobileBackLabel]="mobilePreviewOpen() ? 'Libraries' : null"
        (mobileBack)="closeMobilePreview()" />

      <h1 class="sr-only">Libraries</h1>
      <div class="split" [class.mobile-preview-open]="mobilePreviewOpen()">
        <aside class="list-pane" aria-label="Shared snippet libraries">
          <div class="search-wrap">
            <div class="search-box">
              <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="var(--secondary)" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <circle cx="7" cy="7" r="4" />
                <path d="m10 10 3.5 3.5" />
              </svg>
              <input
                #searchInput
                id="search-snippets-input"
                type="search"
                placeholder="Search snippets"
                aria-label="Search snippets"
                [value]="query()"
                (input)="onSearchInput($event)" />
              @if (!query()) {
                <span class="kbd">/</span>
              }
            </div>
          </div>

          <div
            #snippetList
            class="clip-scroll"
            role="listbox"
            aria-label="Library snippets"
            (keydown)="onListKeydown($event)">
            @if (store.loading() && store.libraries().length === 0) {
              <div class="list-state" role="status">
                <span class="spinner" aria-hidden="true"></span>
                <span>Loading libraries…</span>
              </div>
            } @else if (store.error(); as err) {
              <div class="list-state list-state-column" role="alert">
                <p class="error-text">{{ err }}</p>
                <button type="button" class="btn compact" (click)="store.refresh()">Retry</button>
              </div>
            } @else if (filteredLibraries().length === 0) {
              <div class="empty-row">
                @if (query().trim()) {
                  <p class="empty-list-title">No snippets matching “{{ query().trim() }}”</p>
                } @else {
                  <p class="empty-list-title">No shared snippet libraries</p>
                  <p class="empty-note">Libraries shared with your account appear here.</p>
                }
              </div>
            } @else {
              @for (library of filteredLibraries(); track library.id; let idx = $index) {
                @if (idx > 0) {
                  <div class="group-sep" role="separator"></div>
                }
                <p class="section-label">{{ library.name }}</p>
                @if (library.updatesUnverified) {
                  <p class="library-closure" role="status">Library updates couldn’t be verified.</p>
                }
                @if (library.closed) {
                  <p class="library-closure">
                    {{ libraryClosureNotice(library.closesAt) }}
                  </p>
                }
                @if (library.snippets.length === 0 && !library.updatesUnverified) {
                  <div class="empty-row">No snippets</div>
                } @else {
                  @for (snippet of library.snippets; track snippet.id) {
                    <button
                      type="button"
                      class="clip-row"
                      role="option"
                      [attr.data-snippet-key]="snippetKey(snippet)"
                      [attr.tabindex]="selectedSnippet() && snippetKey(selectedSnippet()!) === snippetKey(snippet) ? 0 : -1"
                      [class.selected]="selectedKey() === snippetKey(snippet)"
                      [attr.aria-selected]="selectedKey() === snippetKey(snippet)"
                      (click)="selectSnippet(snippet, true)">
                      <span class="clip-body">
                        <span class="clip-title">{{ snippet.name }}</span>
                        @if (snippet.keyword) {
                          <span class="clip-sub">{{ snippet.keyword }}</span>
                        }
                      </span>
                      @if (snippet.keyword) {
                        <span class="clip-meta">{{ snippet.keyword }}</span>
                      }
                      <svg class="clip-chevron" width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                        <path d="m6 4 4 4-4 4" />
                      </svg>
                    </button>
                  }
                }
              }
            }
          </div>
        </aside>

        <main class="preview-pane" aria-label="Snippet preview">
          @if (selectedSnippet(); as snippet) {
            <div class="preview-head">
              <div class="preview-title-block">
                <h2 #previewHeading tabindex="-1">{{ snippet.name }}</h2>
                <p class="preview-source">
                  {{ snippet.libraryName }}@if (snippet.keyword) { · {{ snippet.keyword }} }
                </p>
              </div>
              <div class="actions">
                <button type="button" class="btn primary" (click)="copySnippet(snippet)">
                  {{ copiedKey() === snippetKey(snippet) ? 'Copied' : 'Copy' }}
                </button>
              </div>
            </div>

            @if (copyError(); as err) {
              <p class="error-text" role="alert">{{ err }}</p>
            }

            <div class="preview-content">
              <p class="preview-text">{{ snippet.text }}</p>
            </div>

            <div class="mobile-actions">
              <button type="button" class="btn primary" (click)="copySnippet(snippet)">
                {{ copiedKey() === snippetKey(snippet) ? 'Copied' : 'Copy' }}
              </button>
            </div>
          }
        </main>
      </div>

      <span class="sr-only" role="status" aria-live="polite">{{ announcement() }}</span>
    </div>
  `,
})
export class LibrariesComponent implements OnInit {
  private readonly auth = inject(AuthService);
  private readonly clipboard = inject(ClipboardService);
  readonly store = inject(LibraryStoreService);

  @ViewChild('searchInput') private searchInput?: ElementRef<HTMLInputElement>;
  private readonly snippetList = viewChild<ElementRef<HTMLDivElement>>('snippetList');
  private readonly previewHeading = viewChild<ElementRef<HTMLHeadingElement>>('previewHeading');

  readonly query = signal('');
  readonly selectedKey = signal<string | null>(null);
  readonly mobilePreviewOpen = signal(false);
  readonly copiedKey = signal<string | null>(null);
  readonly copyError = signal<string | null>(null);
  readonly announcement = signal('');

  private pushedMobileHistory = false;
  private mobileOriginKey: string | null = null;

  readonly filteredLibraries = computed<readonly LoadedLibrary[]>(() => {
    const q = this.query().trim().toLowerCase();
    const all = this.store.libraries();
    if (!q) {
      return all;
    }
    const result: LoadedLibrary[] = [];
    for (const lib of all) {
      const libMatch = lib.name.toLowerCase().includes(q);
      const matching = libMatch
        ? lib.snippets
        : lib.snippets.filter(
            (sn) =>
              sn.name.toLowerCase().includes(q) ||
              (sn.keyword?.toLowerCase().includes(q) ?? false) ||
              sn.text.toLowerCase().includes(q)
          );
      if (matching.length > 0 || (libMatch && lib.updatesUnverified)) {
        result.push({ ...lib, snippets: matching });
      }
    }
    return result;
  });

  readonly flatSnippets = computed<readonly LibrarySnippetItem[]>(() => {
    const items: LibrarySnippetItem[] = [];
    for (const lib of this.filteredLibraries()) {
      items.push(...lib.snippets);
    }
    return items;
  });

  readonly selectedSnippet = computed<LibrarySnippetItem | null>(() => {
    const list = this.flatSnippets();
    if (list.length === 0) {
      return null;
    }
    const key = this.selectedKey();
    return list.find((item) => this.snippetKey(item) === key) ?? list[0];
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
        if (!session) {
          this.store.clear();
        }
      });
    });

    effect(() => {
      const list = this.flatSnippets();
      const current = untracked(() => this.selectedKey());
      if (list.length === 0) {
        this.selectedKey.set(null);
        this.mobilePreviewOpen.set(false);
      } else if (!current || !list.some((item) => this.snippetKey(item) === current)) {
        this.selectedKey.set(this.snippetKey(list[0]));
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
  }

  @HostListener('window:popstate')
  onPopState(): void {
    if (this.mobilePreviewOpen()) {
      this.pushedMobileHistory = false;
      this.mobilePreviewOpen.set(false);
      this.restoreOriginRowFocus();
    }
  }

  snippetKey(snippet: LibrarySnippetItem): string {
    return `${snippet.libraryId}:${snippet.id}`;
  }

  libraryClosureNotice(closesAt: number | null): string {
    if (typeof closesAt !== 'number' || !Number.isFinite(closesAt) || closesAt <= 0) {
      return 'This library is closed.';
    }
    const date = new Date(closesAt * millisecondsPerSecond);
    if (Number.isNaN(date.getTime())) {
      return 'This library is closed.';
    }
    const dateLabel = date.toLocaleDateString(undefined, { dateStyle: 'medium' });
    return `This library is closed. Save anything you need before ${dateLabel}.`;
  }

  onSearchInput(event: Event): void {
    this.query.set((event.target as HTMLInputElement).value);
  }

  selectSnippet(snippet: LibrarySnippetItem, openMobile = false): void {
    const key = this.snippetKey(snippet);
    this.selectedKey.set(key);
    if (openMobile && window.innerWidth < 768) {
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

  async copySnippet(snippet: LibrarySnippetItem): Promise<void> {
    const key = this.snippetKey(snippet);
    this.copyError.set(null);
    const result = await this.clipboard.copyText(snippet.text);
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
    const list = this.flatSnippets();
    if (list.length === 0) {
      return;
    }
    const currentIdx = list.findIndex((item) => this.snippetKey(item) === this.selectedKey());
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
    const nextKey = this.snippetKey(next);
    this.selectedKey.set(nextKey);
    this.focusSnippetRow(nextKey);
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
      const snippet = this.selectedSnippet();
      if (snippet) {
        event.preventDefault();
        void this.copySnippet(snippet);
      }
    }
  }

  private focusSnippetRow(key: string): void {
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
      this.focusSnippetRow(key);
    }, 0);
  }
}
