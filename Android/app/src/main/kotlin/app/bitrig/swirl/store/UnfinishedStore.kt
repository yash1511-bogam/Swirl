package app.bitrig.swirl.store

import app.bitrig.swirl.engine.UnfinishedState
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** Uploads that were begun at the services and never finished, whose parts the services keep until they're removed. */
class UnfinishedStore(private val context: StoreContext) {
  private val current = MutableStateFlow(UnfinishedState())
  val state: StateFlow<UnfinishedState> = current

  internal fun apply(state: UnfinishedState) { current.value = state }

  /** What Swirl's own notes know of a connection, without asking its service. */
  fun remember(account: String) = context.perform { call("unfinished.remember", "id" to account) }
  /** Asks the service what it keeps. */
  fun look(account: String) = context.perform { call("unfinished.look", "id" to account) }
  /** Opens the list of a connection, and asks its service. */
  fun review(account: String) = context.perform { call("unfinished.review", "id" to account) }
  fun close() = context.perform { call("unfinished.close") }
  fun remove(account: String, upload: String) = context.perform { call("unfinished.remove", "id" to account, "upload" to upload) }
  /** Removes all of those Swirl began. Others may belong to apps that are still sending them. */
  fun removeSwirls(account: String) = context.perform { call("unfinished.removeSwirls", "id" to account) }
}
