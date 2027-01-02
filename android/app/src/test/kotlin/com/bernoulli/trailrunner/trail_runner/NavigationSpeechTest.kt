package com.bernoulli.trailrunner.trail_runner

import android.app.Application
import android.content.Context
import android.os.Bundle
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.speech.tts.Voice
import java.util.Locale
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class NavigationSpeechTest {
    private enum class Behavior { SPEAKS, DEAD, SILENT, ERRORS, NEVER_STARTS }

    private class FakeEngine(
        context: Context,
        private val behavior: Behavior,
        private val offlineVoices: Set<Voice>,
        private val languageVoice: Voice?,
    ) : TextToSpeech(context, null) {
        val spoken = mutableListOf<String>()
        var selectedVoice: Voice? = null
        var chosenLanguage: Locale? = null
        var closed = false
        private var progress: UtteranceProgressListener? = null

        override fun setOnUtteranceProgressListener(listener: UtteranceProgressListener?): Int {
            progress = listener
            return SUCCESS
        }

        override fun getVoices(): Set<Voice> = offlineVoices

        override fun getVoice(): Voice? = languageVoice

        override fun setVoice(voice: Voice?): Int {
            selectedVoice = voice
            return SUCCESS
        }

        override fun setLanguage(loc: Locale?): Int {
            chosenLanguage = loc
            return LANG_COUNTRY_AVAILABLE
        }

        override fun speak(
            text: CharSequence,
            queueMode: Int,
            params: Bundle?,
            utteranceId: String,
        ): Int {
            when (behavior) {
                Behavior.DEAD -> return ERROR
                Behavior.ERRORS -> progress!!.onError(utteranceId, ERROR_SERVICE)
                Behavior.SPEAKS -> {
                    spoken += text.toString()
                    progress!!.onStart(utteranceId)
                    progress!!.onDone(utteranceId)
                }
                else -> Unit
            }
            return SUCCESS
        }

        override fun shutdown() {
            closed = true
        }
    }

    private val engines = mutableListOf<FakeEngine>()
    private val replies = mutableListOf<Boolean>()

    private fun speech(
        vararg behaviors: Behavior,
        voices: Set<Voice> = setOf(voice("offline-us", Locale.US)),
        languageVoice: Voice? = null,
    ) = NavigationSpeech(RuntimeEnvironment.getApplication()) { context, listener ->
        val behavior = behaviors[engines.size]
        FakeEngine(context, behavior, voices, languageVoice).also {
            engines += it
            if (behavior != Behavior.NEVER_STARTS) listener.onInit(TextToSpeech.SUCCESS)
        }
    }

    private fun voice(
        name: String,
        locale: Locale,
        quality: Int = Voice.QUALITY_HIGH,
        network: Boolean = false,
        features: Set<String> = emptySet(),
    ) = Voice(name, locale, quality, Voice.LATENCY_NORMAL, network, features)

    private fun idle() = shadowOf(Looper.getMainLooper()).idle()

    private fun waitForTimeout() =
        shadowOf(Looper.getMainLooper())
            .idleFor(NavigationSpeech.START_TIMEOUT_MS, TimeUnit.MILLISECONDS)

    @Test
    fun reusesAHealthyEngine() {
        val speech = speech(Behavior.SPEAKS)
        speech.speak("one") { replies += it }
        idle()
        speech.speak("two") { replies += it }
        idle()
        assertEquals(listOf(true, true), replies)
        assertEquals(listOf("one", "two"), engines.single().spoken)
    }

    @Test
    fun replacesADeadEngineAndSpeaksTheSameGuidance() {
        val speech = speech(Behavior.DEAD, Behavior.SPEAKS)
        speech.speak("Turn left") { replies += it }
        idle()
        assertEquals(listOf(true), replies)
        assertTrue(engines[0].closed)
        assertEquals(listOf("Turn left"), engines[1].spoken)
        assertEquals("offline-us", engines[1].selectedVoice?.name)
    }

    @Test
    fun replacesAnEngineThatReportsAnError() {
        val speech = speech(Behavior.ERRORS, Behavior.SPEAKS)
        speech.speak("Turn left") { replies += it }
        idle()
        assertEquals(listOf(true), replies)
    }

    @Test
    fun replacesEnginesThatNeverStartOrNeverSpeak() {
        for (broken in listOf(Behavior.NEVER_STARTS, Behavior.SILENT)) {
            engines.clear()
            replies.clear()
            val speech = speech(broken, Behavior.SPEAKS)
            speech.speak("Turn left") { replies += it }
            idle()
            assertTrue(replies.isEmpty())
            waitForTimeout()
            assertEquals(listOf(true), replies)
        }
    }

    @Test
    fun givesUpAfterOneRetryAndRecoversOnTheNextAlert() {
        val speech = speech(Behavior.DEAD, Behavior.DEAD, Behavior.SPEAKS)
        speech.speak("one") { replies += it }
        idle()
        assertEquals(listOf(false), replies)
        speech.speak("two") { replies += it }
        idle()
        assertEquals(listOf(false, true), replies)
    }

    @Test
    fun aNewerAlertOrStopAnswersTheWaitingOne() {
        val speech = speech(Behavior.SILENT)
        speech.speak("one") { replies += it }
        idle()
        speech.speak("two") { replies += it }
        assertEquals(listOf(false), replies)
        speech.stop()
        waitForTimeout()
        assertEquals(listOf(false, false), replies)
        assertEquals(1, engines.size)
    }

    @Test
    fun prefersInstalledOfflineEnglishVoices() {
        val missing = setOf(TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED)
        val ranked = NavigationSpeech.rankOfflineEnglishVoices(
            listOf(
                voice("network-us", Locale.US, network = true),
                voice("missing-us", Locale.US, features = missing),
                voice("offline-gb", Locale.UK, Voice.QUALITY_VERY_HIGH),
                voice("low-us", Locale.US, Voice.QUALITY_LOW),
                voice("offline-us", Locale.US),
                voice("offline-he", Locale("he", "IL")),
            ),
        )
        assertEquals(listOf("offline-us", "low-us", "offline-gb"), ranked.map { it.name })
    }

    @Test
    fun usesTheEnglishLanguageOnlyWhenItsVoiceWorksOffline() {
        val online = voice("network-us", Locale.US, network = true)
        for ((languageVoice, spoken) in listOf(
            voice("default-us", Locale.US) to true,
            online to false,
        )) {
            engines.clear()
            replies.clear()
            val speech = speech(
                Behavior.SPEAKS,
                Behavior.SPEAKS,
                voices = setOf(online),
                languageVoice = languageVoice,
            )
            speech.speak("Turn left") { replies += it }
            idle()
            assertEquals(listOf(spoken), replies)
        }
    }
}
