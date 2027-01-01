package app.bitrig.swirl.ui.cloud

import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.SmbSecurity
import app.bitrig.swirl.ui.parts.ChoiceRow

/** How an SMB connection is protected: always signed and encrypted where the server can, always encrypted, or a guest share. */
@Composable
internal fun SmbSecurityRow(label: String, value: String, isEnabled: Boolean, change: (String) -> Unit) = ChoiceRow(
  label, SmbSecurity.entries, SmbSecurity.entries.firstOrNull { it.name == value } ?: SmbSecurity.automatic,
  {
    stringResource(
      when (it) {
        SmbSecurity.automatic -> R.string.smb_automatic
        SmbSecurity.encrypted -> R.string.smb_encrypted
        SmbSecurity.guest -> R.string.smb_guest
      },
    )
  },
  isEnabled = isEnabled,
) { change(it.name) }
