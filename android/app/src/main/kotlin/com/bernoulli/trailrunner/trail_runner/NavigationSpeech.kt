package com.bernoulli.trailrunner.trail_runner

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.speech.tts.Voice
import android.util.Log
import java.util.Locale

/**
 * Speaks navigation guidance and always answers each request exactly once.
 *
 * Android never reconnects a [TextToSpeech] whose engine process has died: every
 * later call on it fails. A run can outlive the engine, so a failed or silent
 * engine is discarded here and the same guidance is retried once on a new one.
 *
 * Call from the main thread only.
 */
class NavigationSpeech(
    private val context: Context,
    private val createEngine: (Context, TextToSpeech.OnInitListener) -> TextToSpeech =
        { engineContext, listener -> TextToSpeech(engineContext, listener) },
) {
    private class Request(val text: String, val reply: (Boolean) -> Unit) {
        var utteranceId = ""
        var started = false
        var retried = false
    }

    private val handler = Handler(Looper.getMainLooper())
    private val audioManager =
        context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val attributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()
    private val watchdog = Runnable { onTimeout() }
    private val legacyFocusListener = AudioManager.OnAudioFocusChangeListener { }

    private var engine: TextToSpeech? = null
    private var engineReady = false
    private var voiceReady = false
    private var engineNumber = 0
    private var utteranceNumber = 0
    private var request: Request? = null
    private var focusRequest: AudioFocusRequest? = null

    /** Replies true once [text] has been spoken to the end, otherwise false. */
    fun speak(text: String, reply: (Boolean) -> Unit) {
        finish(false)
        val next = Request(text, reply)
        request = next
        begin(next)
    }

    fun stop() {
        finish(false)
        if (engineReady) engine?.stop()
    }

    fun dispose() {
        finish(false)
        closeEngine()
    }

    private fun begin(current: Request) {
        if (engine != null && engineReady) {
            utter(current)
            return
        }
        armWatchdog(START_TIMEOUT_MS)
        if (engine == null) openEngine()
    }

    private fun openEngine() {
        val number = ++engineNumber
        // A failing constructor can report before it returns, so always post.
        engine = createEngine(context) { status ->
            handler.post { if (number == engineNumber) onEngineReady(status) }
        }
    }

    private fun onEngineReady(status: Int) {
        val current = engine ?: return
        if (status != TextToSpeech.SUCCESS) {
            Log.w(TAG, "Speech engine did not start: $status")
            fail()
            return
        }
        current.setOnUtteranceProgressListener(listener)
        current.setAudioAttributes(attributes)
        current.setSpeechRate(SPEECH_RATE)
        current.setPitch(1f)
        engineReady = true
        request?.let { utter(it) }
    }

    private fun utter(current: Request) {
        val speaker = engine ?: return
        if (!voiceReady) voiceReady = selectVoice(speaker)
        if (!voiceReady) {
            Log.w(TAG, "No usable English voice")
            fail()
            return
        }
        current.utteranceId = "navigation-${++utteranceNumber}"
        current.started = false
        requestFocus()
        armWatchdog(START_TIMEOUT_MS)
        val result = speaker.speak(
            current.text,
            TextToSpeech.QUEUE_FLUSH,
            null,
            current.utteranceId,
        )
        if (result != TextToSpeech.SUCCESS) {
            Log.w(TAG, "Speech engine rejected guidance")
            fail()
        }
    }

    private val listener = object : UtteranceProgressListener() {
        override fun onStart(utteranceId: String) = forRequest(utteranceId) {
            it.started = true
            armWatchdog(SPEECH_BASE_TIMEOUT_MS + it.text.length * SPEECH_MS_PER_CHARACTER)
        }

        override fun onDone(utteranceId: String) = forRequest(utteranceId) { finish(true) }

        override fun onStop(utteranceId: String, interrupted: Boolean) =
            forRequest(utteranceId) { finish(false) }

        @Deprecated("Replaced by the overload with an error code")
        override fun onError(utteranceId: String) = onError(utteranceId, TextToSpeech.ERROR)

        override fun onError(utteranceId: String, errorCode: Int) = forRequest(utteranceId) {
            Log.w(TAG, "Speech failed: $errorCode")
            fail()
        }
    }

    private fun forRequest(utteranceId: String, action: (Request) -> Unit) {
        handler.post {
            request?.takeIf { it.utteranceId == utteranceId }?.let(action)
        }
    }

    private fun onTimeout() {
        Log.w(TAG, "Speech engine stopped responding")
        fail()
    }

    /** Discards the engine, then retries guidance the runner has not heard. */
    private fun fail() {
        closeEngine()
        val current = request ?: return
        if (current.retried || current.started) {
            finish(false)
            return
        }
        current.retried = true
        begin(current)
    }

    private fun finish(spoken: Boolean) {
        handler.removeCallbacks(watchdog)
        abandonFocus()
        val finished = request ?: return
        request = null
        finished.reply(spoken)
    }

    private fun closeEngine() {
        engineNumber++
        engineReady = false
        voiceReady = false
        val closing = engine
        engine = null
        try {
            closing?.shutdown()
        } catch (error: RuntimeException) {
            Log.w(TAG, "Could not shut down the speech engine", error)
        }
    }

    private fun armWatchdog(delayMs: Long) {
        handler.removeCallbacks(watchdog)
        handler.postDelayed(watchdog, delayMs)
    }

    private fun selectVoice(speaker: TextToSpeech): Boolean {
        val voices = try {
            speaker.voices
        } catch (error: RuntimeException) {
            Log.w(TAG, "Could not list voices", error)
            null
        }
        if (rankOfflineEnglishVoices(voices.orEmpty())
                .any { speaker.setVoice(it) == TextToSpeech.SUCCESS }
        ) {
            return true
        }
        // Guidance must not reach an online speech service, see PRIVACY.md.
        return FALLBACK_LOCALES.any {
            speaker.setLanguage(it) >= TextToSpeech.LANG_AVAILABLE &&
                speaker.voice?.isNetworkConnectionRequired == false
        }
    }

    private fun requestFocus() {
        abandonFocus()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focusRequest = AudioFocusRequest
                .Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                .setAudioAttributes(attributes)
                .build()
                .also { audioManager.requestAudioFocus(it) }
        } else {
            @Suppress("DEPRECATION")
            audioManager.requestAudioFocus(
                legacyFocusListener,
                AudioManager.STREAM_MUSIC,
                AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
            )
        }
    }

    private fun abandonFocus() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
            focusRequest = null
        } else {
            @Suppress("DEPRECATION")
            audioManager.abandonAudioFocus(legacyFocusListener)
        }
    }

    companion object {
        private const val TAG = "NavigationSpeech"
        private const val SPEECH_RATE = 0.96f
        internal const val START_TIMEOUT_MS = 6_000L
        private const val SPEECH_BASE_TIMEOUT_MS = 6_000L
        private const val SPEECH_MS_PER_CHARACTER = 150L
        private val FALLBACK_LOCALES =
            listOf(Locale.US, Locale.UK, Locale("en", "AU"), Locale.ENGLISH)

        /** Installed English voices that work offline, best first. */
        internal fun rankOfflineEnglishVoices(voices: Collection<Voice>): List<Voice> =
            voices
                .filter {
                    it.locale.language == "en" &&
                        !it.isNetworkConnectionRequired &&
                        TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED !in it.features.orEmpty()
                }
                .sortedWith(
                    compareBy<Voice> {
                        when (it.locale.country) {
                            "US" -> 0
                            "GB" -> 1
                            "AU" -> 2
                            else -> 3
                        }
                    }.thenByDescending { it.quality }.thenBy { it.name },
                )
    }
}
