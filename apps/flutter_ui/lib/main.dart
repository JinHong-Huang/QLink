import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'app_logger.dart';
import 'bridge.dart';
import 'device_store.dart';
import 'l10n/l10n.dart';
import 'pages/devices_page.dart';
import 'pages/home_page.dart';
import 'pages/present_page.dart';
import 'pages/remote_desktop_page.dart';
import 'pages/settings_page.dart';
import 'remote_native_bridge.dart';
import 'theme.dart';
import 'widgets.dart';
import 'widgets/device_card.dart';
import 'window_manager.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  String? androidStorePath;
  if (Platform.isAndroid) {
    final dataDir = await AndroidRemoteController.initDataDir();
    if (dataDir.isNotEmpty) {
      androidStorePath = '$dataDir/devices.json';
    }
  } else {
    final linuxPayload = Platform.isLinux
        ? ToolWindowPayload.tryParseLinuxWindowArgs(args)
        : null;
    if (linuxPayload != null) {
      await QlinkNativeWindow.setSize(
        linuxPayload.width,
        linuxPayload.height,
        center: true,
      );
      await QlinkNativeWindow.setTitle(linuxPayload.title);
      runApp(
        QlinkToolWindowApp(
          payload: linuxPayload,
          emitChildStdoutEvents: true,
        ),
      );
      await QlinkNativeWindow.focus();
      return;
    }

    WindowController? currentWindow;
    ToolWindowPayload? toolPayload;
    try {
      currentWindow = await WindowController.fromCurrentEngine();
      toolPayload = ToolWindowPayload.tryDecode(currentWindow.arguments);
    } catch (_) {}

    if (toolPayload != null) {
      await QlinkNativeWindow.setSize(
        toolPayload.width,
        toolPayload.height,
        center: true,
      );
      await QlinkNativeWindow.setTitle(toolPayload.title);
      runApp(
        QlinkToolWindowApp(
          payload: toolPayload,
          windowController: currentWindow,
        ),
      );
      await currentWindow?.show();
      await QlinkNativeWindow.focus();
      return;
    }
  }

  runApp(QlinkApp(deviceStorePath: androidStorePath));
}

class QlinkApp extends StatefulWidget {
  final String? deviceStorePath;
  final bool autoProbeOnInit;

  const QlinkApp({
    super.key,
    this.deviceStorePath,
    this.autoProbeOnInit = true,
  });

  @override
  State<QlinkApp> createState() => _QlinkAppState();
}

class _QlinkAppState extends State<QlinkApp> {
  final _windowCoordinator = QlinkWindowCoordinator();
  ThemeMode _themeMode = ThemeMode.light;
  Locale? _locale = kZhCnLocale;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'QLink',
      debugShowCheckedModeBanner: false,
      theme: buildQlinkTheme(Brightness.light),
      darkTheme: buildQlinkTheme(Brightness.dark),
      themeMode: _themeMode,
      locale: _locale,
      localizationsDelegates: qlinkLocalizationsDelegates,
      supportedLocales: qlinkSupportedLocales,
      localeResolutionCallback: resolveQlinkLocale,
      home: QlinkShell(
        locale: _locale,
        themeMode: _themeMode,
        windowCoordinator: _windowCoordinator,
        deviceStorePath: widget.deviceStorePath,
        autoProbeOnInit: widget.autoProbeOnInit,
        onLocaleChanged: (l) {
          setState(() => _locale = l);
          _windowCoordinator.broadcastAppearance(
            themeMode: _themeMode,
            locale: l,
          );
        },
        onThemeModeChanged: (m) {
          setState(() => _themeMode = m);
          _windowCoordinator.broadcastAppearance(
            themeMode: m,
            locale: _locale,
          );
        },
      ),
    );
  }
}

class QlinkShell extends StatefulWidget {
  final Locale? locale;
  final ThemeMode themeMode;
  final QlinkWindowCoordinator? windowCoordinator;
  final String? deviceStorePath;
  final bool autoProbeOnInit;
  final ValueChanged<Locale?> onLocaleChanged;
  final ValueChanged<ThemeMode> onThemeModeChanged;

  const QlinkShell({
    super.key,
    required this.locale,
    required this.themeMode,
    this.windowCoordinator,
    this.deviceStorePath,
    this.autoProbeOnInit = true,
    required this.onLocaleChanged,
    required this.onThemeModeChanged,
  });

  @override
  State<QlinkShell> createState() => _QlinkShellState();
}

class _QlinkShellState extends State<QlinkShell> with WidgetsBindingObserver {
  final _bridge = QlinkBridge();
  late final QlinkWindowCoordinator _windowCoordinator;
  late final DeviceStore _deviceStore;
  final _uiRev = ValueNotifier<int>(0);
  final _settings = SelfHostedSettings();
  final _hostConfig = HostConfig();
  bool _refreshingAllDevices = false;
  Timer? _deviceAutoRefreshTimer;
  bool _appInForeground = true;
  DateTime? _lastAutoRefreshAt;
  String? _controllingTarget;

  final _targetCtrl = TextEditingController(text: '127.0.0.1:21116');
  final _pinCtrl = TextEditingController();
  String _activeCertFp = '';
  String? _activeLanHint;
  final _rvAddrCtrl = TextEditingController();
  final _rvKeyCtrl = TextEditingController();
  final _shareCodeCtrl = TextEditingController();
  final _addTargetCtrl = TextEditingController();
  final _presenterNameCtrl = TextEditingController(text: '教师机');

  int _navIndex = 0; // 0=Home (Host Settings), 1=Devices, 2=Settings
  bool _usePlaintext = false;
  bool _busy = false;
  final List<String> _phases = [];
  String _consoleLog = 'Ready · QLink QUIC Engine';
  List<DiscoveredPeer> _lanPeers = [];

  // Host (controlled) daemon state on Home tab
  ManagedProcess? _hostProc;
  LocalAgentInfo _hostInfo = LocalAgentInfo();
  bool _hostStarting = false;
  String? _hostError;
  bool _hostPortInUse = false;
  String? _hostCaptureAlert;
  String? _hostCaptureHint;
  bool _macScreenRecordingMissing = false;
  bool _macAccessibilityMissing = false;
  Completer<IssuedQuickCode>? _pendingQuickCodeCompleter;

  // Remote Control window live session state
  String? _activeControlInstanceKey;
  bool _controlLaunching = false;
  int _controlFps = 0; // 0 = Auto
  int _controlWidth = -1; // -1 = Auto
  int _controlQuality = 0; // 0 = Auto
  String _controlCodec = 'auto';
  String _controlDecoderMode = 'auto';
  bool _controlNativePixelMode = false;

