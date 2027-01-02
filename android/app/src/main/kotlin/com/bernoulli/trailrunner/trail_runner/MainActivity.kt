package com.bernoulli.trailrunner.trail_runner

import android.content.Intent
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var navigationSpeech: NavigationSpeech? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "trail_runner/download_service",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val intent = Intent(this, DownloadService::class.java)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(intent)
                    } else {
                        startService(intent)
                    }
                    result.success(null)
                }
                "stop" -> {
                    stopService(Intent(this, DownloadService::class.java))
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        val speech = NavigationSpeech(applicationContext)
        navigationSpeech = speech
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "trail_runner/navigation_speech",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "speak" -> speech.speak(call.arguments as String) { result.success(it) }
                "stop" -> {
                    speech.stop()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        navigationSpeech?.dispose()
        navigationSpeech = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
