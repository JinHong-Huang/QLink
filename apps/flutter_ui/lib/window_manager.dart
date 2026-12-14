import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'app_logger.dart';
import 'bridge.dart';
import 'device_store.dart';
import 'l10n/l10n.dart';
import 'pages/remote_desktop_page.dart';
import 'remote_native_bridge.dart';
import 'theme.dart';
import 'widgets.dart';
import 'widgets/device_tools.dart';

enum ToolWindowKind { terminal, files, clipboard, remoteDesktop }

String toolWindowKindSlug(ToolWindowKind kind) => switch (kind) {
  ToolWindowKind.terminal => 'terminal',
  ToolWindowKind.files => 'files',
  ToolWindowKind.clipboard => 'clipboard',
  ToolWindowKind.remoteDesktop => 'remote_desktop',
};

ToolWindowKind? parseToolWindowKind(String raw) => switch (raw.trim()) {
  'terminal' => ToolWindowKind.terminal,
  'files' => ToolWindowKind.files,
  'clipboard' => ToolWindowKind.clipboard,
  'remote_desktop' => ToolWindowKind.remoteDesktop,
  _ => null,
};

String themeModeSlug(ThemeMode mode) => switch (mode) {
  ThemeMode.light => 'light',
  ThemeMode.dark => 'dark',
  ThemeMode.system => 'system',
};

ThemeMode parseThemeModeSlug(String raw) => switch (raw.trim().toLowerCase()) {
  'dark' => ThemeMode.dark,
  'system' => ThemeMode.system,
  _ => ThemeMode.light,
};

String localeToSlug(Locale? locale) {
  if (locale == null) return '';
  final country = locale.countryCode;
  if (country != null && country.isNotEmpty) {
    return '${locale.languageCode}_$country';
  }
  return locale.languageCode;
}

Locale? parseLocaleSlug(String raw) {
  final t = raw.trim();
  if (t.isEmpty) return null;
  final parts = t.split(RegExp(r'[-_]'));
  if (parts.length >= 2 && parts[1].isNotEmpty) {
    return Locale(parts[0].toLowerCase(), parts[1].toUpperCase());
  }
  return Locale(parts[0].toLowerCase());
}

/// Thin native OS window helper backed by the per-engine `qlink/window` MethodChannel
/// registered on macOS, Linux, and Windows runners. Safe no-op in headless widget tests.
class QlinkNativeWindow {
  static const _ch = MethodChannel('qlink/window');

  static Future<void> setTitle(String title) async {
    try {
      await _ch.invokeMethod<void>('setTitle', {'title': title});
    } on MissingPluginException {
      // Headless unit test / unsupported platform
    } catch (_) {}
  }

  static Future<void> setSize(
    double width,
    double height, {
    bool center = true,
  }) async {
    try {
      await _ch.invokeMethod<void>('setSize', {
        'width': width,
        'height': height,
        'center': center,
      });
    } on MissingPluginException {
      // Headless unit test / unsupported platform
    } catch (_) {
      // Ignore native window resize error
    }
  }

  static Future<void> focus() async {
    try {
      await _ch.invokeMethod<void>('focus');
    } on MissingPluginException {
      // Headless unit test / unsupported platform
    } catch (_) {
      // Ignore native window focus error
    }
  }

  static Future<void> close() async {
    try {
      await _ch.invokeMethod<void>('close');
    } on MissingPluginException {
      // Headless unit test / unsupported platform
    } catch (_) {
      // Ignore native window close error
    }
  }

  static Future<void> toggleFullscreen() async {
    try {
      await _ch.invokeMethod<void>('toggleFullscreen');
    } on MissingPluginException {
      // Headless unit test / unsupported platform
    } catch (_) {
      // Ignore native window fullscreen toggle error
    }
  }
}

/// Serializable launch payload passed via `WindowConfiguration.arguments` from the
/// main QLink window to each standalone tool OS window (kept inside same-process memory).
class ToolWindowPayload {
  final ToolWindowKind kind;
  final String mainWindowId;
  final String instanceKey;
  final RemoteDevice device;
  final String certFingerprint;
  final String accessSecret;
  final SelfHostedSettings settings;
  final ThemeMode themeMode;
  final String localeCode;
  final String title;
  final double width;
  final double height;
  final int initialFps;
  final int initialWidth;
  final int initialQuality;
  final String initialCodec;
  final String initialDecoderMode;
  final bool initialNativePixelMode;

