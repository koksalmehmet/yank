// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ElementRef, EventEmitter, HostListener, Output, ViewEncapsulation, afterRenderEffect, inject, input, signal, viewChild } from '@angular/core';
import { Router, RouterLink } from '@angular/router';
import { BrandMarkComponent } from './brand-mark.component';
import { RecordingBannerComponent } from './recording-banner.component';
import { AuthService } from '../services/auth.service';
import { ClipStoreService } from '../services/clip-store.service';
import { LibraryStoreService } from '../services/library-store.service';
import { ServerConfigService } from '../services/server-config.service';

@Component({
  selector: 'yank-topbar',
  standalone: true,
  imports: [BrandMarkComponent, RecordingBannerComponent, RouterLink],
  encapsulation: ViewEncapsulation.None,
  template: `
    <header class="topbar">
      @if (mobileBackLabel()) {
        <button type="button" class="back-btn mobile-only-nav" (click)="mobileBack.emit()">
          <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <path d="M10 3.5 5.5 8l4.5 4.5" />
          </svg>
          <span>{{ mobileBackLabel() }}</span>
        </button>
      }

      <a class="brand" routerLink="/history" [class.desktop-only-nav]="mobileBackLabel()" aria-label="Yank by Istanoz">
        <yank-mark />
        <span class="identity-text">
          <span class="brand-name">Yank</span>
          <span class="brand-word">by Istanoz</span>
        </span>
      </a>

      <ng-content select="[slot-search]" />
      <span class="topbar-spacer"></span>
      <ng-content select="[slot-tabs]" />

      <button
        #accountTrigger
        type="button"
        class="avatar"
        [class.open]="menuOpen()"
        aria-label="Account"
        aria-haspopup="menu"
        [attr.aria-expanded]="menuOpen()"
        (click)="toggleMenu($event)"
        (keydown.arrowdown)="openMenu($event)"
        (keydown.arrowup)="openMenu($event)">
        <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
          <circle cx="12" cy="8" r="3.5" />
          <path d="M5 20c.8-3.6 3.6-5.5 7-5.5s6.2 1.9 7 5.5" />
        </svg>
      </button>

      @if (menuOpen()) {
        <div class="account-menu" role="menu" [attr.aria-label]="serverHost() ? 'Account on ' + serverHost() : 'Account'"
          (click)="$event.stopPropagation()" (keydown)="onMenuKeydown($event)">
          @if (serverHost()) {
            <div class="menu-server" aria-hidden="true" [title]="serverOrigin() ?? ''">{{ serverHost() }}</div>
            <div class="menu-sep" role="separator"></div>
          }
          <a #devicesItem class="menu-item" role="menuitem" tabindex="-1" routerLink="/devices" (click)="menuOpen.set(false)">Devices</a>
          <a class="menu-item" role="menuitem" tabindex="-1" routerLink="/settings" (click)="menuOpen.set(false)">Settings</a>
          <button type="button" class="menu-item" role="menuitem" tabindex="-1" (click)="signOut()">Sign out</button>
        </div>
      }
    </header>

    <yank-recording-banner />

    @if (!isHistoryRoute() && clips.deleteError(); as delErr) {
      <div class="inline-banner" role="alert">
        <span class="inline-banner-text error-text">{{ delErr.message }}</span>
        <button type="button" class="link-btn" aria-label="Dismiss delete error" (click)="clips.dismissDeleteError()">Dismiss</button>
      </div>
    }

    @if (clips.pendingDeletes().length > 0) {
      <div class="undo-bar" role="status" aria-live="polite">
        <span class="undo-text">{{ undoDeleteLabel() }}</span>
        <button type="button" class="btn primary" (click)="undoPendingDeletes()">Undo</button>
      </div>
    }

    <span class="sr-only" role="status" aria-live="polite">{{ announcement() }}</span>
  `,
})
export class TopbarComponent {
  private readonly auth = inject(AuthService);
  readonly clips = inject(ClipStoreService);
  private readonly libraries = inject(LibraryStoreService);
  private readonly serverConfig = inject(ServerConfigService);
  private readonly router = inject(Router);

