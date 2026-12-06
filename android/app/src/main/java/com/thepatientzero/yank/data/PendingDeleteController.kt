// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.util.Log
import com.thepatientzero.yank.sync.SyncEngine
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

data class PendingDeleteBatch(
    val ids: Set<String> = emptySet(),
    val generation: Long = 0L,
    val commitFailed: Boolean = false,
)

class PendingDeleteController(
    private val repository: ClipRepository,
    private val syncEngine: SyncEngine,
    private val scope: CoroutineScope,
) {
    private val mutex = Mutex()
    private val _batch = MutableStateFlow(PendingDeleteBatch())
    val batch: StateFlow<PendingDeleteBatch> = _batch.asStateFlow()
    private var timerJob: Job? = null

    suspend fun stageDelete(ids: Set<String>): Int {
        if (ids.isEmpty()) return 0
        return mutex.withLock {
            val marked = repository.markPendingDeleteMany(ids)
            if (marked.isEmpty()) return@withLock 0
            val nextIds = _batch.value.ids + marked
            val nextGen = _batch.value.generation + 1L
            _batch.value = PendingDeleteBatch(nextIds, nextGen)
            timerJob?.cancel()
            timerJob = scope.launch {
                delay(UNDO_WINDOW_MS)
                commitGeneration(nextGen)
            }
            marked.size
        }
    }

    suspend fun undo(): Int {
        return mutex.withLock {
            timerJob?.cancel()
            timerJob = null
            val idsToRestore = _batch.value.ids
            if (idsToRestore.isEmpty()) return@withLock 0
            val restored = try {
                repository.cancelPendingDeleteMany(idsToRestore)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                val currentGen = _batch.value.generation
                timerJob = scope.launch {
                    delay(UNDO_WINDOW_MS)
                    commitGeneration(currentGen)
                }
                throw error
            }
            _batch.value = PendingDeleteBatch(emptySet(), _batch.value.generation + 1L)
            restored
        }
    }

    fun retryCommit() {
        scope.launch {
            val generation = mutex.withLock {
                val current = _batch.value
                if (!current.commitFailed || current.ids.isEmpty()) null else current.generation
            } ?: return@launch
            commitGeneration(generation)
        }
    }

    suspend fun clearPendingState() {
        mutex.withLock {
            timerJob?.cancel()
            timerJob = null
            if (_batch.value.ids.isNotEmpty()) {
                _batch.value = PendingDeleteBatch(emptySet(), _batch.value.generation + 1L)
            }
        }
    }

    suspend fun commitOrphanedDeletesOnStartup() {
        val synced = mutex.withLock {
            if (_batch.value.ids.isNotEmpty()) return@withLock false
            repository.commitAllPendingDeletes()
        }
        if (synced && syncEngine.isConnected()) {
            syncEngine.requestBackgroundSync()
        }
    }

    private suspend fun commitGeneration(expectedGen: Long) {
        mutex.withLock {
            val current = _batch.value
            if (current.generation != expectedGen || current.ids.isEmpty()) return
            timerJob = null
            val synced = try {
                repository.commitPendingDeleteMany(current.ids)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(TAG, "Failed to commit pending clip deletes: ${error.message}", error)
                _batch.value = current.copy(
                    generation = current.generation + 1L,
                    commitFailed = true,
                )
                return@withLock
            }
            _batch.value = PendingDeleteBatch(emptySet(), current.generation + 1L)
            if (synced) {
                syncEngine.requestBackgroundSync()
            }
        }
    }

    companion object {
        private const val TAG = "YankPendingDelete"
        const val UNDO_WINDOW_MS = 10_000L
    }
}
