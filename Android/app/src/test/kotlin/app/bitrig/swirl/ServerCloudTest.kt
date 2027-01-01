package app.bitrig.swirl

import app.bitrig.swirl.engine.CloudCapabilities
import app.bitrig.swirl.engine.NamedChoice
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.ui.cloud.allowedFor
import org.junit.Assert.assertEquals
import org.junit.Test

/** A server's cloud on the phone: the browser offers only what the service can do and the phone's rights there allow (RemoteKit's Rights.swift). */
class ServerCloudTest {
  private val everything = CloudCapabilities(
    listOf("rename", "move", "copy", "space", "share", "search", "shareFolders", "trash"),
    listOf(NamedChoice("hour", "One hour"), NamedChoice("week", "Seven days")),
  )

  @Test
  fun managingKeepsEverythingTheServiceCanDo() {
    assertEquals(everything, everything.allowedFor(RemoteRight.manage))
  }

  @Test
  fun controllingOnlyLooksIntoTheConnection() {
    val allowed = everything.allowedFor(RemoteRight.control)
    assertEquals(listOf("space", "search", "trash"), allowed.capabilities)
    assertEquals(emptyList<NamedChoice>(), allowed.linkLifetimes)
    assertEquals(false, allowed.canRename || allowed.canMove || allowed.canShare)
    assertEquals(true, allowed.canSearch && allowed.hasSpace)
  }

  @Test
  fun lookingOrAddingOffersNothingThatAsksTheServer() {
    for (right in listOf(RemoteRight.look, RemoteRight.add)) assertEquals(listOf("trash"), everything.allowedFor(right).capabilities)
  }
}
