// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ViewEncapsulation } from '@angular/core';
import { RouterLink, RouterLinkActive } from '@angular/router';

@Component({
  selector: 'yank-tabs',
  standalone: true,
  imports: [RouterLink, RouterLinkActive],
  encapsulation: ViewEncapsulation.None,
  template: `
    <nav class="tabs" aria-label="Clips">
      <a class="tab" routerLink="/history" routerLinkActive="on" ariaCurrentWhenActive="page">Recent</a>
      <a class="tab" routerLink="/saved" routerLinkActive="on" ariaCurrentWhenActive="page">Saved</a>
    </nav>
  `,
})
export class TabsComponent {}