  const ToolWindowPayload({
    required this.kind,
    required this.mainWindowId,
    required this.instanceKey,
    required this.device,
    required this.certFingerprint,
    required this.accessSecret,
    required this.settings,
    required this.themeMode,
    required this.localeCode,
    required this.title,
    required this.width,
    required this.height,
    this.initialFps = 0,
    this.initialWidth = -1,
    this.initialQuality = 0,
    this.initialCodec = 'auto',
    this.initialDecoderMode = 'auto',
    this.initialNativePixelMode = false,
  });

  ParsedConnectionPin get credentials => ParsedConnectionPin(
    certFingerprint: certFingerprint,
    accessSecret: accessSecret,
  );

  Locale? get locale => parseLocaleSlug(localeCode);

  bool get isSingleInstancePerDevice => kind != ToolWindowKind.terminal;

  String localizedTitle(AppLocalizations l10n, {LinkRouteType? linkType}) {
    final prefix = switch (kind) {
      ToolWindowKind.terminal => l10n.btnTerminal,
      ToolWindowKind.files => l10n.btnFiles,
      ToolWindowKind.clipboard => l10n.btnClipboard,
      ToolWindowKind.remoteDesktop => l10n.btnStartControl,
    };
    if (kind == ToolWindowKind.remoteDesktop) {
      final route = formatLinkRouteLabel(l10n, linkType ?? device.linkType);
      if (route != null && route.isNotEmpty) {
        return '$prefix · ${device.displayTitle} · $route';
      }
    }
    return '$prefix · ${device.displayTitle}';
  }

  static String buildInstanceKey(ToolWindowKind kind, RemoteDevice device) {
    final devKey = device.deviceId.trim().isNotEmpty
        ? device.deviceId.trim()
        : device.id;
    return '${toolWindowKindSlug(kind)}:$devKey';
  }

  static (double, double) defaultDimensions(ToolWindowKind kind) => switch (kind) {
    ToolWindowKind.terminal => (960, 640),
    ToolWindowKind.files => (880, 620),
    ToolWindowKind.clipboard => (780, 540),
    ToolWindowKind.remoteDesktop => (1280, 820),
  };

  Map<String, dynamic> toJson() => {
    'qlink_tool_window': true,
    'kind': toolWindowKindSlug(kind),
    'main_window_id': mainWindowId,
    'instance_key': instanceKey,
    'device': device.toJson(),
    'cert_fingerprint': certFingerprint,
    'access_secret': accessSecret,
    'settings': {
      'rendezvous': settings.rendezvous,
      'server_key': settings.serverKey,
      'plaintext_default': settings.plaintextDefault,
      'allow_relay': settings.allowRelay,
    },
    'theme_mode': themeModeSlug(themeMode),
    'locale_code': localeCode,
    'title': title,
    'width': width,
    'height': height,
    'initial_fps': initialFps,
    'initial_width': initialWidth,
    'initial_quality': initialQuality,
    'initial_codec': initialCodec,
    'initial_decoder_mode': initialDecoderMode,
    'initial_native_pixel_mode': initialNativePixelMode,
  };

  String encode() => jsonEncode(toJson());

  static const String linuxWindowArgFlag = '--qlink-window-b64';

  /// Parses `--qlink-window-b64 <base64>` from CLI entrypoint args (used on Linux
  /// to isolate each tool/remote window in its own OS process).
  static ToolWindowPayload? tryParseLinuxWindowArgs(List<String> args) {
    for (var i = 0; i + 1 < args.length; i++) {
      if (args[i] == linuxWindowArgFlag) {
        try {
          final rawJson = utf8.decode(base64Decode(args[i + 1].trim()));
          return tryDecode(rawJson);
        } catch (_) {
          return null;
        }
      }
    }
    return null;
  }

