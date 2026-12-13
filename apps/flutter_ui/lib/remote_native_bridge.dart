import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'app_logger.dart';
import 'bridge.dart';

/// Abstract remote control session interface so `RemoteDesktopPage` can run against
/// the Android native `MediaCodec` + JNI backend or a mock session in widget tests.
abstract class RemoteControlSession {
  int get textureId;
  String get target;
  ValueListenable<Size> get videoSize;
  ValueListenable<LiveTelemetry?> get telemetry;
  ValueListenable<PeerMetadata?> get peerMeta;
  ValueListenable<String> get codecLabel;
  ValueListenable<bool> get connected;
  ValueListenable<String?> get errorMessage;
  ValueListenable<String?> get closeReason;
  ValueListenable<bool> get closed;

  void sendMouseMove(int x, int y, {bool relative = true});
  void sendMouseButton(int button, bool pressed);
  void sendMouseWheel(int dx, int dy);
  void sendKey(int scancode, bool pressed);
  void sendKeyTap(int scancode);
  void sendCombo(List<int> modifiers, int keyCode, {bool shift = false});
  void sendText(String text);
  void releaseAllKeys();
  void sendPolicy({
    int? fps,
    int? maxWidth,
    int? quality,
    String? preset,
    String? codec,
  });
  void setDecoderMode(String mode) {}
  void requestKeyframe();
  Future<void> stop();
}

/// Bridges Flutter UI to `QlinkAndroidPlugin` (`MethodChannel` + `EventChannel`)
/// backed by in-process Rust `libqlink_ffi.so` and hardware `MediaCodec` -> `SurfaceProducer`.
class AndroidRemoteController {
  static const _method = MethodChannel('qlink/android_remote');
  static const _events = EventChannel('qlink/android_remote_events');

  static String cachedDataDir = '';

  static Future<String> initDataDir() async {
    if (cachedDataDir.isNotEmpty) return cachedDataDir;
    if (!Platform.isAndroid) return '';
    try {
      final path = await _method.invokeMethod<String>('getDataDir');
      if (path != null && path.trim().isNotEmpty) {
        cachedDataDir = path.trim();
      }
    } catch (_) {}
    return cachedDataDir;
  }

  static Future<String> _resolveSubDir(String sub) async {
    final base = cachedDataDir.isNotEmpty
        ? cachedDataDir
        : (await initDataDir()).ifEmpty(Directory.systemTemp.path);
    final dir = Directory('$base/$sub');
    if (!dir.existsSync()) {
      try {
        dir.createSync(recursive: true);
      } catch (_) {}
    }
    return dir.path;
  }

  static Future<List<DiscoveredPeer>> discoverLan({int timeoutMs = 1000}) async {
    try {
      final raw = await _method.invokeMethod<String>('discoverLan', {
        'timeoutMs': timeoutMs,
      });
      if (raw == null || raw.isEmpty) return [];
      final list = jsonDecode(raw);
      if (list is! List) return [];
      final out = <DiscoveredPeer>[];
      for (final item in list) {
        if (item is Map<String, dynamic>) {
          out.add(
            DiscoveredPeer(
              deviceId: (item['device_id'] ?? '').toString(),
              address: (item['address'] ?? '').toString(),
              name: (item['name'] ?? '').toString(),
              osType: (item['os'] ?? '').toString(),
              supportsPlaintext: item['supports_plaintext'] == true,
              certFingerprint: (item['cert_fingerprint'] ?? '').toString(),
            ),
          );
        }
      }
      return out;
    } catch (_) {
      return [];
    }
  }

