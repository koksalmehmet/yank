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
import { TopbarComponent } from '../components/topbar.component';
import { LibrarySnippetItem, LoadedLibrary } from '../models/sync.models';
import { AuthService } from '../services/auth.service';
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
              <span class="kbd">/</span>
            </div>
          </div>

          <div class="clip-scroll" role="listbox" aria-label="Library snippets">
            @if (store.loading() && store.libraries().length === 0) {
              <div class="empty-state">
                <p>Loading…</p>
              </div>
            } @else if (store.error(); as err) {
              <div class="empty-state">
                <p class="error-text" role="alert">{{ err }}</p>
              </div>
            } @else if (filteredLibraries().length === 0) {
              <div class="empty-state">
                <p>{{ query().trim() ? 'No matching snippets' : 'No shared snippet libraries' }}</p>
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
                      [class.selected]="selectedKey() === snippetKey(snippet)"
                      [attr.aria-selected]="selectedKey() === snippetKey(snippet)"
                      (click)="selectSnippet(snippet, true)">
                      <span class="clip-glyph" aria-hidden="true">
                        <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">
                          <path d="M3 4.5h10M3 8h8M3 11.5h6" />
                        </svg>
                      </span>
                      <span class="clip-body">
                        <span class="clip-title">{{ snippet.name }}</span>
                        <span class="clip-sub">{{ snippet.keyword ?? library.name }}</span>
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
                <h2>{{ snippet.name }}</h2>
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

            <div class="preview-content">
              <p class="share-text">{{ snippet.text }}</p>
            </div>

            <div class="mobile-actions">
              <button type="button" class="btn primary" (click)="copySnippet(snippet)">
                {{ copiedKey() === snippetKey(snippet) ? 'Copied' : 'Copy' }}
              </button>
            </div>
          } @else {
            <div class="empty-state">
              <p>{{ store.libraries().length === 0 ? 'No shared snippet libraries' : 'Select a snippet' }}</p>
            </div>
          }
        </main>
      </div>
    </div>
  `,
})
export class LibrariesComponent implements OnInit {
  private readonly auth = inject(AuthService);
  readonly store = inject(LibraryStoreService);

  @ViewChild('searchInput') private searchInput?: ElementRef<HTMLInputElement>;

  readonly query = signal('');
  readonly selectedKey = signal<string | null>(null);
  readonly mobilePreviewOpen = signal(false);
  readonly copiedKey = signal<string | null>(null);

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
  }

  ngOnInit(): void {
    void this.store.refresh();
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
    this.selectedKey.set(this.snippetKey(snippet));
    if (openMobile) {
      this.mobilePreviewOpen.set(true);
    }
  }

  closeMobilePreview(): void {
    this.mobilePreviewOpen.set(false);
  }

  async copySnippet(snippet: LibrarySnippetItem): Promise<void> {
    const key = this.snippetKey(snippet);
    try {
      await navigator.clipboard.writeText(snippet.text);
      this.copiedKey.set(key);
      setTimeout(() => {
        if (this.copiedKey() === key) {
          this.copiedKey.set(null);
        }
      }, 1500);
    } catch (err) {
      console.warn('Could not copy snippet.', err);
    }
  }

  @HostListener('document:keydown', ['$event'])
  onKeyDown(event: KeyboardEvent): void {
    const target = event.target as HTMLElement | null;
    const isInput = target?.tagName === 'INPUT' || target?.tagName === 'TEXTAREA';

    if (event.key === '/' && !isInput && !event.metaKey && !event.ctrlKey) {
      event.preventDefault();
      this.searchInput?.nativeElement.focus();
      return;
    }
    if (isInput) {
      return;
    }
    const list = this.flatSnippets();
    if (list.length === 0) {
      return;
    }
    const currentIdx = list.findIndex((item) => this.snippetKey(item) === this.selectedKey());
    if (event.key === 'ArrowDown') {
      event.preventDefault();
      const next = list[Math.min(list.length - 1, currentIdx + 1)];
      this.selectSnippet(next);
    } else if (event.key === 'ArrowUp') {
      event.preventDefault();
      const prev = list[Math.max(0, currentIdx - 1)];
      this.selectSnippet(prev);
    } else if (event.key === 'Enter' && this.selectedSnippet()) {
      event.preventDefault();
      void this.copySnippet(this.selectedSnippet()!);
    }
  }
}
