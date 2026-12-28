package app.bitrig.swirl.ui.shell

import androidx.compose.runtime.Immutable
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.coerceAtLeast
import androidx.compose.ui.unit.coerceAtMost
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.min
import app.bitrig.swirl.ui.theme.Fold
import app.bitrig.swirl.ui.theme.table

// Where everything is in a window. Nothing asks which device it is or which way it's turned: only how large the window is, where it
// folds, and which hand holds it. The start and the end are those of the layout, so what's on the right is at the start of an Arabic one.

/** How the sections are reached. */
enum class Tabs {
  /** Over the whole width, as on a phone, with the speeds and the + button in a row above them. */
  Bar,
  /** In one row with the speeds and the + button, on the side of the hand. */
  Row,
  /** Upright in the lower corner on the side of the hand, beside the pages of a foldable that's open. */
  Strip,
  /** At the top of a tablet. */
  Top,
  /** In the sidebar of a large one. */
  Sidebar,
}

/**
 * Two pages beside each other, or one above the other.
 * @property first How far the first one reaches.
 * @property hinge What's lost between the two.
 * @property isOnFold Whether they meet at a fold, which nothing runs across then.
 */
@Immutable
data class Sides(val isUpright: Boolean, val first: Dp, val hinge: Dp = 0.dp, val isOnFold: Boolean = false, val isHalfOpen: Boolean = false)

/**
 * @property isLow A phone on its side.
 * @property wide How wide everything beside the sidebar is.
 * @property sidebar How wide the sidebar is, if it's there.
 * @property origin Where the rest begins.
 */
@Immutable
data class Plan(val tabs: Tabs, val sides: Sides?, val wide: Dp, val isWide: Boolean, val isLow: Boolean, val canHaveSidebar: Boolean, val sidebar: Dp, val origin: Dp)

/** How wide the upright bar with the sections is, and how tall: each of the five can be touched on 50. */
val stripWidth = rowHeight
val stripHeight = 258.dp
/** What it takes from the pages, which end 12 before it. */
val stripRoom = stripWidth + 12.dp

/** A page beside the list where there's no fold to go by. */
private val panelWidth = 390.dp
/** What a list and a page beside it need. */
private val panesLeast = 740.dp
/** The least that's left for what's on one side of a fold, beside it and above it. */
private val sideLeast = 240.dp
private val halfLeast = 300.dp

/**
 * @param isHandAtEnd Whether the hand is where lines end, rather than where they begin.
 * @param wantsSidebar Whether the sidebar is there if it can be.
 */
fun plan(width: Dp, height: Dp, folds: List<Fold>, isFoldable: Boolean, isHandAtEnd: Boolean, wantsSidebar: Boolean = false, startInset: Dp = 0.dp, endInset: Dp = 0.dp): Plan {
  // A phone on its side is as wide as a small tablet, and so is the outside of a wide foldable. They're still phones.
  val isWide = width >= 600.dp && height >= 500.dp
  val isLow = !isWide && (width >= 560.dp || height < 480.dp)
  // Nothing runs from top to bottom across the fold of one that stands like a laptop.
  val canHaveSidebar = isWide && width >= 1040.dp && folds.table == null
  // On a device that folds twice, the sidebar, the list and the transfer have a part each.
  val side = folds.firstOrNull { it.isUpright && it.start in 260.dp..400.dp }?.start ?: sidebarWidth
  val sidebar = if (canHaveSidebar && wantsSidebar) side else 0.dp
  // Where the sidebar ends at a fold, both sides keep away from it.
  val origin = if (sidebar > 0.dp && folds.any { it.isUpright && it.start == side }) sidebar + foldMargin - pageMargin else sidebar
  val wide = width - origin
  fun with(tabs: Tabs, sides: Sides?) = Plan(tabs, sides, wide, isWide, isLow, canHaveSidebar, sidebar, origin)

  val row = if (fitsInOneRow(width - startInset - endInset)) Tabs.Row else Tabs.Bar
  val table = folds.table?.takeIf { it.start >= halfLeast && it.after >= halfLeast }
  if (table != null) return with(row, Sides(false, table.start, table.hinge, isOnFold = true, isHalfOpen = true))
  if ((isFoldable && isWide) || folds.any { it.isUpright && it.isHalfOpen }) {
    val before = (if (sidebar > 0.dp) 0.dp else startInset) + pageMargin + if (isHandAtEnd) 0.dp else stripRoom
    val behind = endInset + pageMargin + if (isHandAtEnd) stripRoom else 0.dp
    /** How much the narrower side of this fold has. */
    fun least(fold: Fold) = min(fold.start - origin - before, fold.after - behind) - foldMargin
    val fold = folds.filter { it.isUpright && least(it) >= sideLeast }.maxWithOrNull(compareBy({ it.isHalfOpen }, { least(it) }))
    if (fold != null) return with(Tabs.Strip, Sides(true, fold.start - origin, fold.hinge, isOnFold = true, isHalfOpen = fold.isHalfOpen))
    if (isWide && wide - stripRoom >= panesLeast) return with(Tabs.Strip, Sides(true, wide - panelWidth - if (isHandAtEnd) stripRoom + endInset else 0.dp))
    return with(row, null)
  }
  if (!isWide) return with(if (isLow) row else Tabs.Bar, null)
  return with(if (sidebar > 0.dp) Tabs.Sidebar else Tabs.Top, Sides(true, wide - panelWidth).takeIf { wide >= panesLeast })
}

