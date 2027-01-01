package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/**
 * Watched folders, as App/Model/AppSettings.swift keeps them in the setting "watchedFolders". On Android, a folder is the
 * tree that the system's picker gave, with a permission that lasts; `path` and `bookmark` are the Mac's and the iPhone's, and
 * are kept as they are. The names are the engine's.
 */
@Serializable
data class WatchedFolderSettings(val version: Int = 1, val folders: List<WatchedFolder> = emptyList()) {
  fun folder(id: String?) = folders.firstOrNull { it.id == id }

  companion object {
    /** As many as the engine keeps. */
    const val MAXIMUM = 50
  }
}

@Serializable
data class WatchedFolder(
  val id: String,
  val name: String = "",
  val path: String? = null,
  val bookmark: String? = null,
  /** The tree from Android's picker. */
  val tree: String? = null,
  val isEnabled: Boolean = true,
  /** Null lets the categories' rules choose, which can ask about this folder. */
  val category: String? = null,
  val includesSubfolders: Boolean = false,
  /** "leave", "delete" or "move". */
  val afterwards: String = "leave",
  /** Where "move" puts the files; null is a folder inside this one, which Swirl makes and doesn't look into. */
  val moveTo: WatchedPlace? = null,
  val addsPaused: Boolean = false,
) {
  companion object {
    val actions = listOf("leave", "delete", "move")
  }
}

@Serializable
data class WatchedPlace(val name: String = "", val path: String? = null, val bookmark: String? = null, val tree: String? = null)

/** The `watchedFolders` event: what each folder did, by its ID, and the names of the folders Swirl makes inside them. */
@Serializable
data class WatchState(
  val folders: Map<String, WatchStatus> = emptyMap(),
  val addedFolder: String = "Added to Swirl",
  val notAddedFolder: String = "Not Added to Swirl",
)

@Serializable
data class WatchStatus(
  /** Seconds since 1970. */
  val lastLook: Double? = null,
  /** Why it can't be looked into. */
  val problem: String? = null,
  /** Files that wait until they're complete. */
  val waiting: Int = 0,
  /** Added since the engine started. */
  val added: Int = 0,
  val recent: List<String> = emptyList(),
  val setAside: List<WatchAside> = emptyList(),
  val failures: List<String> = emptyList(),
)

@Serializable
data class WatchAside(val name: String = "", val reason: String = "")

/** The `watch.notify` event, about files that couldn't be added, or a folder that can't be looked into. */
@Serializable
data class WatchNotice(val title: String = "", val body: String = "")

/** One file as Android lists it, inside the watched folder: "/" between folders, and the time in seconds since 1970. */
@Serializable
data class WatchEntry(val path: String, val size: Long = 0, val modified: Double = 0.0)

/** What `watch.plan` answers: the files to read now, when to look again for the others, and Swirl's own folders. */
@Serializable
data class WatchPlan(
  val read: List<WatchEntry> = emptyList(),
  val again: Double? = null,
  val waiting: Int = 0,
  val own: List<String> = emptyList(),
  val limits: Limits = Limits(),
) {
  /** The most that's read of a torrent file, and of a text file. */
  @Serializable
  data class Limits(val torrent: Int = 64 shl 20, val text: Int = 1 shl 20)
}

/**
 * What to do with a file: "leave"; "delete"; "move" into `folder` inside the watched one, or into the tree `tree`; or "aside"
 * into `folder`, with `note` in a text file beside it, named like the file with ".txt" added.
 */
@Serializable
data class WatchAction(
  val kind: String = "leave",
  val folder: String? = null,
  val tree: String? = null,
  val name: String? = null,
  val reason: String? = null,
  val note: String? = null,
)

/** What `watch.take` answers. */
@Serializable
data class WatchTaken(val action: WatchAction? = null, val added: String? = null, val again: Double? = null)
