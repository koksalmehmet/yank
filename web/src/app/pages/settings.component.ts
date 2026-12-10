// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Component, ElementRef, HostListener, ViewEncapsulation, computed, effect, inject, signal, untracked } from '@angular/core';
import { RouterLink } from '@angular/router';
import { BrandMarkComponent } from '../components/brand-mark.component';
import { TopbarComponent } from '../components/topbar.component';
import {
  REPLACEMENTS_MAX,
  REPLACEMENT_FROM_MAX_CHARS,
  REPLACEMENT_TO_MAX_CHARS,
  SOUNDS_LIKE_MAX,
  SOUNDS_LIKE_MIN_CHARS,
  SPEECH_LANGUAGE_AUTO,
  TERM_MAX_CHARS,
  VOCABULARY_MAX,
  VocabularyTerm,
  WordReplacement,
  scalarCount,
} from '../models/saved.models';
import { ProviderConfigError, ProviderService } from '../services/provider.service';
import { SettingsSyncService } from '../services/settings-sync.service';
import { writeFailureMessage } from '../services/sync-http';

const MINUTES_PER_HOUR = 60;
const LANGUAGE_PATTERN = /^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$/;
const NARROW_VIEWPORT_PX = 768;
const LANGUAGE_SUGGESTIONS = ['auto', 'en-US', 'en-GB', 'de-DE', 'fr-FR', 'es-ES', 'it-IT', 'nl-NL', 'pt-BR', 'tr-TR', 'ja-JP'] as const;

type SectionId = 'general' | 'history' | 'devices' | 'commands';

const SECTIONS: readonly { readonly id: SectionId; readonly label: string }[] = [
  { id: 'general', label: 'General' },
  { id: 'history', label: 'History' },
  { id: 'devices', label: 'Devices' },
  { id: 'commands', label: 'Commands' },
];

interface TermDraft {
  term: string;
  soundsLike: string;
}

function timeOfMinutes(minutes: number): string {
  return `${String(Math.floor(minutes / MINUTES_PER_HOUR)).padStart(2, '0')}:${String(minutes % MINUTES_PER_HOUR).padStart(2, '0')}`;
}

function minutesOfTime(time: string): number | null {
  const match = /^(\d{2}):(\d{2})$/.exec(time);
  return match ? Number(match[1]) * MINUTES_PER_HOUR + Number(match[2]) : null;
}

