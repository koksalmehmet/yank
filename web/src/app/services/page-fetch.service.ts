// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import { Injectable } from '@angular/core';
import { PAGE_TEXT_MAX_BYTES } from '../models/saved.models';

const FETCH_TIMEOUT_MS = 15_000;
const MAX_HTML_BYTES = 4 * 1024 * 1024;
const MIN_ARTICLE_CHARS = 200;
const BLOCK_SELECTOR = 'h1, h2, h3, h4, p, li, blockquote, pre';
const SKIPPED_SELECTOR = 'script, style, noscript, nav, header, footer, aside, form, svg, iframe, template';

export interface PageContent {
  readonly title: string;
  /** The readable text, paragraphs separated by a blank line, or null when the page gave none. */
  readonly text: string | null;
}

/**
 * Reads a page's readable text. A browser can only read a page whose site allows it, so a page it cannot read
 * is kept as its address alone; the browser extension and the apps read the rest.
 */
@Injectable({ providedIn: 'root' })
export class PageFetchService {
  async read(address: string): Promise<PageContent> {
    try {
      const response = await fetch(address, {
        credentials: 'omit',
        cache: 'no-store',
        referrerPolicy: 'no-referrer',
        signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
      });
      const type = response.headers.get('Content-Type') ?? '';
      if (!response.ok || !type.includes('text/html')) {
        return { title: '', text: null };
      }
      const html = await response.text();
      return html.length > MAX_HTML_BYTES ? { title: '', text: null } : this.extract(html);
    } catch {
      return { title: '', text: null };
    }
  }

  /** The title and the main text of an HTML document. Scripts are never run: the markup is parsed inertly. */
  extract(html: string): PageContent {
    const doc = new DOMParser().parseFromString(html, 'text/html');
    const title = (doc.querySelector('title')?.textContent ?? '').replace(/\s+/g, ' ').trim();
    doc.querySelectorAll(SKIPPED_SELECTOR).forEach((node) => node.remove());
    const root = doc.querySelector('article') ?? doc.querySelector('main') ?? doc.body;
    const blocks: string[] = [];
    root?.querySelectorAll(BLOCK_SELECTOR).forEach((node) => {
      if (node.parentElement?.closest(BLOCK_SELECTOR)) {
        return;
      }
      const line = (node.textContent ?? '').replace(/\s+/g, ' ').trim();
      if (line.length > 0) {
        blocks.push(line);
      }
    });
    const text = blocks.join('\n\n');
    if (text.length < MIN_ARTICLE_CHARS || new TextEncoder().encode(text).byteLength > PAGE_TEXT_MAX_BYTES) {
      return { title, text: null };
    }
    return { title, text };
  }
}
