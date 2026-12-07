// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { ChangeDetectionStrategy, Component } from '@angular/core';

@Component({
  selector: 'yank-mark',
  standalone: true,
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    <svg width="20" height="20" viewBox="0 0 20 20" fill="none" stroke="var(--text-2)" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <path d="M14.75 7H16a2.75 2.75 0 0 1 2.75 2.75V16A2.75 2.75 0 0 1 16 18.75H9.75A2.75 2.75 0 0 1 7 16v-1.25" />
      <rect x="1.25" y="1.25" width="12" height="12" rx="3" />
      <path d="M10 10 4.75 4.75m0 0h4m-4 0v4" stroke="var(--focus)" stroke-width="2" />
    </svg>
  `,
})
export class BrandMarkComponent {}
