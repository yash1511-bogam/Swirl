package app.bitrig.swirl.ui.media

import android.graphics.Bitmap
import androidx.compose.animation.Crossfade
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.system.Thumbnails
import app.bitrig.swirl.ui.theme.LocalTones
import app.bitrig.swirl.ui.theme.isMaterial

/**
 * A picture of a video or song, or an icon until there is one.
 * @param corner How round it is in Swirl's own look.
 */
@Composable
fun Thumbnail(address: String?, file: String?, isAudio: Boolean, width: Dp, modifier: Modifier = Modifier, hasSymbol: Boolean = true, corner: Dp = 12.dp) {
  val isMaterial = isMaterial
  val context = LocalContext.current
  val picture by produceState<Bitmap?>(Thumbnails.ready(address, file), address, file) {
    if (value == null) value = Thumbnails.load(context, address, file)
  }
  Box(
    modifier.size(width, width * 9 / 16).clip(if (isMaterial) MaterialTheme.shapes.medium else RoundedCornerShape(corner))
      .background(if (isMaterial) MaterialTheme.colorScheme.secondaryContainer else LocalTones.current.well), Alignment.Center) {
    Crossfade(picture, label = "picture") { shown ->
      if (shown != null) Image(shown.asImageBitmap(), null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
      else Box(Modifier.fillMaxSize(), Alignment.Center) {
        if (hasSymbol) Icon(painterResource(if (isAudio) R.drawable.ic_music else R.drawable.ic_movie), null, Modifier.size(width * 0.28f), if (isMaterial) MaterialTheme.colorScheme.onSecondaryContainer else MaterialTheme.colorScheme.onSurfaceVariant)
      }
    }
  }
}
