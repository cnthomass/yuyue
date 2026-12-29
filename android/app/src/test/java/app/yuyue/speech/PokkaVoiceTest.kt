package app.yuyue.speech

import app.yuyue.analytics.AirTraffic
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yuyue_core.PokkaTier
import java.io.File

class PokkaVoiceTest {

    @Test
    fun pokkaLanguageNormalizationAndDualTierSupport() {
        assertEquals("zh", PokkaModel.normalizeLanguage("zh-Hans"))
        assertEquals("zh", PokkaModel.normalizeLanguage("zh-TW"))
        assertEquals("yue", PokkaModel.normalizeLanguage("zh-HK"))
        assertEquals("yue", PokkaModel.normalizeLanguage("yue"))
        assertEquals("en-GB", PokkaModel.normalizeLanguage("en-GB"))
        assertEquals("en-AU", PokkaModel.normalizeLanguage("en-AU"))
        assertEquals("en-US", PokkaModel.normalizeLanguage("en"))
        assertEquals("pt-BR", PokkaModel.normalizeLanguage("pt-BR"))
        assertEquals("ar-MSA", PokkaModel.normalizeLanguage("ar"))

        assertEquals(15, PokkaModel.supportedLanguages(PokkaTier.MINI).size)
        assertEquals(25, PokkaModel.supportedLanguages(PokkaTier.STANDARD).size)

        assertTrue(PokkaModel.supportsLanguage("zh-Hans", PokkaTier.MINI))
        assertTrue(PokkaModel.supportsLanguage("en-GB", PokkaTier.MINI))
        assertTrue(PokkaModel.supportsLanguage("ja", PokkaTier.MINI))
        assertFalse(PokkaModel.supportsLanguage("yue", PokkaTier.MINI))
        assertFalse(PokkaModel.supportsLanguage("zh-HK", PokkaTier.MINI))
        assertFalse(PokkaModel.supportsLanguage("th", PokkaTier.MINI))

        assertTrue(PokkaModel.supportsLanguage("yue", PokkaTier.STANDARD))
        assertTrue(PokkaModel.supportsLanguage("zh-HK", PokkaTier.STANDARD))
        assertTrue(PokkaModel.supportsLanguage("th", PokkaTier.STANDARD))
        assertFalse(PokkaModel.supportsLanguage("sw", PokkaTier.STANDARD))
    }

    @Test
    fun pokkaBuiltinVoiceCatalogCountsAndManifestIntegrity() {
        val miniVoices = PokkaModel.allSpeakers(PokkaTier.MINI)
        val stdVoices = PokkaModel.allSpeakers(PokkaTier.STANDARD)

        assertEquals(30, miniVoices.size)
        assertEquals(40, stdVoices.size)
        assertTrue(miniVoices.all { it.mini && it.id.startsWith("pokka.") })
        assertTrue(stdVoices.any { it.id == "pokka.yue" && !it.mini })

        val miniManifest = PokkaModel.tierManifest(PokkaTier.MINI)
        val stdManifest = PokkaModel.tierManifest(PokkaTier.STANDARD)
        assertEquals(41, miniManifest.size)
        assertEquals(51, stdManifest.size)
        assertTrue(miniManifest.all { it.sha256.length == 64 && it.sizeBytes > 0uL })
        assertTrue(stdManifest.all { it.sha256.length == 64 && it.sizeBytes > 0uL })
    }

    @Test
    fun airTrafficClassifiesPokkaVoicesAsLocalPokka() {
        assertEquals("local_pokka", AirTraffic.normalizeTtsEngine("pokka"))
        assertEquals("local_pokka", AirTraffic.normalizeTtsEngine("local_pokka"))
        assertEquals("local_pokka", AirTraffic.ttsEngineForVoiceId("pokka.zh"))
        assertEquals("local_pokka", AirTraffic.ttsEngineForVoiceId("pokka.yue"))

        val spec = PokkaModel.allSpeakers(PokkaTier.MINI).first()
        assertEquals("local_pokka", AirTraffic.ttsEngineForVoice(PokkaVoice(spec)))

        val cloned = PokkaClonedVoice(
            id = "cloned.test",
            name = "Test",
            voiceFile = File("/tmp/test.pkv"),
            voiceLang = "zh",
        )
        assertEquals("local_pokka", AirTraffic.ttsEngineForVoice(cloned))
    }
}
