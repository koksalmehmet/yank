// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ElementRef, HostListener, ViewEncapsulation, computed, inject, input, output, signal, viewChild } from '@angular/core';
import { GROUP_NAME_MAX_CHARS, SavedRecordEntry } from '../models/saved.models';
import { ClipStoreService } from '../services/clip-store.service';
import { SavedFormError, SavedRecordsService } from '../services/saved-records.service';
import { writeFailureMessage } from '../services/sync-http';
import { IconComponent } from './icon.component';
import { ModalDialogDirective } from './modal-dialog.directive';

type Dialog = 'rename' | 'group' | 'delete';

/** The More menu of a Saved item: rename, move to a group, delete. */
@Component({
  selector: 'yank-saved-more',
  standalone: true,
  imports: [IconComponent, ModalDialogDirective],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="menu-wrap">
      <button
        #moreButton
        type="button"
        class="btn"
        aria-label="More"
        aria-haspopup="menu"
        [attr.aria-expanded]="menuOpen()"
        (click)="toggleMenu($event)">
        <yank-icon name="more" />
      </button>
      @if (menuOpen()) {
        <div class="menu-pop" role="menu" aria-label="More" (click)="$event.stopPropagation()">
          <button type="button" class="menu-item" role="menuitem" (click)="openDialog('rename')">Rename</button>
          <button type="button" class="menu-item" role="menuitem" (click)="openDialog('group')">Move to group</button>
          <div class="menu-sep" role="separator"></div>
          <button type="button" class="menu-item" role="menuitem" (click)="openDialog('delete')">Delete</button>
        </div>
      }
    </div>

    @if (dialog() === 'rename') {
      <dialog class="scrim" yankDialog="saved-rename-title" (click)="!busy() && closeDialog()" (cancel)="onCancel($event)">
        <section class="sheet" (click)="$event.stopPropagation()">
          <h2 id="saved-rename-title">Rename</h2>
          <form (submit)="submitRename($event)">
            <div class="field-group">
              <label class="field-label" for="saved-rename-input">Name</label>
              <input
                id="saved-rename-input"
                class="text-input"
                type="text"
                autofocus
                maxlength="255"
                [disabled]="busy()"
                [value]="draft()"
                (input)="onDraft($event)" />
            </div>
            @if (error(); as message) {
              <p class="error-text sheet-error" role="alert">{{ message }}</p>
            }
            <div class="sheet-actions">
              <button type="button" class="btn" [disabled]="busy()" (click)="closeDialog()">Cancel</button>
              <button type="submit" class="btn primary" [disabled]="busy()">{{ busy() ? 'Saving…' : 'Rename' }}</button>
            </div>
          </form>
        </section>
      </dialog>
    }

    @if (dialog() === 'group') {
      <dialog class="scrim" yankDialog="saved-group-title" (click)="!busy() && closeDialog()" (cancel)="onCancel($event)">
        <section class="sheet" (click)="$event.stopPropagation()">
          <h2 id="saved-group-title">Move to group</h2>
          <form (submit)="submitGroup($event)">
            <div class="field-group">
              <label class="field-label" for="saved-group-input">Group</label>
              <input
                id="saved-group-input"
                class="text-input"
                type="text"
                list="saved-group-options"
                autofocus
                autocomplete="off"
                [attr.maxlength]="groupMax"
                [disabled]="busy()"
                [value]="draft()"
                (input)="onDraft($event)" />
              <datalist id="saved-group-options">
                @for (name of groups(); track name) {
                  <option [value]="name"></option>
                }
              </datalist>
            </div>
            @if (error(); as message) {
              <p class="error-text sheet-error" role="alert">{{ message }}</p>
            }
            <div class="sheet-actions">
              <button type="button" class="btn" [disabled]="busy()" (click)="closeDialog()">Cancel</button>
              <button type="submit" class="btn primary" [disabled]="busy()">{{ busy() ? 'Saving…' : 'Move' }}</button>
            </div>
          </form>
        </section>
      </dialog>
    }

    @if (dialog() === 'delete') {
      <dialog class="scrim" yankDialog="saved-delete-title" (click)="!busy() && closeDialog()" (cancel)="onCancel($event)">
        <section class="sheet" (click)="$event.stopPropagation()">
          <h2 id="saved-delete-title">Delete “{{ entry().name }}”?</h2>
          @if (error(); as message) {
            <p class="error-text sheet-error" role="alert">{{ message }}</p>
          }
          <div class="sheet-actions">
            <button type="button" class="btn" autofocus [disabled]="busy()" (click)="closeDialog()">Cancel</button>
            <button type="button" class="btn primary" [disabled]="busy()" (click)="confirmDelete()">
              {{ busy() ? 'Deleting…' : 'Delete' }}
            </button>
          </div>
        </section>
      </dialog>
    }
  `,
})
export class SavedMoreComponent {
  private readonly saved = inject(SavedRecordsService);
  private readonly clips = inject(ClipStoreService);

  readonly entry = input.required<SavedRecordEntry>();
  readonly removed = output<void>();

  private readonly moreButton = viewChild.required<ElementRef<HTMLButtonElement>>('moreButton');

  readonly groupMax = GROUP_NAME_MAX_CHARS;
  readonly menuOpen = signal(false);
  readonly dialog = signal<Dialog | null>(null);
  readonly draft = signal('');
  readonly busy = signal(false);
  readonly error = signal<string | null>(null);

  /** Every group in use, whatever kind of item holds it. */
  readonly groups = computed<readonly string[]>(() => {
    const names = new Set<string>();
    for (const item of this.clips.savedItems()) {
      if (item.group) {
        names.add(item.group);
      }
    }
    for (const item of this.saved.library()) {
      if (item.group) {
        names.add(item.group);
      }
    }
    return [...names].sort((a, b) => a.localeCompare(b));
  });

  @HostListener('document:click')
  closeMenuOnOutsideClick(): void {
    this.menuOpen.set(false);
  }

  @HostListener('document:keydown.escape')
  closeMenuOnEscape(): void {
    this.menuOpen.set(false);
  }

  toggleMenu(event: Event): void {
    event.stopPropagation();
    this.menuOpen.update((open) => !open);
  }

  openDialog(dialog: Dialog): void {
    // The clicked menu item goes away with the menu. Moving focus to the button first lets the dialog hand focus back to it.
    this.moreButton().nativeElement.focus();
    this.menuOpen.set(false);
    this.error.set(null);
    this.draft.set(dialog === 'rename' ? this.entry().name : dialog === 'group' ? (this.entry().group ?? '') : '');
    this.dialog.set(dialog);
  }

  closeDialog(): void {
    this.dialog.set(null);
  }

  onCancel(event: Event): void {
    event.preventDefault();
    if (!this.busy()) {
      this.closeDialog();
    }
  }

  onDraft(event: Event): void {
    this.draft.set((event.target as HTMLInputElement).value);
  }

  async submitRename(event: Event): Promise<void> {
    event.preventDefault();
    await this.run(() => this.saved.rename(this.entry(), this.draft()));
  }

  async submitGroup(event: Event): Promise<void> {
    event.preventDefault();
    const group = this.draft().trim();
    await this.run(() => this.saved.setGroup(this.entry(), group.length > 0 ? group : null));
  }

  async confirmDelete(): Promise<void> {
    if (await this.run(() => this.saved.remove(this.entry()))) {
      this.removed.emit();
    }
  }

  private async run(action: () => Promise<unknown>): Promise<boolean> {
    if (this.busy()) {
      return false;
    }
    this.busy.set(true);
    this.error.set(null);
    try {
      await action();
      this.closeDialog();
      return true;
    } catch (err) {
      if (err instanceof SavedFormError) {
        this.error.set(err.message);
      } else {
        console.warn('Could not change the saved item.', err);
        this.error.set(writeFailureMessage(err, 'Could not do that. Try again.'));
      }
      return false;
    } finally {
      this.busy.set(false);
    }
  }
}
