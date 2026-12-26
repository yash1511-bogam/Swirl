package app.bitrig.swirl.ui.detail

import app.bitrig.swirl.engine.TorrentFile

/** A folder or file of a torrent, with everything in it added up. */
data class FileNode(val id: String, val name: String, val children: List<FileNode>?, val indices: List<Int>, val length: Long, val completed: Long, val file: TorrentFile?) {
  val progress get() = if (length == 0L) 1.0 else completed.toDouble() / length
  val isFolder get() = children != null

  companion object {
    fun tree(files: List<TorrentFile>): List<FileNode> = level(files, 0, "")

    private fun level(files: List<TorrentFile>, depth: Int, path: String): List<FileNode> {
      val (here, deeper) = files.partition { it.path.size <= depth + 1 }
      val folders = deeper.groupBy { it.path[depth] }.map { (name, inside) ->
        val children = level(inside, depth + 1, "$path/$name")
        FileNode("$path/$name", name, children, children.flatMap { it.indices }, children.sumOf { it.length }, children.sumOf { it.completed }, null)
      }
      val own = here.map { FileNode("#${it.index}", it.name, null, listOf(it.index), it.length, (it.length * it.progress).toLong(), it) }
      return folders.sortedWith(natural) + own.sortedWith(natural)
    }

    /** "Part 2" comes before "Part 10". */
    private val natural = Comparator<FileNode> { a, b -> compare(a.name, b.name) }

    fun compare(a: String, b: String): Int {
      var i = 0
      var j = 0
      while (i < a.length && j < b.length) {
        if (a[i].isDigit() && b[j].isDigit()) {
          val m = a.drop(i).takeWhile { it.isDigit() }
          val n = b.drop(j).takeWhile { it.isDigit() }
          val x = m.trimStart('0')
          val y = n.trimStart('0')
          val order = if (x.length != y.length) x.length - y.length else x.compareTo(y)
          if (order != 0) return order
          i += m.length
          j += n.length
        } else {
          val order = a[i].lowercaseChar().compareTo(b[j].lowercaseChar())
          if (order != 0) return order
          i++
          j++
        }
      }
      return (a.length - i) - (b.length - j)
    }
  }
}

/** The rows that show with these folders open, with how deep each one is. */
fun List<FileNode>.rows(open: Set<String>, depth: Int = 0): List<Pair<FileNode, Int>> =
  flatMap { node -> listOf(node to depth) + if (node.id in open) node.children.orEmpty().rows(open, depth + 1) else emptyList() }
