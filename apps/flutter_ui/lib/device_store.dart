import 'dart:convert';
import 'dart:io';

import 'remote_native_bridge.dart';

enum LinkRouteType { lanDirect, p2pPunch, relay, unknown }

enum DeviceOnlineState { unknown, checking, online, authFailed, offline }

enum NetworkQualityGrade { excellent, good, fair, poor, offline, unknown }

LinkRouteType parseLinkRouteType(String raw) {
  return switch (raw.trim().toLowerCase()) {
    'lan_direct' || 'lan' => LinkRouteType.lanDirect,
    'p2p_punch' || 'p2p' => LinkRouteType.p2pPunch,
    'relay' => LinkRouteType.relay,
    _ => LinkRouteType.unknown,
  };
}

String linkRouteTypeSlug(LinkRouteType t) => switch (t) {
  LinkRouteType.lanDirect => 'lan_direct',
  LinkRouteType.p2pPunch => 'p2p_punch',
  LinkRouteType.relay => 'relay',
  LinkRouteType.unknown => 'unknown',
};

/// Persisted remote device card entry (saved to `~/.qlink/devices.json`).
class RemoteDevice {
  final String id;
  String deviceId;
  String hostname;
  String osType;
  String osArch;
  String remark;
  String notes;
  String group;
  String address;
  String accessSecret;
  bool rememberSecret;
  bool preferPlaintext;
  bool pinned;
  String certFingerprint;

  // Live / last-known status & network quality
  DeviceOnlineState onlineState;
  String authError;
  LinkRouteType linkType;
  bool lastPlaintext;
  double? rttMs;
  double? jitterMs;
  double? lossPct;
  double? throughputMbps;
  DateTime? lastCheckedAt;
  DateTime? lastConnectedAt;
  String? lastError;

  // Persisted per-device remote control HUD preferences
  int preferredFps;
  int preferredWidth;
  int preferredQuality;
  String preferredCodec;
  String preferredDecoderMode;
  bool preferredNativePixelMode;

  RemoteDevice({
    required this.id,
    this.deviceId = '',
    this.hostname = '',
    this.osType = '',
    this.osArch = '',
    this.remark = '',
    this.notes = '',
    this.group = '',
    required this.address,
    this.accessSecret = '',
    this.rememberSecret = true,
    this.preferPlaintext = false,
    this.pinned = false,
    this.certFingerprint = '',
    this.onlineState = DeviceOnlineState.unknown,
    this.authError = '',
    this.linkType = LinkRouteType.unknown,
    this.lastPlaintext = false,
    this.rttMs,
    this.jitterMs,
    this.lossPct,
    this.throughputMbps,
    this.lastCheckedAt,
    this.lastConnectedAt,
    this.lastError,
    this.preferredFps = 0,
    this.preferredWidth = -1,
    this.preferredQuality = 0,
    this.preferredCodec = 'auto',
    this.preferredDecoderMode = 'auto',
    this.preferredNativePixelMode = false,
  });

  /// True when a full 256-bit (64-hex) SHA-256 certificate fingerprint is pinned.
  bool get hasPinnedCert =>
      RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(certFingerprint.trim());

  /// True when both a full 256-bit cert fingerprint AND a >=14-char access secret are saved.
  bool get hasValidCredentials =>
      hasPinnedCert && accessSecret.runes.length >= 14;

  /// Full connection PIN (`<64-hex SHA-256>-<access_secret>`), or empty if incomplete.
  String get connectionPin => hasValidCredentials
      ? '${certFingerprint.trim().toLowerCase()}-$accessSecret'
      : '';

  /// Exact user-requested title rule:
  /// - No remark -> hostname (e.g. `macmini`)
  /// - With remark -> `remark（hostname）` (e.g. `我的苹果（macmini）`)
  String get displayTitle {
    final r = remark.trim();
    final h = hostname.trim();
    if (r.isNotEmpty && h.isNotEmpty && r.toLowerCase() != h.toLowerCase()) {
      return '$r（$h）';
    }
    if (r.isNotEmpty) return r;
    if (h.isNotEmpty) return h;
    if (deviceId.trim().isNotEmpty) return deviceId.trim();
    return address;
  }

  /// Target string used when initiating a connection:
  /// prefers DeviceID (so LAN hint is tried first AND cross-NAT P2P fallback works seamlessly),
  /// falls back to direct IP:Port address when DeviceID is not yet known.
  String get connectTarget =>
      deviceId.trim().isNotEmpty ? deviceId.trim() : address.trim();

  /// Optional LAN direct address hint passed via `--lan-hint` when `connectTarget` is a DeviceID.
  String? get lanAddressHint {
    final addr = address.trim();
    if (deviceId.trim().isEmpty || addr.isEmpty || addr == deviceId.trim()) {
      return null;
    }
    return addr;
  }

