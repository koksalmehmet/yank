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
import { IconComponent } from '../components/icon.component';
import { TabsComponent } from '../components/tabs.component';
import { TopbarComponent } from '../components/topbar.component';
import { SavedKind } from '../models/sync.models';
import { AuthService } from '../services/auth.service';
import { ClipStoreService } from '../services/clip-store.service';
import { ClipboardService } from '../services/clipboard.service';
import { LibraryStoreService } from '../services/library-store.service';

const millisecondsPerSecond = 1000;
const UNGROUPED_NAME = 'Saved';

interface SavedRow {
  readonly key: string;
  readonly kind: SavedKind;
  readonly name: string;
  readonly keyword: string | null;
  readonly text: string;
  readonly sectionName: string;
}

interface SavedSection {
  readonly key: string;
  readonly name: string;
  readonly unverified: boolean;
  readonly closure: string | null;
  readonly rows: readonly SavedRow[];
}

@Component({
  selector: 'yank-saved',
  standalone: true,
  imports: [IconComponent, TabsComponent, TopbarComponent],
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
          <div
            #snippetList
            class="clip-scroll"
            role="listbox"
            aria-label="Saved items"
            (keydown)="onListKeydown($event)">
            @if (store.error(); as err) {
              <div class="list-state list-state-column" role="alert">
                <p class="error-text">{{ err }}</p>
                <button type="button" class="btn compact" (click)="store.refresh()">Retry</button>
              </div>
            }
            @if (clips.syncError(); as err) {
              <div class="list-state list-state-column" role="alert">
                <p class="error-text">{{ err }}</p>
              </div>
            }
            @if (sections().length === 0) {
              @if (!store.error() && !clips.syncError()) {
                @if (!clips.initialSyncDone() || store.loading()) {
                  <div class="list-state" role="status">
                    <span class="spinner" aria-hidden="true"></span>
                    <span>Loading saved items…</span>
                  </div>
                } @else {
                  <div class="empty-row">
                    @if (query().trim()) {
                      <p class="empty-list-title">Nothing saved matching “{{ query().trim() }}”</p>
                    } @else {
                      <p class="empty-list-title">Nothing saved yet</p>
                      <p class="empty-note">Items saved on your devices and shared with you appear here.</p>
                    }
                  </div>
                }
              }
            }
            @for (section of sections(); track section.key) {
              <p class="section-label">{{ section.name }}</p>
              @if (section.unverified) {
                <p class="library-closure" role="status">Library updates couldn’t be verified.</p>
              }
              @if (section.closure) {
                <p class="library-closure">{{ section.closure }}</p>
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
                        <yank-icon [name]="row.kind === 'link' ? 'link' : 'text'" />
                      </span>
                      <span class="clip-title">{{ row.name }}</span>
                      @if (row.keyword) {
                        <span class="clip-meta mono">{{ row.keyword }}</span>
                      }
                    </button>
                  </div>
                }
              }
            }
          </div>
        </aside>

        <main class="preview-pane" aria-label="Saved preview">
          @if (selectedRow(); as row) {
            <div class="preview-head">
              <p class="preview-source">
                {{ row.sectionName }}@if (row.keyword) { · {{ row.keyword }} }
              </p>
              <h2 #previewHeading tabindex="-1">{{ row.name }}</h2>
              <div class="actions">
                <button type="button" class="btn primary" (click)="copyRow(row)">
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
              <button type="button" class="btn primary" (click)="copyRow(row)">
                {{ copiedKey() === row.key ? 'Copied' : 'Copy' }}
              </button>
            </div>
          }
        </main>
      </div>

      <span class="sr-only" role="status" aria-live="polite">{{ announcement() }}</span>
    </div>
  `,
})
export class SavedComponent implements OnInit {
  private readonly auth = inject(AuthService);
  private readonly clipboard = inject(ClipboardService);
  readonly clips = inject(ClipStoreService);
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

  private readonly ownRows = computed<readonly SavedRow[]>(() =>
    this.clips.savedItems().map((item) => ({
      key: `own:${item.id}`,
      kind: item.kind,
      name: item.name,
      keyword: item.keyword,
      text: item.content,
      sectionName: item.group ?? UNGROUPED_NAME,
    }))
  );

  readonly sections = computed<readonly SavedSection[]>(() => {
    const q = this.query().trim().toLowerCase();
    const matches = (row: SavedRow): boolean =>
      !q ||
      row.name.toLowerCase().includes(q) ||
      (row.keyword?.toLowerCase().includes(q) ?? false) ||
      row.text.toLowerCase().includes(q);
    const result: SavedSection[] = [];
    const byGroup = new Map<string, SavedRow[]>();
    for (const row of this.ownRows()) {
      if (!matches(row)) {
        continue;
      }
      const rows = byGroup.get(row.sectionName);
      if (rows) {
        rows.push(row);
      } else {
        byGroup.set(row.sectionName, [row]);
      }
    }
    for (const [name, rows] of byGroup) {
      result.push({ key: `own:${name}`, name, unverified: false, closure: null, rows });
    }
    for (const lib of this.store.libraries()) {
      const libMatch = lib.name.toLowerCase().includes(q);
      const rows = lib.snippets
        .map<SavedRow>((sn) => ({
          key: `${sn.libraryId}:${sn.id}`,
          kind: 'text',
          name: sn.name,
          keyword: sn.keyword,
          text: sn.text,
          sectionName: lib.name,
        }))
        .filter((row) => libMatch || matches(row));
      if (rows.length > 0 || (libMatch && lib.updatesUnverified) || !q) {
        result.push({
          key: `lib:${lib.id}`,
          name: lib.name,
          unverified: lib.updatesUnverified,
          closure: lib.closed ? this.libraryClosureNotice(lib.closesAt) : null,
          rows,
        });
      }
    }
    return result;
  });

  readonly flatRows = computed<readonly SavedRow[]>(() => this.sections().flatMap((section) => section.rows));

  readonly selectedRow = computed<SavedRow | null>(() => {
    const list = this.flatRows();
    if (list.length === 0) {
      return null;
    }
    const key = this.selectedKey();
    return list.find((item) => item.key === key) ?? list[0];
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
      const list = this.flatRows();
      const current = untracked(() => this.selectedKey());
      if (list.length === 0) {
        this.selectedKey.set(null);
        this.mobilePreviewOpen.set(false);
      } else if (!current || !list.some((item) => item.key === current)) {
        this.selectedKey.set(list[0].key);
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

  selectRow(row: SavedRow, openMobile = false): void {
    const key = row.key;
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
      if (row) {
        event.preventDefault();
        void this.copyRow(row);
      }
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