  static ToolWindowPayload? tryDecode(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['qlink_tool_window'] != true) return null;
      final kind = parseToolWindowKind((decoded['kind'] ?? '').toString());
      if (kind == null) return null;
      final devMap = decoded['device'];
      if (devMap is! Map<String, dynamic>) return null;
      final setMap =
          (decoded['settings'] as Map<String, dynamic>?) ?? const {};
      final (defW, defH) = defaultDimensions(kind);
      return ToolWindowPayload(
        kind: kind,
        mainWindowId: (decoded['main_window_id'] ?? '').toString(),
        instanceKey: (decoded['instance_key'] ?? '').toString(),
        device: RemoteDevice.fromJson(devMap),
        certFingerprint: (decoded['cert_fingerprint'] ?? '').toString(),
        accessSecret: (decoded['access_secret'] ?? '').toString(),
        settings: SelfHostedSettings(
          rendezvous: (setMap['rendezvous'] ?? '').toString(),
          serverKey: (setMap['server_key'] ?? '').toString(),
          plaintextDefault: setMap['plaintext_default'] == true,
          allowRelay: setMap['allow_relay'] != false,
        ),
        themeMode: parseThemeModeSlug((decoded['theme_mode'] ?? 'light').toString()),
        localeCode: (decoded['locale_code'] ?? '').toString(),
        title: (decoded['title'] ?? 'QLink').toString(),
        width: (decoded['width'] as num?)?.toDouble() ?? defW,
        height: (decoded['height'] as num?)?.toDouble() ?? defH,
        initialFps: (decoded['initial_fps'] as num?)?.toInt() ?? 0,
        initialWidth: (decoded['initial_width'] as num?)?.toInt() ?? -1,
        initialQuality: (decoded['initial_quality'] as num?)?.toInt() ?? 0,
        initialCodec: (decoded['initial_codec'] ?? 'auto').toString(),
        initialDecoderMode:
            (decoded['initial_decoder_mode'] ?? 'auto').toString(),
        initialNativePixelMode: decoded['initial_native_pixel_mode'] == true,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Manages spawning, deduplicating, theme/locale broadcasting, peer updates, and
/// shutdown cleanup for standalone tool OS windows from the main QLink window.
class QlinkWindowCoordinator {
  static const String _childEventPrefix = 'QLINK_CHILD_EVENT:';

  String? _mainWindowId;
  final Map<String, Process> _linuxChildProcesses = {};
  void Function(PeerMetadata meta, String usedPin, bool usedPlaintext)?
      _onPeerConnected;
  void Function(
    String instanceKey,
    String state, {
    String? error,
    int? fps,
    int? width,
    int? quality,
    String? codec,
    String? decoderMode,
    bool? nativePixelMode,
  })? _onRemoteControlState;

  Future<String> ensureMainWindowId() async {
    if (_mainWindowId != null && _mainWindowId!.isNotEmpty) {
      return _mainWindowId!;
    }
    if (Platform.isLinux) {
      return 'linux_main';
    }
    try {
      final ctrl = await WindowController.fromCurrentEngine();
      _mainWindowId = ctrl.windowId;
      return ctrl.windowId;
    } catch (_) {
      return '';
    }
  }

  void _handleWindowMessage(String method, Map<String, dynamic> m) {
    if (method == 'peerConnected') {
      final metaMap = m['meta'];
      if (metaMap is Map && _onPeerConnected != null) {
        final meta = PeerMetadata.tryParse(jsonEncode(metaMap));
        if (meta != null) {
          _onPeerConnected!(
            meta,
            (m['used_pin'] ?? '').toString(),
            m['used_plaintext'] == true,
          );
        }
      }
    } else if (method == 'remoteControlState' &&
        _onRemoteControlState != null) {
      final key = (m['instance_key'] ?? '').toString();
      final state = (m['state'] ?? '').toString();
      final err = m['error']?.toString();
      final fps = (m['fps'] as num?)?.toInt();
      final width = (m['width'] as num?)?.toInt();
      final quality = (m['quality'] as num?)?.toInt();
      final codec = m['codec']?.toString();
      final decoderMode = m['decoder_mode']?.toString();
      final nativePixelMode = m['native_pixel_mode'] is bool
          ? m['native_pixel_mode'] as bool
          : null;
      _onRemoteControlState!(
        key,
        state,
        error: err,
        fps: fps,
        width: width,
        quality: quality,
        codec: codec,
        decoderMode: decoderMode,
        nativePixelMode: nativePixelMode,
      );
    } else if (method == 'appendLog') {
      final lvlRaw = (m['level'] ?? 'info').toString().toLowerCase();
      final lvl = switch (lvlRaw) {
        'error' => AppLogLevel.error,
        'warn' => AppLogLevel.warn,
        _ => AppLogLevel.info,
      };
      final src = (m['source'] ?? 'window').toString();
      final msg = (m['message'] ?? '').toString();
      AppLogStore.instance.log(src, msg, level: lvl, writeToDisk: false);
    }
  }

  Future<void> listenPeerUpdates(
    void Function(PeerMetadata meta, String usedPin, bool usedPlaintext)
        onPeerConnected, {
    void Function(
      String instanceKey,
      String state, {
      String? error,
      int? fps,
      int? width,
      int? quality,
      String? codec,
      String? decoderMode,
      bool? nativePixelMode,
    })? onRemoteControlState,
  }) async {
    _onPeerConnected = onPeerConnected;
    _onRemoteControlState = onRemoteControlState;
    if (Platform.isLinux) {
      _mainWindowId = 'linux_main';
      return;
    }
    try {
      final ctrl = await WindowController.fromCurrentEngine();
      _mainWindowId = ctrl.windowId;
      await ctrl.setWindowMethodHandler((call) async {
        if (call.arguments is Map) {
          _handleWindowMessage(
            call.method,
            Map<String, dynamic>.from(call.arguments as Map),
          );
        }
        return null;
      });
    } on MissingPluginException {
      // Headless unit test
    } catch (_) {
      // Multi-window handler unavailable
    }
  }

  Future<bool> isToolWindowOpen(String instanceKey) async {
    if (Platform.isLinux) {
      return _linuxChildProcesses.containsKey(instanceKey);
    }
    try {
      final windows = await WindowController.getAll();
      for (final wc in windows) {
        final parsed = ToolWindowPayload.tryDecode(wc.arguments);
        if (parsed != null && parsed.instanceKey == instanceKey) {
          return true;
        }
      }
      return false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<void> closeToolWindowByInstanceKey(String instanceKey) async {
    if (Platform.isLinux) {
      final proc = _linuxChildProcesses.remove(instanceKey);
      if (proc != null) {
        try {
          proc.kill();
        } catch (_) {}
      }
      return;
    }
    try {
      final windows = await WindowController.getAll();
      for (final wc in windows) {
        final parsed = ToolWindowPayload.tryDecode(wc.arguments);
        if (parsed != null && parsed.instanceKey == instanceKey) {
          try {
            await wc.invokeMethod<void>('closeWindow');
          } catch (_) {
            // Ignore already-closed sub-window
          }
        }
      }
    } on MissingPluginException {
      // Headless unit test
    } catch (_) {
      // Ignore cleanup error
    }
  }

  Future<void> _openLinuxChildWindow(ToolWindowPayload payload) async {
    if (payload.isSingleInstancePerDevice &&
        _linuxChildProcesses.containsKey(payload.instanceKey)) {
      return;
    }
    final encoded = base64Encode(utf8.encode(payload.encode()));
    final proc = await Process.start(
      Platform.resolvedExecutable,
      [ToolWindowPayload.linuxWindowArgFlag, encoded],
    );
    final key = payload.instanceKey;
    _linuxChildProcesses[key] = proc;

    proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      if (!line.startsWith(_childEventPrefix)) return;
      final body = line.substring(_childEventPrefix.length);
      try {
        final parsed = jsonDecode(body);
        if (parsed is Map<String, dynamic>) {
          final kind = (parsed['kind'] ?? '').toString();
          final data = parsed['data'];
          if (data is Map) {
            _handleWindowMessage(kind, Map<String, dynamic>.from(data));
          }
        }
      } catch (_) {}
    });

    proc.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      final trimmed = line.trim();
      if (trimmed.isNotEmpty) {
        AppLogStore.instance.warn('linux_win', trimmed);
      }
    });

    unawaited(
      proc.exitCode.then((code) {
        if (identical(_linuxChildProcesses[key], proc)) {
          _linuxChildProcesses.remove(key);
        }
        if (code != 0) {
          final msg = 'Linux 独立窗口进程异常退出 (exitCode=$code)';
          AppLogStore.instance.error('linux_win', msg);
          _onRemoteControlState?.call(key, 'closed', error: msg);
        } else {
          _onRemoteControlState?.call(key, 'closed');
        }
      }),
    );
  }