@Component({
  selector: 'yank-settings',
  standalone: true,
  imports: [BrandMarkComponent, RouterLink, TopbarComponent],
  encapsulation: ViewEncapsulation.None,
  template: `
    <div class="app-screen">
      <yank-topbar [mobileBackLabel]="sectionOpen() ? 'Settings' : null" (mobileBack)="closeSection()" />
      <main class="page-body">
        <div class="settings-split" [class.section-open]="sectionOpen()">
          <div class="settings-side">
            <div class="settings-identity">
              <yank-mark />
              <span class="identity-text">
                <span class="brand-name">Yank</span>
                <span class="brand-word">Trail</span>
              </span>
            </div>
            <h1 class="settings-title">Settings</h1>
            <nav aria-label="Settings sections">
              @for (section of sections; track section.id) {
                <button
                  type="button"
                  class="settings-nav-item"
                  [attr.aria-current]="current() === section.id ? 'page' : null"
                  [attr.data-section]="section.id"
                  (click)="openSection(section.id)">
                  {{ section.label }}
                </button>
              }
            </nav>
            <p class="settings-foot">Istanoz</p>
          </div>

          <div class="settings-body">
            @switch (current()) {
              @case ('general') {
                <section class="section-block" aria-labelledby="h-general">
                  <div class="section-head">
                    <h2 id="h-general" class="settings-section-title" tabindex="-1">General</h2>
                  </div>
                  <div class="section-block" aria-labelledby="h-voice">
                    <div class="section-head">
                      <h3 id="h-voice">Voice</h3>
                    </div>
                    <div class="form">
                      <div class="fr">
                        <label class="l" for="speech-language">Speech language</label>
                        <input
                          id="speech-language"
                          class="text-input language-input"
                          type="text"
                          list="speech-language-options"
                          autocomplete="off"
                          [disabled]="busy() !== null"
                          [value]="settings.view().speechLanguage"
                          (change)="onLanguage($event)" />
                        <datalist id="speech-language-options">
                          @for (tag of languageSuggestions; track tag) {
                            <option [value]="tag"></option>
                          }
                        </datalist>
                      </div>
                    </div>
                    @if (error('language'); as message) {
                      <p class="error-text fr-error" role="alert">{{ message }}</p>
                    }
                  </div>

                  <div class="section-block" aria-labelledby="h-vocabulary">
                    <div class="section-head">
                      <h3 id="h-vocabulary">Vocabulary</h3>
                      <button type="button" class="btn" [disabled]="terms().length >= vocabularyMax" (click)="addTerm()">Add word</button>
                    </div>
                    @for (entry of terms(); track $index; let index = $index) {
                      <div class="pair-row">
                        <input
                          class="text-input"
                          type="text"
                          [attr.aria-label]="'Word ' + (index + 1)"
                          [attr.maxlength]="termMax"
                          [value]="entry.term"
                          (input)="setTerm(index, 'term', $event)" />
                        <input
                          class="text-input"
                          type="text"
                          [attr.aria-label]="'Sounds like, word ' + (index + 1)"
                          placeholder="Sounds like"
                          [value]="entry.soundsLike"
                          (input)="setTerm(index, 'soundsLike', $event)" />
                        <button type="button" class="btn ghost" [attr.aria-label]="'Remove word ' + (index + 1)" (click)="removeTerm(index)">Remove</button>
                      </div>
                    }
                    @if (error('vocabulary'); as message) {
                      <p class="error-text fr-error" role="alert">{{ message }}</p>
                    }
                    <div class="sheet-actions">
                      <button type="button" class="btn primary" [disabled]="busy() !== null" (click)="saveVocabulary()">
                        {{ busy() === 'vocabulary' ? 'Saving…' : 'Save' }}
                      </button>
                    </div>
                  </div>

                  <div class="section-block" aria-labelledby="h-replacements">
                    <div class="section-head">
                      <h3 id="h-replacements">Replacements</h3>
                      <button type="button" class="btn" [disabled]="replacements().length >= replacementsMax" (click)="addReplacement()">Add</button>
                    </div>
                    @for (entry of replacements(); track $index; let index = $index) {
                      <div class="pair-row">
                        <input
                          class="text-input"
                          type="text"
                          [attr.aria-label]="'Replace ' + (index + 1)"
                          [attr.maxlength]="fromMax"
                          [value]="entry.from"
                          (input)="setReplacement(index, 'from', $event)" />
                        <span class="pair-arrow" aria-hidden="true">→</span>
                        <input
                          class="text-input"
                          type="text"
                          [attr.aria-label]="'With ' + (index + 1)"
                          [attr.maxlength]="toMax"
                          [value]="entry.to"
                          (input)="setReplacement(index, 'to', $event)" />
                        <button type="button" class="btn ghost" [attr.aria-label]="'Remove replacement ' + (index + 1)" (click)="removeReplacement(index)">Remove</button>
                      </div>
                    }
                    @if (error('replacements'); as message) {
                      <p class="error-text fr-error" role="alert">{{ message }}</p>
                    }
                    <div class="sheet-actions">
                      <button type="button" class="btn primary" [disabled]="busy() !== null" (click)="saveReplacements()">
                        {{ busy() === 'replacements' ? 'Saving…' : 'Save' }}
                      </button>
                    </div>
                  </div>
                </section>
              }
              @case ('history') {
                <section class="section-block" aria-labelledby="h-history">
                  <div class="section-head">
                    <h2 id="h-history" class="settings-section-title" tabindex="-1">History</h2>
                  </div>
                  <div class="form">
                    <a class="fr settings-link" routerLink="/history">
                      <span class="l">Your clips</span>
                      <span class="fr-value">Open</span>
                    </a>
                  </div>
                </section>
              }
              @case ('devices') {
                <section class="section-block" aria-labelledby="h-devices">
                  <div class="section-head">
                    <h2 id="h-devices" class="settings-section-title" tabindex="-1">Devices</h2>
                  </div>
                  <div class="form">
                    <a class="fr settings-link" routerLink="/devices">
                      <span class="l">Your devices</span>
                      <span class="fr-value">Open</span>
                    </a>
                  </div>
                </section>
              }
              @case ('commands') {
                <section class="section-block" aria-labelledby="h-commands">
                  <div class="section-head">
                    <h2 id="h-commands" class="settings-section-title" tabindex="-1">Commands</h2>
                  </div>
                  <div class="section-block" aria-labelledby="h-provider">
                    <div class="section-head">
                      <h3 id="h-provider">AI</h3>
                    </div>
                    <form (submit)="saveProvider($event)">
                      <div class="field-group">
                        <label class="field-label" for="provider-address">Address</label>
                        <input
                          id="provider-address"
                          class="text-input"
                          type="url"
                          autocomplete="off"
                          placeholder="https://"
                          [value]="providerAddress()"
                          (input)="providerAddress.set(value($event))" />
                      </div>
                      <div class="field-group">
                        <label class="field-label" for="provider-model">Model</label>
                        <input id="provider-model" class="text-input" type="text" autocomplete="off" [value]="providerModel()" (input)="providerModel.set(value($event))" />
                      </div>
                      <div class="field-group">
                        <label class="field-label" for="provider-speech">Speech model</label>
                        <input id="provider-speech" class="text-input" type="text" autocomplete="off" [value]="providerSpeech()" (input)="providerSpeech.set(value($event))" />
                      </div>
                      <div class="field-group">
                        <label class="field-label" for="provider-key">API key</label>
                        <input id="provider-key" class="text-input" type="password" autocomplete="off" [value]="providerKey()" (input)="providerKey.set(value($event))" />
                        <p class="provider-help">Kept until this tab is closed or reloaded.</p>
                      </div>
                      @if (providerMessage(); as message) {
                        <p class="status-notice" role="status">{{ message }}</p>
                      }
                      @if (providerError(); as message) {
                        <p class="error-text" role="alert">{{ message }}</p>
                      }
                      <div class="sheet-actions">
                        <button type="submit" class="btn primary">Save</button>
                      </div>
                    </form>
                  </div>

                  <div class="section-block" aria-labelledby="h-digest">
                    <div class="section-head">
                      <h3 id="h-digest">This morning</h3>
                    </div>
                    <div class="form">
                      <div class="fr">
                        <span class="l" id="digest-label">Daily digest</span>
                        <button
                          type="button"
                          class="switch"
                          role="switch"
                          aria-labelledby="digest-label"
                          [attr.aria-checked]="settings.view().digest.enabled"
                          [disabled]="busy() !== null"
                          (click)="toggleDigest()"></button>
                      </div>
                      @if (settings.view().digest.enabled) {
                        <div class="fr">
                          <label class="l" for="digest-time">Show it at</label>
                          <input
                            id="digest-time"
                            class="text-input time-input"
                            type="time"
                            [disabled]="busy() !== null"
                            [value]="digestTime()"
                            (change)="onDigestTime($event)" />
                        </div>
                      }
                    </div>
                    @if (error('digest'); as message) {
                      <p class="error-text fr-error" role="alert">{{ message }}</p>
                    }
                  </div>
                </section>
              }
            }
          </div>
        </div>
      </main>
    </div>
  `,
})
export class SettingsComponent {
  readonly settings = inject(SettingsSyncService);
  private readonly provider = inject(ProviderService);
  private readonly host = inject<ElementRef<HTMLElement>>(ElementRef);