  // Presentation state
  PresentMode _presentMode = PresentMode.windowed;
  bool _multiSelectSources = false;
  bool _multiSelectTargets = true;
  bool _useMulticast = false;
  bool _openTeacherPreview = true;
  int _presentFps = 0; // 0 = Auto ABR
  int _presentWidth = -1; // -1 = Auto ABR, 0 = Original unscaled
  int _presentQuality = 0; // 0 = Auto ABR
  LiveTelemetry? _presentTelemetry;
  final List<PresentTargetOption> _manualTargets = [
    const PresentTargetOption(
      addressOrId: '127.0.0.1:21116',
      label: 'Local Agent',
      subtitle: '127.0.0.1:21116',
    ),
  ];
  final Set<String> _selectedTargets = {'127.0.0.1:21116'};
  final Set<String> _selectedSources = {'screen:0'};
  ManagedProcess? _activePresentation;
  String? _previewUrl;
  final List<String> _presentLogs = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isAndroid) {
      _navIndex = 1;
    }
    _windowCoordinator = widget.windowCoordinator ?? QlinkWindowCoordinator();
    _deviceStore = DeviceStore(customPath: widget.deviceStorePath);
    _deviceStore.load();
    if (!Platform.isAndroid) {
      _windowCoordinator.listenPeerUpdates(
        (meta, usedPin, usedPlaintext) {
          if (!mounted) return;
          setState(() {
            _recordConnectedPeer(
              meta,
              usedPin: usedPin.isNotEmpty ? usedPin : null,
              usedPlaintext: usedPlaintext,
            );
          });
        },
        onRemoteControlState: (
          instanceKey,
          state, {
          error,
          fps,
          width,
          quality,
          codec,
          decoderMode,
          nativePixelMode,
        }) {
          if (!mounted) return;
          if (state == 'telemetry' || state == 'prefs') {
            if (fps != null) _controlFps = fps;
            if (width != null) _controlWidth = width;
            if (quality != null) _controlQuality = quality;
            if (codec != null && codec.isNotEmpty) _controlCodec = codec;
            if (decoderMode != null && decoderMode.isNotEmpty) {
              _controlDecoderMode = decoderMode;
            }
            if (nativePixelMode != null) {
              _controlNativePixelMode = nativePixelMode;
            }
            final prefTarget = _controllingTarget ??
                (instanceKey.startsWith('remote_desktop:')
                    ? instanceKey.substring('remote_desktop:'.length)
                    : '');
            if (prefTarget.isNotEmpty) {
              _deviceStore.updateControlPreferences(
                target: prefTarget,
                fps: fps,
                width: width,
                quality: quality,
                codec: codec,
                decoderMode: decoderMode,
                nativePixelMode: nativePixelMode,
              );
            }
            return;
          }
          if (instanceKey != _activeControlInstanceKey) return;
          switch (state) {
            case 'ready':
              AppLogStore.instance.info('control', '远程控制窗口首帧就绪 ($instanceKey)');
              if (_controlLaunching) {
                setState(() => _controlLaunching = false);
              }
            case 'error':
              if (_controlLaunching) {
                setState(() => _controlLaunching = false);
              }
              if (error != null && error.trim().isNotEmpty) {
                AppLogStore.instance.error('control', error.trim());
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(error.trim()),
                    duration: const Duration(seconds: 6),
                  ),
                );
              }
            case 'closed':
              AppLogStore.instance.info('control', '远程控制窗口已关闭 ($instanceKey)');
              setState(() {
                _activeControlInstanceKey = null;
                _controlLaunching = false;
                _controllingTarget = null;
                _consoleLog = 'Remote control closed';
              });
          }
        },
      );
    }
    if (widget.autoProbeOnInit) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (!Platform.isAndroid) {
          _refreshMacPermissions();
          _loadLocalHostInfo();
        }
        if (_deviceStore.devices.isNotEmpty) {
          _refreshAllDevices(mediaTest: false);
        }
      });
      _deviceAutoRefreshTimer = Timer.periodic(
        const Duration(seconds: 30),
        (_) {
          if (!mounted ||
              !_appInForeground ||
              _refreshingAllDevices ||
              _deviceStore.devices.isEmpty) {
            return;
          }
          _refreshAllDevices(mediaTest: false, silent: true);
        },
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appInForeground = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed && mounted) {
      if (Platform.isMacOS) {
        _refreshMacPermissions();
      }
      if (widget.autoProbeOnInit &&
          !_refreshingAllDevices &&
          _deviceStore.devices.isNotEmpty) {
        final elapsed = _lastAutoRefreshAt == null
            ? const Duration(seconds: 999)
            : DateTime.now().difference(_lastAutoRefreshAt!);
        if (elapsed >= const Duration(seconds: 15)) {
          _refreshAllDevices(mediaTest: false, silent: true);
        }
      }
    }
  }

  Future<void> _refreshMacPermissions() async {
    final st = await QlinkBridge.checkMacPermissions();
    if (!mounted) return;
    setState(() {
      _macScreenRecordingMissing = !st.screenRecording;
      _macAccessibilityMissing = !st.accessibility;
      if (st.screenRecording &&
          _hostCaptureAlert != null &&
          _hostCaptureAlert!.contains('TCC')) {
        // Keep alert only if active capture still emits it; permission check alone may cache pre-restart status.
      }
    });
  }

  Future<void> _openMacScreenRecordingGuide() async {
    await QlinkBridge.requestMacScreenRecording();
    await QlinkBridge.openMacPrivacySettings(accessibility: false);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          '请在系统设置「录屏与系统录音」中删除旧的 qlink_ui 后重新勾选授权，并重启应用。',
        ),
        duration: Duration(seconds: 6),
      ),
    );
  }

  Future<void> _openMacAccessibilityGuide() async {
    await QlinkBridge.openMacPrivacySettings(accessibility: true);
  }

  String _currentThemeSlug() => switch (widget.themeMode) {
    ThemeMode.light => 'light',
    ThemeMode.dark => 'dark',
    ThemeMode.system => 'system',
  };

  @override
  void didUpdateWidget(covariant QlinkShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.themeMode != widget.themeMode) {
      final slug = _currentThemeSlug();
      _activePresentation?.sendTheme(slug);
      _hostProc?.sendTheme(slug);
    }
  }

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _uiRev.value++;
  }

  @override
  void dispose() {
    _deviceAutoRefreshTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _windowCoordinator.closeAllToolWindows();
    _uiRev.dispose();
    _hostProc?.stop();
    _activePresentation?.stop();
    _targetCtrl.dispose();
    _pinCtrl.dispose();
    _rvAddrCtrl.dispose();
    _rvKeyCtrl.dispose();
    _shareCodeCtrl.dispose();
    _addTargetCtrl.dispose();
    _presenterNameCtrl.dispose();
    super.dispose();
  }

  List<PresentTargetOption> _allPresentTargets() {
    final seen = <String>{};
    final out = <PresentTargetOption>[];
    for (final d in _deviceStore.devices) {
      final key = d.connectTarget;
      if (key.isNotEmpty && seen.add(key)) {
        final dot = switch (d.onlineState) {
          DeviceOnlineState.online => '🟢',
          DeviceOnlineState.authFailed => '🟠',
          DeviceOnlineState.offline => '🔴',
          DeviceOnlineState.checking => '🟡',
          DeviceOnlineState.unknown => '⚪',
        };
        out.add(
          PresentTargetOption(
            addressOrId: key,
            label: '$dot ${d.displayTitle}',
            subtitle:
                '${d.address}${d.deviceId.isNotEmpty ? ' · ID ${d.deviceId}' : ''}',
          ),
        );
      }
    }
    for (final p in _lanPeers) {
      if (seen.add(p.address)) {
        out.add(
          PresentTargetOption(
            addressOrId: p.address,
            label: '🟢 ${p.name}',
            subtitle: 'LAN ${p.address} · ID ${p.deviceId}',
          ),
        );
      }
    }
    for (final m in _manualTargets) {
      if (seen.add(m.addressOrId)) {
        out.add(m);
      }
    }
    return out;
  }

  // --- Remote Device Card Store & Probing Helpers ---
  void _recordConnectedPeer(
    PeerMetadata meta, {
    String? usedPin,
    bool? usedPlaintext,
    double? jitterMs,
    double? lossPct,
    double? throughputMbps,
    bool markConnectedNow = true,
  }) {
    String? secret;
    if (usedPin != null && usedPin.trim().isNotEmpty) {
      final parsed = validateConnectionPin(
        usedPin,
        pinnedCertFp: meta.certFingerprint.isNotEmpty
            ? meta.certFingerprint
            : (_activeCertFp.isNotEmpty ? _activeCertFp : null),
      ).parsed;
      secret = parsed?.accessSecret;
    }
    _deviceStore.upsertConnected(
      target: meta.target,
      deviceId: meta.deviceId,
      hostname: meta.hostname,
      osType: meta.osType,
      osArch: meta.osArch,
      remoteAddr: meta.remoteAddr,
      linkType: meta.linkType,
      plaintext: usedPlaintext ?? meta.plaintext,
      rttMs: meta.rttMs,
      jitterMs: jitterMs,
      lossPct: lossPct,
      throughputMbps: throughputMbps,
      certFingerprint: meta.certFingerprint,
      accessSecret: secret,
      markConnectedNow: markConnectedNow,
    );
  }

  Future<ParsedConnectionPin?> _ensurePinForDevice(RemoteDevice dev) async {
    if (dev.hasValidCredentials) {
      return ParsedConnectionPin(
        certFingerprint: dev.certFingerprint.trim().toLowerCase(),
        accessSecret: dev.accessSecret,
      );
    }
    final prompted = await showPromptPinDialog(
      context: context,
      device: dev,
    );
    if (prompted == null || !mounted) return null;
    setState(() {
      dev.certFingerprint = prompted.certFingerprint;
      if (dev.rememberSecret) {
        dev.accessSecret = prompted.accessSecret;
      }
      dev.authError = '';
      _deviceStore.save();
    });
    return prompted;
  }

  Future<void> _updatePinForDevice(RemoteDevice dev) async {
    final s = context.l10n;
    final prompted = await showPromptPinDialog(
      context: context,
      device: dev,
      confirmLabel: s.btnSaveAndRetest,
    );
    if (prompted == null || !mounted) return;
    setState(() {
      dev.certFingerprint = prompted.certFingerprint;
      dev.accessSecret = prompted.accessSecret;
      dev.rememberSecret = true;
      dev.authError = '';
      dev.lastError = null;
      _deviceStore.save();
    });
    await _probeSingleDevice(dev, mediaTest: false);
  }

  Future<void> _probeSingleDevice(
    RemoteDevice dev, {
    bool mediaTest = true,
    bool promptIfMissing = false,
    bool silent = false,
  }) async {
    ParsedConnectionPin? creds;
    if (dev.hasValidCredentials) {
      creds = ParsedConnectionPin(
        certFingerprint: dev.certFingerprint.trim().toLowerCase(),
        accessSecret: dev.accessSecret,
      );
    } else if (promptIfMissing) {
      creds = await _ensurePinForDevice(dev);
      if (creds == null || !mounted) return;
    }

    if (!silent) {
      setState(() {
        dev.onlineState = DeviceOnlineState.checking;
        dev.lastError = null;
      });
    }
    final res = await _bridge.probeDevice(
      target: dev.connectTarget,
      pin: creds?.fullPin ?? '',
      certFingerprint: creds?.certFingerprint,
      lanHint: dev.lanAddressHint,
      plaintext: dev.preferPlaintext,
      settings: _settings,
      count: mediaTest ? 4 : 2,
      mediaTest: mediaTest,
    );
    if (!mounted) return;
    setState(() {
      dev.lastCheckedAt = DateTime.now();
      final isOnline =
          res.status == ProbeStatus.online &&
          res.online &&
          (res.lossPct == null || res.lossPct! < 100.0);
      if (isOnline) {
        _deviceStore.upsertConnected(
          target: dev.connectTarget,
          deviceId: res.deviceId.isNotEmpty ? res.deviceId : dev.deviceId,
          hostname: res.hostname.isNotEmpty ? res.hostname : dev.hostname,
          osType: res.osType.isNotEmpty ? res.osType : dev.osType,
          osArch: res.osArch.isNotEmpty ? res.osArch : dev.osArch,
          remoteAddr: res.remoteAddr,
          linkType: res.linkType,
          plaintext: res.plaintext,
          rttMs: res.rttAvgMs,
          jitterMs: res.jitterMs,
          lossPct: res.lossPct,
          throughputMbps: res.throughputMbps,
          certFingerprint: res.certFingerprint.isNotEmpty
              ? res.certFingerprint
              : (creds?.certFingerprint ?? dev.certFingerprint),
          accessSecret: creds?.accessSecret,
          markConnectedNow: false,
        );
      } else if (res.status == ProbeStatus.authFailed) {
        dev.onlineState = DeviceOnlineState.authFailed;
        dev.authError = res.authError.isNotEmpty ? res.authError : 'bad_secret';
        dev.rttMs = null;
        dev.jitterMs = null;
        dev.lossPct = null;
        if (res.deviceId.isNotEmpty && dev.deviceId.isEmpty) {
          dev.deviceId = res.deviceId;
        }
        dev.lastError = res.error ?? 'Authentication failed';
        _deviceStore.sort();
        _deviceStore.save();
      } else {
        dev.onlineState = DeviceOnlineState.offline;
        dev.authError = '';
        dev.rttMs = null;
        dev.jitterMs = null;
        dev.lossPct = null;
        dev.lastError = res.error ?? 'Unreachable';
        _deviceStore.sort();
        _deviceStore.save();
      }
    });
  }

  Future<void> _refreshAllDevices({
    bool mediaTest = false,
    bool silent = false,
  }) async {
    if (_refreshingAllDevices || _deviceStore.devices.isEmpty) return;
    _lastAutoRefreshAt = DateTime.now();
    if (silent) {
      _refreshingAllDevices = true;
    } else {
      setState(() => _refreshingAllDevices = true);
    }
    final snapshot = List<RemoteDevice>.from(_deviceStore.devices);
    const maxConcurrent = 4;
    var cursor = 0;

    Future<void> worker() async {
      while (cursor < snapshot.length && mounted) {
        final dev = snapshot[cursor++];
        await _probeSingleDevice(
          dev,
          mediaTest: mediaTest,
          promptIfMissing: false,
          silent: silent,
        );
      }
    }

    await Future.wait(
      List.generate(min(maxConcurrent, snapshot.length), (_) => worker()),
    );
    if (!mounted) {
      _refreshingAllDevices = false;
      return;
    }
    if (silent) {
      _refreshingAllDevices = false;
    } else {
      setState(() => _refreshingAllDevices = false);
    }
  }

  Future<void> _openAddConnectDeviceDialog({
    String initialTarget = '',
    String initialHostname = '',
    String initialOsType = '',
  }) async {
    final result = await showAddOrConnectDeviceDialog(
      context: context,
      initialTarget: initialTarget,
      initialHostname: initialHostname,
      initialOsType: initialOsType,
      initialPlaintext: _usePlaintext,
    );
    if (result == null || !mounted) return;
    final dev = result.device;
    setState(() {
      _deviceStore.addOrUpdateManual(dev);
      _selectDeviceIntoQuickBar(dev, overridePin: result.connectPin);
    });
    if (result.connectNow) {
      if (dev.preferPlaintext) {
        final confirmed = await showUnencryptedConnectionWarningDialog(
          context: context,
          deviceName: dev.displayTitle,
        );
        if (!confirmed || !mounted) {
          if (mounted && dev.connectTarget.isNotEmpty) {
            await _probeSingleDevice(dev, mediaTest: false);
          }
          return;
        }
      }
      await _startRemoteControl();
    } else if (dev.connectTarget.isNotEmpty) {
      await _probeSingleDevice(dev, mediaTest: false);
    }
  }

  Future<void> _editExistingDevice(RemoteDevice existing) async {
    final updated = await showDeviceEditDialog(
      context: context,
      existing: existing,
    );
    if (updated == null || !mounted) return;
    setState(() {
      _deviceStore.addOrUpdateManual(updated);
    });
  }

  void _selectDeviceIntoQuickBar(RemoteDevice dev, {String? overridePin}) {
    _targetCtrl.text = dev.connectTarget;
    _activeCertFp = dev.certFingerprint;
    _activeLanHint = dev.lanAddressHint;
    if (overridePin != null && overridePin.trim().isNotEmpty) {
      _pinCtrl.text = overridePin.trim();
    } else if (dev.hasValidCredentials) {
      _pinCtrl.text = dev.connectionPin;
    } else {
      _pinCtrl.text = '';
    }
    _usePlaintext = dev.preferPlaintext;
  }

  Future<void> _controlDevice(RemoteDevice dev) async {
    final target = dev.connectTarget;
    final isSameTarget = _controllingTarget == target ||
        _controllingTarget == dev.deviceId ||
        _controllingTarget == dev.address;
    if (Platform.isAndroid) {
      if (_controlLaunching && isSameTarget) {
        return;
      }
    } else if (_activeControlInstanceKey != null && isSameTarget) {
      final stillOpen = await _windowCoordinator.isToolWindowOpen(
        _activeControlInstanceKey!,
      );
      if (!mounted) return;
      if (stillOpen) {
        if (_controlLaunching) return;
        _stopRemoteControl();
        return;
      }
      setState(() {
        _activeControlInstanceKey = null;
        _controlLaunching = false;
        _controllingTarget = null;
      });
    }
    final creds = await _ensurePinForDevice(dev);
    if (creds == null || !mounted) return;
    setState(() => _selectDeviceIntoQuickBar(dev, overridePin: creds.fullPin));
    await _startRemoteControl();
  }

  Future<void> _openToolWindow(RemoteDevice dev, ToolWindowKind kind) async {
    final s = context.l10n;
    final creds = await _ensurePinForDevice(dev);
    if (creds == null || !mounted) return;

    final mainWindowId = await _windowCoordinator.ensureMainWindowId();
    if (!mounted) return;
    final (w, h) = ToolWindowPayload.defaultDimensions(kind);
    final titlePrefix = switch (kind) {
      ToolWindowKind.terminal => s.btnTerminal,
      ToolWindowKind.files => s.btnFiles,
      ToolWindowKind.clipboard => s.btnClipboard,
      ToolWindowKind.remoteDesktop => s.btnStartControl,
    };
    final payload = ToolWindowPayload(
      kind: kind,
      mainWindowId: mainWindowId,
      instanceKey: ToolWindowPayload.buildInstanceKey(kind, dev),
      device: dev,
      certFingerprint: creds.certFingerprint,
      accessSecret: creds.accessSecret,
      settings: _settings,
      themeMode: widget.themeMode,
      localeCode: localeToSlug(widget.locale),
      title: '$titlePrefix · ${dev.displayTitle}',
      width: w,
      height: h,
    );
    try {
      await _windowCoordinator.openToolWindow(payload: payload);
    } catch (e) {
      if (!mounted) return;
      setState(() => _consoleLog = 'Failed to open window ($titlePrefix): $e');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to open window: $e')),
      );
    }
  }

  Future<void> _filesForDevice(RemoteDevice dev) =>
      _openToolWindow(dev, ToolWindowKind.files);

  Future<void> _terminalForDevice(RemoteDevice dev) =>
      _openToolWindow(dev, ToolWindowKind.terminal);

  Future<void> _clipboardForDevice(RemoteDevice dev) =>
      _openToolWindow(dev, ToolWindowKind.clipboard);

  void _presentToDevice(RemoteDevice dev) {
    setState(() {
      _selectDeviceIntoQuickBar(dev);
      _selectedTargets
        ..clear()
        ..add(dev.connectTarget);
    });
    _openPresentationModal();
  }

  Future<void> _openPresentationModal() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final p = QlinkPalette.of(ctx);
        return Dialog(
          backgroundColor: p.canvas,
          insetPadding: const EdgeInsets.all(24),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: p.border),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 820, maxHeight: 740),
            child: ListenableBuilder(
              listenable: _uiRev,
              builder: (_, _) => PresentPage(
                mode: _presentMode,
                onModeChanged: (m) => setState(() => _presentMode = m),
                multiSelectSources: _multiSelectSources,
                onMultiSelectSourcesChanged: (v) => setState(() {
                  _multiSelectSources = v;
                  if (!v && _selectedSources.length > 1) {
                    final first = _selectedSources.first;
                    _selectedSources
                      ..clear()
                      ..add(first);
                  }
                }),
                selectedSources: _selectedSources,
                onToggleSource: (spec) => setState(() {
                  if (_multiSelectSources) {
                    if (_selectedSources.contains(spec)) {
                      if (_selectedSources.length > 1) {
                        _selectedSources.remove(spec);
                      }
                    } else {
                      _selectedSources.add(spec);
                    }
                  } else {
                    _selectedSources
                      ..clear()
                      ..add(spec);
                  }
                }),
                multiSelectTargets: _multiSelectTargets,
                onMultiSelectTargetsChanged: (v) => setState(() {
                  _multiSelectTargets = v;
                  if (!v && _selectedTargets.length > 1) {
                    final first = _selectedTargets.first;
                    _selectedTargets
                      ..clear()
                      ..add(first);
                  }
                }),
                allTargets: _allPresentTargets(),
                selectedTargets: _selectedTargets,
                onToggleTarget: (id) => setState(() {
                  if (_multiSelectTargets) {
                    if (_selectedTargets.contains(id)) {
                      _selectedTargets.remove(id);
                    } else {
                      _selectedTargets.add(id);
                    }
                  } else {
                    _selectedTargets
                      ..clear()
                      ..add(id);
                  }
                }),
                onSelectAllOrClear: () => setState(() {
                  final all = _allPresentTargets();
                  if (_selectedTargets.length == all.length) {
                    _selectedTargets.clear();
                  } else {
                    _selectedTargets.addAll(all.map((e) => e.addressOrId));
                  }
                }),
                onScanLan: _scanLan,
                addTargetCtrl: _addTargetCtrl,
                onAddTarget: () {
                  final t = _addTargetCtrl.text.trim();
                  if (t.isEmpty) return;
                  setState(() {
                    if (!_manualTargets.any((e) => e.addressOrId == t)) {
                      _manualTargets.add(
                        PresentTargetOption(
                          addressOrId: t,
                          label: t,
                          subtitle: 'Manual',
                        ),
                      );
                    }
                    if (_multiSelectTargets) {
                      _selectedTargets.add(t);
                    } else {
                      _selectedTargets
                        ..clear()
                        ..add(t);
                    }
                    _addTargetCtrl.clear();
                  });
                },
                presenterNameCtrl: _presenterNameCtrl,
                fps: _presentFps,
                onFpsChanged: (v) {
                  setState(() => _presentFps = v);
                  _activePresentation?.sendPolicy(fps: v);
                },
                width: _presentWidth,
                onWidthChanged: (v) {
                  final q = _defaultQualityForWidth(v);
                  setState(() {
                    _presentWidth = v;
                    _presentQuality = q;
                  });
                  _activePresentation?.sendPolicy(maxWidth: v, quality: q);
                },
                onPreset: _applyPresentPreset,
                telemetry: _presentTelemetry,
                useMulticast: _useMulticast,
                onMulticastChanged: (v) => setState(() => _useMulticast = v),
                openPreview: _openTeacherPreview,
                onOpenPreviewChanged: (v) =>
                    setState(() => _openTeacherPreview = v),
                presenting: _activePresentation != null,
                onStart: _startPresentation,
                onStop: _stopPresentation,
                previewUrl: _previewUrl,
                logs: _presentLogs,
                onClose: () => Navigator.of(ctx).pop(),
              ),
            ),
          ),
        );
      },
    );
  }

  // --- Host (Controlled) Controls ---
  Future<void> _loadLocalHostInfo({
    bool resetCert = false,
    bool refreshPin = false,
    bool applyPolicy = false,
  }) async {
    final info = await _bridge.queryLocalAgentInfo(
      host: _hostConfig,
      resetCert: resetCert,
      refreshPin: refreshPin,
      applyPolicy: applyPolicy,
    );
    if (!mounted || info == null) return;
    setState(() {
      _hostInfo = info;
      if (!applyPolicy && info.pinInfo != null) {
        _hostConfig.pinRotation = info.pinInfo!.policy;
      }
    });
  }

  Future<void> _toggleHostRunning({
    bool resetCert = false,
    bool forceRestart = false,
  }) async {
    if (_hostStarting) return;
    if (_hostProc != null && !resetCert && !forceRestart) {
      final old = _hostProc;
      setState(() {
        _hostProc = null;
        _hostError = null;
        _hostPortInUse = false;
        _consoleLog = 'Local host daemon stopped.';
      });
      await old?.stopAndWait();
      return;
    }
    if (_hostProc != null) {
      final old = _hostProc;
      setState(() => _hostProc = null);
      await old?.stopAndWait();
      if (!mounted) return;
    }
    setState(() {
      _hostStarting = true;
      _hostError = null;
      _hostPortInUse = false;
    });
    ManagedProcess? launchedRef;
    try {
      final proc = await _bridge.startLocalAgent(
        host: _hostConfig,
        settings: _settings,
        theme: _currentThemeSlug(),
        resetCert: resetCert,
        onInfo: (info) {
          if (!mounted) return;
          setState(() {
            _hostInfo = LocalAgentInfo(
              deviceId: info.deviceId != '---' ? info.deviceId : _hostInfo.deviceId,
              hostname: info.hostname.isNotEmpty ? info.hostname : _hostInfo.hostname,
              osType: info.osType.isNotEmpty ? info.osType : _hostInfo.osType,
              osArch: info.osArch.isNotEmpty ? info.osArch : _hostInfo.osArch,
              port: info.port,
              publicAddr: info.publicAddr,
              lanAddrs: info.lanAddrs,
              primaryLan: info.primaryLan.isNotEmpty
                  ? info.primaryLan
                  : _hostInfo.primaryLan,
              viewerUrl: info.viewerUrl,
              certFingerprint: info.certFingerprint.isNotEmpty
                  ? info.certFingerprint
                  : _hostInfo.certFingerprint,
              activeGrants: info.activeGrants,
              pinInfo: info.pinInfo ?? _hostInfo.pinInfo,
            );
            if (info.pinInfo != null) {
              _hostConfig.pinRotation = info.pinInfo!.policy;
            }
          });
        },
        onQuickCodeIssued: (code) {
          if (_pendingQuickCodeCompleter != null &&
              !_pendingQuickCodeCompleter!.isCompleted) {
            _pendingQuickCodeCompleter!.complete(code);
          }
          if (!mounted) return;
          setState(() {
            _hostInfo.activeGrants = code.activeGrants;
          });
        },
        onCaptureAlert: (code, message, hint) {
          if (!mounted) return;
          final hasErr =
              code != null && code.isNotEmpty && message != null && message.isNotEmpty;
          setState(() {
            if (hasErr) {
              _hostCaptureAlert = message;
              _hostCaptureHint = hint;
              if (code == 'permission_denied') {
                _macScreenRecordingMissing = true;
              }
            } else {
              _hostCaptureAlert = null;
              _hostCaptureHint = null;
              _macScreenRecordingMissing = false;
            }
          });
          if (hasErr && _navIndex != 0) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('$message（请切回「主页」查看权限引导）'),
                action: SnackBarAction(
                  label: '去授权',
                  onPressed: () {
                    setState(() => _navIndex = 0);
                    _openMacScreenRecordingGuide();
                  },
                ),
                duration: const Duration(seconds: 6),
              ),
            );
          }
        },
        onLog: (line) {
          if (!mounted) return;
          if (line.trim().isNotEmpty) {
            _consoleLog = line;
          }
        },
        onExit: (code) {
          if (!mounted) return;
          if (_hostProc != null && _hostProc == launchedRef) {
            setState(() {
              _hostProc = null;
              _hostStarting = false;
              _consoleLog = 'qlink-agent exited (code=$code)';
            });
          }
        },
      );
      launchedRef = proc;
      if (!mounted) {
        proc.stop();
        return;
      }
      setState(() {
        _hostProc = proc;
        _hostStarting = false;
        _hostError = null;
        _hostPortInUse = false;
        _hostCaptureAlert = null;
        _hostCaptureHint = null;
        _consoleLog = resetCert
            ? 'Local Ed25519 certificate reset & qlink-agent restarted on :${_hostConfig.port}'
            : 'Local qlink-agent started on :${_hostConfig.port}';
      });
      _refreshMacPermissions();
    } on HostStartException catch (e) {
      if (!mounted) return;
      setState(() {
        _hostProc = null;
        _hostStarting = false;
        _hostError = e.message;
        _hostPortInUse = e.portInUse;
        _consoleLog = e.details.isNotEmpty ? e.details : e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _hostProc = null;
        _hostStarting = false;
        _hostError = e.toString();
        _hostPortInUse = false;
        _consoleLog = 'Failed to start local agent: $e';
      });
    }
  }

  Future<void> _startHostOnFreePort() async {
    if (_hostStarting) return;
    try {
      final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final freePort = sock.port;
      sock.close();
      if (!mounted) return;
      setState(() {
        _hostConfig.port = freePort;
        _hostError = null;
        _hostPortInUse = false;
      });
      await _loadLocalHostInfo();
      if (!mounted) return;
      await _toggleHostRunning(forceRestart: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _hostError = e.toString());
    }
  }

  void _onHostPortChanged(int newPort) {
    if (_hostProc != null || _hostStarting) return;
    setState(() {
      _hostConfig.port = newPort;
      _hostError = null;
      _hostPortInUse = false;
    });
    _loadLocalHostInfo();
  }

  Future<IssuedQuickCode?> _issueQuickCode(QuickCodeDuration duration) async {
    IssuedQuickCode? issued;
    if (_hostProc != null) {
      final comp = Completer<IssuedQuickCode>();
      _pendingQuickCodeCompleter = comp;
      _hostProc!.issueQuickCode(duration);
      try {
        issued = await comp.future.timeout(const Duration(seconds: 3));
      } catch (_) {
        issued = null;
      } finally {
        if (_pendingQuickCodeCompleter == comp) {
          _pendingQuickCodeCompleter = null;
        }
      }
    } else {
      issued = await _bridge.issueQuickCodeOffline(
        host: _hostConfig,
        duration: duration,
      );
      if (issued != null && mounted) {
        setState(() {
          _hostInfo.activeGrants = issued!.activeGrants;
        });
      }
    }
    return issued;
  }

  Future<void> _revokeQuickCodes() async {
    final toast = context.l10n.revokeCodesDoneToast;
    if (_hostProc != null) {
      _hostProc!.revokeQuickCodes();
      if (mounted) {
        setState(() => _hostInfo.activeGrants = 0);
      }
    } else {
      await _bridge.revokeQuickCodesOffline(host: _hostConfig);
      await _loadLocalHostInfo();
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(toast)),
    );
  }

  Future<void> _resetHostCert() async {
    if (_hostProc != null) {
      await _toggleHostRunning(resetCert: true);
    } else {
      await _loadLocalHostInfo(resetCert: true);
    }
  }

  // --- Outgoing Remote Actions ---
  Future<void> _scanLan() async {
    final emptyMsg = context.l10n.emptyLanDevices;
    setState(() => _busy = true);
    final peers = await _bridge.discoverLan();
    if (!mounted) return;
    final toProbe = <RemoteDevice>[];
    setState(() {
      _lanPeers = peers;
      for (final p in peers) {
        final existing = _deviceStore.findMatch(
          deviceId: p.deviceId,
          address: p.address,
        );
        if (existing != null) {
          existing.linkType = LinkRouteType.lanDirect;
          if (p.deviceId.isNotEmpty && existing.deviceId.isEmpty) {
            existing.deviceId = p.deviceId;
          }
          if (p.address.isNotEmpty) {
            existing.address = p.address;
          }
          if (p.name.isNotEmpty && p.name != 'qlink-node') {
            existing.hostname = p.name;
          }
          if (p.osType.isNotEmpty) {
            existing.osType = p.osType;
          }
          existing.lastCheckedAt = DateTime.now();
          if (!existing.hasValidCredentials) {
            existing.onlineState = DeviceOnlineState.authFailed;
            existing.authError = 'missing_pin';
          } else if (existing.onlineState != DeviceOnlineState.online) {
            toProbe.add(existing);
          }
        }
      }
      _deviceStore.sort();
      _deviceStore.save();
      _busy = false;
      _consoleLog = peers.isEmpty
          ? emptyMsg
          : 'Discovered ${peers.length} LAN peer(s).';
    });
    for (final d in toProbe) {
      if (!mounted) break;
      await _probeSingleDevice(d, mediaTest: false);
    }
  }

  // --- Interactive Remote Control Window Actions ---
  Future<void> _startRemoteControl() async {
    final target = _targetCtrl.text.trim();
    if (target.isEmpty) return;
    final pin = _pinCtrl.text.trim();
    final fp = _activeCertFp;
    final plain = _usePlaintext;

    if (Platform.isAndroid) {
      setState(() {
        _controllingTarget = target;
        _controlLaunching = true;
        _consoleLog = 'Opening Flutter self-rendered remote view for $target ...';
      });
      try {
        final savedInit = _deviceStore.findMatch(address: target, deviceId: target);
        final session = await AndroidRemoteController.startRemoteControl(
          target: target,
          pin: pin,
          certFingerprint: fp,
          lanHint: _activeLanHint,
          plaintext: plain,
          settings: _settings,
          fps: savedInit?.preferredFps ?? _controlFps,
          quality: savedInit?.preferredQuality ?? _controlQuality,
          width: savedInit?.preferredWidth ?? _controlWidth,
        );
        void onMeta() {
          final meta = session.peerMeta.value;
          if (meta != null && mounted) {
            setState(() {
              _recordConnectedPeer(
                meta,
                usedPin: pin,
                usedPlaintext: plain,
              );
            });
          }
        }
        void onTel() {
          final tel = session.telemetry.value;
          if (tel != null) {
            _controlFps = tel.policyFps;
            _controlWidth = tel.policyWidth;
            _controlQuality = tel.policyQuality;
          }
        }
        session.peerMeta.addListener(onMeta);
        session.telemetry.addListener(onTel);
        if (!mounted) {
          await session.stop();
          return;
        }
        setState(() => _controlLaunching = false);
        final saved = _deviceStore.findMatch(address: target, deviceId: target);
        final initFps = saved?.preferredFps ?? _controlFps;
        final initWidth = saved?.preferredWidth ?? _controlWidth;
        final initQuality = saved?.preferredQuality ?? _controlQuality;
        final initCodec = saved?.preferredCodec ?? _controlCodec;
        final initDecoderMode = saved?.preferredDecoderMode ?? _controlDecoderMode;
        await Navigator.of(context).push<void>(
          MaterialPageRoute(
            builder: (_) => RemoteDesktopPage(
              session: session,
              title: saved?.displayTitle ?? target,
              initialPeerOs: saved?.osType ?? '',
              initialFps: initFps,
              initialWidth: initWidth,
              initialQuality: initQuality,
              initialCodec: initCodec,
              initialDecoderMode: initDecoderMode,
              desktopMode: false,
              onPreferencesChanged: ({
                fps,
                width,
                quality,
                codec,
                decoderMode,
                nativePixelMode,
              }) {
                if (fps != null) _controlFps = fps;
                if (width != null) _controlWidth = width;
                if (quality != null) _controlQuality = quality;
                if (codec != null) _controlCodec = codec;
                if (decoderMode != null) _controlDecoderMode = decoderMode;
                if (nativePixelMode != null) {
                  _controlNativePixelMode = nativePixelMode;
                }
                _deviceStore.updateControlPreferences(
                  target: target,
                  fps: fps,
                  width: width,
                  quality: quality,
                  codec: codec,
                  decoderMode: decoderMode,
                  nativePixelMode: nativePixelMode,
                );
              },
            ),
          ),
        );
        session.peerMeta.removeListener(onMeta);
        session.telemetry.removeListener(onTel);
        await session.stop();
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('远程控制启动失败: $e')),
          );
        }
      } finally {
        if (mounted) {
          setState(() {
            _controlLaunching = false;
            _controllingTarget = null;
            _consoleLog = 'Remote control closed';
          });
        }
      }
      return;
    }

    final saved = _deviceStore.findMatch(address: target, deviceId: target);
    final resolvedAddr = (saved?.address ?? '').trim().isNotEmpty
        ? saved!.address
        : ((_activeLanHint ?? '').trim().isNotEmpty
            ? _activeLanHint!.trim()
            : target);
    final dev = saved != null
        ? (RemoteDevice.fromJson(saved.toJson())
          ..preferPlaintext = plain
          ..address = resolvedAddr
          ..certFingerprint = (fp.trim().isNotEmpty
              ? fp.trim()
              : saved.certFingerprint))
        : RemoteDevice(
            id: target,
            deviceId: target,
            address: resolvedAddr,
            certFingerprint: fp.trim(),
            preferPlaintext: plain,
          );
    final parsed = validateConnectionPin(
      pin,
      pinnedCertFp: fp.trim().isNotEmpty ? fp.trim() : dev.certFingerprint,
    ).parsed;
    final resolvedCertFp =
        (parsed != null && parsed.certFingerprint.isNotEmpty)
            ? parsed.certFingerprint
            : (fp.trim().isNotEmpty ? fp.trim() : dev.certFingerprint);
    final resolvedSecret = parsed != null ? parsed.accessSecret : pin;
    final instanceKey =
        ToolWindowPayload.buildInstanceKey(ToolWindowKind.remoteDesktop, dev);
    final prevKey = _activeControlInstanceKey;
    if (prevKey != null && prevKey != instanceKey) {
      await _windowCoordinator.closeToolWindowByInstanceKey(prevKey);
    }
    if (!mounted) return;
    final mainWindowId = await _windowCoordinator.ensureMainWindowId();
    if (!mounted) return;
    final (w, h) =
        ToolWindowPayload.defaultDimensions(ToolWindowKind.remoteDesktop);
    final s = context.l10n;
    final routeSuffix = formatLinkRouteLabel(s, dev.linkType);
    final windowTitle = routeSuffix != null && routeSuffix.isNotEmpty
        ? '${s.btnStartControl} · ${dev.displayTitle} · $routeSuffix'
        : '${s.btnStartControl} · ${dev.displayTitle}';
    final payload = ToolWindowPayload(
      kind: ToolWindowKind.remoteDesktop,
      mainWindowId: mainWindowId,
      instanceKey: instanceKey,
      device: dev,
      certFingerprint: resolvedCertFp,
      accessSecret: resolvedSecret,
      settings: _settings,
      themeMode: widget.themeMode,
      localeCode: localeToSlug(widget.locale),
      title: windowTitle,
      width: w,
      height: h,
      initialFps: saved?.preferredFps ?? _controlFps,
      initialWidth: saved?.preferredWidth ?? _controlWidth,
      initialQuality: saved?.preferredQuality ?? _controlQuality,
      initialCodec: saved?.preferredCodec ?? _controlCodec,
      initialDecoderMode: saved?.preferredDecoderMode ?? _controlDecoderMode,
      initialNativePixelMode:
          saved?.preferredNativePixelMode ?? _controlNativePixelMode,
    );

    setState(() {
      _controllingTarget = target;
      _activeControlInstanceKey = instanceKey;
      _controlLaunching = true;
      _consoleLog = 'Opening Flutter self-rendered remote window for $target ...';
    });
    AppLogStore.instance.info(
      'control',
      '启动远程控制窗口 target=$target instance=$instanceKey',
    );
    try {
      await _windowCoordinator.openToolWindow(payload: payload);
    } catch (e) {
      AppLogStore.instance.error('control', '打开远程控制窗口失败: $e');
      if (!mounted) return;
      setState(() {
        _activeControlInstanceKey = null;
        _controlLaunching = false;
        _controllingTarget = null;
        _consoleLog = 'Failed to open remote control: $e';
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('远程控制启动失败：$e')),
      );
    }
  }

  void _stopRemoteControl() {
    final key = _activeControlInstanceKey;
    if (key != null) {
      _windowCoordinator.closeToolWindowByInstanceKey(key);
    }
    setState(() {
      _activeControlInstanceKey = null;
      _controlLaunching = false;
      _controllingTarget = null;
    });
  }

  void _applyPresentPreset(String preset) {
    final (f, w, q) = _presetTuple(preset);
    setState(() {
      _presentFps = f;
      _presentWidth = w;
      _presentQuality = q;
    });
    _activePresentation?.sendPolicy(preset: preset);
  }

  (int, int, int) _presetTuple(String preset) => switch (preset) {
    'original' => (60, 0, 96),
    'high_fps' => (120, 1920, 84),
    'eco' => (30, 854, 68),
    _ => (0, -1, 0),
  };

  int _defaultQualityForWidth(int w) {
    if (w < 0) return 0;
    if (w == 0) return 96;
    if (w <= 720) return 62;
    if (w <= 1024) return 68;
    if (w <= 1500) return 76;
    if (w <= 2100) return 84;
    if (w <= 2800) return 90;
    return 93;
  }

  // --- Presentation Actions ---
  Future<void> _startPresentation() async {
    if (_selectedTargets.isEmpty) return;
    final targets = _selectedTargets.toList();
    final resolvedTargets = <String>[];
    final targetPins = <String>[];
    final targetLanHints = <String>[];
    final missingPinTargets = <String>[];
    for (final t in targets) {
      final saved = _deviceStore.findMatch(address: t, deviceId: t);
      if (saved != null && saved.hasValidCredentials) {
        resolvedTargets.add(saved.connectTarget);
        targetPins.add(saved.connectionPin);
        targetLanHints.add(saved.lanAddressHint ?? '');
      } else {
        final ql = tryParseQlUri(t);
        if (ql != null) {
          resolvedTargets.add(ql.target);
          targetPins.add(ql.fullPin);
          targetLanHints.add(ql.lanHint ?? '');
        } else {
          final fallback = validateConnectionPin(
            _pinCtrl.text,
            pinnedCertFp: _activeCertFp.isNotEmpty ? _activeCertFp : null,
          );
          if (fallback.isValid) {
            resolvedTargets.add(t);
            targetPins.add(fallback.parsed!.fullPin);
            targetLanHints.add(_activeLanHint ?? '');
          } else {
            missingPinTargets.add(t);
          }
        }
      }
    }
    if (missingPinTargets.isNotEmpty) {
      final msg = context.l10n.errMissingPinTargets(
        missingPinTargets.join(', '),
      );
      setState(() => _presentLogs.add('ERR: $msg'));
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
      return;
    }
    if (_usePlaintext) {
      final confirmed = await showUnencryptedConnectionWarningDialog(
        context: context,
        deviceName: resolvedTargets.join(', '),
      );
      if (!confirmed || !mounted) return;
    }

    setState(() {
      _presentLogs.clear();
      _previewUrl = null;
      _presentTelemetry = null;
    });
    try {
      final proc = await _bridge.startPresentation(
        targets: resolvedTargets,
        targetPins: targetPins,
        targetLanHints: targetLanHints,
        mode: _presentMode,
        sources: _selectedSources.toList(),
        plaintext: _usePlaintext,
        settings: _settings,
        fps: _presentFps,
        quality: _presentQuality,
        width: _presentWidth,
        useMulticast: _useMulticast,
        openPreview: _openTeacherPreview,
        presenterName: _presenterNameCtrl.text,
        theme: _currentThemeSlug(),
        onLog: (line) {
          if (!mounted) return;
          setState(() {
            _presentLogs.add(line);
            if (_presentLogs.length > 60) _presentLogs.removeAt(0);
          });
        },
        onPreviewUrl: (u) {
          if (!mounted) return;
          setState(() => _previewUrl = u);
        },
        onPeerConnected: (meta) {
          if (!mounted) return;
          setState(() {
            _recordConnectedPeer(
              meta,
              usedPlaintext: _usePlaintext,
            );
          });
        },
        onTelemetry: (tel) {
          if (!mounted) return;
          setState(() {
            _presentTelemetry = tel;
            _presentFps = tel.policyFps;
            _presentWidth = tel.policyWidth;
            _presentQuality = tel.policyQuality;
          });
        },
        onExit: (code) {
          if (!mounted) return;
          setState(() {
            _activePresentation = null;
            _presentTelemetry = null;
            _presentLogs.add('[stopped] exit=$code');
          });
        },
      );
      if (!mounted) return;
      setState(() => _activePresentation = proc);
    } catch (e) {
      if (!mounted) return;
      setState(() => _presentLogs.add('ERR: $e'));
    }
  }

  void _stopPresentation() {
    _activePresentation?.stop();
    setState(() {
      _activePresentation = null;
      _presentTelemetry = null;
    });
  }

  // --- Settings Actions ---
  void _saveSettings() {
    setState(() {
      _settings.rendezvous = _rvAddrCtrl.text.trim();
      _settings.serverKey = _rvKeyCtrl.text.trim();
      _settings.plaintextDefault = _usePlaintext;
      _shareCodeCtrl.text =
          _settings.hasPublicServer ? _settings.toShareCode() : '';
    });
    final s = context.l10n;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          _settings.hasPublicServer
              ? '${s.statusPublicReady}: ${_settings.rendezvous}'
              : s.statusLanOnly,
        ),
      ),
    );
  }

  void _importShareCode() {
    final parsed = SelfHostedSettings.fromShareCode(_shareCodeCtrl.text);
    if (parsed == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.invalidShareCodeToast)),
      );
      return;
    }
    setState(() {
      _settings.rendezvous = parsed.rendezvous;
      _settings.serverKey = parsed.serverKey;
      _settings.plaintextDefault = parsed.plaintextDefault;
      _settings.allowRelay = parsed.allowRelay;
      _rvAddrCtrl.text = parsed.rendezvous;
      _rvKeyCtrl.text = parsed.serverKey;
      _usePlaintext = parsed.plaintextDefault;
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    final wide = MediaQuery.of(context).size.width >= 820;

    final page = switch (_navIndex) {
      0 => HomePage(
          hostConfig: _hostConfig,
          hostInfo: _hostInfo,
          hostRunning: _hostProc != null,
          hostStarting: _hostStarting,
          hostError: _hostError,
          hostPortInUse: _hostPortInUse,
          hostCaptureAlert: _hostCaptureAlert,
          hostCaptureHint: _hostCaptureHint,
          macScreenRecordingMissing: _macScreenRecordingMissing,
          macAccessibilityMissing: _macAccessibilityMissing,
          onOpenScreenRecordingSettings: _openMacScreenRecordingGuide,
          onOpenAccessibilitySettings: _openMacAccessibilityGuide,
          onRecheckPermissions: _refreshMacPermissions,
          onIssueQuickCode: _issueQuickCode,
          onRevokeQuickCodes: _revokeQuickCodes,
          onResetHostCert: _resetHostCert,
          onToggleHostRunning: () => _toggleHostRunning(),
          onStartHostFreePort: _startHostOnFreePort,
          onHostPortChanged: _onHostPortChanged,
          onHostConfigChanged: (_) => setState(() {}),
        ),
      1 => DevicesPage(
          busy: _busy,
          phases: _phases,
          consoleLog: _consoleLog,
          lanPeers: _lanPeers,
          savedDevices: _deviceStore.devices,
          refreshingAll: _refreshingAllDevices,
          controllingTarget: _controllingTarget,
          onRefreshAllDevices: () => _refreshAllDevices(mediaTest: false),
          onAddConnectDevice: () => _openAddConnectDeviceDialog(),
          onControlDevice: _controlDevice,
          onSpeedTestDevice: (d) =>
              _probeSingleDevice(d, mediaTest: true, promptIfMissing: false),
          onUpdatePinDevice: _updatePinForDevice,
          onFilesDevice: _filesForDevice,
          onTerminalDevice: _terminalForDevice,
          onClipboardDevice: _clipboardForDevice,
          onPresentDevice: _presentToDevice,
          onTogglePinDevice: (d) => setState(() {
            d.pinned = !d.pinned;
            _deviceStore.sort();
            _deviceStore.save();
          }),
          onEditDevice: _editExistingDevice,
          onDeleteDevice: (d) => setState(() {
            _deviceStore.removeById(d.id);
          }),
          controlling: _activeControlInstanceKey != null,
          controlLaunching: _controlLaunching,
          onOpenPresentation: _openPresentationModal,
          onStopPresentation: _stopPresentation,
          presenting: _activePresentation != null,
          presentTargetCount: _selectedTargets.length,
          presentTelemetry: _presentTelemetry,
          presentFps: _presentFps,
          presentWidth: _presentWidth,
          onPresentPreset: _applyPresentPreset,
          onPresentFpsChanged: (v) {
            setState(() => _presentFps = v);
            _activePresentation?.sendPolicy(fps: v);
          },
          onPresentWidthChanged: (v) {
            final q = _defaultQualityForWidth(v);
            setState(() {
              _presentWidth = v;
              _presentQuality = q;
            });
            _activePresentation?.sendPolicy(maxWidth: v, quality: q);
          },
          onScanLan: _scanLan,
          onSelectLanPeer: (peer) {
            _openAddConnectDeviceDialog(
              initialTarget: peer.address,
              initialHostname: peer.name,
              initialOsType: peer.osType,
            );
          },
        ),
      _ => SettingsPage(
          themeMode: widget.themeMode,
          onThemeModeChanged: widget.onThemeModeChanged,
          locale: widget.locale,
          onLocaleChanged: widget.onLocaleChanged,
          settings: _settings,
          rvAddrCtrl: _rvAddrCtrl,
          rvKeyCtrl: _rvKeyCtrl,
          shareCodeCtrl: _shareCodeCtrl,
          onAllowRelayChanged: (v) => setState(() => _settings.allowRelay = v),
          onSaveSettings: _saveSettings,
          onImportShareCode: _importShareCode,
          onCopyShareCode: () {
            if (_shareCodeCtrl.text.isEmpty) return;
            Clipboard.setData(ClipboardData(text: _shareCodeCtrl.text));
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(s.copiedToast)),
            );
          },
        ),
    };

    return Scaffold(
      appBar: wide
          ? null
          : AppBar(
              backgroundColor: p.sidebar,
              surfaceTintColor: Colors.transparent,
              title: Row(
                children: [
                  Icon(Icons.bolt_rounded, color: p.brand),
                  const SizedBox(width: 6),
                  const Text('QLink', style: TextStyle(fontWeight: FontWeight.w700)),
                ],
              ),
            ),
      body: Row(
        children: [
          if (wide) _buildSidebar(s, p),
          Expanded(child: page),
        ],
      ),
      bottomNavigationBar: wide
          ? null
          : NavigationBar(
              selectedIndex: _navIndex,
              backgroundColor: p.sidebar,
              onDestinationSelected: (i) => setState(() => _navIndex = i),
              destinations: [
                NavigationDestination(
                  icon: const Icon(Icons.home_outlined),
                  selectedIcon: const Icon(Icons.home_rounded),
                  label: s.navHome,
                ),
                NavigationDestination(
                  icon: const Icon(Icons.devices_outlined),
                  selectedIcon: const Icon(Icons.devices_rounded),
                  label: s.navDevices,
                ),
                NavigationDestination(
                  icon: const Icon(Icons.settings_outlined),
                  selectedIcon: const Icon(Icons.settings_rounded),
                  label: s.navSettings,
                ),
              ],
            ),
    );
  }

  Widget _buildSidebar(AppLocalizations s, QlinkPalette p) {
    final items = [
      (0, Icons.home_outlined, Icons.home_rounded, s.navHome),
      (1, Icons.devices_outlined, Icons.devices_rounded, s.navDevices),
      (2, Icons.settings_outlined, Icons.settings_rounded, s.navSettings),
    ];

    return Container(
      width: 220,
      decoration: BoxDecoration(
        color: p.sidebar,
        border: Border(right: BorderSide(color: p.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Brand Header
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
            child: Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [p.brand, p.brand.withValues(alpha: 0.72)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(
                    Icons.bolt_rounded,
                    color: Colors.white,
                    size: 22,
                  ),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'QLink',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.3,
                          color: p.inkPrimary,
                        ),
                      ),
                      Text(
                        s.appSubtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: p.inkMuted),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          // 3 Clean Nav Items: 主页 / 设备列表 / 设置
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Column(
              children: [
                for (final (idx, icon, activeIcon, label) in items)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: InkWell(
                      onTap: () => setState(() => _navIndex = idx),
                      borderRadius: BorderRadius.circular(10),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 140),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 11,
                        ),
                        decoration: BoxDecoration(
                          color: _navIndex == idx
                              ? p.brandSoft
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              _navIndex == idx ? activeIcon : icon,
                              size: 20,
                              color: _navIndex == idx
                                  ? p.brand
                                  : p.inkSecondary,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                label,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: _navIndex == idx
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: _navIndex == idx
                                      ? p.brand
                                      : p.inkPrimary,
                                ),
                              ),
                            ),
                            if (idx == 0 && _hostProc != null)
                              Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: p.success,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            if (idx == 1 &&
                                (_activePresentation != null ||
                                    _activeControlInstanceKey != null))
                              Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: _activePresentation != null
                                      ? p.danger
                                      : p.success,
                                  shape: BoxShape.circle,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
            child: ValueListenableBuilder<int>(
              valueListenable: AppLogStore.instance.errorCount,
              builder: (_, errs, _) {
                return OutlinedButton.icon(
                  onPressed: () => showAppLogDialog(context),
                  icon: Icon(
                    Icons.article_outlined,
                    size: 16,
                    color: errs > 0 ? p.danger : p.inkSecondary,
                  ),
                  label: Text(
                    errs > 0 ? s.btnSidebarLogsCount(errs) : s.btnSidebarLogs,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: errs > 0 ? p.danger : p.inkPrimary,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(36),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                );
              },
            ),
          ),
          // Network Status Pill (Theme & Language live exclusively in Settings!)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 18),
            child: QStatusPill(
              label: _settings.hasPublicServer
                  ? s.statusPublicReady
                  : s.statusLanOnly,
              foreground: _settings.hasPublicServer ? p.success : p.inkSecondary,
              background: _settings.hasPublicServer ? p.successSoft : p.recessed,
              dot: true,
            ),
          ),
        ],
      ),
    );
  }
}
