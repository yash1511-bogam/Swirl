package app.bitrig.swirl

import app.bitrig.swirl.engine.BackupAccount
import app.bitrig.swirl.engine.BackupConnection
import app.bitrig.swirl.engine.BackupPreview
import app.bitrig.swirl.engine.FolderMapping
import app.bitrig.swirl.engine.ImportScan
import app.bitrig.swirl.engine.ImportedCategory
import app.bitrig.swirl.engine.TransferCategory
import app.bitrig.swirl.system.BackupFiles
import app.bitrig.swirl.ui.backup.MoveInDraft
import app.bitrig.swirl.ui.backup.NEW_CATEGORY
import app.bitrig.swirl.ui.backup.RestoreDraft
import app.bitrig.swirl.ui.backup.accountChoices
import app.bitrig.swirl.ui.backup.choices
import app.bitrig.swirl.ui.backup.mappings
import app.bitrig.swirl.ui.backup.opened
import app.bitrig.swirl.ui.backup.scanned
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.Calendar
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the Backup & Moving page chooses before the engine restores, moves in or writes anything. */
class BackupTest {
  private val preview = BackupPreview(
    token = "t", folders = listOf("/Users/sam/Downloads", "D:\\Films"), suggestions = listOf(FolderMapping("/Users/sam/Downloads", "/storage/emulated/0/Download/Swirl")),
    accounts = listOf(BackupAccount("here", isHere = true), BackupAccount("along", comesAlong = true), BackupAccount("missing")),
    connections = listOf(BackupConnection("along", "Backblaze B2")), hasSettings = true, categoryCount = 2, feedCount = 0, ruleCount = 1)

  @Test fun opensWithWhatSwirlFound() {
    val draft = RestoreDraft(File("/cache/backup.swirlbackup"), needsPassword = true, isWrongPassword = true).opened(preview)
    assertFalse(draft.needsPassword)
    assertFalse(draft.isWrongPassword)
    assertTrue(draft.settings)
    // Rules come back with the feeds, even without a feed of their own.
    assertTrue(draft.feeds)
    assertTrue(draft.connections)
    assertEquals(listOf(FolderMapping("/Users/sam/Downloads", "/storage/emulated/0/Download/Swirl")), draft.mappings())
  }

  @Test fun mapsOnlyTheFoldersThatWereChosen() {
    val draft = RestoreDraft(File("/cache/b"), preview = preview, folders = mapOf("D:\\Films" to "/storage/emulated/0/Movies", "/Users/sam/Downloads" to "", "/elsewhere" to "/x"))
    // An empty choice, and folders the backup doesn't have, aren't sent.
    assertEquals(listOf(FolderMapping("D:\\Films", "/storage/emulated/0/Movies")), draft.mappings())
  }

  @Test fun savesWhatHasNoConnectionHereOnThisDevice() {
    val draft = RestoreDraft(File("/cache/b")).opened(preview)
    // The one that comes along with its keys needs nothing, unless the connections stay out.
    assertEquals(mapOf("missing" to ""), draft.accountChoices())
    assertEquals(mapOf("along" to "", "missing" to ""), draft.copy(connections = false).accountChoices())
    assertEquals(mapOf("missing" to "mine"), draft.copy(accounts = draft.accounts + ("missing" to "mine")).accountChoices())
  }

  @Test fun bringsInTheOtherAppsCategories() {
    val scan = ImportScan(
      token = "s", client = "qBittorrent", folders = listOf("/home/sam/Downloads"), suggestions = listOf(FolderMapping("/home/sam/Downloads", "/storage/emulated/0/Download/Swirl")),
      categories = listOf(ImportedCategory("films", 2), ImportedCategory("Linux", 1)))
    val draft = MoveInDraft(File("/cache/import")).scanned(scan, listOf(TransferCategory("c1", "Films")))
    assertNull(draft.folder)
    // A Swirl category of the same name takes them; the others get one of their own.
    assertEquals(mapOf("films" to "c1", "Linux" to NEW_CATEGORY), draft.categories)
    val choices = draft.choices(mapOf("Linux" to "c2"))
    assertEquals(mapOf("films" to "c1", "Linux" to "c2"), choices.categories)
    assertEquals(listOf(FolderMapping("/home/sam/Downloads", "/storage/emulated/0/Download/Swirl")), choices.folders)
    assertFalse(choices.keepsStates)
    assertEquals("quick", choices.check)
    // Before they're made, and for none, nothing is sent for them.
    assertEquals(mapOf("films" to "c1"), draft.copy(categories = draft.categories + ("films" to "c1")).choices().categories)
    assertEquals(emptyMap<String, String>(), draft.copy(categories = mapOf("films" to "", "Linux" to NEW_CATEGORY)).choices().categories)
    assertEquals("full", draft.copy(checksFully = true, keepsStates = true).choices().check)
  }

  @Test fun namesFromStrangersStayInTheirFolder() {
    assertEquals("a_b", BackupFiles.safeName("a/b"))
    assertEquals("_etc_passwd", BackupFiles.safeName("/etc/passwd"))
    assertNull(BackupFiles.safeName(".."))
    assertNull(BackupFiles.safeName("."))
    assertNull(BackupFiles.safeName("  "))
    assertNull(BackupFiles.safeName(null))
    assertEquals("resume.dat", BackupFiles.safeName("resume.dat\u0000"))
    assertEquals(200, BackupFiles.safeName("x".repeat(1_000))?.length)
  }

  @Test fun copiesNoMoreThanItsLimit() {
    val out = ByteArrayOutputStream()
    assertEquals(10L, BackupFiles.copy(ByteArrayInputStream(ByteArray(10)), out, 10))
    assertEquals(10, out.size())
    assertThrows(BackupFiles.TooLarge::class.java) { BackupFiles.copy(ByteArrayInputStream(ByteArray(11)), ByteArrayOutputStream(), 10) }
  }

  @Test fun namesABackupByItsDay() {
    val day = Calendar.getInstance().apply { set(2026, Calendar.MARCH, 29, 9, 5) }.time
    assertEquals("Swirl Backup 2026-03-29 09.05.swirlbackup", BackupFiles.backupName(day))
  }
}
