package app.swirl.bridge

/** For what's tidied up or passed on when nothing can be done about it going wrong. */
internal inline fun quietly(work: () -> Unit) {
  try {
    work()
  } catch (_: Exception) {
  }
}
