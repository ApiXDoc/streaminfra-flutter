import Flutter
import UIKit

/// StreamInfra Flutter plugin — registers the broadcaster MethodChannel
/// ('streaminfra/broadcaster') and the 'streaminfra_preview' PlatformView.
public class StreaminfraPlugin: NSObject, FlutterPlugin {

    private var channel: StreamInfraChannel?

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = StreaminfraPlugin()
        let ch = StreamInfraChannel()
        instance.channel = ch
        // the engine retains registered plugins — `ch` stays alive via `instance`
        ch.register(messenger: registrar.messenger(), registrar: registrar)
    }
}
