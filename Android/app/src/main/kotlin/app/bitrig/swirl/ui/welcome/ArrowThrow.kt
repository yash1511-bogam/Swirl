package app.bitrig.swirl.ui.welcome

import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.cos

/**
 * The gold arrow of the first screen as a thing with weight: it drops in, hangs there and breathes, follows a finger, and falls when it's thrown.
 * Where it is and how fast it goes carry on from one to the next, so nothing ever jumps. The same as App/Views/Intro/ArrowThrow.swift.
 */
class ArrowThrow {
  private enum class Stage { Waiting, Hanging, Held, Falling }
  private var stage = Stage.Waiting

  /** How tall the screen is. Everything goes by it, so that it feels the same on a phone and on a large display. */
  var height = 2_000f
  /** How far it is from where it hangs, in pixels, down being positive. */
  var y = 0f
    private set
  /** In pixels a second. */
  var speed = 0f
    private set
  /** How much longer it is than usual: it gives a little when it's pulled, and more the faster it goes. */
  var stretch = 0f
    private set
  private var stretching = 0f
  /** How long it has hung there. */
  private var hanging = 0f
  /** Where it was when it was taken hold of, and where the finger wants it. */
  private var grip = 0f
  private var finger = 0f

  val isHeld get() = stage == Stage.Held
  val isFalling get() = stage == Stage.Falling
  /** It has come to rest and can be explained. */
  val hasLanded get() = stage != Stage.Waiting && (stage != Stage.Hanging || hanging > 0.9f)
  /** Letting go now makes it fall. */
  val isArmed get() = stage == Stage.Held && finger > reach
  /** It's far enough down for the colours to pour in behind it. */
  val pours get() = stage == Stage.Falling && y > height * 0.2f

  private val reach get() = height * 0.13f

  /** It comes in from above the screen. */
  fun drop() {
    if (stage != Stage.Waiting) return
    y = -height * 0.64f
    speed = 0f
    stage = Stage.Hanging
  }

  /** It's taken hold of where it is, also on its way. */
  fun take() {
    if (stage != Stage.Hanging) return
    grip = y
    finger = y
    stage = Stage.Held
  }

  /** @param pull How far the finger has moved since. */
  fun move(pull: Float) {
    if (stage != Stage.Held) return
    val wanted = grip + pull
    // Down it comes along, exactly under the finger. Up it resists.
    finger = if (wanted > 0 || grip < 0) wanted else -(1 - 1 / (-wanted * 0.55f / (height * 0.1f) + 1)) * height * 0.1f
  }

  /** Where it would come to rest decides, so a short, quick flick is as good as a long pull. Returns whether it falls. */
  fun release(velocity: Float): Boolean {
    if (stage != Stage.Held) return false
    y = finger
    speed = velocity.coerceIn(-height * 4, height * 6)
    if (y + speed * 0.12f > reach && speed > -height * 0.25f) {
      stage = Stage.Falling
      return true
    }
    stage = Stage.Hanging
    hanging = hanging.coerceAtLeast(1f)
    return false
  }

  /** Without a finger, it's tossed up a little and comes down. */
  fun toss() {
    if (stage != Stage.Hanging && stage != Stage.Held) return
    if (stage == Stage.Held) y = finger
    speed = speed.coerceAtMost(0f) - height * 0.62f
    stage = Stage.Falling
  }

  fun advance(time: Float) {
    if (stage == Stage.Waiting || time <= 0) return
    // Small steps, so that it moves the same at every frame rate.
    val steps = ceil(time / 0.004f).toInt().coerceAtLeast(1)
    val step = time / steps
    val before = y
    repeat(steps) {
      when (stage) {
        Stage.Waiting -> return
        Stage.Held -> y = finger
        Stage.Falling -> {
          speed += height * 7.2f * step
          y += speed * step
        }
        Stage.Hanging -> {
          hanging += step
          // It breathes, but only once it has settled.
          val breath = ((hanging - 1.1f).coerceAtLeast(0f) / 1.2f).coerceAtMost(1f)
          val rest = height * 0.009f * breath * (1 - cos((hanging - 1.1f) * 2.6f)) / 2
          speed += ((rest - y) * STIFFNESS * STIFFNESS - speed * 2 * 0.52f * STIFFNESS) * step
          y += speed * step
        }
      }
      val wanted = if (stage == Stage.Held) (y / height * 0.6f).coerceIn(-0.09f, 0.2f) else (abs(speed) / height * 0.085f).coerceAtMost(0.42f)
      stretching += ((wanted - stretch) * 24 * 24 - stretching * 2 * 0.72f * 24) * step
      stretch += stretching * step
    }
    // While it's held, the finger says how fast it goes. A little evened out, because touches don't come as regularly as frames.
    if (stage == Stage.Held) speed += ((y - before) / time - speed) * 0.4f
  }

  private companion object {
    const val STIFFNESS = 10.5f
  }
}
