package app.bitrig.swirl

import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.Feed
import app.bitrig.swirl.engine.FeedState
import app.bitrig.swirl.engine.SwirlEngine
import app.bitrig.swirl.store.FeedStore
import app.bitrig.swirl.store.StoreContext
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Test

/** The feeds' last error stays in their state, which comes again with every change: it's told once, to the one who asked. */
class FeedErrorsTest {
  private val engine = object : SwirlEngine {
    override val isDemo = true
    override fun start(options: String, onEvent: (name: String, json: String) -> Unit) = Unit
    override fun call(method: String, arguments: String) = """{"ok":null}"""
    override fun stop() = Unit
  }
  private val feed = Feed("a", "https://example.org/rss", "Example")

  private class Desk(val store: FeedStore, val told: MutableList<String>) {
    var added = 0

    /** Asks for something, and has these states follow. */
    suspend fun ask(work: FeedStore.() -> Job, vararg states: FeedState) {
      val job = store.work()
      // It reads the state there is before it asks.
      yield()
      states.forEach(store::apply)
      job.join()
      yield()
    }

    suspend fun add(vararg states: FeedState) = ask({ add("https://example.org/rss", "") { added++ } }, *states)
  }

  private fun desk(test: suspend Desk.() -> Unit) = runBlocking {
    val context = StoreContext(EngineClient(lazyOf(engine)), CoroutineScope(coroutineContext))
    val told = mutableListOf<String>()
    val listening = launch(start = CoroutineStart.UNDISPATCHED) { context.problems.collect { told += it.message } }
    Desk(FeedStore(context), told).test()
    listening.cancelAndJoin()
  }

  @Test fun aFeedThatsAddedIsFelt() = desk {
    add(FeedState(listOf(feed), isRefreshing = true), FeedState(listOf(feed)))
    assertEquals(1, added)
    assertEquals(emptyList<String>(), told)
  }

  @Test fun anErrorIsToldOnceAndNothingIsFelt() = desk {
    val failed = FeedState(lastError = "Too many feeds")
    add(failed)
    assertEquals(0, added)
    assertEquals(listOf("Too many feeds"), told)
    // It comes again with every change, such as another feed that's removed or looked at.
    store.apply(failed.copy(downloadsAutomatically = true))
    ask({ refreshAll() }, failed.copy(feeds = listOf(feed)))
    assertEquals(listOf("Too many feeds"), told)
  }

  @Test fun theSameErrorIsNewOnceItWasGone() = desk {
    val failed = FeedState(listOf(feed), lastError = "No connection")
    ask({ refresh("a") }, failed)
    ask({ refresh("a") }, FeedState(listOf(feed), isRefreshing = true), failed)
    assertEquals(listOf("No connection", "No connection"), told)
  }

  @Test fun anOldErrorOfAnotherPlaceIsntTold() = desk {
    store.apply(FeedState(listOf(feed), lastError = "Yesterday's"))
    yield()
    assertEquals(emptyList<String>(), told)
  }
}
