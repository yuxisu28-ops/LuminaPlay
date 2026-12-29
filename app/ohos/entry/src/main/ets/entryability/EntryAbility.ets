
import { FlutterAbility, FlutterEngine } from '@ohos/flutter_ohos';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';
import OhosAvPlayerPlugin from '../plugins/OhosAvPlayerPlugin';
import OvpPlatformAdapterPlugin from '../plugins/OvpPlatformAdapterPlugin';

export default class EntryAbility extends FlutterAbility {
  configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine)
    GeneratedPluginRegistrant.registerWith(flutterEngine)
    flutterEngine.getPlugins()?.add(new OhosAvPlayerPlugin())
    flutterEngine.getPlugins()?.add(new OvpPlatformAdapterPlugin())
  }
}