  static Future<ProbeResult> probeDevice({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    int count = 3,
    bool mediaTest = false,
  }) async {
    try {
      final dataDir = await _resolveSubDir('cli-data');
      final cfg = {
        'data_dir': dataDir,
        'target': target.trim(),
        'pin': pin.trim(),
        if (certFingerprint != null && certFingerprint.trim().isNotEmpty)
          'cert_fp': certFingerprint.trim(),
        if (lanHint != null && lanHint.trim().isNotEmpty)
          'lan_hint': lanHint.trim(),
        if (settings.hasPublicServer) 'rendezvous': settings.rendezvous.trim(),
        if (settings.serverKey.trim().isNotEmpty)
          'server_key': settings.serverKey.trim(),
        'plaintext': plaintext,
        'allow_relay': settings.allowRelay,
        'count': count,
        'media_test': mediaTest,
      };
      final raw = await _method.invokeMethod<String>('probeDevice', {
        'configJson': jsonEncode(cfg),
      });
      if (raw != null) {
        final parsed = ProbeResult.tryParse(raw);
        if (parsed != null) return parsed;
      }
      return ProbeResult(
        online: false,
        status: ProbeStatus.offline,
        target: target.trim(),
        error: 'Probe returned empty response',
      );
    } catch (e) {
      return ProbeResult(
        online: false,
        status: ProbeStatus.offline,
        target: target.trim(),
        error: e.toString(),
      );
    }
  }

  static Future<NativeRemoteSession> startRemoteControl({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    required int fps,
    required int quality,
    required int width,
  }) async {
    final dataDir = await _resolveSubDir('cli-data');
    return _startNativeRemoteSession(
      method: _method,
      events: _events,
      configJson: _buildRemoteControlConfigJson(
        dataDir: dataDir,
        target: target,
        pin: pin,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
        plaintext: plaintext,
        settings: settings,
        fps: fps,
        quality: quality,
        width: width,
      ),
      target: target.trim(),
      errorPrefix: 'Failed to start native Android remote session',
    );
  }
}

/// Bridges desktop Flutter UI (`macOS` / `Linux` / `Windows`) to native
/// platform `FlutterTexture` + hardware/SIMD decoders backed by `qlink-ffi`.
class DesktopRemoteController {
  static const _method = MethodChannel('qlink/desktop_remote');
  static const _events = EventChannel('qlink/desktop_remote_events');

  static String resolveDataDir() {
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.systemTemp.path;
    final dir = Directory('$home/.qlink/cli-data');
    if (!dir.existsSync()) {
      try {
        dir.createSync(recursive: true);
      } catch (_) {}
    }
    return dir.path;
  }

  static Future<NativeRemoteSession> startRemoteControl({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    required int fps,
    required int quality,
    required int width,
  }) async {
    return _startNativeRemoteSession(
      method: _method,
      events: _events,
      configJson: _buildRemoteControlConfigJson(
        dataDir: resolveDataDir(),
        target: target,
        pin: pin,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
        plaintext: plaintext,
        settings: settings,
        fps: fps,
        quality: quality,
        width: width,
      ),
      target: target.trim(),
      errorPrefix: 'Failed to start native desktop remote session',
    );
  }
}

String _buildRemoteControlConfigJson({
  required String dataDir,
  required String target,
  required String pin,
  String? certFingerprint,
  String? lanHint,
  required bool plaintext,
  required SelfHostedSettings settings,
  required int fps,
  required int quality,
  required int width,
}) {
  final cfg = {
    'data_dir': dataDir,
    'target': target.trim(),
    'pin': pin.trim(),
    if (certFingerprint != null && certFingerprint.trim().isNotEmpty)
      'cert_fp': certFingerprint.trim(),
    if (lanHint != null && lanHint.trim().isNotEmpty) 'lan_hint': lanHint.trim(),
    if (settings.hasPublicServer) 'rendezvous': settings.rendezvous.trim(),
    if (settings.serverKey.trim().isNotEmpty)
      'server_key': settings.serverKey.trim(),
    'plaintext': plaintext,
    'allow_relay': settings.allowRelay,
    'source': 'screen:0',
    'fps': fps,
    'quality': quality,
    'max_width': width,
  };
  return jsonEncode(cfg);
}