  readonly sections = SECTIONS;
  readonly current = signal<SectionId>('general');
  /** On a narrow screen the four sections are a list, and a chosen section replaces it until Back. */
  readonly sectionOpen = signal(false);
  private pushedHistory = false;

  readonly languageSuggestions = LANGUAGE_SUGGESTIONS;
  readonly vocabularyMax = VOCABULARY_MAX;
  readonly replacementsMax = REPLACEMENTS_MAX;
  readonly termMax = TERM_MAX_CHARS;
  readonly fromMax = REPLACEMENT_FROM_MAX_CHARS;
  readonly toMax = REPLACEMENT_TO_MAX_CHARS;

  readonly busy = signal<'digest' | 'language' | 'vocabulary' | 'replacements' | null>(null);
  private readonly errors = signal<Readonly<Record<string, string>>>({});
  readonly terms = signal<readonly TermDraft[]>([]);
  readonly replacements = signal<readonly WordReplacement[]>([]);
  readonly providerAddress = signal(this.provider.address());
  readonly providerModel = signal(this.provider.model());
  readonly providerSpeech = signal(this.provider.speechModel());
  readonly providerKey = signal(this.provider.apiKey());
  readonly providerMessage = signal<string | null>(null);
  readonly providerError = signal<string | null>(null);
  /** Change only when the synced lists do, so a draft being typed is not replaced by an unrelated change. */
  private readonly syncedVocabulary = computed(() => JSON.stringify(this.settings.view().vocabulary));
  private readonly syncedReplacements = computed(() => JSON.stringify(this.settings.view().replacements));

