// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank

import android.app.Application
import com.thepatientzero.yank.data.AiProvider
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.LibraryAi
import com.thepatientzero.yank.data.PendingDeleteController
import com.thepatientzero.yank.data.SettingsStore
import com.thepatientzero.yank.data.SyncSeedVault
import com.thepatientzero.yank.data.YankDatabase
import com.thepatientzero.yank.digest.DigestBuilder
import com.thepatientzero.yank.digest.DigestDismissal
import com.thepatientzero.yank.digest.DigestScheduler
import com.thepatientzero.yank.ime.typing.LearnedWords
import com.thepatientzero.yank.meeting.MeetingRecorder
import com.thepatientzero.yank.security.AppLockManager
import com.thepatientzero.yank.speech.SpeechModelStore
import com.thepatientzero.yank.speech.SpeechRuntime
import com.thepatientzero.yank.speech.VoiceMemo
import com.thepatientzero.yank.sync.SyncEngine
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

class YankApplication : Application() {
    val applicationScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    lateinit var database: YankDatabase
        private set
    lateinit var clipRepository: ClipRepository
        private set
    lateinit var settingsStore: SettingsStore
        private set
    lateinit var appLockManager: AppLockManager
        private set
    lateinit var syncVault: SyncSeedVault
        private set
    lateinit var syncEngine: SyncEngine
        private set
    lateinit var pendingDeleteController: PendingDeleteController
        private set
    lateinit var speech: SpeechRuntime
        private set
    lateinit var meetings: MeetingRecorder
        private set
    lateinit var aiProvider: AiProvider
        private set
    lateinit var voiceMemo: VoiceMemo
        private set
    lateinit var digest: DigestBuilder
        private set
    lateinit var digestDismissal: DigestDismissal
        private set

    /** The one list of learned keyboard words, shared by the keyboard and the settings screen so clearing it clears both. */
    lateinit var learnedWords: LearnedWords
        private set

    override fun onCreate() {
        super.onCreate()
        settingsStore = SettingsStore(this)
        database = YankDatabase.create(this)
        syncVault = SyncSeedVault(this)
        clipRepository = ClipRepository(this, database) { syncVault.activeAccountIdHex() }
        appLockManager = AppLockManager(this, settingsStore, applicationScope)
        syncEngine = SyncEngine(this, database, clipRepository, settingsStore, syncVault)
        pendingDeleteController = PendingDeleteController(clipRepository, syncEngine, applicationScope)
        aiProvider = AiProvider(this, syncVault)
        speech = SpeechRuntime(this, settingsStore, aiProvider, SpeechModelStore(this), applicationScope)
        meetings = MeetingRecorder(this, speech, clipRepository.saved, LibraryAi(aiProvider), applicationScope)
        voiceMemo = VoiceMemo(this, speech, clipRepository.saved, applicationScope)
        digest = DigestBuilder(database, syncVault)
        digestDismissal = DigestDismissal(this)
        learnedWords = LearnedWords(this)
        applicationScope.launch {
            settingsStore.settings.map { it.digest }.distinctUntilChanged().collect { DigestScheduler.schedule(this@YankApplication, it) }
        }
        applicationScope.launch {
            syncEngine.loadPersistedDevices()
            pendingDeleteController.commitOrphanedDeletesOnStartup()
            if (clipRepository.migrateProtectedClipsToSaved() > 0) syncEngine.requestBackgroundSync()
        }
        if (syncEngine.isConnected()) {
            syncEngine.schedulePeriodicSync()
        }
    }
}