  /// Normalized OS slug: `macos` | `windows` | `linux` | `''`.
  String get normalizedOs {
    final o = osType.trim().toLowerCase();
    if (o == 'macos' || o == 'darwin' || o == 'osx') return 'macos';
    if (o == 'windows' || o == 'win32' || o == 'win') return 'windows';
    if (o == 'linux') return 'linux';
    return '';
  }

  NetworkQualityGrade get qualityGrade {
    if (onlineState == DeviceOnlineState.offline) {
      return NetworkQualityGrade.offline;
    }
    if (onlineState == DeviceOnlineState.authFailed) {
      return NetworkQualityGrade.unknown;
    }
    final rtt = rttMs;
    if (rtt == null) {
      return onlineState == DeviceOnlineState.online
          ? NetworkQualityGrade.good
          : NetworkQualityGrade.unknown;
    }
    final loss = lossPct ?? 0.0;
    if (rtt <= 15.0 && loss <= 0.1) return NetworkQualityGrade.excellent;
    if (rtt <= 45.0 && loss <= 1.0) return NetworkQualityGrade.good;
    if (rtt <= 100.0 && loss <= 3.0) return NetworkQualityGrade.fair;
    return NetworkQualityGrade.poor;
  }

  int get signalBars => switch (qualityGrade) {
    NetworkQualityGrade.excellent => 4,
    NetworkQualityGrade.good => 3,
    NetworkQualityGrade.fair => 2,
    NetworkQualityGrade.poor => 1,
    NetworkQualityGrade.offline || NetworkQualityGrade.unknown => 0,
  };

  Map<String, dynamic> toJson() => {
    'id': id,
    'device_id': deviceId,
    'hostname': hostname,
    'os_type': osType,
    'os_arch': osArch,
    'remark': remark,
    'notes': notes,
    'group': group,
    'address': address,
    'access_secret': rememberSecret ? accessSecret : '',
    'remember_secret': rememberSecret,
    'prefer_plaintext': preferPlaintext,
    'pinned': pinned,
    'cert_fingerprint': certFingerprint.trim().toLowerCase(),
    'link_type': linkRouteTypeSlug(linkType),
    'last_plaintext': lastPlaintext,
    'rtt_ms': rttMs,
    'jitter_ms': jitterMs,
    'loss_pct': lossPct,
    'throughput_mbps': throughputMbps,
    'last_checked_at': lastCheckedAt?.toIso8601String(),
    'last_connected_at': lastConnectedAt?.toIso8601String(),
    'preferred_fps': preferredFps,
    'preferred_width': preferredWidth,
    'preferred_quality': preferredQuality,
    'preferred_codec': preferredCodec,
    'preferred_decoder_mode': preferredDecoderMode,
    'preferred_native_pixel_mode': preferredNativePixelMode,
  };

  factory RemoteDevice.fromJson(Map<String, dynamic> m) {
    final remember =
        (m['remember_secret'] ?? m['remember_password']) != false;
    final rawSecret = (m['access_secret'] ?? m['password'] ?? '').toString();
    // Drop legacy short passwords (e.g. old default "admin") — strict >=14 chars required!
    final validSecret =
        remember && rawSecret.runes.length >= 14 ? rawSecret : '';
    final rawFp = (m['cert_fingerprint'] ?? '').toString().trim().toLowerCase();
    final validFp = RegExp(r'^[0-9a-f]{64}$').hasMatch(rawFp) ? rawFp : '';
    return RemoteDevice(
      id: (m['id'] ?? '').toString(),
      deviceId: (m['device_id'] ?? '').toString(),
      hostname: (m['hostname'] ?? '').toString(),
      osType: (m['os_type'] ?? '').toString(),
      osArch: (m['os_arch'] ?? '').toString(),
      remark: (m['remark'] ?? '').toString(),
      notes: (m['notes'] ?? '').toString(),
      group: (m['group'] ?? '').toString(),
      address: (m['address'] ?? '').toString(),
      accessSecret: validSecret,
      rememberSecret: remember,
      preferPlaintext: m['prefer_plaintext'] == true,
      pinned: m['pinned'] == true,
      certFingerprint: validFp,
      onlineState: DeviceOnlineState.unknown,
      linkType: parseLinkRouteType((m['link_type'] ?? '').toString()),
      lastPlaintext: m['last_plaintext'] == true,
      rttMs: (m['rtt_ms'] as num?)?.toDouble(),
      jitterMs: (m['jitter_ms'] as num?)?.toDouble(),
      lossPct: (m['loss_pct'] as num?)?.toDouble(),
      throughputMbps: (m['throughput_mbps'] as num?)?.toDouble(),
      lastCheckedAt: _parseDate(m['last_checked_at']),
      lastConnectedAt: _parseDate(m['last_connected_at']),
      preferredFps: (m['preferred_fps'] as num?)?.toInt() ?? 0,
      preferredWidth: (m['preferred_width'] as num?)?.toInt() ?? -1,
      preferredQuality: (m['preferred_quality'] as num?)?.toInt() ?? 0,
      preferredCodec:
          (m['preferred_codec'] ?? 'auto').toString().trim().isEmpty
              ? 'auto'
              : (m['preferred_codec'] ?? 'auto').toString().trim(),
      preferredDecoderMode:
          (m['preferred_decoder_mode'] ?? 'auto').toString().trim().isEmpty
              ? 'auto'
              : (m['preferred_decoder_mode'] ?? 'auto').toString().trim(),
      preferredNativePixelMode: m['preferred_native_pixel_mode'] == true,
    );
  }

