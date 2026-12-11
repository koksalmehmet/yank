// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { ChangeDetectionStrategy, Component } from '@angular/core';

@Component({
  selector: 'yank-mark',
  standalone: true,
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `<span class="tile" aria-hidden="true"></span>`,
})
export class BrandMarkComponent {}
