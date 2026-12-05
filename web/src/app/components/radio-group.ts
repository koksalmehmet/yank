// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

export function handleRadioGroupKeydown<T>(
  event: KeyboardEvent,
  options: readonly T[],
  current: T,
  onSelect: (next: T) => void
): void {
  if (options.length === 0) {
    return;
  }
  const index = options.indexOf(current);
  let nextIndex = -1;
  if (event.key === 'ArrowRight' || event.key === 'ArrowDown') {
    nextIndex = index < 0 ? 0 : (index + 1) % options.length;
  } else if (event.key === 'ArrowLeft' || event.key === 'ArrowUp') {
    nextIndex = index <= 0 ? options.length - 1 : index - 1;
  } else if (event.key === 'Home') {
    nextIndex = 0;
  } else if (event.key === 'End') {
    nextIndex = options.length - 1;
  }
  if (nextIndex < 0) {
    return;
  }
  event.preventDefault();
  onSelect(options[nextIndex]);
  const group = event.currentTarget;
  if (group instanceof HTMLElement) {
    const radios = group.querySelectorAll<HTMLButtonElement>('[role="radio"]');
    radios[nextIndex]?.focus();
  }
}
