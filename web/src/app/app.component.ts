// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ViewEncapsulation, effect, inject, untracked } from '@angular/core';
import { Router, RouterOutlet } from '@angular/router';
import { AuthService } from './services/auth.service';
import { ClipStoreService } from './services/clip-store.service';
import { LibraryStoreService } from './services/library-store.service';
import { SavedRecordsService } from './services/saved-records.service';

function isEmbeddedInFrame(): boolean {
  try {
    return window.top !== window.self;
  } catch {
    return true;
  }
}

@Component({
  selector: 'yank-root',
  standalone: true,
  imports: [RouterOutlet],
  encapsulation: ViewEncapsulation.None,
  template: `
    @if (embeddedInFrame) {
      <div class="auth-shell">
        <main class="auth-panel" aria-label="Open in a browser tab">
          <h1 class="trust-heading">Open Yank in its own browser tab</h1>
          <p class="helper-text">Yank does not run inside an embedded frame.</p>
        </main>
      </div>
    } @else {
      <router-outlet />
    }
  `,
})
export class AppComponent {
  private readonly auth = inject(AuthService);
  private readonly clips = inject(ClipStoreService);
  private readonly libraries = inject(LibraryStoreService);
  private readonly saved = inject(SavedRecordsService);
  private readonly router = inject(Router);
  private wasSignedIn = false;

  readonly embeddedInFrame = isEmbeddedInFrame();

  constructor() {
    effect(() => {
      const signedIn = this.auth.isSignedIn();
      if (signedIn) {
        untracked(() => {
          this.clips.startSync();
          this.saved.resumeUploads().catch((err: unknown) => {
            console.warn('Could not finish the uploads left from last time.', err);
          });
        });
      } else if (this.wasSignedIn) {
        untracked(() => {
          this.clips.stopSync();
          this.libraries.clear();
          const url = this.router.url;
          if (!url.startsWith('/signin') && !url.startsWith('/s')) {
            if (this.auth.sessionNotice()) {
              this.auth.rememberReturnUrl(url);
            }
            void this.router.navigateByUrl('/signin');
          }
        });
      }
      this.wasSignedIn = signedIn;
    });
  }
}