Future<NativeRemoteSession> _startNativeRemoteSession({
  required MethodChannel method,
  required EventChannel events,
  required String configJson,
  required String target,
  required String errorPrefix,
}) async {
  final res = await method.invokeMapMethod<String, dynamic>(
    'startRemoteControl',
    {'configJson': configJson},
  );
  if (res == null) {
    throw StateError(errorPrefix);
  }
  final handle = (res['handle'] as num).toInt();
  final textureId = (res['textureId'] as num).toInt();
  return NativeRemoteSession(
    handle: handle,
    textureId: textureId,
    target: target,
    methodChannel: method,
    eventStream: events.receiveBroadcastStream(),
  );
}

typedef AndroidRemoteSession = NativeRemoteSession;

class NativeRemoteSession implements RemoteControlSession {
  final int handle;
  @override
  final int textureId;
  @override
  final String target;
  final MethodChannel _method;

  @override
  final ValueNotifier<Size> videoSize = ValueNotifier(const Size(1920, 1080));
  @override
  final ValueNotifier<LiveTelemetry?> telemetry = ValueNotifier(null);
  @override
  ValueListenable<PeerMetadata?> get peerMeta => _peerMeta;
  final ValueNotifier<PeerMetadata?> _peerMeta = ValueNotifier(null);
  @override
  final ValueNotifier<String> codecLabel = ValueNotifier('硬解准备中...');
  @override
  final ValueNotifier<bool> connected = ValueNotifier(false);
  @override
  final ValueNotifier<String?> errorMessage = ValueNotifier(null);
  @override
  final ValueNotifier<String?> closeReason = ValueNotifier(null);
  @override
  final ValueNotifier<bool> closed = ValueNotifier(false);

  StreamSubscription<dynamic>? _sub;
  bool _stopped = false;

  NativeRemoteSession({
    required this.handle,
    required this.textureId,
    required this.target,
    required MethodChannel methodChannel,
    required Stream<dynamic> eventStream,
  }) : _method = methodChannel {
    _sub = eventStream.listen(_handleEvent);
  }

  void _handleEvent(dynamic raw) {
    if (raw is! Map) return;
    final evHandle = (raw['handle'] as num?)?.toInt();
    if (evHandle != null && evHandle != handle) return;
    final type = raw['type']?.toString() ?? '';
    switch (type) {
      case 'log':
        final lvlRaw = (raw['level']?.toString() ?? 'info').toLowerCase();
        final lvl = switch (lvlRaw) {
          'error' => AppLogLevel.error,
          'warn' => AppLogLevel.warn,
          _ => AppLogLevel.info,
        };
        final msg = raw['message']?.toString() ?? '';
        AppLogStore.instance.log('native', msg, level: lvl);
      case 'connected':
        connected.value = true;
        final payload = raw['payload']?.toString() ?? '';
        final meta = PeerMetadata.tryParse(payload);
        if (meta != null) {
          _peerMeta.value = meta;
          AppLogStore.instance.info(
            'remote',
            '已连接 ${meta.hostname} (${meta.osType}/${meta.osArch}) · ${meta.linkType.name} · ${meta.rttMs?.toStringAsFixed(1) ?? '-'}ms',
          );
        }
      case 'video_size':
        final w = (raw['width'] as num?)?.toDouble() ?? 0;
        final h = (raw['height'] as num?)?.toDouble() ?? 0;
        final lbl = raw['codecLabel']?.toString() ?? '';
        if (w > 0 && h > 0) {
          videoSize.value = Size(w, h);
          if (errorMessage.value != null) {
            errorMessage.value = null;
          }
          AppLogStore.instance.info(
            'decoder',
            '画面格式 ${w.round()}x${h.round()}${lbl.isNotEmpty ? ' ($lbl)' : ''}',
          );
        }
        if (lbl.isNotEmpty) {
          codecLabel.value = lbl;
        }
      case 'telemetry':
        final payload = raw['payload']?.toString() ?? '';
        final tel = LiveTelemetry.tryParse(payload);
        if (tel != null) {
          telemetry.value = tel;
          if (tel.width > 0 && tel.height > 0) {
            final cur = videoSize.value;
            if (cur.width <= 0 || cur.height <= 0) {
              videoSize.value = Size(
                tel.width.toDouble(),
                tel.height.toDouble(),
              );
            }
          }
        }
      case 'error':
        final msg = raw['message']?.toString().trim() ?? '';
        if (msg.isNotEmpty) {
          AppLogStore.instance.error('remote', msg);
        }
        errorMessage.value = msg.isEmpty ? null : msg;
      case 'closed':
        final reason = raw['reason']?.toString().trim() ?? '';
        closeReason.value = reason;
        if (reason == 'user_stopped') {
          AppLogStore.instance.info('remote', '用户主动停止远程控制会话');
        } else {
          final msg = reason.isEmpty
              ? '远端连接已意外断开（无额外说明）'
              : '远端连接已断开：$reason';
          AppLogStore.instance.error('remote', msg);
          if (errorMessage.value == null || errorMessage.value!.trim().isEmpty) {
            errorMessage.value = msg;
          }
        }
        closed.value = true;
    }
  }