  Future<void> openToolWindow({required ToolWindowPayload payload}) async {
    if (Platform.isLinux) {
      await _openLinuxChildWindow(payload);
      return;
    }
    if (payload.isSingleInstancePerDevice) {
      try {
        final existingWindows = await WindowController.getAll();
        for (final wc in existingWindows) {
          final parsed = ToolWindowPayload.tryDecode(wc.arguments);
          if (parsed != null && parsed.instanceKey == payload.instanceKey) {
            await wc.show();
            try {
              await wc.invokeMethod<void>('focusWindow');
            } catch (_) {
              // Ignore focus failure on closing window
            }
            return;
          }
        }
      } catch (_) {
        // Proceed to create a fresh window if listing fails
      }
    }

    await WindowController.create(
      WindowConfiguration(
        hiddenAtLaunch: true,
        arguments: payload.encode(),
      ),
    );
  }

  Future<void> broadcastAppearance({
    required ThemeMode themeMode,
    required Locale? locale,
  }) async {
    if (Platform.isLinux) return;
    try {
      final myId = await ensureMainWindowId();
      final windows = await WindowController.getAll();
      final args = <String, dynamic>{
        'theme_mode': themeModeSlug(themeMode),
        'locale_code': localeToSlug(locale),
      };
      for (final wc in windows) {
        if (wc.windowId == myId) continue;
        if (ToolWindowPayload.tryDecode(wc.arguments) == null) continue;
        try {
          await wc.invokeMethod<void>('updateAppearance', args);
        } catch (_) {
          // Ignore closed sub-window
        }
      }
    } on MissingPluginException {
      // Headless unit test
    } catch (_) {
      // Ignore broadcast error
    }
  }