  constructor() {
    effect(() => {
      this.syncedVocabulary();
      untracked(() =>
        this.terms.set(this.settings.view().vocabulary.map((entry) => ({ term: entry.term, soundsLike: entry.soundsLike.join(', ') })))
      );
    });
    effect(() => {
      this.syncedReplacements();
      untracked(() => this.replacements.set(this.settings.view().replacements.map((entry) => ({ from: entry.from, to: entry.to }))));
    });
  }

  @HostListener('window:popstate')
  onPopState(): void {
    if (this.sectionOpen()) {
      this.pushedHistory = false;
      this.sectionOpen.set(false);
      this.focusSoon(`[data-section="${this.current()}"]`);
    }
  }

  openSection(id: SectionId): void {
    this.current.set(id);
    if (window.innerWidth >= NARROW_VIEWPORT_PX) {
      return;
    }
    if (!this.sectionOpen()) {
      window.history.pushState({ yankSettingsSection: true }, '');
      this.pushedHistory = true;
    }
    this.sectionOpen.set(true);
    this.focusSoon('.settings-section-title');
  }

  closeSection(): void {
    if (!this.sectionOpen()) {
      return;
    }
    if (this.pushedHistory) {
      window.history.back();
      return;
    }
    this.sectionOpen.set(false);
    this.focusSoon(`[data-section="${this.current()}"]`);
  }

  error(field: string): string | null {
    return this.errors()[field] ?? null;
  }

  digestTime(): string {
    return timeOfMinutes(this.settings.view().digest.minutes);
  }

  value(event: Event): string {
    return (event.target as HTMLInputElement).value;
  }

  toggleDigest(): void {
    const current = this.settings.view().digest;
    void this.write('digest', () => this.settings.setDigest({ enabled: !current.enabled, minutes: current.minutes }));
  }

  async onDigestTime(event: Event): Promise<void> {
    const input = event.target as HTMLInputElement;
    const minutes = minutesOfTime(input.value);
    if (minutes === null) {
      return;
    }
    const saved = await this.write('digest', () => this.settings.setDigest({ enabled: this.settings.view().digest.enabled, minutes }));
    if (!saved) {
      input.value = this.digestTime();
    }
  }

  async onLanguage(event: Event): Promise<void> {
    const input = event.target as HTMLInputElement;
    const language = input.value.trim();
    if (language !== SPEECH_LANGUAGE_AUTO && !LANGUAGE_PATTERN.test(language)) {
      this.setError('language', 'Use a language tag such as en-US, or auto.');
      return;
    }
    const saved = await this.write('language', () => this.settings.setSpeechLanguage(language));
    if (!saved) {
      input.value = this.settings.view().speechLanguage;
    }
  }

