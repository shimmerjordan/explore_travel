package com.explorejournal.explore_journal

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 借声音：说话、听话的这一会儿请别的应用的歌停下，用完还回去，它们自己接着放。
 *
 * 录音和播放的插件要的都是「从此归我」：按一下对讲，车上放着的歌就停了，不去点不会再响。所以不许
 * 它们自己去要，都从这里借。Dart 侧是 `SoundFocus`。
 */
internal class SoundFocus(context: Context, private val channel: MethodChannel) :
    MethodChannel.MethodCallHandler, AudioManager.OnAudioFocusChangeListener {
    private val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager

    private val request by lazy {
        AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build())
            // 导航只要求小声一点时也告诉我们：两个声音叠着说，哪个都听不清。
            .setWillPauseWhenDucked(true)
            // 正打着电话时先记下，挂了再给。
            .setAcceptsDelayedFocusGain(true)
            .setOnAudioFocusChangeListener(this)
            .build()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "borrow" -> result.success(borrow())
            "giveBack" -> {
                giveBack()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    override fun onAudioFocusChange(change: Int) = channel.invokeMethod("changed", change)

    @Suppress("DEPRECATION")
    private fun borrow() =
        if (Build.VERSION.SDK_INT >= 26) audio.requestAudioFocus(request)
        else audio.requestAudioFocus(
            this, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)

    @Suppress("DEPRECATION")
    fun giveBack() {
        if (Build.VERSION.SDK_INT >= 26) audio.abandonAudioFocusRequest(request)
        else audio.abandonAudioFocus(this)
    }
}