  Future<void> closeAllToolWindows() async {
    if (Platform.isLinux) {
      final procs = List<Process>.from(_linuxChildProcesses.values);
      _linuxChildProcesses.clear();
      for (final p in procs) {
        try {
          p.kill();
        } catch (_) {}
      }
      return;
    }
    try {
      final myId = await ensureMainWindowId();
      final windows = await WindowController.getAll();
      for (final wc in windows) {
        if (wc.windowId == myId) continue;
        if (ToolWindowPayload.tryDecode(wc.arguments) == null) continue;
        try {
          await wc.invokeMethod<void>('closeWindow');
        } catch (_) {
          // Ignore already-closed sub-window
        }
      }
    } on MissingPluginException {
      // Headless unit test
    } catch (_) {
      // Ignore cleanup error
    }
  }
}

/// Root Flutter widget rendered inside every standalone SSH / Files / Clipboard OS window.
class QlinkToolWindowApp extends StatefulWidget {
  final ToolWindowPayload payload;
  final WindowController? windowController;
  final bool autoConnectOrLoad;
  final bool emitChildStdoutEvents;

  const QlinkToolWindowApp({
    super.key,
    required this.payload,
    this.windowController,
    this.autoConnectOrLoad = true,
    this.emitChildStdoutEvents = false,
  });

  @override
  State<QlinkToolWindowApp> createState() => _QlinkToolWindowAppState();
}

class _QlinkToolWindowAppState extends State<QlinkToolWindowApp> {
  late ThemeMode _themeMode;
  late Locale? _locale;
  LinkRouteType? _liveLinkType;
  final _bridge = QlinkBridge();

  @override
  void initState() {
    super.initState();
    _themeMode = widget.payload.themeMode;
    _locale = widget.payload.locale;
    _bindWindowHandlers();
  }

  Future<void> _bindWindowHandlers() async {
    final wc = widget.windowController;
    if (wc == null) return;
    try {
      await wc.setWindowMethodHandler((call) async {
        switch (call.method) {
          case 'updateAppearance':
            if (call.arguments is Map && mounted) {
              final m = Map<String, dynamic>.from(call.arguments as Map);
              final newTheme = parseThemeModeSlug(
                (m['theme_mode'] ?? '').toString(),
              );
              final newLocale = parseLocaleSlug(
                (m['locale_code'] ?? '').toString(),
              );
              setState(() {
                _themeMode = newTheme;
                _locale = newLocale;
              });
              final effectiveLocale =
                  newLocale ?? WidgetsBinding.instance.platformDispatcher.locale;
              final lang =
                  effectiveLocale.languageCode == 'en' ? 'en' : 'zh';
              final localized = lookupAppLocalizations(Locale(lang));
              await QlinkNativeWindow.setTitle(
                widget.payload.localizedTitle(
                  localized,
                  linkType: _liveLinkType,
                ),
              );
            }
          case 'focusWindow':
            await QlinkNativeWindow.focus();
          case 'closeWindow':
            await QlinkNativeWindow.close();
        }
        return null;
      });
    } on MissingPluginException {
      // Headless unit test
    } catch (_) {
      // Ignore handler binding error
    }
  }

