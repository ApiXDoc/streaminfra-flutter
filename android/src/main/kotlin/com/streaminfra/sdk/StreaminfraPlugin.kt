package com.streaminfra.sdk

import io.flutter.embedding.engine.plugins.FlutterPlugin

/**
 * StreamInfra Flutter plugin — registers the broadcaster MethodChannel
 * ('streaminfra/broadcaster') and the 'streaminfra_preview' PlatformView.
 */
class StreaminfraPlugin : FlutterPlugin {

    private var channel: StreamInfraChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val ch = StreamInfraChannel(binding.applicationContext, binding.binaryMessenger)
        channel = ch
        binding.platformViewsController.registry
            .registerViewFactory("streaminfra_preview", ch.previewFactory())
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.broadcaster?.stop()
        channel = null
    }
}
