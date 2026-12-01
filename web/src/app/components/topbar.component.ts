// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, EventEmitter, HostListener, Output, ViewEncapsulation, inject, input, signal } from '@angular/core';
import { Router, RouterLink, RouterLinkActive } from '@angular/router';
import { AuthService } from '../services/auth.service';
import { ClipStoreService } from '../services/clip-store.service';
import { LibraryStoreService } from '../services/library-store.service';
import { ServerConfigService } from '../services/server-config.service';

@Component({
  selector: 'yank-topbar',
  standalone: true,
  imports: [RouterLink, RouterLinkActive],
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
      } @else if (showHistoryBack()) {
        <a class="back-btn mobile-only-nav" routerLink="/history">
          <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <path d="M10 3.5 5.5 8l4.5 4.5" />
          </svg>
          <span>History</span>
        </a>
      }

      <div class="topbar-left" [class.desktop-only-nav]="mobileBackLabel() || showHistoryBack()">
        <a class="brand" routerLink="/history">
          <svg width="20" height="20" viewBox="0 0 20 20" fill="none" stroke="var(--secondary)" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <path d="M14.75 7H16a2.75 2.75 0 0 1 2.75 2.75V16A2.75 2.75 0 0 1 16 18.75H9.75A2.75 2.75 0 0 1 7 16v-1.25" />
            <rect x="1.25" y="1.25" width="12" height="12" rx="3" />
            <path d="M10 10 4.75 4.75m0 0h4m-4 0v4" stroke="var(--brand-arrow)" stroke-width="2" />
          </svg>
          <span class="wordmark">Yank<span class="dot">.</span></span>
        </a>
        @if (showHistoryBack()) {
          <a class="nav-back" routerLink="/history">
            <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <path d="M10 3.5 5.5 8l4.5 4.5" />
            </svg>
            <span>History</span>
          </a>
        } @else {
          <nav class="topbar-nav" aria-label="Primary">
            <a class="nav-link" routerLink="/history" routerLinkActive="active">History</a>
            <a class="nav-link" routerLink="/libraries" routerLinkActive="active">Libraries</a>
          </nav>
        }
      </div>

      <button
        type="button"
        class="account-trigger"
        [class.open]="menuOpen()"
        aria-haspopup="menu"
        [attr.aria-expanded]="menuOpen()"
        (click)="toggleMenu($event)">
        <span>Account</span>
        <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
          <path d="m4.5 6.5 3.5 3.5 3.5-3.5" />
        </svg>
      </button>

      @if (menuOpen()) {
        <div class="account-menu" role="menu" aria-label="Account" (click)="$event.stopPropagation()">
          @if (serverHost()) {
            <div class="menu-server" [title]="serverOrigin() ?? ''">{{ serverHost() }}</div>
            <div class="menu-sep" role="separator"></div>
          }
          <a class="menu-item" role="menuitem" routerLink="/libraries" (click)="menuOpen.set(false)">Libraries</a>
          <a class="menu-item" role="menuitem" routerLink="/devices" (click)="menuOpen.set(false)">Devices</a>
          <div class="menu-sep" role="separator"></div>
          <button type="button" class="menu-item danger" role="menuitem" (click)="signOut()">Sign out</button>
        </div>
      }
    </header>
  `,
})
export class TopbarComponent {
  private readonly auth = inject(AuthService);
  private readonly clips = inject(ClipStoreService);
  private readonly libraries = inject(LibraryStoreService);
  private readonly serverConfig = inject(ServerConfigService);
  private readonly router = inject(Router);

  readonly serverHost = this.serverConfig.displayHost;
  readonly serverOrigin = this.serverConfig.origin;

  readonly showHistoryBack = input(false);
  readonly mobileBackLabel = input<string | null>(null);
  @Output() readonly mobileBack = new EventEmitter<void>();

  readonly menuOpen = signal(false);

  toggleMenu(event: Event): void {
    event.stopPropagation();
    this.menuOpen.update((open) => !open);
  }

  @HostListener('document:click')
  onDocumentClick(): void {
    if (this.menuOpen()) {
      this.menuOpen.set(false);
    }
  }

  @HostListener('document:keydown.escape')
  onEscape(): void {
    if (this.menuOpen()) {
      this.menuOpen.set(false);
    }
  }

  async signOut(): Promise<void> {
    this.menuOpen.set(false);
    this.clips.stopSync();
    this.libraries.clear();
    await this.auth.signOut(true, true);
    await this.router.navigateByUrl('/signin');
  }
}
