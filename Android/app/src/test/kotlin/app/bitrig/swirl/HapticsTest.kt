package app.bitrig.swirl

import app.bitrig.swirl.feel.Haptic
import app.bitrig.swirl.feel.HapticKind
import app.bitrig.swirl.feel.HapticRules
import app.bitrig.swirl.feel.HapticSettings
import app.bitrig.swirl.feel.HapticStrength
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HapticsTest {
  private val all = HapticSettings()

  @Test fun everyKindCanBeTurnedOffByItself() {
    for (kind in HapticKind.entries) {
      val settings = all.with(kind, false)
      Haptic.entries.forEach { haptic ->
        val played = HapticRules().decide(haptic, settings, true, 0)
        if (haptic.kind == kind) assertNull(haptic.name, played) else assertNotNull(haptic.name, played)
      }
      assertEquals(all, settings.with(kind, true))
    }
  }

  @Test fun nothingIsPlayedWhenOffOrInTheBackground() {
    Haptic.entries.forEach {
      assertNull(HapticRules().decide(it, all.copy(isOn = false), true, 0))
      assertNull(HapticRules().decide(it, all, false, 0))
    }
  }

  @Test fun strengthScalesAndIsNeverNothing() {
    val played = HapticStrength.entries.map { HapticRules().decide(Haptic.Land, all.copy(strength = it), true, 0)!! }
    assertTrue(played[0] < played[1] && played[1] < played[2])
    assertEquals(1f, played[2], 0f)
    assertEquals(0.05f, HapticRules().decide(Haptic.Land, all, true, 0, 0.01f)!!, 0.001f)
  }

  @Test fun resultsThatComeTogetherAreFeltOnce() {
    val rules = HapticRules()
    assertNotNull(rules.decide(Haptic.Success, all, true, 1_000))
    assertNull(rules.decide(Haptic.Success, all, true, 1_300))
    assertNull(rules.decide(Haptic.Success, all, true, 2_100))
    assertNotNull(rules.decide(Haptic.Success, all, true, 1_000 + HapticRules.TOGETHER))
  }

  @Test fun somethingWorseIsStillFelt() {
    val rules = HapticRules()
    assertNotNull(rules.decide(Haptic.Success, all, true, 1_000))
    assertNotNull(rules.decide(Haptic.Failure, all, true, 1_100))
    assertNull(rules.decide(Haptic.Success, all, true, 1_200))
    assertNull(rules.decide(Haptic.Failure, all, true, 1_300))
  }

  @Test fun oneTouchGivesOneAnswer() {
    val rules = HapticRules()
    assertNotNull(rules.decide(Haptic.Swap, all, true, 1_000))
    assertNull(rules.decide(Haptic.Land, all, true, 1_010))
    assertNotNull(rules.decide(Haptic.Land, all, true, 1_000 + HapticRules.ONE_TOUCH))
    // A result isn't lost to the touch that caused it.
    assertNotNull(rules.decide(Haptic.Success, all, true, 1_040))
  }

  @Test fun whatIsNotPlayedDoesntHoldBackWhatFollows() {
    val rules = HapticRules()
    assertNull(rules.decide(Haptic.Success, all, false, 1_000))
    assertNotNull(rules.decide(Haptic.Success, all, true, 1_050))
  }
}
