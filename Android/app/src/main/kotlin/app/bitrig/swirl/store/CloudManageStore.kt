package app.bitrig.swirl.store

import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudCapabilities
import app.bitrig.swirl.engine.CloudItem
import app.bitrig.swirl.engine.CloudItems
import app.bitrig.swirl.engine.CloudLink
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.CloudSpace
import app.bitrig.swirl.engine.CopyOutcome
import app.bitrig.swirl.engine.SyncState
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/**
 * Renaming, moving, copying, links, searching and the free space of the cloud browser, and folders kept in step with cloud
 * folders: the engine's `cloud.` and `sync.` methods, and its `sync` event.
 */
class CloudManageStore(private val context: StoreContext) {
  private val current = MutableStateFlow(SyncState())
  val sync: StateFlow<SyncState> = current

  internal fun apply(state: SyncState) { current.value = state }

  suspend fun capabilities(account: String): CloudCapabilities =
    context.client.call(CloudCapabilities.serializer(), "cloud.capabilities", "id" to account)

  suspend fun rename(account: String, path: String, name: String): CloudItem =
    context.client.call(CloudItem.serializer(), "cloud.rename", "id" to account, "path" to path, "name" to name)

  suspend fun move(account: String, paths: List<String>, folder: String): List<CloudItem> =
    context.client.call(CloudItems.serializer(), "cloud.move", "id" to account, "paths" to paths, "folder" to folder).items

  /** At the service where it can, and otherwise through this device, as uploads to `to`. */
  suspend fun copy(account: String, paths: List<String>, to: CloudLocation): CopyOutcome =
    context.client.call(CopyOutcome.serializer(), "cloud.copy", "id" to account, "paths" to paths, "to" to mapOf("account" to to.account, "path" to to.path))

  suspend fun space(account: String): CloudSpace = context.client.call(CloudSpace.serializer(), "cloud.space", "id" to account)

  /** @param lifetime One of the connection's `linkLifetimes`, or null for the service's usual link. */
  suspend fun shareLink(account: String, path: String, lifetime: String?): String =
    context.client.call(CloudLink.serializer(), "cloud.share", "id" to account, "path" to path, "lifetime" to lifetime).url

  suspend fun search(account: String, folder: String, text: String): List<CloudItem> =
    context.client.call(CloudItems.serializer(), "cloud.search", "id" to account, "path" to folder, "text" to text).items

  /** @param direction "upload" or "download". @param schedule "manual", "hourly", "everySixHours" or "daily". */
  fun addSync(
    folder: String, to: CloudLocation, direction: String, replacesChanged: Boolean, mirrorsDeletions: Boolean, includesHidden: Boolean, schedule: String,
  ) = context.perform(R.string.couldnt_keep_in_step) {
    call(
      "sync.add", "folder" to folder, "id" to to.account, "path" to to.path, "direction" to direction, "replacesChanged" to replacesChanged,
      "mirrorsDeletions" to mirrorsDeletions, "includesHidden" to includesHidden, "schedule" to schedule)
  }

  fun updateSync(id: String, replacesChanged: Boolean? = null, mirrorsDeletions: Boolean? = null, includesHidden: Boolean? = null, schedule: String? = null) =
    context.perform(R.string.couldnt_keep_in_step) {
      call(
        "sync.update", "sync" to id, "replacesChanged" to replacesChanged, "mirrorsDeletions" to mirrorsDeletions, "includesHidden" to includesHidden,
        "schedule" to schedule)
    }

  /** Forgets it. Nothing is deleted on either side. */
  fun removeSync(id: String) = context.perform(R.string.couldnt_keep_in_step) { call("sync.remove", "sync" to id) }
  fun preview(id: String) = context.perform(R.string.couldnt_keep_in_step) { call("sync.preview", "sync" to id) }
  /** @param confirmed The person said yes to replacing and deleting what the plan shows. Without that, only copies go. */
  fun run(id: String, confirmed: Boolean) = context.perform(R.string.couldnt_keep_in_step) { call("sync.run", "sync" to id, "confirmed" to confirmed) }
  fun cancel(id: String) = context.perform { call("sync.cancel", "sync" to id) }
}
