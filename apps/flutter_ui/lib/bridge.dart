import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:flutter/services.dart';

import 'device_store.dart';
import 'l10n/generated/app_localizations.dart';
import 'remote_native_bridge.dart';

final AppLocalizations _defaultL10n = lookupAppLocalizations(const Locale('zh'));

class SelfHostedSettings {
  String rendezvous;
  String serverKey;
  bool plaintextDefault;
  bool allowRelay;

  SelfHostedSettings({
    this.rendezvous = '',
    this.serverKey = '',
    this.plaintextDefault = false,
    this.allowRelay = true,
  });

  bool get hasPublicServer => rendezvous.trim().isNotEmpty;

  String toShareCode() {
    final jsonMap = {
      'rendezvous': rendezvous.trim(),
      'server_key': serverKey.trim(),
      'default_mode': plaintextDefault ? 'quic_plaintext' : 'quic_encrypted',
      'allow_relay': allowRelay,
    };
    final bytes = utf8.encode(jsonEncode(jsonMap));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return 'qlink://$hex';
  }

  static SelfHostedSettings? fromShareCode(String code) {
    final trimmed = code.trim();
    if (!trimmed.startsWith('qlink://')) return null;
    final hex = trimmed.substring('qlink://'.length);
    if (hex.isEmpty || hex.length.isOdd) return null;
    try {
      final bytes = <int>[];
      for (var i = 0; i < hex.length; i += 2) {
        bytes.add(int.parse(hex.substring(i, i + 2), radix: 16));
      }
      final map = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      return SelfHostedSettings(
        rendezvous: (map['rendezvous'] ?? '').toString(),
        serverKey: (map['server_key'] ?? '').toString(),
        plaintextDefault: map['default_mode'] == 'quic_plaintext',
        allowRelay: map['allow_relay'] != false,
      );
    } catch (_) {
      return null;
    }
  }
}

const int kCertFingerprintHexLen = 64;
const int kMinAccessSecretLen = 14;

enum PinRotationPolicy { hourly, monthly, permanent }

enum QuickCodeDuration { oneHour, oneDay, oneWeek, oneMonth, permanent }

String quickCodeDurationSlug(QuickCodeDuration d) => switch (d) {
  QuickCodeDuration.oneHour => '1h',
  QuickCodeDuration.oneDay => '1d',
  QuickCodeDuration.oneWeek => '7d',
  QuickCodeDuration.oneMonth => '30d',
  QuickCodeDuration.permanent => 'permanent',
};

class IssuedQuickCode {
  final String qlUri;
  final String ttlSlug;
  final String ttlLabel;
  final int createdAtUnix;
  final int? expiresAtUnix;
  final int activeGrants;

  const IssuedQuickCode({
    required this.qlUri,
    required this.ttlSlug,
    this.ttlLabel = '',
    required this.createdAtUnix,
    this.expiresAtUnix,
    this.activeGrants = 0,
  });

