// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ime.typing

import android.content.Context
import java.util.Locale

/**
 * The languages the typing keyboard has word data for, with the letters its keys carry. The rows and the letters held for
 * accents follow Hex's Android keyboard (MIT); the word data is Hex's too (see assets/licenses/typing-credits.txt).
 */
enum class TypingLanguage(val code: String, val label: String, val rows: List<String>) {
    ENGLISH("en", "English", listOf("qwertyuiop", "asdfghjkl", "zxcvbnm")),
    SPANISH("es", "Español", listOf("qwertyuiop", "asdfghjklñ", "zxcvbnm")),
    NORWEGIAN("nb", "Norsk bokmål", listOf("qwertyuiopå", "asdfghjkløæ", "zxcvbnm")),
    GERMAN("de", "Deutsch", listOf("qwertzuiopü", "asdfghjklöä", "yxcvbnm")),
    FRENCH("fr", "Français", listOf("azertyuiop", "qsdfghjklm", "wxcvbn'")),
    ITALIAN("it", "Italiano", listOf("qwertyuiop", "asdfghjkl", "zxcvbnm")),
    PORTUGUESE("pt", "Português", listOf("qwertyuiop", "asdfghjkl", "zxcvbnm")),
    ;

    /** Whether the letter keys already carry an apostrophe, so the bottom row does not need one. */
    val hasApostropheKey: Boolean get() = rows.any { '\'' in it }

    /** The characters a letter key holds: the letter first, then its accents. Empty when it holds nothing. */
    fun holds(letter: Char): List<String> {
        val lower = letter.lowercaseChar()
        val raw = when (this) {
            SPANISH -> when (lower) {
                'a' -> "aáàäâãåąæāª"; 'e' -> "eéèëêęėē"; 'i' -> "iíïìîįī"; 'o' -> "oóòöôõøœōº"; 'u' -> "uúüùûū"
                else -> ACCENTS[lower]
            }
            NORWEGIAN -> when (lower) {
                'a' -> "aàáâäãā"; 'o' -> "oôöòóœōõ"; 'æ' -> "æä"; 'ø' -> "øö"
                else -> ACCENTS[lower]
            }
            FRENCH -> when (lower) {
                'a' -> "aàâæáäãåāª"; 'e' -> "eéèêëēęė"; 'i' -> "iîïìíīįĩ"; 'o' -> "oôœöòóõøōº"; 'u' -> "uùûüúūũ"
                'y' -> "yÿ"; 'c' -> "cçćč"; 'n' -> "nñ"; 's' -> "sß"; '\'' -> "'’‘‚‹›"
                else -> null
            }
            ITALIAN -> when (lower) {
                'a' -> "aàáâäæãåāª"; 'e' -> "eèéêëęėē"; 'i' -> "iìíîïĩīį"; 'o' -> "oòóôöõøœōº"; 'u' -> "uùúûüũū"
                'c' -> "cçčć"; 'n' -> "nñ"; 's' -> "sß"
                else -> null
            }
            GERMAN -> when (lower) {
                'a' -> "aàáâæãåā"; 'o' -> "oôòóœøōõ"; 'u' -> "uûùúū"
                else -> ACCENTS[lower]
            }
            PORTUGUESE -> when (lower) {
                'a' -> "aáãàâäåæª"; 'e' -> "eéêèęėēë"; 'i' -> "iíîìïįī"; 'o' -> "oôóõòöœøōº"; 'u' -> "uúüùûū"
                'c' -> "cç"; 'n' -> "nñ"
                else -> null
            }
            ENGLISH -> ACCENTS[lower]
        }
        return raw.orEmpty().map { (if (letter.isUpperCase()) (if (it == 'ß') 'ẞ' else it.uppercaseChar()) else it).toString() }
    }

    /** The key a character is typed on: itself when it has a key, else the plain letter it is held on, or null. */
    fun keyFor(character: Char): Char? {
        val lower = character.lowercaseChar()
        if (rows.any { lower in it }) return lower
        for (row in rows) for (key in row) if (holds(key).any { it.firstOrNull()?.lowercaseChar() == lower }) return key
        return null
    }

    companion object {
        private val ACCENTS = mapOf(
            'e' to "eèéêëēėę", 'a' to "aàáâäæãåā", 'i' to "iìíîïīį", 'o' to "oôöòóœøōõ", 'u' to "uûüùúū", 'y' to "yÿ",
            'n' to "nñń", 'c' to "cçćč", 's' to "sßśš", 'z' to "zžźż", 'l' to "lł", 'ñ' to "ñn",
        )

        fun byCode(code: String?): TypingLanguage = entries.firstOrNull { it.code == code } ?: ENGLISH

        /** The language that matches the phone's own, or English. */
        fun ofPhone(): TypingLanguage = entries.firstOrNull { it.code == Locale.getDefault().language } ?: ENGLISH
    }
}

/** Which typing languages are on and which one the keys show now. Kept on the phone. */
class TypingLanguages(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    /** The languages that are on, in a fixed order. English alone until the person turns more on. */
    fun enabled(): List<TypingLanguage> {
        val saved = prefs.getStringSet(KEY_ENABLED, null) ?: return listOf(TypingLanguage.ofPhone())
        return TypingLanguage.entries.filter { it.code in saved }.ifEmpty { listOf(TypingLanguage.ENGLISH) }
    }

    fun setEnabled(language: TypingLanguage, on: Boolean) {
        val next = enabled().map { it.code }.toMutableSet()
        if (on) next += language.code else if (next.size > 1) next -= language.code
        prefs.edit().putStringSet(KEY_ENABLED, next).apply()
        if (current() !in enabled()) setCurrent(enabled().first())
    }

    fun current(): TypingLanguage {
        val language = TypingLanguage.byCode(prefs.getString(KEY_CURRENT, null))
        return language.takeIf { it in enabled() } ?: enabled().first()
    }

    fun setCurrent(language: TypingLanguage) {
        prefs.edit().putString(KEY_CURRENT, language.code).apply()
    }

    /** The language after the current one among those that are on. */
    fun next(): TypingLanguage {
        val on = enabled()
        return on[(on.indexOf(current()) + 1) % on.size]
    }

    private companion object {
        const val PREFS_NAME = "typing_languages"
        const val KEY_ENABLED = "enabled"
        const val KEY_CURRENT = "current"
    }
}
