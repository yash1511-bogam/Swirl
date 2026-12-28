package app.bitrig.swirl

import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.system.Legal
import java.io.File
import java.time.LocalDate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The terms and the privacy policy have to say the same in every language. */
class LegalTest {
  private val folder = generateSequence(File("").absoluteFile) { it.parentFile }.map { File(it, "App/Resources/Legal") }.first { it.isDirectory }
  private fun read(language: String) = EngineClient.json.decodeFromString(Legal.serializer(), File(folder, "Legal-$language.json").readText())
  private fun shape(document: Legal.Document) = document.sections.map { section -> section.body.map { it.startsWith("- ") } }

  @Test
  fun everyLanguageHasAllOfIt() {
    val english = read("en")
    LocalDate.parse(english.updated)
    for (language in Languages.all) {
      val legal = read(language)
      assertEquals(language, english.updated, legal.updated)
      assertEquals(language, shape(english.terms), shape(legal.terms))
      assertEquals(language, shape(english.privacy), shape(legal.privacy))
      val words = listOf(legal.terms, legal.privacy).flatMap { document -> listOf(document.title, document.intro) + document.sections.flatMap { listOf(it.title) + it.body } }
      assertTrue(language, words.all { it.isNotBlank() && '@' !in it })
    }
  }
}