/** Where something at the end of a window is, from the window's start and from its lower edge. */
@Immutable
data class Place(val start: Dp, val width: Dp, val bottom: Dp, val height: Dp = rowHeight) {
  val end get() = start + width
  val top get() = bottom + height
}

/**
 * Everything that floats at the end of a window. Nothing of it is over anything else.
 * @property speeds What's moving, or what can be done with what's chosen.
 * @property actions The buttons of the transfer that's open on the other side.
 * @property top How far up they reach over the list.
 */
@Immutable
data class Bars(val tabs: Place?, val speeds: Place, val add: Place, val actions: Place?, val top: Dp)

/**
 * The tabs are on the side of the hand. So is the + button where it's above them or without them, and the last of a transfer's buttons.
 * @param edge How far the lowest of them is from the edge of the screen.
 * @param hasOpen Whether a transfer is open on the other side.
 * @param isTiny The outside of a flip phone, where the + button is beside the sections.
 * @param inset How much further in the row begins, on pages that aren't as wide as the window.
 * @param isMain Whether the page's own button is there instead of the speeds. It's as wide as the page, like on an iPad.
 */
fun bars(plan: Plan, isHandAtEnd: Boolean, edge: Dp, hasSpeeds: Boolean, hasAdd: Boolean, hasOpen: Boolean, isTiny: Boolean = false, inset: Dp = 0.dp, startInset: Dp = 0.dp, endInset: Dp = 0.dp, isMain: Boolean = false): Bars {
  val most = if (isMain) Dp.Infinity else overviewMost
  val from = (if (plan.sidebar > 0.dp) 0.dp else startInset) + pageMargin
  val to = plan.wide - endInset - pageMargin
  val addRoom = if (hasAdd) rowHeight + rowGap else 0.dp

  /** @param isTogether Whether the speeds are beside the + button, also where there's more room than they need. */
  fun row(tabs: Place?, from: Dp, to: Dp, bottom: Dp, isAddAtEnd: Boolean, top: Dp, isTogether: Boolean = true, most: Dp = Dp.Infinity, actions: Place? = null): Bars {
    val width = (to - from - addRoom).coerceAtMost(most).coerceAtLeast(0.dp)
    val start = if (!isAddAtEnd) from + addRoom else if (isTogether) to - addRoom - width else from
    return Bars(tabs, Place(start, width, bottom), Place(if (isAddAtEnd) to - rowHeight else from, rowHeight, bottom), actions, top)
  }

  return when (plan.tabs) {
    Tabs.Bar -> {
      if (isTiny) {
        val tabs = Place(if (isHandAtEnd) from else from + addRoom, to - from - addRoom, edge)
        return Bars(tabs, Place(from, to - from, tabs.top + rowGap), Place(if (isHandAtEnd) to - rowHeight else from, rowHeight, edge), null, if (hasSpeeds) tabs.top + rowGap + rowHeight else tabs.top)
      }
      val tabs = Place(from, to - from, edge, if (plan.isLow) 48.dp else 62.dp)
      val above = tabs.top + rowGap
      row(tabs, from, to, above, isHandAtEnd, if (hasSpeeds || hasAdd) above + rowHeight else tabs.top, actions = Place(from, to - from, above).takeIf { hasOpen })
    }
    Tabs.Row -> {
      val width = if (hasOpen) tabsBesideActions(to - from) else if (hasSpeeds) tabsWidth(to - from - addRoom) else (to - from - addRoom).coerceAtMost(tabsWell)
      val tabs = Place(if (isHandAtEnd) to - width else from, width, edge)
      val first = if (isHandAtEnd) from else tabs.end + rowGap
      val last = if (isHandAtEnd) tabs.start - rowGap else to
      row(tabs, first, last, edge, !isHandAtEnd, tabs.top, most = overviewMost, actions = Place(first, last - first, edge).takeIf { hasOpen })
    }
    Tabs.Strip -> {
      val away = if (plan.sides?.isOnFold == true) foldMargin else pageMargin
      val sides = plan.sides ?: Sides(true, plan.wide)
      val tabs = Place(if (isHandAtEnd) to - stripWidth else from, stripWidth, edge, stripHeight)
      val open = sides.first + sides.hinge + away
      row(
        tabs, if (isHandAtEnd) from else from + stripRoom, sides.first - away, edge, !isHandAtEnd, if (hasSpeeds || hasAdd) edge + rowHeight else edge, most = most,
        actions = Place(open, (if (isHandAtEnd) to - stripRoom else to) - open, edge).takeIf { hasOpen })
    }
    Tabs.Top, Tabs.Sidebar -> {
      val first = plan.sides?.first?.takeIf { hasOpen }
      row(
        null, from + inset, (if (first != null) first - pageMargin else to) - inset, edge, isHandAtEnd, if (hasSpeeds || hasAdd) edge + rowHeight else edge, isTogether = false, most = most,
        actions = first?.let { Place(it + pageMargin, to - it - pageMargin, edge) })
    }
  }
}
