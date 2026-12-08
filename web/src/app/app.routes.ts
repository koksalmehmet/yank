// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { inject } from '@angular/core';
import { CanActivateFn, Router, Routes } from '@angular/router';
import { AuthService, sanitizeReturnRoute } from './services/auth.service';
import { ServerConfigService } from './services/server-config.service';
import { DevicesComponent } from './pages/devices.component';
import { HistoryComponent } from './pages/history.component';
import { SavedComponent } from './pages/saved.component';
import { SettingsComponent } from './pages/settings.component';
import { ShareComponent } from './pages/share.component';
import { SignInComponent } from './pages/signin.component';

function isReloadNavigation(): boolean {
  if (typeof performance === 'undefined' || typeof performance.getEntriesByType !== 'function') {
    return false;
  }
  const entries = performance.getEntriesByType('navigation');
  const first = entries[0];
  return typeof first === 'object' && first !== null && 'type' in first && first.type === 'reload';
}

function pageNameForRoute(route: string | null): string | null {
  if (route === '/devices') {
    return 'Devices';
  }
  if (route === '/saved') {
    return 'Saved';
  }
  if (route === '/settings') {
    return 'Settings';
  }
  return null;
}

const requireSignedIn: CanActivateFn = async (_route, state) => {
  const auth = inject(AuthService);
  const serverConfig = inject(ServerConfigService);
  const router = inject(Router);
  if (!auth.ready()) {
    await auth.restore();
  }
  if (auth.isSignedIn()) {
    return true;
  }
  const target = sanitizeReturnRoute(state.url);
  if (target) {
    auth.rememberReturnUrl(target);
  }
  if (!auth.sessionNotice() && serverConfig.hasServer()) {
    const pageName = pageNameForRoute(target);
    if (isReloadNavigation()) {
      auth.setSessionNotice(
        pageName
          ? `Reloading ended your session because keys stay in memory. Sign in again to return to ${pageName}.`
          : 'Reloading ended your session because keys stay in memory. Sign in again to continue.'
      );
    } else if (pageName) {
      auth.setSessionNotice(`Sign in to open ${pageName}.`);
    }
  }
  return router.parseUrl('/signin');
};

const requireSignedOut: CanActivateFn = async () => {
  const auth = inject(AuthService);
  const router = inject(Router);
  if (!auth.ready()) {
    await auth.restore();
  }
  return auth.isSignedIn() ? router.parseUrl(auth.consumeReturnUrl()) : true;
};

export const appRoutes: Routes = [
  { path: 'signin', component: SignInComponent, canActivate: [requireSignedOut], title: 'Sign in · Yank' },
  { path: 'history', component: HistoryComponent, canActivate: [requireSignedIn], title: 'Recent · Yank' },
  { path: 'saved', component: SavedComponent, canActivate: [requireSignedIn], title: 'Saved · Yank' },
  { path: 'libraries', pathMatch: 'full', redirectTo: 'saved' },
  { path: 'settings', component: SettingsComponent, canActivate: [requireSignedIn], title: 'Settings · Yank' },
  { path: 'devices', component: DevicesComponent, canActivate: [requireSignedIn], title: 'Devices · Yank' },
  { path: 's', children: [{ path: '**', component: ShareComponent, title: 'Shared clip · Yank' }] },
  { path: 's-legacy', children: [{ path: '**', component: ShareComponent, title: 'Shared clip · Yank' }] },
  { path: '', pathMatch: 'full', redirectTo: 'history' },
  { path: '**', redirectTo: 'history' },
];
