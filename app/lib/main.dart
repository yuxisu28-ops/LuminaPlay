import 'dart:async';
import 'dart:io';

import 'package:dpad/dpad.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'bridge/ovp_ffi_bridge.dart';
import 'shell/app_shell.dart';
import 'state/app_state.dart';
import 'theme/ovp_theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid || Platform.isIOS || Platform.operatingSystem == 'ohos') {
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
  }
  if (Platform.operatingSystem != 'ohos') {
    MediaKit.ensureInitialized();
  }
  final state = OvpAppState(bridge: OvpFfiBridge());
  state.bootstrap();
  runApp(OvpApp(state: state));
}

class OvpApp extends StatelessWidget {
  const OvpApp({super.key, required this.state});

  final OvpAppState state;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<({ThemePref theme, UiStyle style})>(
      valueListenable: state.themeNotifier,
      builder: (context, pref, _) {
        final mode = switch (pref.theme) {
          ThemePref.system => ThemeMode.system,
          ThemePref.dark => ThemeMode.dark,
          ThemePref.light => ThemeMode.light,
        };
        return MaterialApp(
          title: 'LuminaPlay',
          debugShowCheckedModeBanner: false,
          themeMode: mode,
          theme: OvpTheme.light(pref.style),
          darkTheme: OvpTheme.dark(pref.style),
          builder: Dpad.wrap(),
          home: OvpAppShell(state: state),
        );
      },
    );
  }
}