  static DateTime? _parseDate(dynamic v) {
    if (v == null) return null;
    return DateTime.tryParse(v.toString());
  }
}

/// Persistent local store (`~/.qlink/devices.json`) managing saved RemoteDevice cards.
class DeviceStore {
  final String filePath;
  final List<RemoteDevice> devices = [];

  DeviceStore({String? customPath}) : filePath = customPath ?? _defaultPath();

  static String _defaultPath() {
    final sep = Platform.pathSeparator;
    if (Platform.isAndroid && AndroidRemoteController.cachedDataDir.isNotEmpty) {
      return '${AndroidRemoteController.cachedDataDir}${sep}devices.json';
    }
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.systemTemp.path;
    return '$home$sep.qlink${sep}devices.json';
  }

  void load() {
    devices.clear();
    final f = File(filePath);
    if (!f.existsSync()) return;
    try {
      final raw = f.readAsStringSync();
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is Map<String, dynamic>) {
            final dev = RemoteDevice.fromJson(item);
            if (dev.id.isNotEmpty || dev.address.isNotEmpty) {
              devices.add(dev);
            }
          }
        }
      }
      sort();
    } catch (_) {}
  }

  void save() {
    try {
      final f = File(filePath);
      if (!f.parent.existsSync()) {
        f.parent.createSync(recursive: true);
      }
      final payload = const JsonEncoder.withIndent(
        '  ',
      ).convert(devices.map((d) => d.toJson()).toList());
      f.writeAsStringSync(payload);
    } catch (_) {}
  }

  void sort() {
    int stateRank(DeviceOnlineState s) => switch (s) {
      DeviceOnlineState.online => 0,
      DeviceOnlineState.authFailed => 1,
      DeviceOnlineState.checking || DeviceOnlineState.unknown => 2,
      DeviceOnlineState.offline => 3,
    };
    devices.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      final ao = stateRank(a.onlineState);
      final bo = stateRank(b.onlineState);
      if (ao != bo) return ao.compareTo(bo);
      final titleCmp = a.displayTitle.toLowerCase().compareTo(
        b.displayTitle.toLowerCase(),
      );
      if (titleCmp != 0) return titleCmp;
      return a.id.compareTo(b.id);
    });
  }

  RemoteDevice? findMatch({String? deviceId, String? address, String? id}) {
    final cleanId = id?.trim() ?? '';
    final cleanDev = deviceId?.trim() ?? '';
    final cleanAddr = address?.trim() ?? '';
    for (final d in devices) {
      if (cleanId.isNotEmpty && d.id == cleanId) return d;
      if (cleanDev.isNotEmpty && d.deviceId == cleanDev) return d;
    }
    if (cleanAddr.isNotEmpty) {
      for (final d in devices) {
        if (d.address == cleanAddr || d.deviceId == cleanAddr) return d;
      }
    }
    return null;
  }

  /// Auto-record or update a device whenever any remote session succeeds!
  RemoteDevice upsertConnected({
    required String target,
    String deviceId = '',
    String hostname = '',
    String osType = '',
    String osArch = '',
    String remoteAddr = '',
    LinkRouteType linkType = LinkRouteType.unknown,
    bool plaintext = false,
    double? rttMs,
    double? jitterMs,
    double? lossPct,
    double? throughputMbps,
    String certFingerprint = '',
    String? accessSecret,
    bool markConnectedNow = true,
    bool reorderExisting = false,
  }) {
    final effectiveAddr =
        remoteAddr.trim().isNotEmpty ? remoteAddr.trim() : target.trim();
    final existing = findMatch(deviceId: deviceId, address: target) ??
        findMatch(address: effectiveAddr);

    final now = DateTime.now();
    final cleanFp = certFingerprint.trim().toLowerCase();
    final validSecret =
        accessSecret != null && accessSecret.runes.length >= 14
            ? accessSecret
            : null;
    if (existing != null) {
      if (deviceId.trim().isNotEmpty) existing.deviceId = deviceId.trim();
      if (hostname.trim().isNotEmpty && hostname.trim() != 'qlink-node') {
        existing.hostname = hostname.trim();
      } else if (existing.hostname.isEmpty && hostname.trim().isNotEmpty) {
        existing.hostname = hostname.trim();
      }
      if (osType.trim().isNotEmpty) existing.osType = osType.trim();
      if (osArch.trim().isNotEmpty) existing.osArch = osArch.trim();
      if (target.trim().isNotEmpty && target.contains(':')) {
        existing.address = target.trim();
      } else if (remoteAddr.trim().isNotEmpty &&
          remoteAddr.contains(':') &&
          !remoteAddr.startsWith('240.')) {
        existing.address = remoteAddr.trim();
      } else if (effectiveAddr.isNotEmpty && existing.address.isEmpty) {
        existing.address = effectiveAddr;
      }
      if (RegExp(r'^[0-9a-f]{64}$').hasMatch(cleanFp)) {
        existing.certFingerprint = cleanFp;
      }
      if (existing.rememberSecret && validSecret != null) {
        existing.accessSecret = validSecret;
      }
      existing.onlineState = DeviceOnlineState.online;
      existing.authError = '';
      if (linkType != LinkRouteType.unknown) existing.linkType = linkType;
      existing.lastPlaintext = plaintext;
      if (rttMs != null) existing.rttMs = rttMs;
      if (jitterMs != null) existing.jitterMs = jitterMs;
      if (lossPct != null) existing.lossPct = lossPct;
      if (throughputMbps != null) existing.throughputMbps = throughputMbps;
      existing.lastCheckedAt = now;
      if (markConnectedNow) existing.lastConnectedAt = now;
      existing.lastError = null;
      if (reorderExisting) {
        sort();
      }
      save();
      return existing;
    }

    final key = deviceId.trim().isNotEmpty ? deviceId.trim() : effectiveAddr;
    final initialAddr = (remoteAddr.trim().isNotEmpty &&
            remoteAddr.contains(':') &&
            !remoteAddr.startsWith('240.'))
        ? remoteAddr.trim()
        : (target.trim().contains(':') ? target.trim() : '');
    final created = RemoteDevice(
      id: key,
      deviceId: deviceId.trim(),
      hostname: hostname.trim(),
      osType: osType.trim(),
      osArch: osArch.trim(),
      address: initialAddr.isNotEmpty ? initialAddr : effectiveAddr,
      accessSecret: validSecret ?? '',
      rememberSecret: true,
      preferPlaintext: plaintext,
      certFingerprint: RegExp(r'^[0-9a-f]{64}$').hasMatch(cleanFp) ? cleanFp : '',
      onlineState: DeviceOnlineState.online,
      authError: '',
      linkType: linkType,
      lastPlaintext: plaintext,
      rttMs: rttMs,
      jitterMs: jitterMs,
      lossPct: lossPct,
      throughputMbps: throughputMbps,
      lastCheckedAt: now,
      lastConnectedAt: markConnectedNow ? now : null,
    );
    devices.add(created);
    sort();
    save();
    return created;
  }

  void addOrUpdateManual(RemoteDevice dev) {
    final idx = devices.indexWhere((d) => d.id == dev.id);
    if (idx >= 0) {
      devices[idx] = dev;
    } else {
      devices.add(dev);
    }
    if (!dev.rememberSecret) {
      dev.accessSecret = '';
    }
    sort();
    save();
  }

  void removeById(String id) {
    devices.removeWhere((d) => d.id == id);
    save();
  }

  /// Persist per-device remote control HUD preferences (`devices.json`).
  bool updateControlPreferences({
    required String target,
    int? fps,
    int? width,
    int? quality,
    String? codec,
    String? decoderMode,
    bool? nativePixelMode,
  }) {
    final dev = findMatch(address: target, deviceId: target);
    if (dev == null) return false;
    bool changed = false;
    if (fps != null && dev.preferredFps != fps) {
      dev.preferredFps = fps;
      changed = true;
    }
    if (width != null && dev.preferredWidth != width) {
      dev.preferredWidth = width;
      changed = true;
    }
    if (quality != null && dev.preferredQuality != quality) {
      dev.preferredQuality = quality;
      changed = true;
    }
    if (codec != null && codec.trim().isNotEmpty && dev.preferredCodec != codec.trim()) {
      dev.preferredCodec = codec.trim();
      changed = true;
    }
    if (decoderMode != null &&
        decoderMode.trim().isNotEmpty &&
        dev.preferredDecoderMode != decoderMode.trim()) {
      dev.preferredDecoderMode = decoderMode.trim();
      changed = true;
    }
    if (nativePixelMode != null && dev.preferredNativePixelMode != nativePixelMode) {
      dev.preferredNativePixelMode = nativePixelMode;
      changed = true;
    }
    if (changed) {
      save();
    }
    return changed;
  }
}
