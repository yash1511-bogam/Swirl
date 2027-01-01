package app.bitrig.swirl.ui.settings

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.StepperRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.readable

/**
 * How many peers each transfer uploads to at once, on the Connection page: Automatic opens more slots than the set number
 * while the line has room for them; otherwise that number is the most (UploadSlots.swift in the engine).
 */
@Composable
fun UploadSlotsGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val note =
    if (settings.uploadSlotsAutomatic) stringResource(R.string.upload_slots_automatic_note) + "\n\n" + stringResource(R.string.upload_slots_mobile_note)
    else stringResource(R.string.upload_slots_fixed_note)
  Group(Modifier.readable(), stringResource(R.string.upload_slots_section), note) {
    row { SwitchRow(stringResource(R.string.automatic_upload_slots), settings.uploadSlotsAutomatic) { app.settings.set(EngineSettings::uploadSlotsAutomatic, it) } }
    row { StepperRow(stringResource(R.string.upload_slots), settings.uploadSlots, 1..50) { app.settings.set(EngineSettings::uploadSlots, it) } }
  }
}
