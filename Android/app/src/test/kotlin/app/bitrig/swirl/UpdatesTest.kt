package app.bitrig.swirl

import app.bitrig.swirl.system.Updates
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Nothing replaces this version with an older one or the same one, by the same rules for what's newer as `SwirlRelease` on Apple's systems. */
class UpdatesTest {
  private fun release(tag: String, build: Int?): String {
    val notes = build?.let { "\"What's new\\n\\n<!-- build $it -->\"" } ?: "null"
    return """{"tag_name":"$tag","body":$notes,"assets":[{"name":"Swirl-$tag-android.apk","browser_download_url":"https://github.com/owner/Swirl/releases/download/$tag/Swirl.apk"}]}"""
  }

  private fun newest(vararg releases: String) = Updates.newest("[${releases.joinToString(",")}]")

  @Test fun onlyAHigherBuildIsNewer() {
    val release = newest(release("v0.30", 30))!!
    assertTrue(Updates.isNewer(release, "0.29", 29))
    assertFalse(Updates.isNewer(release, "0.30", 30))
    assertFalse(Updates.isNewer(release, "0.31", 31))
    // The version doesn't count against the build: it went from 1.0 down to 0.17.
    assertTrue(Updates.isNewer(release, "1.0", 16))
    assertFalse(Updates.isNewer(newest(release("v1.0", 16))!!, "0.30", 30))
    assertFalse(Updates.isNewer(newest(release("v9.9.9", 29))!!, "0.30", 30))
  }

  /** What can't be shown to be newer isn't offered at all. */
  @Test fun releasesWithoutABuildAreLeftOut() {
    assertNull(newest(release("v1.5", null)))
    assertNull(newest(release("v0.30", 0)))
    assertNull(newest(release("latest", 40)))
    assertNull(newest("""{"tag_name":"v0.30","body":"<!-- build 99999999999999999999 -->","assets":[{"name":"Swirl.apk","browser_download_url":"https://example.org/a.apk"}]}"""))
    assertEquals(listOf(31, 29), Updates.all("[${release("v2.0", null)},${release("v0.29", null)},${release("v3.1", 31)}]").map { it.build })
  }

  /** A downloaded file has to be Swirl, of a higher version code, and from the same maker, before Android is asked to install it. */
  @Test fun aFileReplacesThisVersionOnlyIfItsNewerSwirlFromTheSameMaker() {
    val own = "app.bitrig.swirl"
    val key = setOf("308201e4a003")
    assertNull(Updates.refusal(own, 31, own, 30, key, key))
    assertNull(Updates.refusal(own, 31, own, 30, emptySet(), emptySet()))
    assertEquals(R.string.update_damaged, Updates.refusal(own, 30, own, 30, key, key))
    assertEquals(R.string.update_damaged, Updates.refusal(own, 29, own, 30, key, key))
    assertEquals(R.string.update_damaged, Updates.refusal(own, 0, own, 30, emptySet(), emptySet()))
    assertEquals(R.string.update_damaged, Updates.refusal("app.bitrig.swirl.other", 31, own, 30, key, key))
    assertEquals(R.string.update_damaged, Updates.refusal(null, 31, own, 30, key, key))
    assertEquals(R.string.update_other_key, Updates.refusal(own, 31, own, 30, key, setOf("308201e4a004")))
  }
}