  Future<void> _sendToMainWindow(
    String method,
    Map<String, dynamic> data,
  ) async {
    if (widget.emitChildStdoutEvents) {
      try {
        stdout.writeln(
          '${QlinkWindowCoordinator._childEventPrefix}${jsonEncode({'kind': method, 'data': data})}',
        );
      } catch (_) {}
      return;
    }
    final mainId = widget.payload.mainWindowId.trim();
    if (mainId.isEmpty) return;
    try {
      await WindowController.fromWindowId(mainId).invokeMethod<void>(
        method,
        data,
      );
    } catch (_) {
      // Main window unavailable
    }
  }

  Future<void> _notifyPeerConnected(PeerMetadata meta) async {
    if (meta.linkType != LinkRouteType.unknown) {
      _liveLinkType = meta.linkType;
      final effectiveLocale =
          _locale ?? WidgetsBinding.instance.platformDispatcher.locale;
      final lang = effectiveLocale.languageCode == 'en' ? 'en' : 'zh';
      final localized = lookupAppLocalizations(Locale(lang));
      await QlinkNativeWindow.setTitle(
        widget.payload.localizedTitle(localized, linkType: meta.linkType),
      );
    }
    await _sendToMainWindow(
      'peerConnected',
      {
        'meta': {
          'target': meta.target,
          'device_id': meta.deviceId,
          'hostname': meta.hostname,
          'os': meta.osType,
          'arch': meta.osArch,
          'cert_fingerprint': meta.certFingerprint,
          'remote_addr': meta.remoteAddr,
          'link_kind': linkRouteTypeSlug(meta.linkType),
          'transport_mode': meta.plaintext ? 'quic_plaintext' : 'quic_encrypted',
          'rtt_ms': meta.rttMs,
        },
        'used_pin': widget.payload.credentials.fullPin,
        'used_plaintext': widget.payload.device.preferPlaintext,
      },
    );
  }

  Future<void> _notifyRemoteControlState(
    String state, {
    String? error,
    int? fps,
    int? width,
    int? quality,
    String? codec,
    String? decoderMode,
    bool? nativePixelMode,
  }) => _sendToMainWindow(
    'remoteControlState',
    {
      'instance_key': widget.payload.instanceKey,
      'state': state,
      'error': ?error,
      'fps': ?fps,
      'width': ?width,
      'quality': ?quality,
      'codec': ?codec,
      'decoder_mode': ?decoderMode,
      'native_pixel_mode': ?nativePixelMode,
    },
  );

  Future<void> _forwardLogToMain(
    AppLogLevel level,
    String source,
    String message,
  ) => _sendToMainWindow(
    'appendLog',
    {
      'level': switch (level) {
        AppLogLevel.error => 'error',
        AppLogLevel.warn => 'warn',
        AppLogLevel.info => 'info',
      },
      'source': source,
      'message': message,
    },
  );

  @override
  Widget build(BuildContext context) {
    final p = widget.payload;
    final body = switch (p.kind) {
      ToolWindowKind.terminal => DeviceTerminalWindowPage(
          bridge: _bridge,
          settings: p.settings,
          device: p.device,
          credentials: p.credentials,
          onPeerConnected: _notifyPeerConnected,
          autoConnect: widget.autoConnectOrLoad,
        ),
      ToolWindowKind.files => DeviceFilesWindowPage(
          bridge: _bridge,
          settings: p.settings,
          device: p.device,
          credentials: p.credentials,
          onPeerConnected: _notifyPeerConnected,
          autoLoad: widget.autoConnectOrLoad,
        ),
      ToolWindowKind.clipboard => DeviceClipboardWindowPage(
          bridge: _bridge,
          settings: p.settings,
          device: p.device,
          credentials: p.credentials,
          onPeerConnected: _notifyPeerConnected,
        ),
      ToolWindowKind.remoteDesktop => DeviceRemoteDesktopWindowPage(
          payload: p,
          onPeerConnected: _notifyPeerConnected,
          onStateChanged: _notifyRemoteControlState,
          onLog: _forwardLogToMain,
          autoConnect: widget.autoConnectOrLoad,
        ),
    };

    return MaterialApp(
      title: p.title,
      debugShowCheckedModeBanner: false,
      theme: buildQlinkTheme(Brightness.light),
      darkTheme: buildQlinkTheme(Brightness.dark),
      themeMode: _themeMode,
      locale: _locale,
      localizationsDelegates: qlinkLocalizationsDelegates,
      supportedLocales: qlinkSupportedLocales,
      localeResolutionCallback: resolveQlinkLocale,
      home: body,
    );
  }
}

