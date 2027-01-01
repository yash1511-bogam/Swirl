package app.bitrig.swirl.store

import app.bitrig.swirl.R
import app.bitrig.swirl.engine.BatchStarted
import app.bitrig.swirl.engine.CategoriesState
import app.bitrig.swirl.engine.CategoryPreview
import app.bitrig.swirl.engine.CategoryRule
import app.bitrig.swirl.engine.CategorySettings
import app.bitrig.swirl.engine.CategorySuggestion
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.FileSkipRules
import app.bitrig.swirl.engine.TransferCategory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject

/** Categories, their rules, and changes to many transfers at once. The engine keeps them; Docs/MOBILE.md has the methods. */
class CategoryStore(private val context: StoreContext) {
  private val current = MutableStateFlow(CategoriesState())
  val state: StateFlow<CategoriesState> = current

  internal fun apply(state: CategoriesState) {
    current.value = state
  }

  fun category(id: String?) = current.value.settings.category(id)

  private val json get() = EngineClient.json

  fun add(name: String) = context.perform { call("category.add", "name" to name) }
  fun save(category: TransferCategory) = context.perform { call("category.save", "category" to json.encodeToJsonElement(TransferCategory.serializer(), category)) }
  /** Its transfers stay where they are, in none. */
  fun remove(id: String) = context.perform { call("category.remove", "id" to id) }
  fun reorder(id: String, to: Int) = context.perform { call("category.reorder", "id" to id, "to" to to) }

  fun save(rule: CategoryRule) = context.perform { call("category.saveRule", "rule" to json.encodeToJsonElement(CategoryRule.serializer(), rule)) }
  fun removeRule(id: String) = context.perform { call("category.removeRule", "id" to id) }
  /** Rules are tried in their order. */
  fun reorderRule(id: String, to: Int) = context.perform { call("category.reorderRule", "id" to id, "to" to to) }
  fun setFallback(id: String?) = context.perform { call("category.setFallback", "id" to id) }
  fun setSkip(skip: FileSkipRules) = context.perform { call("category.setSkip", "skip" to json.encodeToJsonElement(FileSkipRules.serializer(), skip)) }
  fun replaceAll(settings: CategorySettings) = context.perform { call("category.replace", "settings" to json.encodeToJsonElement(CategorySettings.serializer(), settings)) }

  /** What rules would do with the transfers there are; `settings` tries ones that aren't saved yet. */
  suspend fun preview(settings: CategorySettings? = null, rule: String? = null): List<CategoryPreview> = context.client.call(
    ListSerializer(CategoryPreview.serializer()), "category.preview", "settings" to settings?.let { json.encodeToJsonElement(CategorySettings.serializer(), it) }, "rule" to rule)

  /** What a naming pattern would call these transfers. */
  suspend fun previewName(pattern: String, ids: Collection<String>, category: String? = null): Map<String, String> = context.client.call(
    MapSerializer(String.serializer(), String.serializer()), "category.previewName", "pattern" to pattern, "ids" to ids, "category" to category)

  /** For the add sheet. `files` are what `torrent.inspect` says, and nothing for a link. */
  suspend fun suggest(name: String, trackers: List<String>, files: JsonElement? = null, isPrivate: Boolean? = null): CategorySuggestion =
    context.client.call(CategorySuggestion.serializer(), "category.suggest", "name" to name, "trackers" to trackers, "files" to files, "isPrivate" to isPrivate)

  // Many at once, each with its progress in `state.batches`.

  /** Into a category, or out of theirs with null. With `appliesSettings` they also move to its place and take its limits. */
  fun assign(ids: Collection<String>, category: String?, appliesSettings: Boolean = false) =
    context.perform { call("category.assign", "ids" to ids, "category" to category, "appliesSettings" to appliesSettings) }

  /** `change` is a TransferChange: {category?:{id,appliesSettings}, labels?, addLabels, removeLabels, priority?, limits?:{download,upload}, seeding?:{ratio,minutes}, sequential?, folder?}. */
  fun change(ids: Collection<String>, change: JsonObject) = context.perform { call("category.change", "ids" to ids, "change" to change) }

  /**
   * The same for a screen that follows the batch itself, such as Edit Transfers: its ID, or null when the engine or the server refused it,
   * which is shown then.
   */
  suspend fun startChange(ids: Collection<String>, change: JsonObject): String? = try {
    context.client.call(BatchStarted.serializer(), "category.change", "ids" to ids, "change" to change).batch.ifEmpty { null }
  } catch (e: CancellationException) {
    throw e
  } catch (e: Exception) {
    context.report(Problem(R.string.couldnt_change_transfers, e.localizedMessage ?: e.toString(), (e as? EngineException)?.title))
    null
  }

  fun moveFiles(ids: Collection<String>, folder: String) = context.perform(R.string.couldnt_move) { call("category.moveTransfers", "ids" to ids, "folder" to folder) }
  fun relabel(ids: Collection<String>, adding: List<String> = emptyList(), removing: List<String> = emptyList()) =
    context.perform { call("category.relabel", "ids" to ids, "adding" to adding, "removing" to removing) }
  fun undo(batch: String) = context.perform { call("category.undo", "batch" to batch) }
  fun cancel(batch: String) = context.perform { call("category.cancel", "batch" to batch) }
  /** Forgets what went wrong after they finished, once it was read. */
  fun dismissProblems(ids: Collection<String>) = context.perform { call("category.dismiss", "ids" to ids) }
}
