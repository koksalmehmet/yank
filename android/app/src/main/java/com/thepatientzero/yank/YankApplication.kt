// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank

import android.app.Application
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.SettingsStore
import com.thepatientzero.yank.data.SyncSeedVault
import com.thepatientzero.yank.data.YankDatabase
import com.thepatientzero.yank.security.AppLockManager
import com.thepatientzero.yank.sync.SyncEngine
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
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

    override fun onCreate() {
        super.onCreate()
        database = YankDatabase.create(this)
        syncVault = SyncSeedVault(this)
        clipRepository = ClipRepository(this, database) { syncVault.activeAccountIdHex() }
        settingsStore = SettingsStore(this)
        appLockManager = AppLockManager(this, settingsStore, applicationScope)
        syncEngine = SyncEngine(this, database, clipRepository, syncVault)
        applicationScope.launch {
            syncEngine.loadPersistedDevices()
            val committedAny = clipRepository.commitAllPendingDeletes()
            if (committedAny && syncEngine.isConnected()) {
                syncEngine.requestBackgroundSync()
            }
        }
        if (syncEngine.isConnected()) {
            syncEngine.schedulePeriodicSync()
        }
    }
}
