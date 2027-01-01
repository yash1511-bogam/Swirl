package app.bitrig.swirl.ui.media

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudProvider
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.parts.Toggle

/** Whether a connection of this service loads a file from its address itself, as `CloudDownloadPlaces.fetchingServices` says in the engine. */
internal val CloudProvider.fetchesByItself: Boolean get() = this == CloudProvider.azure

/**
 * "Let the service fetch it" in the card for web downloads, in both looks, where they go to a cloud connection whose service loads a
 * file from its address itself: the file goes from the website to the service, and this phone's connection isn't used. A shown server's
 * connections are the server's, which the cloud's state has then.
 */
@Composable
internal fun ServiceFetchRow(app: AppModel, draft: WebDraft, place: SaveLocation) {
  val cloud by app.swirl.cloud.state.collectAsStateWithLifecycle()
  val location = (place as? SaveLocation.Cloud)?.location ?: return
  // One that encrypts its files, on this phone or on the shown server, gets the bytes: the service would keep what it loaded as it is.
  val account = cloud.accounts.firstOrNull { it.id == location.account }?.takeIf { it.encryption == null } ?: return
  val service = account.provider.takeIf { it.fetchesByItself } ?: return
  val haptics = LocalHaptics.current
  Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
    Row(
      Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).toggleable(draft.serviceFetches, role = Role.Switch) {
        draft.serviceFetches = it
        haptics.switched(it)
      }.heightIn(min = 48.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
      Text(stringResource(R.string.web_service_fetches), Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
      Toggle(draft.serviceFetches, null)
    }
    Note(stringResource(R.string.web_service_fetches_note, service.title))
  }
}