/// Standalone Flutter self-rendered remote desktop page hosted inside its own
/// OS window (`ToolWindowKind.remoteDesktop`) powered by `DesktopRemoteController`.
class DeviceRemoteDesktopWindowPage extends StatefulWidget {
  final ToolWindowPayload payload;
  final void Function(PeerMetadata meta)? onPeerConnected;
  final void Function(
    String state, {
    String? error,
    int? fps,
    int? width,
    int? quality,
    String? codec,
    String? decoderMode,
    bool? nativePixelMode,
  })? onStateChanged;
  final void Function(AppLogLevel level, String source, String message)?
      onLog;
  final bool autoConnect;
  final RemoteControlSession? overrideSession;

  const DeviceRemoteDesktopWindowPage({
    super.key,
    required this.payload,
    this.onPeerConnected,
    this.onStateChanged,
    this.onLog,
    this.autoConnect = true,
    this.overrideSession,
  });

  @override
  State<DeviceRemoteDesktopWindowPage> createState() =>
      _DeviceRemoteDesktopWindowPageState();
}

class _DeviceRemoteDesktopWindowPageState
    extends State<DeviceRemoteDesktopWindowPage> {
  RemoteControlSession? _session;
  String? _startError;
  bool _closedNotified = false;
  bool _peerNotified = false;
  int _lastFps = -999;
  int _lastWidth = -999;
  int _lastQuality = -999;
  String? _lastError;

  @override
  void initState() {
    super.initState();
    if (widget.overrideSession != null) {
      _attachSession(widget.overrideSession!);
    } else if (widget.autoConnect) {
      _startSession();
    }
  }

  @override
  void dispose() {
    _detachListeners();
    _notifyClosedOnce();
    super.dispose();
  }

  void _notifyClosedOnce() {
    if (_closedNotified) return;
    _closedNotified = true;
    widget.onStateChanged?.call('closed');
  }

  void _attachSession(RemoteControlSession session) {
    _session = session;
    session.peerMeta.addListener(_onPeerMeta);
    session.telemetry.addListener(_onTelemetry);
    session.errorMessage.addListener(_onErrorMsg);
    _onPeerMeta();
    _onTelemetry();
    _onErrorMsg();
  }

  void _detachListeners() {
    final s = _session;
    if (s == null) return;
    s.peerMeta.removeListener(_onPeerMeta);
    s.telemetry.removeListener(_onTelemetry);
    s.errorMessage.removeListener(_onErrorMsg);
  }

  void _onPeerMeta() {
    if (_peerNotified) return;
    final meta = _session?.peerMeta.value;
    if (meta != null) {
      _peerNotified = true;
      widget.onPeerConnected?.call(meta);
    }
  }

  void _onTelemetry() {
    final tel = _session?.telemetry.value;
    if (tel == null) return;
    if (tel.policyFps == _lastFps &&
        tel.policyWidth == _lastWidth &&
        tel.policyQuality == _lastQuality) {
      return;
    }
    _lastFps = tel.policyFps;
    _lastWidth = tel.policyWidth;
    _lastQuality = tel.policyQuality;
    widget.onStateChanged?.call(
      'telemetry',
      fps: tel.policyFps,
      width: tel.policyWidth,
      quality: tel.policyQuality,
    );
  }

  void _onErrorMsg() {
    final msg = _session?.errorMessage.value?.trim();
    if (msg != null && msg.isNotEmpty && msg != _lastError) {
      _lastError = msg;
      widget.onStateChanged?.call('error', error: msg);
    }
  }

  void _recordLog(AppLogLevel level, String source, String message) {
    AppLogStore.instance.log(source, message, level: level);
    widget.onLog?.call(level, source, message);
  }

  Future<void> _startSession() async {
    final p = widget.payload;
    final fp = p.certFingerprint.trim().isNotEmpty
        ? p.certFingerprint.trim()
        : p.device.certFingerprint.trim();
    final lanHintRaw = p.device.lanAddressHint?.trim() ?? '';
    _recordLog(
      AppLogLevel.info,
      'window',
      '正在连接 ${p.device.displayTitle} (target=${p.device.connectTarget}, plaintext=${p.device.preferPlaintext})',
    );
    try {
      final session = await DesktopRemoteController.startRemoteControl(
        target: p.device.connectTarget,
        pin: p.credentials.fullPin,
        certFingerprint: fp.isNotEmpty ? fp : null,
        lanHint: lanHintRaw.isNotEmpty ? lanHintRaw : null,
        plaintext: p.device.preferPlaintext,
        settings: p.settings,
        fps: p.initialFps,
        quality: p.initialQuality,
        width: p.initialWidth,
      );
      if (!mounted) {
        await session.stop();
        return;
      }
      setState(() {
        _startError = null;
        _attachSession(session);
      });
    } catch (e) {
      final msg = e.toString();
      _recordLog(AppLogLevel.error, 'window', '启动远程桌面会话失败: $msg');
      widget.onStateChanged?.call('error', error: msg);
      if (!mounted) return;
      setState(() => _startError = msg);
    }
  }

  Future<void> _reconnectSession() async {
    final old = _session;
    _detachListeners();
    setState(() {
      _session = null;
      _startError = null;
      _peerNotified = false;
      _lastError = null;
    });
    if (old != null) {
      await old.stop();
    }
    if (!mounted) return;
    await _startSession();
  }

  Future<void> _closeWindow() async {
    _notifyClosedOnce();
    await QlinkNativeWindow.close();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.payload;
    final s = context.l10n;
    if (_session != null) {
      return RemoteDesktopPage(
        session: _session!,
        title: p.device.displayTitle,
        initialPeerOs: p.device.osType,
        initialFps: p.initialFps,
        initialWidth: p.initialWidth,
        initialQuality: p.initialQuality,
        initialCodec: p.initialCodec,
        initialDecoderMode: p.initialDecoderMode,
        initialNativePixelMode: p.initialNativePixelMode,
        desktopMode: true,
        onFirstFrame: () => widget.onStateChanged?.call('ready'),
        onToggleFullscreen: QlinkNativeWindow.toggleFullscreen,
        onCloseRequested: _closeWindow,
        onReconnect: _reconnectSession,
        onPreferencesChanged: ({
          fps,
          width,
          quality,
          codec,
          decoderMode,
          nativePixelMode,
        }) => widget.onStateChanged?.call(
          'prefs',
          fps: fps,
          width: width,
          quality: quality,
          codec: codec,
          decoderMode: decoderMode,
          nativePixelMode: nativePixelMode,
        ),
      );
    }
    if (!widget.autoConnect) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(
          child: Text(
            'Remote Desktop Standby',
            style: TextStyle(color: Colors.white70),
          ),
        ),
      );
    }
    if (_startError != null) {
      return Scaffold(
        backgroundColor: const Color(0xFF090D16),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.warning_amber_rounded,
                    color: Color(0xFFF87171),
                    size: 36,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    s.remoteStartFailedTitle,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  SelectableText(
                    _startError!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Color(0xFFFCA5A5), fontSize: 13),
                  ),
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      OutlinedButton.icon(
                        onPressed: () => showAppLogDialog(context),
                        icon: const Icon(Icons.article_outlined, size: 16),
                        label: Text(s.btnViewCopyLogs),
                      ),
                      TextButton(
                        onPressed: _closeWindow,
                        child: Text(s.btnCloseWindow),
                      ),
                      FilledButton.icon(
                        onPressed: () {
                          setState(() => _startError = null);
                          _startSession();
                        },
                        icon: const Icon(Icons.refresh_rounded, size: 16),
                        label: Text(s.btnRetry),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    return Scaffold(
      backgroundColor: Colors.black,
      body: Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 12),
            Text(
              s.remoteStartingWindow,
              style: const TextStyle(color: Colors.white, fontSize: 14),
            ),
          ],
        ),
      ),
    );
  }
}
