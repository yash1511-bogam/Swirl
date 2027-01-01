package app.bitrig.swirl

import app.bitrig.swirl.engine.CategoryPlace
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TransferCategory
import app.bitrig.swirl.ui.categories.EditLine
import app.bitrig.swirl.ui.categories.EditPart
import app.bitrig.swirl.ui.categories.LabelChoice
import app.bitrig.swirl.ui.categories.MAXIMUM_LABEL_LENGTH
import app.bitrig.swirl.ui.categories.TransferEdit
import app.bitrig.swirl.ui.categories.folderName
import app.bitrig.swirl.ui.categories.isSameFolder
import app.bitrig.swirl.ui.categories.preview
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Edit Transfers: what's sent to the engine as a TransferChange, and what What Changes says it would do. */
class EditTransfersTest {
  private val films = TransferCategory("films", "Films", place = CategoryPlace(folder = "/storage/emulated/0/Films"), unfinishedFolder = "/storage/emulated/0/Unfinished")
  private val finished = Torrent("a", "Alpha", savePath = "/storage/emulated/0/Download", labels = listOf("Linux"), category = "films", isComplete = true, priority = 4)
  private val inCloud = Torrent("b", "Beta", savePath = "/storage/emulated/0/Download", destination = "account/Backups", isSequential = true)
  private val unfinished = Torrent("c", "Gamma", savePath = "/storage/emulated/0/Films/", labels = listOf("old", "Linux"), downloadLimit = 1024)
  private val chosen = listOf(finished, inCloud, unfinished)

  private fun empty(): JsonObject = buildJsonObject {
    put("addLabels", JsonArray(emptyList()))
    put("removeLabels", JsonArray(emptyList()))
  }

  @Test
  fun nothingChosenChangesNothing() {
    val edit = TransferEdit()
    assertTrue(edit.isEmpty)
    assertEquals(empty(), edit.json())
    assertEquals(emptyList<EditLine>(), edit.preview(chosen, listOf(films)))
  }

  @Test
  fun categoryIsOutOrInWithItsSettings() {
    assertEquals(JsonObject(emptyMap()), TransferEdit(category = "").json()["category"])
    val into = TransferEdit(category = "films", appliesSettings = true).json()["category"]
    assertEquals(buildJsonObject {
      put("id", "films")
      put("appliesSettings", true)
    }, into)
    assertEquals(listOf(EditLine(EditPart.Category, 1)), TransferEdit(category = "").preview(chosen, listOf(films)))
    assertEquals(listOf(EditLine(EditPart.Category, 2)), TransferEdit(category = "films").preview(chosen, listOf(films)))
  }

  @Test
  fun aCategoryWithItsPlaceMovesOnlyWhatIsHereAndElsewhere() {
    val lines = TransferEdit(category = "films", appliesSettings = true).preview(chosen, listOf(films))
    // Every one takes its settings again. The finished one goes to its place, the unfinished one to its folder for unfinished files,
    // and the one in the cloud stays there.
    assertEquals(listOf(EditLine(EditPart.Category, 3), EditLine(EditPart.Place, 2)), lines)
    // A folder that's chosen as well is where they go instead.
    val both = TransferEdit(category = "films", appliesSettings = true, folder = "/storage/emulated/0/Download").preview(chosen, listOf(films))
    assertEquals(listOf(EditLine(EditPart.Category, 3), EditLine(EditPart.Folder, 1)), both)
  }

  @Test
  fun labelsAreTrimmedShortenedAndSorted() {
    val long = "x".repeat(MAXIMUM_LABEL_LENGTH + 20)
    val edit = TransferEdit().withLabel("  linux ", LabelChoice.Add).withLabel("Archive", LabelChoice.Add).withLabel(long, LabelChoice.Add)
      .withLabel("old", LabelChoice.Remove).withLabel("   ", LabelChoice.Add)
    assertEquals(listOf("Archive", "linux", "x".repeat(MAXIMUM_LABEL_LENGTH)), edit.adding)
    assertEquals(listOf("old"), edit.removing)
    assertFalse(edit.isEmpty)
    // No Change takes a label's choice away again.
    assertEquals(listOf("Archive", "linux"), edit.withLabel(long, LabelChoice.Keep).adding)
    val json = edit.json()
    assertEquals(JsonArray(listOf("Archive", "linux", "x".repeat(MAXIMUM_LABEL_LENGTH)).map { JsonPrimitive(it) }), json["addLabels"])
    assertEquals(JsonArray(listOf(JsonPrimitive("old"))), json["removeLabels"])
    val counted = TransferEdit().withLabel("Linux", LabelChoice.Add).withLabel("old", LabelChoice.Remove).preview(chosen, emptyList())
    assertEquals(listOf(EditLine(EditPart.Add, 1), EditLine(EditPart.Remove, 1)), counted)
  }

  @Test
  fun limitsAndGoalsStayWithinWhatTheEngineTakes() {
    val edit = TransferEdit(changesLimits = true, downloadLimit = 10, uploadLimit = null, changesGoals = true, ratio = 0.0, minutes = 5)
    val json = edit.json()
    assertEquals(buildJsonObject { put("download", 1024) }, json["limits"])
    assertEquals(buildJsonObject {
      put("ratio", 0.1)
      put("minutes", 60)
    }, json["seeding"])
    // No limits and no goals: both are sent, empty.
    val none = TransferEdit(changesLimits = true, changesGoals = true, ratio = null).json()
    assertEquals(JsonObject(emptyMap()), none["limits"])
    assertEquals(JsonObject(emptyMap()), none["seeding"])
    assertEquals(listOf(EditLine(EditPart.Limits, 1), EditLine(EditPart.Goals, 0)), TransferEdit(changesLimits = true, changesGoals = true, ratio = null).preview(chosen, emptyList()))
  }

  @Test
  fun priorityOrderAndFolder() {
    val edit = TransferEdit(priority = 4, sequential = true, folder = "/storage/emulated/0/Films")
    val json = edit.json()
    assertEquals(JsonPrimitive(4), json["priority"])
    assertEquals(JsonPrimitive(true), json["sequential"])
    assertEquals(JsonPrimitive("/storage/emulated/0/Films"), json["folder"])
    assertNull(json["category"])
    // The one already there and the one in the cloud keep their place.
    assertEquals(listOf(EditLine(EditPart.Priority, 2), EditLine(EditPart.Sequential, 2), EditLine(EditPart.Folder, 1)), edit.preview(chosen, emptyList()))
  }

  @Test
  fun foldersAreComparedWithoutTheirLastSlash() {
    assertTrue(isSameFolder("/storage/emulated/0/Films/", "/storage/emulated/0/Films"))
    assertTrue(isSameFolder("/", "/"))
    assertFalse(isSameFolder("/storage/emulated/0/Films", "/storage/emulated/0/Film"))
    assertEquals("Films", folderName("/storage/emulated/0/Films/"))
    assertEquals("/", folderName("/"))
  }
}