  addTerm(): void {
    this.terms.update((all) => [...all, { term: '', soundsLike: '' }]);
  }

  removeTerm(index: number): void {
    this.terms.update((all) => all.filter((_, at) => at !== index));
  }

  setTerm(index: number, field: keyof TermDraft, event: Event): void {
    const next = this.value(event);
    this.terms.update((all) => all.map((entry, at) => (at === index ? { ...entry, [field]: next } : entry)));
  }

  saveVocabulary(): void {
    const parsed: VocabularyTerm[] = [];
    for (const entry of this.terms()) {
      const term = entry.term.trim();
      const soundsLike = entry.soundsLike
        .split(',')
        .map((part) => part.trim())
        .filter((part) => part.length > 0);
      if (term.length === 0 && soundsLike.length === 0) {
        continue;
      }
      if (term.length === 0 || soundsLike.length > SOUNDS_LIKE_MAX || soundsLike.some((part) => scalarCount(part) < SOUNDS_LIKE_MIN_CHARS || scalarCount(part) > TERM_MAX_CHARS)) {
        this.setError('vocabulary', `Each word needs a name, and at most ${SOUNDS_LIKE_MAX} spellings of ${SOUNDS_LIKE_MIN_CHARS} to ${TERM_MAX_CHARS} characters.`);
        return;
      }
      parsed.push({ term, soundsLike });
    }
    void this.write('vocabulary', () => this.settings.setVocabulary(parsed));
  }

  addReplacement(): void {
    this.replacements.update((all) => [...all, { from: '', to: '' }]);
  }

  removeReplacement(index: number): void {
    this.replacements.update((all) => all.filter((_, at) => at !== index));
  }

  setReplacement(index: number, field: keyof WordReplacement, event: Event): void {
    const next = this.value(event);
    this.replacements.update((all) => all.map((entry, at) => (at === index ? { ...entry, [field]: next } : entry)));
  }

  saveReplacements(): void {
    const parsed = this.replacements().filter((entry) => entry.from.length > 0 || entry.to.length > 0);
    if (parsed.some((entry) => entry.from.trim().length === 0)) {
      this.setError('replacements', 'Each replacement needs a word to replace.');
      return;
    }
    void this.write('replacements', () => this.settings.setReplacements(parsed.map((entry) => ({ from: entry.from.trim(), to: entry.to }))));
  }

  saveProvider(event: Event): void {
    event.preventDefault();
    this.providerMessage.set(null);
    this.providerError.set(null);
    try {
      this.provider.save(this.providerAddress(), this.providerModel(), this.providerSpeech(), this.providerKey());
      this.providerMessage.set('Saved.');
    } catch (err) {
      this.providerError.set(err instanceof ProviderConfigError ? err.message : 'Could not save this.');
    }
  }

  private setError(field: string, message: string | null): void {
    this.errors.update((all) => {
      const next = { ...all };
      if (message === null) {
        delete next[field];
      } else {
        next[field] = message;
      }
      return next;
    });
  }

  private focusSoon(selector: string): void {
    setTimeout(() => this.host.nativeElement.querySelector<HTMLElement>(selector)?.focus(), 0);
  }

  /** Runs one change at a time. Resolves with whether it was saved. */
  private async write(field: 'digest' | 'language' | 'vocabulary' | 'replacements', action: () => Promise<void>): Promise<boolean> {
    if (this.busy() !== null) {
      return false;
    }
    this.busy.set(field);
    this.setError(field, null);
    try {
      await action();
      return true;
    } catch (err) {
      console.warn('Could not save the setting.', err);
      this.setError(field, writeFailureMessage(err, 'Could not save this. Try again.'));
      return false;
    } finally {
      this.busy.set(null);
    }
  }
}
