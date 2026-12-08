// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ime.typing

import android.text.InputType
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.util.Locale

/** Which set of keys shows. */
enum class KeyPlane { LETTERS, NUMBERS, SYMBOLS }

/** Whether the next letter is a capital. */
enum class ShiftState { OFF, ONCE, LOCKED }

/**
 * What the typing keyboard does with each key. It keeps the word being typed as composing text in the field, so the field
 * and the suggestion strip agree, and finishes it on space, punctuation, enter, a chosen suggestion or when the cursor
 * moves away. Fields that must not be second-guessed (passwords, addresses, numbers) get plain characters and no learning.
 */
internal class TypingController(
    private val lexicon: () -> TypingLexicon?,
    private val learned: LearnedWords,
    private val connection: () -> InputConnection?,
    private val editor: () -> EditorInfo?,
    private val pressEnter: () -> Unit,
    private val deleteOne: () -> Unit,
) {
    var plane by mutableStateOf(KeyPlane.LETTERS)
        private set
    var shift by mutableStateOf(ShiftState.OFF)
        private set
    var suggestions by mutableStateOf<List<String>>(emptyList())
        private set

    private val composing = StringBuilder()
    private var previousWord: String? = null
    private var plain = false
    private var autoShift = false
    private var lastSpaceAt = -1L

    /** Called when the keyboard opens on a field. */
    fun start(info: EditorInfo?) {
        composing.setLength(0)
        previousWord = null
        suggestions = emptyList()
        val type = info?.inputType ?: 0
        val typeClass = type and InputType.TYPE_MASK_CLASS
        val variation = type and InputType.TYPE_MASK_VARIATION
        plain = typeClass != InputType.TYPE_CLASS_TEXT ||
            variation == InputType.TYPE_TEXT_VARIATION_PASSWORD ||
            variation == InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD ||
            variation == InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD ||
            variation == InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS ||
            variation == InputType.TYPE_TEXT_VARIATION_URI ||
            (type and InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS) != 0
        plane = if (typeClass == InputType.TYPE_CLASS_NUMBER || typeClass == InputType.TYPE_CLASS_PHONE ||
            typeClass == InputType.TYPE_CLASS_DATETIME
        ) {
            KeyPlane.NUMBERS
        } else {
            KeyPlane.LETTERS
        }
        shift = ShiftState.OFF
        autoShift = false
        refreshCapitals()
    }

    /** Called when the keyboard closes or the field changes. */
    fun finish() {
        composing.setLength(0)
        suggestions = emptyList()
    }

    /** Called when the cursor or the text changed without a key of this keyboard, so the word in progress is over. */
    fun selectionChanged(candidatesStart: Int, candidatesEnd: Int, newSelStart: Int, newSelEnd: Int) {
        if (composing.isEmpty()) {
            refreshCapitals()
            return
        }
        val cursorInWord = candidatesStart >= 0 && newSelStart == newSelEnd && newSelStart in candidatesStart..candidatesEnd
        if (!cursorInWord) {
            composing.setLength(0)
            connection()?.finishComposingText()
            suggestions = emptyList()
            previousWord = null
            refreshCapitals()
        }
    }

    fun toggleShift() {
        shift = when (shift) {
            ShiftState.OFF -> ShiftState.ONCE
            ShiftState.ONCE -> ShiftState.LOCKED
            ShiftState.LOCKED -> ShiftState.OFF
        }
        autoShift = false
    }

    fun showPlane(next: KeyPlane) {
        finishWord(autocorrect = true)
        plane = next
    }

    /** A character key. */
    fun type(character: String) {
        val input = connection() ?: return
        if (plain || plane != KeyPlane.LETTERS || !character.first().isLetter() && character != "'") {
            if (plane == KeyPlane.LETTERS && !plain) finishWord(autocorrect = true)
            val text = if (plane == KeyPlane.LETTERS && shift != ShiftState.OFF) character.uppercase(Locale.ROOT) else character
            input.commitText(text, 1)
            afterCharacter()
            if (!plain && plane == KeyPlane.LETTERS) refreshSuggestions()
            return
        }
        val cased = if (shift != ShiftState.OFF) character.uppercase(Locale.ROOT) else character
        composing.append(cased)
        input.setComposingText(composing, 1)
        afterCharacter()
        refreshSuggestions()
    }

    /** Punctuation ends the word and may attach to it with no space, as a full stop does. */
    fun punctuation(mark: String) {
        val input = connection() ?: return
        finishWord(autocorrect = true)
        input.commitText(mark, 1)
        if (mark in SENTENCE_ENDS) shift = if (shift == ShiftState.LOCKED) shift else ShiftState.OFF
        previousWord = if (mark in SENTENCE_ENDS) null else previousWord
        refreshCapitals()
        refreshSuggestions()
    }

    fun space() {
        val input = connection() ?: return
        val now = System.currentTimeMillis()
        if (!plain && composing.isEmpty() && now - lastSpaceAt < DOUBLE_SPACE_MS && endsWithWordAndSpace(input)) {
            input.deleteSurroundingText(1, 0)
            input.commitText(". ", 1)
            lastSpaceAt = -1L
            previousWord = null
            refreshCapitals()
            refreshSuggestions()
            return
        }
        finishWord(autocorrect = true)
        input.commitText(" ", 1)
        lastSpaceAt = now
        refreshCapitals()
        refreshSuggestions()
    }

    fun backspace() {
        val input = connection() ?: return
        if (composing.isNotEmpty()) {
            composing.setLength(composing.length - 1)
            if (composing.isEmpty()) input.commitText("", 1) else input.setComposingText(composing, 1)
            refreshSuggestions()
            return
        }
        deleteOne()
        previousWord = null
        refreshCapitals()
        refreshSuggestions()
    }

    fun enter() {
        finishWord(autocorrect = true)
        previousWord = null
        pressEnter()
        refreshCapitals()
        refreshSuggestions()
    }

    /** The person tapped a suggestion: it replaces the word in progress and a space follows. */
    fun choose(word: String) {
        val input = connection() ?: return
        val replaced = when {
            composing.isNotEmpty() -> matchCase(word, composing.toString())
            shift != ShiftState.OFF -> word.replaceFirstChar { it.uppercase(Locale.ROOT) }
            else -> word
        }
        input.commitText(replaced, 1)
        input.commitText(" ", 1)
        afterCharacter()
        learnFrom(replaced)
        composing.setLength(0)
        previousWord = replaced
        lastSpaceAt = -1L
        refreshCapitals()
        refreshSuggestions()
    }

    /** Puts text from outside the keys (a dictation, a clip) after the word in progress. */
    fun finishForInsert() = finishWord(autocorrect = false)

    /** Called after text was inserted by something other than a key. */
    fun inserted() {
        previousWord = null
        refreshCapitals()
        refreshSuggestions()
    }

    private fun afterCharacter() {
        if (shift == ShiftState.ONCE) shift = ShiftState.OFF
        autoShift = false
        lastSpaceAt = -1L
    }

    private fun finishWord(autocorrect: Boolean) {
        if (composing.isEmpty()) return
        val input = connection() ?: return
        val typed = composing.toString()
        val model = lexicon()
        val fixed = if (autocorrect && model != null) fix(model, typed) else typed
        input.commitText(fixed, 1)
        learnFrom(fixed)
        previousWord = fixed
        composing.setLength(0)
    }

    private fun fix(model: TypingLexicon, typed: String): String {
        model.correction(typed, previousWord, learned.learned())?.let { return it }
        val lower = typed.lowercase(Locale.ROOT)
        if (typed == lower) model.properName(lower)?.let { return it }
        return typed
    }

    private fun learnFrom(word: String) {
        if (plain) return
        val model = lexicon() ?: return
        learned.saw(word, knownWord = model.isWord(word.lowercase(Locale.ROOT)))
    }

    private fun matchCase(word: String, typed: String): String = when {
        typed.length > 1 && typed.all { it.isUpperCase() } -> word.uppercase(Locale.ROOT)
        typed.first().isUpperCase() -> word.replaceFirstChar { it.uppercase(Locale.ROOT) }
        else -> word
    }

    private fun refreshSuggestions() {
        if (plain || plane != KeyPlane.LETTERS) {
            suggestions = emptyList()
            return
        }
        val model = lexicon()
        if (model == null) {
            suggestions = emptyList()
            return
        }
        suggestions = if (composing.isEmpty()) {
            previousWord?.let { model.nextWords(it, SUGGESTION_COUNT) }.orEmpty()
        } else {
            val typed = composing.toString()
            val lower = typed.lowercase(Locale.ROOT)
            val completions = model.completions(lower, previousWord, SUGGESTION_COUNT, learned.learned())
            (listOf(typed) + completions.map { matchCase(it, typed) }).distinct().take(SUGGESTION_COUNT)
        }
    }

    /** Capital after the start of a sentence or field, as the field asks for it. */
    private fun refreshCapitals() {
        if (plain || plane != KeyPlane.LETTERS) return
        val type = editor()?.inputType ?: return
        val wants = connection()?.getCursorCapsMode(type) ?: 0
        if (wants != 0 && shift == ShiftState.OFF) {
            shift = ShiftState.ONCE
            autoShift = true
        } else if (wants == 0 && autoShift && shift == ShiftState.ONCE) {
            shift = ShiftState.OFF
            autoShift = false
        }
    }

    private fun endsWithWordAndSpace(input: InputConnection): Boolean {
        val before = input.getTextBeforeCursor(2, 0) ?: return false
        return before.length == 2 && before[1] == ' ' && before[0].isLetterOrDigit()
    }

    private companion object {
        const val SUGGESTION_COUNT = 3
        const val DOUBLE_SPACE_MS = 600L
        val SENTENCE_ENDS = setOf(".", "!", "?")
    }
}
