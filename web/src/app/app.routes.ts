// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { inject } from '@angular/core';
import { CanActivateFn, Router, Routes } from '@angular/router';
import { AuthService } from './services/auth.service';
import { DevicesComponent } from './pages/devices.component';
import { HistoryComponent } from './pages/history.component';
import { LibrariesComponent } from './pages/libraries.component';
import { ShareComponent } from './pages/share.component';
import { SignInComponent } from './pages/signin.component';

const requireSignedIn: CanActivateFn = async () => {
  const auth = inject(AuthService);
  const router = inject(Router);
  if (!auth.ready()) {
    await auth.restore();
  }
  return auth.isSignedIn() ? true : router.parseUrl('/signin');
};

const requireSignedOut: CanActivateFn = async () => {
  const auth = inject(AuthService);
  const router = inject(Router);
  if (!auth.ready()) {
    await auth.restore();
  }
  return auth.isSignedIn() ? router.parseUrl('/history') : true;
};

export const appRoutes: Routes = [
  { path: 'signin', component: SignInComponent, canActivate: [requireSignedOut], title: 'Sign in · Yank' },
  { path: 'history', component: HistoryComponent, canActivate: [requireSignedIn], title: 'History · Yank' },
  { path: 'libraries', component: LibrariesComponent, canActivate: [requireSignedIn], title: 'Libraries · Yank' },
  { path: 'devices', component: DevicesComponent, canActivate: [requireSignedIn], title: 'Devices · Yank' },
  { path: 's', children: [{ path: '**', component: ShareComponent, title: 'Shared clip · Yank' }] },
  { path: 's-legacy', children: [{ path: '**', component: ShareComponent, title: 'Shared clip · Yank' }] },
  { path: '', pathMatch: 'full', redirectTo: 'history' },
  { path: '**', redirectTo: 'history' },
];