  @override
  void sendMouseMove(int x, int y, {bool relative = true}) {
    if (_stopped) return;
    _method.invokeMethod<void>('sendMouseMove', {
      'handle': handle,
      'x': x,
      'y': y,
      'relative': relative,
    });
  }

  void _sendInputMap(Map<String, dynamic> ev) {
    if (_stopped) return;
    _method.invokeMethod<void>('sendInput', {
      'handle': handle,
      'json': jsonEncode(ev),
    });
  }

  @override
  void sendMouseButton(int button, bool pressed) {
    _sendInputMap({
      'kind': 'mouse_button',
      'button': button,
      'pressed': pressed,
    });
  }

  @override
  void sendMouseWheel(int dx, int dy) {
    _sendInputMap({'kind': 'mouse_wheel', 'dx': dx, 'dy': dy});
  }

  @override
  void sendKey(int scancode, bool pressed) {
    _sendInputMap({'kind': 'key', 'scancode': scancode, 'pressed': pressed});
  }

  @override
  void sendKeyTap(int scancode) {
    sendKey(scancode, true);
    sendKey(scancode, false);
  }

  @override
  void sendCombo(List<int> modifiers, int keyCode, {bool shift = false}) {
    final held = <int>[...modifiers];
    if (shift && !held.contains(16)) {
      held.add(16);
    }
    for (final m in held) {
      sendKey(m, true);
    }
    sendKey(keyCode, true);
    sendKey(keyCode, false);
    for (final m in held.reversed) {
      sendKey(m, false);
    }
  }

  @override
  void sendText(String text) {
    if (text.isEmpty) return;
    _sendInputMap({'kind': 'text', 'text': text});
  }

  @override
  void releaseAllKeys() {
    _sendInputMap({'kind': 'release_all_keys'});
  }

  @override
  void sendPolicy({
    int? fps,
    int? maxWidth,
    int? quality,
    String? preset,
    String? codec,
  }) {
    if (_stopped) return;
    final map = <String, dynamic>{
      'fps': ?fps,
      'max_width': ?maxWidth,
      'quality': ?quality,
      'preset': ?preset,
      'codec': ?codec,
    };
    _method.invokeMethod<void>('sendPolicy', {
      'handle': handle,
      'json': jsonEncode(map),
    });
  }

  @override
  void setDecoderMode(String mode) {
    if (_stopped) return;
    _method.invokeMethod<void>('setDecoderMode', {
      'handle': handle,
      'mode': mode,
    }).catchError((_) {});
  }

  @override
  void requestKeyframe() {
    if (_stopped) return;
    _method.invokeMethod<void>('requestKeyframe', {'handle': handle});
  }

  @override
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await _sub?.cancel();
    _sub = null;
    try {
      await _method.invokeMethod<void>('stopRemoteControl', {
        'handle': handle,
      });
    } catch (_) {}
    closed.value = true;
  }
}

extension _StringFallback on String {
  String ifEmpty(String fallback) => isEmpty ? fallback : this;
}
