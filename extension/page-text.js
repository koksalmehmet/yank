// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

/**
 * Reads the title and the readable text of the page it runs in. It is injected into the tab, so it must not use
 * anything outside its own body. The text is the page's headings, paragraphs, list items, quotes and code, one block
 * to a paragraph, without menus, scripts, forms and hidden parts (also those a style sheet hides), cut to `maxBytes` of UTF-8 at a block boundary.
 */
function readPage(maxBytes) {
  const blockSelector = 'h1,h2,h3,h4,h5,h6,p,li,blockquote,pre,figcaption';
  const skipSelector = 'script,style,noscript,nav,header,footer,aside,form,iframe,svg,canvas,template,[hidden],[aria-hidden="true"]';
  const root = document.querySelector('article') ?? document.querySelector('main,[role="main"]') ?? document.body;
  const encoder = new TextEncoder();
  const blocks = [];
  let used = 0;
  /** The text an element holds itself, without the blocks inside it, which are read on their own. */
  const ownText = (element) => {
    let text = '';
    for (const child of element.childNodes) {
      if (child.nodeType === Node.TEXT_NODE) {
        text += child.textContent;
      } else if (
        child.nodeType === Node.ELEMENT_NODE &&
        !child.matches(blockSelector) &&
        child.querySelector(blockSelector) === null &&
        child.closest(skipSelector) === null &&
        child.checkVisibility()
      ) {
        text += child.innerText;
      }
    }
    return text;
  };
  for (const element of root.querySelectorAll(blockSelector)) {
    if (element.closest(skipSelector) !== null || !element.checkVisibility()) {
      continue;
    }
    const holdsBlocks = element.querySelector(blockSelector) !== null;
    const text = (holdsBlocks ? ownText(element) : (element.innerText ?? '')).replace(/\s+/g, ' ').trim();
    if (text.length === 0) {
      continue;
    }
    const size = encoder.encode(text).byteLength + 2;
    if (used + size > maxBytes) {
      break;
    }
    blocks.push(text);
    used += size;
  }
  return { title: document.title.trim(), text: blocks.join('\n\n') };
}
