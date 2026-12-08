// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

/** The length of this text in Unicode code points, which is how a synced length given in characters is counted. */
fun String.characterCount(): Int = codePointCount(0, length)

/** At most the first [count] code points of this text, never cutting a surrogate pair. */
fun String.takeCharacters(count: Int): String =
    if (characterCount() <= count) this else substring(0, offsetByCodePoints(0, count))
