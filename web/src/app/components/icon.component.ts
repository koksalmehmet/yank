// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { ChangeDetectionStrategy, Component, ViewEncapsulation, input } from '@angular/core';

export type IconName =
  | 'link'
  | 'text'
  | 'image'
  | 'code'
  | 'copy'
  | 'more'
  | 'search'
  | 'check'
  | 'laptop'
  | 'phone'
  | 'desktop'
  | 'browser'
  | 'file'
  | 'people'
  | 'mic'
  | 'play'
  | 'pause'
  | 'stop'
  | 'alert';

const DEFAULT_ICON_SIZE = 16;

@Component({
  selector: 'yank-icon',
  standalone: true,
  encapsulation: ViewEncapsulation.None,
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    <svg
      [attr.width]="size()"
      [attr.height]="size()"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="1.7"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true">
      @switch (name()) {
        @case ('link') {
          <path d="M10 14a4 4 0 0 0 5.7 0l3-3a4 4 0 0 0-5.7-5.7l-1 1" />
          <path d="M14 10a4 4 0 0 0-5.7 0l-3 3a4 4 0 0 0 5.7 5.7l1-1" />
        }
        @case ('text') {
          <path d="M5 7h14M5 12h14M5 17h9" />
        }
        @case ('image') {
          <rect x="4" y="5" width="16" height="14" rx="2.5" />
          <circle cx="9" cy="10" r="1.6" />
          <path d="m20 16-4.5-4.5L7 19" />
        }
        @case ('code') {
          <path d="m8 8-4 4 4 4M16 8l4 4-4 4" />
        }
        @case ('copy') {
          <rect x="8" y="8" width="12" height="12" rx="2" />
          <path d="M16 8V5.5A1.5 1.5 0 0 0 14.5 4h-9A1.5 1.5 0 0 0 4 5.5v9A1.5 1.5 0 0 0 5.5 16H8" />
        }
        @case ('more') {
          <circle cx="6" cy="12" r="1.2" fill="currentColor" />
          <circle cx="12" cy="12" r="1.2" fill="currentColor" />
          <circle cx="18" cy="12" r="1.2" fill="currentColor" />
        }
        @case ('search') {
          <circle cx="11" cy="11" r="6.5" />
          <path d="m16 16 4 4" />
        }
        @case ('check') {
          <path d="m5 12.5 4.5 4.5L19 7.5" />
        }
        @case ('laptop') {
          <rect x="5" y="5" width="14" height="10" rx="1.5" />
          <path d="M3 19h18" />
        }
        @case ('phone') {
          <rect x="7" y="3" width="10" height="18" rx="2.5" />
          <path d="M11 18h2" />
        }
        @case ('desktop') {
          <rect x="3.5" y="4.5" width="17" height="11" rx="1.5" />
          <path d="M9 20h6M12 15.5V20" />
        }
        @case ('browser') {
          <rect x="3.5" y="4.5" width="17" height="15" rx="2" />
          <path d="M3.5 9h17" />
        }
        @case ('file') {
          <path d="M7 3.5h6.5L18 8v11.5a1 1 0 0 1-1 1H7a1 1 0 0 1-1-1v-15a1 1 0 0 1 1-1Z" />
          <path d="M13.5 3.5V8H18" />
        }
        @case ('people') {
          <circle cx="9" cy="9" r="3" />
          <path d="M3.5 19c.6-3 2.8-4.5 5.5-4.5s4.9 1.5 5.5 4.5" />
          <path d="M16 6.5a3 3 0 0 1 0 5.5M17.5 14.7c1.6.6 2.7 2 3 4.3" />
        }
        @case ('mic') {
          <rect x="9" y="3.5" width="6" height="11" rx="3" />
          <path d="M5.5 11.5a6.5 6.5 0 0 0 13 0M12 18v2.5" />
        }
        @case ('play') {
          <path d="M8 5.5v13l10-6.5-10-6.5Z" />
        }
        @case ('pause') {
          <path d="M9 5.5v13M15 5.5v13" />
        }
        @case ('stop') {
          <rect x="6.5" y="6.5" width="11" height="11" rx="2" />
        }
        @case ('alert') {
          <path d="M12 4.5 3.5 19h17L12 4.5Z" />
          <path d="M12 10v4M12 16.8v.2" />
        }
      }
    </svg>
  `,
})
export class IconComponent {
  readonly name = input.required<IconName>();
  readonly size = input(DEFAULT_ICON_SIZE);
}
