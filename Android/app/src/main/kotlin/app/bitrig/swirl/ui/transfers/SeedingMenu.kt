package app.bitrig.swirl.ui.transfers

import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MenuItem

/**
 * The switch for super seeding in a transfer's menu, for what's complete and kept on this device. It's on while the transfers super seed
 * whenever they're the only seed: by the person's choice, or by the rule on the Queue page.
 */
@Composable
internal fun SuperSeedingItem(app: AppModel, chosen: List<Torrent>, ids: Set<String>, close: () -> Unit) {
  if (chosen.isEmpty() || chosen.any { !it.isComplete || it.destination != null }) return
  val haptics = LocalHaptics.current
  val isOn = chosen.all { it.superSeeds }
  MenuItem(R.drawable.ic_arrow_circle_up, stringResource(R.string.super_seeding), isOn) {
    haptics.switched(!isOn)
    app.transfers.setSuperSeeding(ids, !isOn)
    close()
  }
}