  readonly serverHost = this.serverConfig.displayHost;
  readonly serverOrigin = this.serverConfig.origin;
  readonly announcement = signal('');

  readonly mobileBackLabel = input<string | null>(null);
  @Output() readonly mobileBack = new EventEmitter<void>();

  readonly menuOpen = signal(false);
  private readonly accountTrigger = viewChild.required<ElementRef<HTMLButtonElement>>('accountTrigger');
  private readonly firstItem = viewChild<ElementRef<HTMLElement>>('devicesItem');

  constructor() {
    afterRenderEffect({
      write: () => this.firstItem()?.nativeElement.focus(),
    });
  }

  toggleMenu(event: Event): void {
    event.stopPropagation();
    if (this.menuOpen()) {
      this.onEscape();
    } else {
      this.openMenu(event);
    }
  }

  openMenu(event: Event): void {
    event.preventDefault();
    this.menuOpen.set(true);
  }

  onMenuKeydown(event: KeyboardEvent): void {
    if (event.key === 'Escape') {
      event.preventDefault();
      this.onEscape();
    } else if (event.key === 'Tab') {
      this.menuOpen.set(false);
    } else if (['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) {
      event.preventDefault();
      this.moveMenuFocus(event);
    }
    event.stopPropagation();
  }

  private moveMenuFocus(event: KeyboardEvent): void {
    const menu = event.currentTarget;
    if (!(menu instanceof HTMLElement)) {
      return;
    }
    const items = Array.from(menu.querySelectorAll<HTMLElement>('[role="menuitem"]'));
    const current = items.findIndex((item) => item === document.activeElement);
    const last = items.length - 1;
    const next =
      event.key === 'Home' ? 0
      : event.key === 'End' ? last
      : event.key === 'ArrowDown' ? Math.min(current + 1, last)
      : Math.max(current - 1, 0);
    items[next]?.focus();
  }

  @HostListener('document:click')
  onDocumentClick(): void {
    if (this.menuOpen()) {
      this.menuOpen.set(false);
    }
  }

  @HostListener('document:keydown', ['$event'])
  onDocumentKeydown(event: KeyboardEvent): void {
    if (event.key === 'Escape') {
      if (this.menuOpen()) {
        event.preventDefault();
        this.onEscape();
      }
      return;
    }
    if (event.defaultPrevented || this.clips.pendingDeletes().length === 0) {
      return;
    }
    if (typeof document !== 'undefined' && document.querySelector('dialog[open]')) {
      return;
    }
    const target = event.target;
    const inEditable =
      target instanceof HTMLElement &&
      (target.tagName === 'INPUT' || target.tagName === 'TEXTAREA' || target.isContentEditable);
    if (
      !inEditable &&
      event.key.toLowerCase() === 'z' &&
      (event.metaKey || event.ctrlKey) &&
      !event.shiftKey &&
      !event.altKey
    ) {
      event.preventDefault();
      this.undoPendingDeletes();
    }
  }

  onEscape(): void {
    if (this.menuOpen()) {
      this.menuOpen.set(false);
      this.accountTrigger().nativeElement.focus();
    }
  }

  isHistoryRoute(): boolean {
    const path = this.router.url.split(/[?#]/, 1)[0];
    return path === '/history' || path === '';
  }

  undoDeleteLabel(): string {
    const pending = this.clips.pendingDeletes();
    return pending.length === 1 ? `Deleted “${pending[0].clip.title}”` : `${pending.length} clips deleted`;
  }

  undoPendingDeletes(): void {
    const restored = this.clips.undoPendingDeletes();
    if (restored.length === 0) {
      return;
    }
    this.announcement.set(restored.length > 1 ? `${restored.length} clips restored` : 'Clip restored');
  }

  async signOut(): Promise<void> {
    this.menuOpen.set(false);
    const pendingWrites = this.clips.detachDeletesForSignOut();
    this.clips.stopSync();
    this.libraries.clear();
    this.auth.clearReturnUrl();
    this.auth.setSessionNotice(null);
    await this.auth.signOut(true, true, true, true, undefined, pendingWrites);
    await this.router.navigateByUrl('/signin');
  }
}