  static IssuedQuickCode? tryParse(String jsonText) {
    try {
      final m = jsonDecode(jsonText) as Map<String, dynamic>;
      var uri = (m['ql_uri'] ?? '').toString().trim();
      if (uri.isEmpty) {
        final devId = (m['device_id'] ?? '').toString().trim();
        final fp = normalizeCertFingerprint256(
          (m['cert_fingerprint'] ?? '').toString(),
        );
        final sec = (m['secret'] ?? '').toString();
        final directHint = (m['direct_hint'] ?? '').toString().trim();
        if (devId.isEmpty ||
            fp == null ||
            validateAccessSecret(sec) != null) {
          return null;
        }
        uri = formatQlUri(
          deviceId: devId,
          certFingerprint: fp,
          secret: sec,
          lanAddr: directHint.isNotEmpty ? directHint : null,
        );
      }
      return IssuedQuickCode(
        qlUri: uri,
        ttlSlug: (m['ttl_slug'] ?? '').toString(),
        ttlLabel: (m['ttl_label'] ?? '').toString(),
        createdAtUnix: (m['created_at_unix'] as num?)?.toInt() ?? 0,
        expiresAtUnix: (m['expires_at_unix'] as num?)?.toInt(),
        activeGrants: (m['active_grants'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }
}

String pinRotationSlug(PinRotationPolicy p) => switch (p) {
  PinRotationPolicy.hourly => 'hourly',
  PinRotationPolicy.monthly => 'monthly',
  PinRotationPolicy.permanent => 'permanent',
};

PinRotationPolicy parsePinRotationPolicy(String raw) =>
    switch (raw.trim().toLowerCase()) {
      'monthly' || 'month' || '30d' || '1m' => PinRotationPolicy.monthly,
      'permanent' || 'fixed' || 'static' || 'never' => PinRotationPolicy.permanent,
      _ => PinRotationPolicy.hourly,
    };

class ParsedConnectionPin {
  final String certFingerprint;
  final String accessSecret;

  const ParsedConnectionPin({
    required this.certFingerprint,
    required this.accessSecret,
  });

  String get fullPin => '$certFingerprint-$accessSecret';
}

class PinValidationResult {
  final ParsedConnectionPin? parsed;
  final String? error;

  const PinValidationResult.ok(this.parsed) : error = null;
  const PinValidationResult.err(this.error) : parsed = null;

  bool get isValid => parsed != null;
}

final _hex64Re = RegExp(r'^[0-9a-f]{64}$');
final _ctrlCharRe = RegExp(r'[\x00-\x1F\x7F]');

/// Validate and normalize a full 256-bit SHA-256 certificate fingerprint (exact 64 hex chars).
String? normalizeCertFingerprint256(String raw) {
  var s = raw.trim();
  if (s.toLowerCase().startsWith('sha256:')) {
    s = s.substring(7);
  }
  s = s.replaceAll(RegExp(r'[:\s]'), '').toLowerCase();
  return _hex64Re.hasMatch(s) ? s : null;
}

/// Validate an access secret (>= 14 characters, no control chars or outer whitespace).
String? validateAccessSecret(String raw, {AppLocalizations? l10n}) {
  final t = l10n ?? _defaultL10n;
  if (_ctrlCharRe.hasMatch(raw)) {
    return t.errSecretCtrlChars;
  }
  if (raw.trim() != raw) {
    return t.errSecretOuterSpaces;
  }
  final len = raw.runes.length;
  if (len < kMinAccessSecretLen) {
    return t.errSecretTooShort(kMinAccessSecretLen, len);
  }
  return null;
}

/// Validate a connection PIN (`<64-hex SHA-256>-<secret >=14 chars>`), or standalone
/// `>=14`-char secret when a valid 64-char `pinnedCertFp` is already stored for the device.
PinValidationResult validateConnectionPin(
  String input, {
  String? pinnedCertFp,
  AppLocalizations? l10n,
}) {
  final t = l10n ?? _defaultL10n;
  final trimmed = input.trim();
  if (trimmed.isEmpty) {
    return PinValidationResult.err(t.errPinEmpty);
  }

  final normalizedPinned =
      pinnedCertFp != null && pinnedCertFp.trim().isNotEmpty
          ? normalizeCertFingerprint256(pinnedCertFp)
          : null;

  var body = trimmed;
  if (body.toLowerCase().startsWith('sha256:')) {
    body = body.substring(7);
  }

  if (body.length > kCertFingerprintHexLen) {
    final prefix = body.substring(0, kCertFingerprintHexLen).toLowerCase();
    final sep = body[kCertFingerprintHexLen];
    if (_hex64Re.hasMatch(prefix) &&
        (sep == '-' || sep == ':' || sep == '.' || sep == '@' || sep == ' ')) {
      final secret = body.substring(kCertFingerprintHexLen + 1);
      final secErr = validateAccessSecret(secret, l10n: t);
      if (secErr != null) {
        return PinValidationResult.err(secErr);
      }
      if (normalizedPinned != null && normalizedPinned != prefix) {
        return PinValidationResult.err(t.errPinCertMismatch);
      }
      return PinValidationResult.ok(
        ParsedConnectionPin(certFingerprint: prefix, accessSecret: secret),
      );
    }
  }

  if (normalizedPinned != null) {
    final secErr = validateAccessSecret(trimmed, l10n: t);
    if (secErr != null) {
      return PinValidationResult.err(secErr);
    }
    return PinValidationResult.ok(
      ParsedConnectionPin(
        certFingerprint: normalizedPinned,
        accessSecret: trimmed,
      ),
    );
  }

  return PinValidationResult.err(t.errPinInvalidFormat(kMinAccessSecretLen));
}

class ParsedQuickLinkUri {
  final String target;
  final String? lanHint;
  final String certFingerprint;
  final String accessSecret;

  const ParsedQuickLinkUri({
    required this.target,
    this.lanHint,
    required this.certFingerprint,
    required this.accessSecret,
  });

  String get fullPin => '$certFingerprint-$accessSecret';

  bool get targetIsDirectAddress =>
      target.contains(':') ||
      target.toLowerCase() == 'localhost' ||
      RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(target);

  String get deviceId => targetIsDirectAddress ? '' : target;

  String get address =>
      (lanHint != null && lanHint!.isNotEmpty)
          ? lanHint!
          : (targetIsDirectAddress ? target : '');
}

class QlUriParseResult {
  final ParsedQuickLinkUri? parsed;
  final String? error;

  const QlUriParseResult.ok(this.parsed) : error = null;
  const QlUriParseResult.err(this.error) : parsed = null;

  bool get isValid => parsed != null;
}

/// Build `ql://<device_id>?pin=<64-hex SHA-256>-<secret>[&lan=<ip:port>]`.
/// Hostname & OS are intentionally omitted — they are exchanged automatically during handshake.
String formatQlUri({
  required String deviceId,
  required String certFingerprint,
  required String secret,
  String? lanAddr,
}) {
  final pin = '${certFingerprint.trim().toLowerCase()}-$secret';
  final encPin = Uri.encodeComponent(pin);
  final host = deviceId.trim();
  final lan = lanAddr?.trim() ?? '';
  if (lan.isNotEmpty) {
    return 'ql://$host?pin=$encPin&lan=${Uri.encodeComponent(lan)}';
  }
  return 'ql://$host?pin=$encPin';
}

final _qlUriExtractRe = RegExp(
  r'ql://[A-Za-z0-9\-._~:/?#@!$&*+,;=%]+',
  caseSensitive: false,
);

/// Extract the first `ql://...` URI from either a bare URI or a full multi-line share message.
String? extractQlUri(String raw) {
  final m = _qlUriExtractRe.firstMatch(raw);
  return m?.group(0);
}

/// Format unix seconds into exact local `YYYY-MM-DD HH:MM`.
String formatExpiryYmdHm(int unixSecs) {
  final dt = DateTime.fromMillisecondsSinceEpoch(unixSecs * 1000).toLocal();
  final y = dt.year.toString().padLeft(4, '0');
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  return '$y-$m-$d $hh:$mm';
}

/// Build the friendly multi-line share invitation copied to clipboard when issuing a quick-connect code.
String formatQuickCodeShareText({
  required String deviceName,
  required String ttlLabel,
  required String qlUri,
  int? expiresAtUnix,
  AppLocalizations? l10n,
}) {
  final t = l10n ?? _defaultL10n;
  final cleanName = deviceName.trim().isEmpty ? 'QLink' : deviceName.trim();
  final validLine = expiresAtUnix != null
      ? t.shareValidWithExpiry(ttlLabel, formatExpiryYmdHm(expiresAtUnix))
      : ttlLabel;
  return t.shareInviteMessage(cleanName, validLine, qlUri);
}

/// Parse `ql://<target>?pin=<64-hex>-<secret>[&lan=<ip:port>]` or shorthand `ql://<target>/<64-hex>-<secret>`,
/// either bare or embedded inside a multi-line share invitation.
QlUriParseResult parseQlUri(String raw, {AppLocalizations? l10n}) {
  final t = l10n ?? _defaultL10n;
  final extracted = extractQlUri(raw);
  if (extracted == null) {
    return QlUriParseResult.err(t.errQlMissingScheme);
  }
  final rest = extracted.substring(5);
  final qIdx = rest.indexOf('?');
  final authorityPath = qIdx >= 0 ? rest.substring(0, qIdx) : rest;
  final query = qIdx >= 0 ? rest.substring(qIdx + 1) : '';

  final slashIdx = authorityPath.indexOf('/');
  final rawHost =
      (slashIdx >= 0 ? authorityPath.substring(0, slashIdx) : authorityPath)
          .trim();
  final rawPathPin =
      slashIdx >= 0 ? authorityPath.substring(slashIdx + 1).trim() : '';

  if (rawHost.isEmpty) {
    return QlUriParseResult.err(t.errQlMissingTarget);
  }

  String? target;
  try {
    target = Uri.decodeComponent(rawHost).trim();
  } catch (_) {
    return QlUriParseResult.err(t.errQlInvalidTargetEncoding);
  }
  if (target.isEmpty) {
    return QlUriParseResult.err(t.errQlMissingTarget);
  }

  String? rawPin;
  String? lanHint;
  if (query.isNotEmpty) {
    for (final pair in query.split('&')) {
      if (pair.isEmpty) continue;
      final eq = pair.indexOf('=');
      if (eq < 0) continue;
      final k = pair.substring(0, eq).trim().toLowerCase();
      final vRaw = pair.substring(eq + 1);
      String v;
      try {
        v = Uri.decodeComponent(vRaw);
      } catch (_) {
        return QlUriParseResult.err(t.errQlInvalidParamEncoding);
      }
      if (k == 'pin') {
        rawPin = v;
      } else if (k == 'lan') {
        final lv = v.trim();
        if (lv.isNotEmpty) lanHint = lv;
      }
    }
  }
  if (rawPin == null && rawPathPin.isNotEmpty) {
    try {
      rawPin = Uri.decodeComponent(rawPathPin);
    } catch (_) {
      return QlUriParseResult.err(t.errQlInvalidPinEncoding);
    }
  }

  if (rawPin == null || rawPin.trim().isEmpty) {
    return QlUriParseResult.err(t.errQlMissingPinParam);
  }

  final pinRes = validateConnectionPin(rawPin, l10n: t);
  if (!pinRes.isValid || pinRes.parsed == null) {
    return QlUriParseResult.err(pinRes.error ?? t.errPinEmpty);
  }

  return QlUriParseResult.ok(
    ParsedQuickLinkUri(
      target: target,
      lanHint: lanHint,
      certFingerprint: pinRes.parsed!.certFingerprint,
      accessSecret: pinRes.parsed!.accessSecret,
    ),
  );
}

ParsedQuickLinkUri? tryParseQlUri(String raw) {
  final extracted = extractQlUri(raw);
  if (extracted == null) return null;
  return parseQlUri(extracted).parsed;
}

class LocalPinInfo {
  final String deviceId;
  final String certFingerprint;
  final String secret;
  final String pin;
  final PinRotationPolicy policy;
  final String policyLabel;
  final int createdAtUnix;
  final int? expiresAtUnix;

  const LocalPinInfo({
    this.deviceId = '',
    required this.certFingerprint,
    required this.secret,
    required this.pin,
    required this.policy,
    required this.policyLabel,
    required this.createdAtUnix,
    this.expiresAtUnix,
  });

  static LocalPinInfo? tryParse(String jsonText) {
    try {
      final m = jsonDecode(jsonText) as Map<String, dynamic>;
      final fp = (m['cert_fingerprint'] ?? '').toString();
      final sec = (m['secret'] ?? '').toString();
      final pin = (m['pin'] ?? '').toString();
      if (fp.length != kCertFingerprintHexLen || sec.isEmpty) return null;
      return LocalPinInfo(
        deviceId: (m['device_id'] ?? '').toString(),
        certFingerprint: fp,
        secret: sec,
        pin: pin.isNotEmpty ? pin : '$fp-$sec',
        policy: parsePinRotationPolicy((m['policy'] ?? 'hourly').toString()),
        policyLabel: (m['policy_label'] ?? '').toString(),
        createdAtUnix: (m['created_at_unix'] as num?)?.toInt() ?? 0,
        expiresAtUnix: (m['expires_at_unix'] as num?)?.toInt(),
      );
    } catch (_) {
      return null;
    }
  }
}

class HostConfig {
  int port;
  PinRotationPolicy pinRotation;
  String customSecret;
  bool allowInput;
  bool allowClipboard;
  bool allowFile;
  bool allowTerminal;
  bool allowPlaintext;

  HostConfig({
    this.port = 21116,
    this.pinRotation = PinRotationPolicy.hourly,
    this.customSecret = '',
    this.allowInput = true,
    this.allowClipboard = true,
    this.allowFile = true,
    this.allowTerminal = true,
    this.allowPlaintext = true,
  });
}

class LocalAgentInfo {
  String deviceId;
  String hostname;
  String osType;
  String osArch;
  int port;
  String publicAddr;
  String lanAddrs;
  String primaryLan;
  String directHint;
  String viewerUrl;
  String certFingerprint;
  int activeGrants;
  LocalPinInfo? pinInfo;

  LocalAgentInfo({
    this.deviceId = '---',
    this.hostname = '',
    this.osType = '',
    this.osArch = '',
    this.port = 21116,
    this.publicAddr = '',
    this.lanAddrs = '',
    this.primaryLan = '',
    this.directHint = '',
    this.viewerUrl = '',
    this.certFingerprint = '',
    this.activeGrants = 0,
    this.pinInfo,
  });

  bool get hasPublicIp => publicAddr.trim().isNotEmpty;

  bool get hasLanIp {
    final l = lanAddrs.trim();
    return l.isNotEmpty && !l.startsWith('0.0.0.0:');
  }

  /// Show LAN IP row unless this host ONLY has a public IP (no private LAN IP).
  bool get shouldShowLanIp => !(hasPublicIp && !hasLanIp);

  String get displayDeviceName {
    final h = hostname.trim();
    if (h.isNotEmpty) return h;
    return deviceId;
  }

  String get effectivePrimaryLan {
    if (primaryLan.trim().isNotEmpty) return primaryLan.trim();
    final first = lanAddrs
        .split(',')
        .map((e) => e.trim())
        .firstWhere(
          (e) => e.isNotEmpty && !e.startsWith('0.0.0.0:'),
          orElse: () => '',
        );
    return first;
  }

  String get effectiveDirectHint {
    if (directHint.trim().isNotEmpty) return directHint.trim();
    if (effectivePrimaryLan.isNotEmpty) return effectivePrimaryLan;
    return publicAddr.trim();
  }

  /// Standard `ql://<device_id>?pin=...&lan=<ip:port>` URI built purely in Dart.
  String get qlUri {
    final pi = pinInfo;
    if (pi == null) return '';
    final id = (pi.deviceId.isNotEmpty ? pi.deviceId : deviceId).trim();
    if (id.isEmpty || id == '---') return '';
    return formatQlUri(
      deviceId: id,
      certFingerprint: pi.certFingerprint,
      secret: pi.secret,
      lanAddr: effectiveDirectHint.isNotEmpty ? effectiveDirectHint : null,
    );
  }

  /// Pure Device-ID `ql://<device_id>?pin=...` URI built purely in Dart.
  String get qlUriIdOnly {
    final pi = pinInfo;
    if (pi == null) return '';
    final id = (pi.deviceId.isNotEmpty ? pi.deviceId : deviceId).trim();
    if (id.isEmpty || id == '---') return '';
    return formatQlUri(
      deviceId: id,
      certFingerprint: pi.certFingerprint,
      secret: pi.secret,
    );
  }

  static LocalAgentInfo? tryParseInfoJson(String jsonText) {
    try {
      final m = jsonDecode(jsonText) as Map<String, dynamic>;
      final pin = LocalPinInfo.tryParse(jsonText);
      final devId = (m['device_id'] ?? '---').toString();
      final pubAddr = (m['public_addr'] ?? '').toString().trim();
      final lanAddrs = (m['lan_addrs'] ?? '').toString().trim();
      final primaryLan = (m['primary_lan'] ?? '').toString().trim();
      final directHint = (m['direct_hint'] ?? '').toString().trim();
      return LocalAgentInfo(
        deviceId: devId,
        hostname: (m['name'] ?? '').toString(),
        osType: (m['os'] ?? '').toString(),
        osArch: (m['arch'] ?? '').toString(),
        port: (m['port'] as num?)?.toInt() ?? 21116,
        publicAddr: pubAddr,
        lanAddrs: lanAddrs,
        primaryLan: primaryLan,
        directHint: directHint,
        certFingerprint: (m['cert_fingerprint'] ?? '').toString(),
        activeGrants: (m['active_grants'] as num?)?.toInt() ?? 0,
        pinInfo: pin,
      );
    } catch (_) {
      return null;
    }
  }
}

class HostStartException implements Exception {
  final bool portInUse;
  final int port;
  final String message;
  final String details;

  const HostStartException({
    required this.portInUse,
    required this.port,
    required this.message,
    this.details = '',
  });

  @override
  String toString() => message;
}

class DiscoveredPeer {
  final String deviceId;
  final String address;
  final String name;
  final String osType;
  final bool supportsPlaintext;
  final String certFingerprint;

  const DiscoveredPeer({
    required this.deviceId,
    required this.address,
    required this.name,
    this.osType = '',
    required this.supportsPlaintext,
    required this.certFingerprint,
  });
}

class RemoteDirItem {
  final bool isDir;
  final int size;
  final String name;

  const RemoteDirItem({
    required this.isDir,
    required this.size,
    required this.name,
  });
}

class PeerMetadata {
  final String target;
  final String deviceId;
  final String hostname;
  final String osType;
  final String osArch;
  final String remoteAddr;
  final LinkRouteType linkType;
  final bool plaintext;
  final double? rttMs;
  final String certFingerprint;

  const PeerMetadata({
    required this.target,
    required this.deviceId,
    required this.hostname,
    this.osType = '',
    this.osArch = '',
    required this.remoteAddr,
    required this.linkType,
    required this.plaintext,
    required this.rttMs,
    required this.certFingerprint,
  });

  static PeerMetadata? tryParse(String jsonText) {
    try {
      final m = jsonDecode(jsonText) as Map<String, dynamic>;
      return PeerMetadata(
        target: (m['target'] ?? '').toString(),
        deviceId: (m['device_id'] ?? '').toString(),
        hostname: (m['hostname'] ?? '').toString(),
        osType: (m['os'] ?? '').toString(),
        osArch: (m['arch'] ?? '').toString(),
        remoteAddr: (m['remote_addr'] ?? '').toString(),
        linkType: parseLinkRouteType((m['link_kind'] ?? '').toString()),
        plaintext: (m['transport_mode'] ?? '').toString() == 'quic_plaintext',
        rttMs: (m['rtt_ms'] as num?)?.toDouble(),
        certFingerprint: (m['cert_fingerprint'] ?? '').toString(),
      );
    } catch (_) {
      return null;
    }
  }
}

enum ProbeStatus { online, authFailed, offline }

class ProbeResult {
  final bool online;
  final ProbeStatus status;
  final String authError;
  final String target;
  final String deviceId;
  final String hostname;
  final String osType;
  final String osArch;
  final String remoteAddr;
  final LinkRouteType linkType;
  final bool plaintext;
  final String certFingerprint;
  final double? rttMinMs;
  final double? rttAvgMs;
  final double? rttMaxMs;
  final double? jitterMs;
  final double? lossPct;
  final double? throughputMbps;
  final String? error;

  const ProbeResult({
    required this.online,
    ProbeStatus? status,
    this.authError = '',
    required this.target,
    this.deviceId = '',
    this.hostname = '',
    this.osType = '',
    this.osArch = '',
    this.remoteAddr = '',
    this.linkType = LinkRouteType.unknown,
    this.plaintext = false,
    this.certFingerprint = '',
    this.rttMinMs,
    this.rttAvgMs,
    this.rttMaxMs,
    this.jitterMs,
    this.lossPct,
    this.throughputMbps,
    this.error,
  }) : status = status ?? (online ? ProbeStatus.online : ProbeStatus.offline);

  static ProbeResult? tryParse(String jsonText) {
    try {
      final m = jsonDecode(jsonText) as Map<String, dynamic>;
      final rawOnline = m['online'] == true;
      final rawStatus = (m['status'] ?? '').toString().trim().toLowerCase();
      final lossPct = (m['loss_pct'] as num?)?.toDouble();
      var status = switch (rawStatus) {
        'online' => ProbeStatus.online,
        'auth_failed' => ProbeStatus.authFailed,
        'offline' => ProbeStatus.offline,
        _ => rawOnline ? ProbeStatus.online : ProbeStatus.offline,
      };
      var online = rawOnline;
      var error = m['error']?.toString();
      // A probe with 100% packet loss received zero liveness replies and must never show online.
      if (status == ProbeStatus.online && lossPct != null && lossPct >= 100.0) {
        online = false;
        status = ProbeStatus.offline;
        if (error == null || error.trim().isEmpty) {
          error = '100% packet loss (no ping reply)';
        }
      }
      return ProbeResult(
        online: online,
        status: status,
        authError: (m['auth_error'] ?? '').toString(),
        target: (m['target'] ?? '').toString(),
        deviceId: (m['device_id'] ?? '').toString(),
        hostname: (m['hostname'] ?? '').toString(),
        osType: (m['os'] ?? '').toString(),
        osArch: (m['arch'] ?? '').toString(),
        remoteAddr: (m['remote_addr'] ?? '').toString(),
        linkType: parseLinkRouteType((m['link_kind'] ?? '').toString()),
        plaintext: (m['transport_mode'] ?? '').toString() == 'quic_plaintext',
        certFingerprint: (m['cert_fingerprint'] ?? '').toString(),
        rttMinMs: (m['rtt_min_ms'] as num?)?.toDouble(),
        rttAvgMs: (m['rtt_avg_ms'] as num?)?.toDouble(),
        rttMaxMs: (m['rtt_max_ms'] as num?)?.toDouble(),
        jitterMs: (m['jitter_ms'] as num?)?.toDouble(),
        lossPct: lossPct,
        throughputMbps: (m['throughput_mbps'] as num?)?.toDouble(),
        error: error,
      );
    } catch (_) {
      return null;
    }
  }
}

class BridgeResult {
  final bool ok;
  final String stdout;
  final String stderr;
  final List<String> phases;
  final String? connectedBadge;
  final PeerMetadata? peerMeta;

  const BridgeResult({
    required this.ok,
    required this.stdout,
    required this.stderr,
    required this.phases,
    this.connectedBadge,
    this.peerMeta,
  });
}

enum PresentMode { windowed, fullscreen }

class LiveTelemetry {
  final String sessionId;
  final int rttMs;
  final double actualFps;
  final int targetFps;
  final int width;
  final int height;
  final int quality;
  final int lastFrameKb;
  final String strategyLabel;
  final bool autoFps;
  final bool autoClarity;
  final bool autoQuality;
  final int policyFps;
  final int policyWidth;
  final int policyQuality;
  final String transportLabel;
  final int targetsCount;
  final int framesSent;
  final int bytesPerSec;
  final int totalBytes;
  final double frameDropPct;
  final int framesDropped;

  const LiveTelemetry({
    required this.sessionId,
    required this.rttMs,
    required this.actualFps,
    required this.targetFps,
    required this.width,
    required this.height,
    required this.quality,
    required this.lastFrameKb,
    required this.strategyLabel,
    required this.autoFps,
    required this.autoClarity,
    required this.autoQuality,
    required this.policyFps,
    required this.policyWidth,
    required this.policyQuality,
    required this.transportLabel,
    required this.targetsCount,
    required this.framesSent,
    this.bytesPerSec = 0,
    this.totalBytes = 0,
    this.frameDropPct = 0.0,
    this.framesDropped = 0,
  });

  static LiveTelemetry? tryParse(String jsonText) {
    try {
      final m = jsonDecode(jsonText) as Map<String, dynamic>;
      return LiveTelemetry(
        sessionId: (m['session_id'] ?? '').toString(),
        rttMs: (m['rtt_ms'] as num?)?.toInt() ?? 0,
        actualFps: (m['actual_fps'] as num?)?.toDouble() ?? 0.0,
        targetFps: (m['target_fps'] as num?)?.toInt() ?? 0,
        width: (m['width'] as num?)?.toInt() ?? 0,
        height: (m['height'] as num?)?.toInt() ?? 0,
        quality: (m['quality'] as num?)?.toInt() ?? 0,
        lastFrameKb: (m['last_frame_kb'] as num?)?.toInt() ?? 0,
        strategyLabel: (m['strategy_label'] ?? '').toString(),
        autoFps: m['auto_fps'] == true,
        autoClarity: m['auto_clarity'] == true,
        autoQuality: m['auto_quality'] == true,
        policyFps: (m['policy_fps'] as num?)?.toInt() ?? 0,
        policyWidth: (m['policy_width'] as num?)?.toInt() ?? -1,
        policyQuality: (m['policy_quality'] as num?)?.toInt() ?? 0,
        transportLabel: (m['transport_label'] ?? '').toString(),
        targetsCount: (m['targets_count'] as num?)?.toInt() ?? 1,
        framesSent: (m['frames_sent'] as num?)?.toInt() ?? 0,
        bytesPerSec: (m['bytes_per_sec'] as num?)?.toInt() ?? 0,
        totalBytes: (m['total_bytes'] as num?)?.toInt() ?? 0,
        frameDropPct: (m['frame_drop_pct'] as num?)?.toDouble() ?? 0.0,
        framesDropped: (m['frames_dropped'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }
}

class ManagedProcess {
  final Process process;
  ManagedProcess(this.process);

  void sendPolicy({int? fps, int? maxWidth, int? quality, String? preset}) {
    final map = <String, dynamic>{
      'fps': ?fps,
      'max_width': ?maxWidth,
      'quality': ?quality,
      'preset': ?preset,
    };
    try {
      process.stdin.writeln('POLICY ${jsonEncode(map)}');
    } catch (_) {}
  }

  void refreshPin() {
    try {
      process.stdin.writeln('PIN_REFRESH');
    } catch (_) {}
  }

  void issueQuickCode(QuickCodeDuration duration) {
    try {
      process.stdin.writeln('ISSUE_CODE ${quickCodeDurationSlug(duration)}');
    } catch (_) {}
  }

  void revokeQuickCodes() {
    try {
      process.stdin.writeln('REVOKE_CODES');
    } catch (_) {}
  }

  void setPinPolicy(PinRotationPolicy policy, {String? customSecret}) {
    final slug = pinRotationSlug(policy);
    try {
      if (customSecret != null && customSecret.isNotEmpty) {
        process.stdin.writeln('PIN_POLICY $slug $customSecret');
      } else {
        process.stdin.writeln('PIN_POLICY $slug');
      }
    } catch (_) {}
  }

  void sendTheme(String theme) {
    try {
      process.stdin.writeln('THEME ${theme.trim()}');
    } catch (_) {}
  }

  void stop() {
    if (Platform.isWindows) {
      process.kill();
    } else {
      process.kill(ProcessSignal.sigint);
    }
  }

  Future<void> stopAndWait({
    Duration timeout = const Duration(milliseconds: 1200),
  }) async {
    stop();
    try {
      await process.exitCode.timeout(timeout);
    } catch (_) {
      try {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode.timeout(const Duration(milliseconds: 400));
      } catch (_) {}
    }
  }
}

/// Live interactive PTY shell handle wired to `qlink-cli shell --gui`.
class InteractiveShellSession {
  final Process process;
  bool _closed = false;

  InteractiveShellSession(this.process);

  void writeInput(String text) {
    if (_closed || text.isEmpty) return;
    writeBytes(utf8.encode(text));
  }

  void writeBytes(List<int> bytes) {
    if (_closed || bytes.isEmpty) return;
    try {
      process.stdin.writeln(
        jsonEncode({'t': 'd', 'b': base64Encode(bytes)}),
      );
    } catch (_) {}
  }

  void resize(int cols, int rows) {
    if (_closed) return;
    try {
      process.stdin.writeln(
        jsonEncode({
          't': 'r',
          'c': cols.clamp(2, 1000),
          'r': rows.clamp(2, 500),
        }),
      );
    } catch (_) {}
  }

  void close() {
    if (_closed) return;
    _closed = true;
    try {
      process.stdin.writeln('{"t":"q"}');
    } catch (_) {}
    if (Platform.isWindows) {
      process.kill();
    } else {
      process.kill(ProcessSignal.sigint);
    }
  }
}

const _utf8LenientCodec = Utf8Codec(allowMalformed: true);
const _utf8LenientDecoder = Utf8Decoder(allowMalformed: true);

class MacPermissionStatus {
  final bool screenRecording;
  final bool accessibility;

  const MacPermissionStatus({
    required this.screenRecording,
    required this.accessibility,
  });
}

/// Bridge from Flutter UI to the compiled Rust `qlink-cli` and `qlink-agent` binaries.
class QlinkBridge {
  static const MethodChannel _macWindowChannel = MethodChannel('qlink/window');

  static Future<MacPermissionStatus> checkMacPermissions() async {
    if (!Platform.isMacOS) {
      return const MacPermissionStatus(
        screenRecording: true,
        accessibility: true,
      );
    }
    try {
      final res = await _macWindowChannel.invokeMapMethod<String, dynamic>(
        'checkMacPermissions',
      );
      return MacPermissionStatus(
        screenRecording: res?['screenRecording'] as bool? ?? true,
        accessibility: res?['accessibility'] as bool? ?? true,
      );
    } on MissingPluginException {
      return const MacPermissionStatus(
        screenRecording: true,
        accessibility: true,
      );
    } catch (_) {
      return const MacPermissionStatus(
        screenRecording: true,
        accessibility: true,
      );
    }
  }

  static Future<bool> requestMacScreenRecording() async {
    if (!Platform.isMacOS) return true;
    try {
      return await _macWindowChannel.invokeMethod<bool>(
            'requestScreenRecording',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> openMacPrivacySettings({
    bool accessibility = false,
  }) async {
    if (!Platform.isMacOS) return false;
    try {
      return await _macWindowChannel.invokeMethod<bool>(
            'openPrivacySettings',
            {'pane': accessibility ? 'accessibility' : 'screen'},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }
  static String _binFileName(String name) =>
      Platform.isWindows ? '$name.exe' : name;

  /// Reliably locates `qlink-cli` / `qlink-agent` even when launched from a macOS `.app` bundle
  /// whose working directory is `/`.
  static String resolveBinary(String name) {
    final fileName = _binFileName(name);
    final sep = Platform.pathSeparator;

    // 1. Explicit env override
    final envDir = Platform.environment['QLINK_BIN_DIR'];
    if (envDir != null && envDir.trim().isNotEmpty) {
      final p = '${envDir.trim()}$sep$fileName';
      if (File(p).existsSync()) return p;
    }

    // 2. Sibling binary bundled inside `.app/Contents/MacOS/` or release folder
    final exeDir = File(Platform.resolvedExecutable).parent;
    final sibling = '${exeDir.path}$sep$fileName';
    if (File(sibling).existsSync()) return sibling;

    // 3. Walk up ancestor directories from BOTH executable path and current working directory
    //    to locate `<repo>/target/release/<bin>` or `<repo>/target/debug/<bin>`.
    for (final start in [Directory.current, exeDir]) {
      Directory cur = start.absolute;
      for (var depth = 0; depth < 12; depth++) {
        for (final profile in ['release', 'debug']) {
          final cand = '${cur.path}${sep}target$sep$profile$sep$fileName';
          if (File(cand).existsSync()) return cand;
        }
        final parent = cur.parent;
        if (parent.path == cur.path) break;
        cur = parent;
      }
    }

    // 4. Common user install locations (macOS/Linux)
    final home = Platform.environment['HOME'];
    if (home != null && home.isNotEmpty) {
      final cargoBin = '$home$sep.cargo${sep}bin$sep$fileName';
      if (File(cargoBin).existsSync()) return cargoBin;
    }
    for (final dir in ['/opt/homebrew/bin', '/usr/local/bin']) {
      final cand = '$dir$sep$fileName';
      if (File(cand).existsSync()) return cand;
    }

    return fileName;
  }

  static String _dataDir(String sub) {
    final sep = Platform.pathSeparator;
    if (Platform.isAndroid && AndroidRemoteController.cachedDataDir.isNotEmpty) {
      final dir = Directory('${AndroidRemoteController.cachedDataDir}$sep$sub');
      if (!dir.existsSync()) {
        try {
          dir.createSync(recursive: true);
        } catch (_) {}
      }
      return dir.path;
    }
    final base = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.systemTemp.path;
    final dir = Directory('$base$sep.qlink$sep$sub');
    if (!dir.existsSync()) {
      try {
        dir.createSync(recursive: true);
      } catch (_) {
        return '${Directory.systemTemp.path}${sep}qlink-$sub';
      }
    }
    return dir.path;
  }

  List<String> _globalArgs(
    String pin,
    bool plaintext,
    SelfHostedSettings settings, {
    String? certFingerprint,
    String? lanHint,
  }) {
    final args = <String>[
      '--data-dir',
      _dataDir('cli-data'),
    ];
    if (pin.trim().isNotEmpty) {
      args.addAll(['--pin', pin.trim()]);
    }
    final cleanFp = certFingerprint?.trim() ?? '';
    if (cleanFp.length == kCertFingerprintHexLen) {
      args.addAll(['--cert-fp', cleanFp]);
    }
    final cleanLan = lanHint?.trim() ?? '';
    if (cleanLan.isNotEmpty) {
      args.addAll(['--lan-hint', cleanLan]);
    }
    if (plaintext) args.add('--plaintext');
    if (settings.hasPublicServer) {
      args.addAll(['--rendezvous', settings.rendezvous.trim()]);
      if (settings.serverKey.trim().isNotEmpty) {
        args.addAll(['--server-key', settings.serverKey.trim()]);
      }
      if (!settings.allowRelay) {
        args.add('--no-relay');
      }
    }
    return args;
  }

  /// Query structured local host identity, 256-bit cert, current secret & PIN
  /// WITHOUT binding any UDP port (safe even when stopped or port is busy!).
  Future<LocalAgentInfo?> queryLocalAgentInfo({
    required HostConfig host,
    bool resetCert = false,
    bool refreshPin = false,
    bool applyPolicy = false,
  }) async {
    try {
      final bin = resolveBinary('qlink-agent');
      final hasCustom = host.pinRotation == PinRotationPolicy.permanent &&
          validateAccessSecret(host.customSecret) == null;
      final args = <String>[
        '--data-dir',
        _dataDir('agent-data'),
        '--bind',
        '0.0.0.0:${host.port}',
        '--info-json',
        if (applyPolicy) ...[
          '--pin-rotation',
          pinRotationSlug(host.pinRotation),
          if (hasCustom) ...['--pin-secret', host.customSecret],
        ],
        if (resetCert) '--reset-cert',
        if (refreshPin) '--refresh-pin',
      ];
      final res = await Process.run(
        bin,
        args,
        stdoutEncoding: _utf8LenientCodec,
        stderrEncoding: _utf8LenientCodec,
      );
      if (res.exitCode != 0) return null;
      final out = res.stdout.toString().trim();
      for (final line in const LineSplitter().convert(out).reversed) {
        final parsed = LocalAgentInfo.tryParseInfoJson(line.trim());
        if (parsed != null) return parsed;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Issue a time-limited structured access grant without binding any UDP port (when host is stopped).
  Future<IssuedQuickCode?> issueQuickCodeOffline({
    required HostConfig host,
    required QuickCodeDuration duration,
  }) async {
    try {
      final bin = resolveBinary('qlink-agent');
      final res = await Process.run(
        bin,
        [
          '--data-dir',
          _dataDir('agent-data'),
          '--bind',
          '0.0.0.0:${host.port}',
          '--issue-code',
          quickCodeDurationSlug(duration),
        ],
        stdoutEncoding: _utf8LenientCodec,
        stderrEncoding: _utf8LenientCodec,
      );
      if (res.exitCode != 0) return null;
      final out = res.stdout.toString().trim();
      for (final line in const LineSplitter().convert(out).reversed) {
        final parsed = IssuedQuickCode.tryParse(line.trim());
        if (parsed != null) return parsed;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Revoke all previously issued quick-connect links without binding any UDP port (when host is stopped).
  Future<bool> revokeQuickCodesOffline({required HostConfig host}) async {
    try {
      final bin = resolveBinary('qlink-agent');
      final res = await Process.run(
        bin,
        [
          '--data-dir',
          _dataDir('agent-data'),
          '--bind',
          '0.0.0.0:${host.port}',
          '--revoke-codes',
        ],
        stdoutEncoding: _utf8LenientCodec,
        stderrEncoding: _utf8LenientCodec,
      );
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Future<void> stopExistingAgentProcess(String dataDir) async {
    Future<void> killVerifiedPid(int pid) async {
      if (pid <= 0 || pid == ioPidFallback()) return;
      if (Platform.isWindows) {
        try {
          final check = await Process.run('tasklist', [
            '/FI',
            'PID eq $pid',
            '/FO',
            'CSV',
            '/NH',
          ]);
          if (check.stdout.toString().toLowerCase().contains('qlink-agent')) {
            await Process.run('taskkill', ['/PID', '$pid', '/T', '/F']);
            await Future<void>.delayed(const Duration(milliseconds: 200));
          }
        } catch (_) {}
        return;
      }
      try {
        final check = await Process.run('ps', ['-p', '$pid', '-o', 'args=']);
        if (check.exitCode != 0 ||
            !check.stdout.toString().contains('qlink-agent')) {
          return;
        }
        await Process.run('kill', ['-TERM', '$pid']);
        for (var i = 0; i < 20; i++) {
          final alive = await Process.run('kill', ['-0', '$pid']);
          if (alive.exitCode != 0) {
            await Future<void>.delayed(const Duration(milliseconds: 80));
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        await Process.run('kill', ['-KILL', '$pid']);
        await Future<void>.delayed(const Duration(milliseconds: 150));
      } catch (_) {}
    }

    try {
      final pidFile = File('$dataDir${Platform.pathSeparator}agent.pid');
      if (await pidFile.exists()) {
        final parsed = int.tryParse((await pidFile.readAsString()).trim());
        if (parsed != null) {
          await killVerifiedPid(parsed);
        }
      }
    } catch (_) {}

    if (!Platform.isWindows && !Platform.isAndroid) {
      try {
        final res = await Process.run('pgrep', ['-f', dataDir]);
        if (res.exitCode == 0) {
          for (final line in LineSplitter.split(res.stdout.toString())) {
            final p = int.tryParse(line.trim());
            if (p != null) {
              await killVerifiedPid(p);
            }
          }
        }
      } catch (_) {}
    }
  }

  static int ioPidFallback() {
    try {
      return pid;
    } catch (_) {
      return -1;
    }
  }

  Future<ManagedProcess> startLocalAgent({
    required HostConfig host,
    required SelfHostedSettings settings,
    String theme = 'system',
    bool resetCert = false,
    required void Function(LocalAgentInfo info) onInfo,
    void Function(IssuedQuickCode code)? onQuickCodeIssued,
    void Function(String? code, String? message, String? hint)? onCaptureAlert,
    required void Function(String line) onLog,
    required void Function(int exitCode) onExit,
  }) async {
    final bin = resolveBinary('qlink-agent');
    final agentDataDir = _dataDir('agent-data');
    await stopExistingAgentProcess(agentDataDir);
    final hasCustom = host.pinRotation == PinRotationPolicy.permanent &&
        validateAccessSecret(host.customSecret) == null;
    final args = <String>[
      '--data-dir',
      agentDataDir,
      '--bind',
      '0.0.0.0:${host.port}',
      '--pin-rotation',
      pinRotationSlug(host.pinRotation),
      '--theme',
      theme,
      if (hasCustom) ...['--pin-secret', host.customSecret],
      if (resetCert) '--reset-cert',
      if (!host.allowInput) '--no-input',
      if (!host.allowClipboard) '--no-clipboard',
      if (!host.allowFile) '--no-file',
      if (!host.allowTerminal) '--no-terminal',
      if (!host.allowPlaintext) '--no-plaintext',
      if (settings.hasPublicServer) ...[
        '--rendezvous',
        settings.rendezvous.trim(),
        if (settings.serverKey.trim().isNotEmpty) ...[
          '--server-key',
          settings.serverKey.trim(),
        ],
      ],
    ];

    final proc = await Process.start(bin, args);
    final info = LocalAgentInfo(port: host.port);

    final readyCompleter = Completer<void>();
    final errLines = <String>[];
    var startupSettled = false;

    void markReady() {
      if (!readyCompleter.isCompleted) {
        startupSettled = true;
        readyCompleter.complete();
      }
    }

    proc.stdout
        .transform(_utf8LenientDecoder)
        .transform(const LineSplitter())
        .listen((line) {
          final t = line.trim();
          if (t.startsWith('[快速连接码]')) {
            final issued = IssuedQuickCode.tryParse(
              t.replaceFirst('[快速连接码]', '').trim(),
            );
            if (issued != null) {
              info.activeGrants = issued.activeGrants;
              onInfo(info);
              onQuickCodeIssued?.call(issued);
            }
            return;
          }
          if (t.startsWith('[采集告警]')) {
            try {
              final m = jsonDecode(t.replaceFirst('[采集告警]', '').trim())
                  as Map<String, dynamic>;
              onCaptureAlert?.call(
                m['code']?.toString(),
                m['message']?.toString(),
                m['hint']?.toString(),
              );
            } catch (_) {}
            onLog(line);
            return;
          }
          if (t.startsWith('[采集恢复]')) {
            onCaptureAlert?.call(null, null, null);
            onLog(line);
            return;
          }
          if (t.startsWith('[连接码统计]')) {
            try {
              final m = jsonDecode(t.replaceFirst('[连接码统计]', '').trim())
                  as Map<String, dynamic>;
              info.activeGrants = (m['active_grants'] as num?)?.toInt() ?? 0;
              onInfo(info);
            } catch (_) {}
            return;
          }
          if (t.startsWith('[连接PIN]')) {
            final rawJson = t.replaceFirst('[连接PIN]', '').trim();
            final parsed = LocalPinInfo.tryParse(rawJson);
            if (parsed != null) {
              info.pinInfo = parsed;
              info.certFingerprint = parsed.certFingerprint;
              if (parsed.deviceId.isNotEmpty) info.deviceId = parsed.deviceId;
              try {
                final m = jsonDecode(rawJson) as Map<String, dynamic>;
                if (m.containsKey('public_addr')) {
                  info.publicAddr = (m['public_addr'] ?? '').toString().trim();
                }
                if (m.containsKey('lan_addrs')) {
                  info.lanAddrs = (m['lan_addrs'] ?? '').toString().trim();
                }
                if (m.containsKey('direct_hint')) {
                  info.directHint = (m['direct_hint'] ?? '').toString().trim();
                }
                if (m.containsKey('active_grants')) {
                  info.activeGrants =
                      (m['active_grants'] as num?)?.toInt() ?? info.activeGrants;
                }
              } catch (_) {}
              onInfo(info);
              markReady();
            }
            return;
          }
          onLog(line);
          if (t.startsWith('设备 ID')) {
            info.deviceId = t.split(':').skip(1).join(':').trim();
            onInfo(info);
          } else if (t.startsWith('设备名称')) {
            final rawName = t.split(':').skip(1).join(':').trim();
            final parenIdx = rawName.lastIndexOf(' (');
            info.hostname =
                parenIdx > 0 ? rawName.substring(0, parenIdx).trim() : rawName;
            onInfo(info);
          } else if (t.startsWith('公网地址')) {
            final v = t.split(':').skip(1).join(':').trim();
            info.publicAddr = (v == '无' || v == '没有') ? '' : v;
            onInfo(info);
          } else if (t.startsWith('局域网地址')) {
            info.lanAddrs = t.split(':').skip(1).join(':').trim();
            final first = info.lanAddrs
                .split(',')
                .map((e) => e.trim())
                .firstWhere(
                  (e) => e.isNotEmpty && !e.startsWith('0.0.0.0:'),
                  orElse: () => '',
                );
            if (first.isNotEmpty) info.primaryLan = first;
            onInfo(info);
          } else if (t.startsWith('演示播放页')) {
            info.viewerUrl = t.split(':').skip(1).join(':').trim();
            onInfo(info);
          } else if (t.startsWith('证书指纹')) {
            info.certFingerprint = t.split(':').skip(1).join(':').trim();
            onInfo(info);
          }
        });
    proc.stderr
        .transform(_utf8LenientDecoder)
        .transform(const LineSplitter())
        .listen((line) {
          if (line.trim().isNotEmpty && errLines.length < 24) {
            errLines.add(line.trim());
          }
          onLog(line);
        });

    proc.exitCode.then((code) {
      if (!readyCompleter.isCompleted) {
        final joined = errLines.join('\n');
        final lower = joined.toLowerCase();
        final portBusy = lower.contains('address already in use') ||
            lower.contains('os error 48') ||
            lower.contains('os error 98') ||
            lower.contains('os error 10048') ||
            lower.contains('addrinuse');
        final err = HostStartException(
          portInUse: portBusy,
          port: host.port,
          message: portBusy
              ? 'UDP 端口 ${host.port} 已被占用（可能已有另一个被控进程正在运行）'
              : (joined.isNotEmpty
                  ? '被控服务启动失败：$joined'
                  : '被控服务异常退出（exit=$code）'),
          details: joined,
        );
        readyCompleter.completeError(err);
      } else if (startupSettled) {
        onExit(code);
      }
    });

    try {
      await readyCompleter.future.timeout(
        const Duration(milliseconds: 2500),
        onTimeout: () {
          // Still alive after 2.5s (e.g. slow Rendezvous registration); treat as running!
          startupSettled = true;
        },
      );
    } catch (_) {
      rethrow;
    }
    return ManagedProcess(proc);
  }

  Future<List<DiscoveredPeer>> discoverLan() async {
    if (Platform.isAndroid) {
      return AndroidRemoteController.discoverLan();
    }
    try {
      final bin = resolveBinary('qlink-cli');
      final res = await Process.run(
        bin,
        ['discover', '--timeout-ms', '1000'],
        stdoutEncoding: _utf8LenientCodec,
        stderrEncoding: _utf8LenientCodec,
      );
      if (res.exitCode != 0) return [];
      final lines = const LineSplitter().convert(res.stdout.toString());
      final peers = <DiscoveredPeer>[];
      for (final line in lines) {
        final t = line.trim();
        if (t.isEmpty ||
            t.startsWith('DEVICE ID') ||
            t.startsWith('未在局域网发现')) {
          continue;
        }
        final cols = t.split(RegExp(r'\s+'));
        if (cols.length >= 5 && (cols[4] == 'yes' || cols[4] == 'no')) {
          peers.add(
            DiscoveredPeer(
              deviceId: cols[0],
              address: cols[1],
              name: cols[2],
              osType: cols[3] == '-' ? '' : cols[3],
              supportsPlaintext: cols[4] == 'yes',
              certFingerprint: '',
            ),
          );
        } else if (cols.length >= 4) {
          peers.add(
            DiscoveredPeer(
              deviceId: cols[0],
              address: cols[1],
              name: cols[2],
              supportsPlaintext: cols[3] == 'yes',
              certFingerprint: '',
            ),
          );
        }
      }
      return peers;
    } catch (_) {
      return [];
    }
  }

  Future<ProbeResult> probeDevice({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    int count = 3,
    bool mediaTest = false,
  }) async {
    if (Platform.isAndroid) {
      return AndroidRemoteController.probeDevice(
        target: target,
        pin: pin,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
        plaintext: plaintext,
        settings: settings,
        count: count,
        mediaTest: mediaTest,
      );
    }
    try {
      final bin = resolveBinary('qlink-cli');
      final args = [
        ..._globalArgs(
          pin,
          plaintext,
          settings,
          certFingerprint: certFingerprint,
          lanHint: lanHint,
        ),
        'ping',
        target.trim(),
        '--count',
        count.toString(),
        if (mediaTest) '--media-test',
        '--json',
      ];
      final res = await Process.run(
        bin,
        args,
        stdoutEncoding: _utf8LenientCodec,
        stderrEncoding: _utf8LenientCodec,
      );
      final out = res.stdout.toString().trim();
      for (final line in const LineSplitter().convert(out).reversed) {
        final parsed = ProbeResult.tryParse(line.trim());
        if (parsed != null) return parsed;
      }
      return ProbeResult(
        online: false,
        status: ProbeStatus.offline,
        target: target.trim(),
        error: res.stderr.toString().trim().isNotEmpty
            ? res.stderr.toString().trim()
            : 'Unreachable (exit=${res.exitCode})',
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

  Future<BridgeResult> pingAndMediaTest({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    bool mediaTest = true,
  }) {
    return _runCli([
      ..._globalArgs(
        pin,
        plaintext,
        settings,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
      ),
      'ping',
      target.trim(),
      '--count',
      '3',
      if (mediaTest) '--media-test',
    ]);
  }

  Future<BridgeResult> execCommand({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    required String command,
  }) {
    return _runCli([
      ..._globalArgs(
        pin,
        plaintext,
        settings,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
      ),
      'exec',
      target.trim(),
      command,
    ]);
  }

  Future<BridgeResult> clipGet({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
  }) {
    return _runCli([
      ..._globalArgs(
        pin,
        plaintext,
        settings,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
      ),
      'clip',
      'get',
      target.trim(),
    ]);
  }

  Future<BridgeResult> clipSet({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    required String text,
  }) {
    return _runCli([
      ..._globalArgs(
        pin,
        plaintext,
        settings,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
      ),
      'clip',
      'set',
      target.trim(),
      text,
    ]);
  }

  Future<ManagedProcess> startClipboardSync({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    required void Function(String line) onLog,
    required void Function(int exitCode) onExit,
  }) async {
    final bin = resolveBinary('qlink-cli');
    final args = [
      ..._globalArgs(
        pin,
        plaintext,
        settings,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
      ),
      'clip',
      'sync',
      target.trim(),
    ];
    final proc = await Process.start(bin, args);
    proc.stdout
        .transform(_utf8LenientDecoder)
        .transform(const LineSplitter())
        .listen(onLog);
    proc.stderr
        .transform(_utf8LenientDecoder)
        .transform(const LineSplitter())
        .listen(onLog);
    proc.exitCode.then(onExit);
    return ManagedProcess(proc);
  }

  Future<(BridgeResult, List<RemoteDirItem>)> listDir({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    String path = '.',
  }) async {
    final res = await _runCli([
      ..._globalArgs(
        pin,
        plaintext,
        settings,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
      ),
      'ls',
      target.trim(),
      path,
    ]);
    final items = <RemoteDirItem>[];
    if (res.ok) {
      for (final line in const LineSplitter().convert(res.stdout)) {
        final m = RegExp(r'^(DIR|FILE)\s+(\d+)\s+(.+)$').firstMatch(line.trim());
        if (m != null) {
          items.add(
            RemoteDirItem(
              isDir: m.group(1) == 'DIR',
              size: int.tryParse(m.group(2) ?? '0') ?? 0,
              name: m.group(3) ?? '',
            ),
          );
        }
      }
    }
    return (res, items);
  }

  Future<BridgeResult> pushFile({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    required String localPath,
    required String remotePath,
  }) {
    return _runCli([
      ..._globalArgs(
        pin,
        plaintext,
        settings,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
      ),
      'push',
      target.trim(),
      localPath.trim(),
      remotePath.trim(),
    ]);
  }

  Future<BridgeResult> pullFile({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    required String remotePath,
    required String localPath,
  }) {
    return _runCli([
      ..._globalArgs(
        pin,
        plaintext,
        settings,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
      ),
      'pull',
      target.trim(),
      remotePath.trim(),
      localPath.trim(),
    ]);
  }

  /// Launch a live interactive PTY shell (`qlink-cli shell --gui`) with byte-accurate
  /// UTF-8 stream decoding and dynamic `Resize(cols, rows)` support.
  Future<InteractiveShellSession> startInteractiveShell({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    int cols = 120,
    int rows = 36,
    required void Function(String text) onOutput,
    void Function(String badge)? onConnectedBadge,
    void Function(PeerMetadata meta)? onPeerConnected,
    void Function(String line)? onStatusLog,
    required void Function(int exitCode) onExit,
  }) async {
    final bin = resolveBinary('qlink-cli');
    final args = [
      ..._globalArgs(
        pin,
        plaintext,
        settings,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
      ),
      'shell',
      target.trim(),
      '--gui',
      '--cols',
      cols.clamp(2, 1000).toString(),
      '--rows',
      rows.clamp(2, 500).toString(),
    ];
    final proc = await Process.start(bin, args);

    // Stateful chunked UTF-8 decoder so multi-byte CJK sequences split across PTY frames never garble!
    final byteStream = StreamController<List<int>>();
    byteStream.stream.transform(_utf8LenientDecoder).listen(onOutput);

    var exitReported = false;
    void reportExit(int code) {
      if (exitReported) return;
      exitReported = true;
      byteStream.close();
      onExit(code);
    }

    proc.stdout
        .transform(_utf8LenientDecoder)
        .transform(const LineSplitter())
        .listen((line) {
          final t = line.trim();
          if (t.isEmpty) return;
          try {
            final m = jsonDecode(t) as Map<String, dynamic>;
            final kind = (m['t'] ?? '').toString();
            if (kind == 'd') {
              final b64 = (m['b'] ?? '').toString();
              if (b64.isNotEmpty && !byteStream.isClosed) {
                byteStream.add(base64Decode(b64));
              }
            } else if (kind == 'e') {
              final code = (m['c'] as num?)?.toInt() ?? 0;
              reportExit(code);
            }
          } catch (_) {
            if (!byteStream.isClosed) {
              byteStream.add(utf8.encode('$line\r\n'));
            }
          }
        });

    proc.stderr
        .transform(_utf8LenientDecoder)
        .transform(const LineSplitter())
        .listen((line) {
          final t = line.trim();
          if (t.startsWith('[设备元数据]')) {
            final meta = PeerMetadata.tryParse(
              t.replaceFirst('[设备元数据]', '').trim(),
            );
            if (meta != null) onPeerConnected?.call(meta);
            return;
          }
          if (t.startsWith('[已连接]')) {
            onConnectedBadge?.call(t.replaceFirst('[已连接]', '').trim());
            return;
          }
          if (t.isNotEmpty) {
            onStatusLog?.call(t);
          }
        });

    proc.exitCode.then(reportExit);
    return InteractiveShellSession(proc);
  }

  Future<ManagedProcess> startPresentation({
    required List<String> targets,
    List<String> targetPins = const [],
    List<String> targetLanHints = const [],
    String fallbackPin = '',
    String? fallbackCertFp,
    required PresentMode mode,
    required List<String> sources,
    required bool plaintext,
    required SelfHostedSettings settings,
    required int fps,
    required int quality,
    required int width,
    required bool useMulticast,
    required bool openPreview,
    required String presenterName,
    String theme = 'system',
    required void Function(String line) onLog,
    required void Function(String previewUrl) onPreviewUrl,
    void Function(LiveTelemetry telemetry)? onTelemetry,
    void Function(PeerMetadata meta)? onPeerConnected,
    required void Function(int exitCode) onExit,
  }) async {
    final bin = resolveBinary('qlink-cli');
    final args = [
      ..._globalArgs(
        targetPins.isEmpty ? fallbackPin : '',
        plaintext,
        settings,
        certFingerprint: targetPins.isEmpty ? fallbackCertFp : null,
      ),
      'present',
      '--targets',
      targets.join(','),
      for (final tp in targetPins) ...['--target-pin', tp],
      for (final lh in targetLanHints)
        ...['--target-lan-hint', lh.trim().isEmpty ? 'none' : lh.trim()],
      '--mode',
      mode == PresentMode.fullscreen ? 'fullscreen' : 'windowed',
      '--sources',
      sources.join(','),
      '--name',
      presenterName.trim().isEmpty ? '教师端' : presenterName.trim(),
      '--fps',
      fps.toString(),
      '--quality',
      quality.toString(),
      '--width=$width',
      '--theme',
      theme,
      if (useMulticast) '--multicast',
      if (openPreview) '--open-preview',
    ];
    final proc = await Process.start(bin, args);
    proc.stdout
        .transform(_utf8LenientDecoder)
        .transform(const LineSplitter())
        .listen((line) {
          if (line.startsWith('[遥测]')) {
            final tel = LiveTelemetry.tryParse(
              line.replaceFirst('[遥测]', '').trim(),
            );
            if (tel != null) onTelemetry?.call(tel);
            return;
          }
          onLog(line);
          if (line.startsWith('[预览]')) {
            onPreviewUrl(line.replaceFirst('[预览]', '').trim());
          }
        });
    proc.stderr
        .transform(_utf8LenientDecoder)
        .transform(const LineSplitter())
        .listen((line) {
          if (line.startsWith('[设备元数据]')) {
            final meta = PeerMetadata.tryParse(
              line.replaceFirst('[设备元数据]', '').trim(),
            );
            if (meta != null) onPeerConnected?.call(meta);
            return;
          }
          onLog(line);
        });
    proc.exitCode.then(onExit);
    return ManagedProcess(proc);
  }

  Future<ManagedProcess> startRemoteControl({
    required String target,
    required String pin,
    String? certFingerprint,
    String? lanHint,
    required bool plaintext,
    required SelfHostedSettings settings,
    required int fps,
    required int quality,
    required int width,
    String theme = 'system',
    required void Function(String line) onLog,
    required void Function(String controlUrl) onControlUrl,
    void Function(LiveTelemetry telemetry)? onTelemetry,
    void Function(PeerMetadata meta)? onPeerConnected,
    void Function(String? code, String? message, String? hint)? onControlAlert,
    void Function()? onFirstFrame,
    required void Function(int exitCode) onExit,
  }) async {
    final bin = resolveBinary('qlink-cli');
    final args = [
      ..._globalArgs(
        pin,
        plaintext,
        settings,
        certFingerprint: certFingerprint,
        lanHint: lanHint,
      ),
      'control',
      target.trim(),
      '--fps',
      fps.toString(),
      '--quality',
      quality.toString(),
      '--width=$width',
      '--theme',
      theme,
    ];
    final proc = await Process.start(bin, args);
    proc.stdout
        .transform(_utf8LenientDecoder)
        .transform(const LineSplitter())
        .listen((line) {
          if (line.startsWith('[遥测]')) {
            final tel = LiveTelemetry.tryParse(
              line.replaceFirst('[遥测]', '').trim(),
            );
            if (tel != null) onTelemetry?.call(tel);
            return;
          }
          if (line.startsWith('[远控告警]')) {
            try {
              final m = jsonDecode(line.replaceFirst('[远控告警]', '').trim())
                  as Map<String, dynamic>;
              onControlAlert?.call(
                m['code']?.toString(),
                m['message']?.toString(),
                m['hint']?.toString(),
              );
            } catch (_) {}
          } else if (line.startsWith('[远控恢复]')) {
            onControlAlert?.call(null, null, null);
          } else if (line.trim().startsWith('[首帧就绪]')) {
            onFirstFrame?.call();
          }
          onLog(line);
          if (line.startsWith('[控制窗口]')) {
            onControlUrl(line.replaceFirst('[控制窗口]', '').trim());
          }
        });
    proc.stderr
        .transform(_utf8LenientDecoder)
        .transform(const LineSplitter())
        .listen((line) {
          if (line.startsWith('[设备元数据]')) {
            final meta = PeerMetadata.tryParse(
              line.replaceFirst('[设备元数据]', '').trim(),
            );
            if (meta != null) onPeerConnected?.call(meta);
            return;
          }
          final t = line.trim();
          if (t.startsWith('[远控错误]') || t.startsWith('[错误]')) {
            final msg = t
                .replaceFirst('[远控错误]', '')
                .replaceFirst('[错误]', '')
                .trim();
            if (msg.isNotEmpty) {
              onControlAlert?.call('remote_error', msg, null);
            }
          }
          onLog(line);
        });
    proc.exitCode.then(onExit);
    return ManagedProcess(proc);
  }

  Future<BridgeResult> _runCli(List<String> args) async {
    try {
      final bin = resolveBinary('qlink-cli');
      final res = await Process.run(
        bin,
        args,
        stdoutEncoding: _utf8LenientCodec,
        stderrEncoding: _utf8LenientCodec,
      );
      final stdout = res.stdout.toString();
      final stderr = res.stderr.toString();
      final phases = <String>[];
      String? badge;
      PeerMetadata? peerMeta;
      for (final line in const LineSplitter().convert(stderr)) {
        final t = line.trim();
        if (t.startsWith('[设备元数据]')) {
          peerMeta = PeerMetadata.tryParse(
            t.replaceFirst('[设备元数据]', '').trim(),
          );
        } else if (t.startsWith('[连接]')) {
          phases.add(t);
        } else if (t.startsWith('[已连接]')) {
          phases.add(t);
          badge = t.replaceFirst('[已连接]', '').trim();
        }
      }
      return BridgeResult(
        ok: res.exitCode == 0,
        stdout: stdout,
        stderr: stderr,
        phases: phases,
        connectedBadge: badge,
        peerMeta: peerMeta,
      );
    } catch (e) {
      return BridgeResult(
        ok: false,
        stdout: '',
        stderr: 'Failed to run qlink-cli: $e',
        phases: const [],
      );
    }
  }
}
