import 'dart:convert';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'bridge.dart';
import 'device_store.dart';
import 'l10n/l10n.dart';
import 'theme.dart';
import 'widgets/device_tools.dart';

enum ToolWindowKind { terminal, files, clipboard }

String toolWindowKindSlug(ToolWindowKind kind) => switch (kind) {
  ToolWindowKind.terminal => 'terminal',
  ToolWindowKind.files => 'files',
  ToolWindowKind.clipboard => 'clipboard',
};

ToolWindowKind? parseToolWindowKind(String raw) => switch (raw.trim()) {
  'terminal' => ToolWindowKind.terminal,
  'files' => ToolWindowKind.files,
  'clipboard' => ToolWindowKind.clipboard,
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

String localeToSlug(Locale? locale) => locale?.languageCode ?? '';

Locale? parseLocaleSlug(String raw) {
  final t = raw.trim().toLowerCase();
  if (t.isEmpty) return null;
  return Locale(t);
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
  });

  ParsedConnectionPin get credentials => ParsedConnectionPin(
    certFingerprint: certFingerprint,
    accessSecret: accessSecret,
  );

  Locale? get locale => parseLocaleSlug(localeCode);

  bool get isSingleInstancePerDevice => kind != ToolWindowKind.terminal;

  String localizedTitle(AppLocalizations l10n) {
    final prefix = switch (kind) {
      ToolWindowKind.terminal => l10n.btnTerminal,
      ToolWindowKind.files => l10n.btnFiles,
      ToolWindowKind.clipboard => l10n.btnClipboard,
    };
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
  };

  String encode() => jsonEncode(toJson());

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
      );
    } catch (_) {
      return null;
    }
  }
}

/// Manages spawning, deduplicating, theme/locale broadcasting, peer updates, and
/// shutdown cleanup for standalone tool OS windows from the main QLink window.
class QlinkWindowCoordinator {
  String? _mainWindowId;

  Future<String> ensureMainWindowId() async {
    if (_mainWindowId != null && _mainWindowId!.isNotEmpty) {
      return _mainWindowId!;
    }
    try {
      final ctrl = await WindowController.fromCurrentEngine();
      _mainWindowId = ctrl.windowId;
      return ctrl.windowId;
    } catch (_) {
      return '';
    }
  }

  Future<void> listenPeerUpdates(
    void Function(PeerMetadata meta, String usedPin, bool usedPlaintext)
        onPeerConnected,
  ) async {
    try {
      final ctrl = await WindowController.fromCurrentEngine();
      _mainWindowId = ctrl.windowId;
      await ctrl.setWindowMethodHandler((call) async {
        if (call.method == 'peerConnected' && call.arguments is Map) {
          final m = Map<String, dynamic>.from(call.arguments as Map);
          final metaMap = m['meta'];
          if (metaMap is Map) {
            final meta = PeerMetadata.tryParse(jsonEncode(metaMap));
            if (meta != null) {
              onPeerConnected(
                meta,
                (m['used_pin'] ?? '').toString(),
                m['used_plaintext'] == true,
              );
            }
          }
        }
        return null;
      });
    } on MissingPluginException {
      // Headless unit test
    } catch (_) {
      // Multi-window handler unavailable
    }
  }

  Future<void> openToolWindow({required ToolWindowPayload payload}) async {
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

  const QlinkToolWindowApp({
    super.key,
    required this.payload,
    this.windowController,
    this.autoConnectOrLoad = true,
  });

  @override
  State<QlinkToolWindowApp> createState() => _QlinkToolWindowAppState();
}

class _QlinkToolWindowAppState extends State<QlinkToolWindowApp> {
  late ThemeMode _themeMode;
  late Locale? _locale;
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
                widget.payload.localizedTitle(localized),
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

  Future<void> _notifyPeerConnected(PeerMetadata meta) async {
    final mainId = widget.payload.mainWindowId.trim();
    if (mainId.isEmpty) return;
    try {
      await WindowController.fromWindowId(mainId).invokeMethod<void>(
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
    } catch (_) {
      // Main window unavailable
    }
  }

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
    };

    return MaterialApp(
      title: p.title,
      debugShowCheckedModeBanner: false,
      theme: buildQlinkTheme(Brightness.light),
      darkTheme: buildQlinkTheme(Brightness.dark),
      themeMode: _themeMode,
      locale: _locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: body,
    );
  }
}
