import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../bridge.dart';
import '../device_store.dart';
import '../l10n/l10n.dart';
import '../theme.dart';

/// Custom vector desktop computer icon with OS emblem inside the screen:
/// - macOS: classic monitor + Apple silhouette
/// - Windows: monitor + 4-pane Windows logo
/// - Linux: monitor + `>_` terminal emblem
/// - Unknown: clean blank monitor outline
class QOsComputerIcon extends StatelessWidget {
  final String osType;
  final String osArch;
  final bool active;
  final double size;

  const QOsComputerIcon({
    super.key,
    required this.osType,
    this.osArch = '',
    this.active = false,
    this.size = 38,
  });

  String get _normOs {
    final o = osType.trim().toLowerCase();
    if (o == 'macos' || o == 'darwin' || o == 'osx') return 'macos';
    if (o == 'windows' || o == 'win32' || o == 'win') return 'windows';
    if (o == 'linux') return 'linux';
    return '';
  }

  String _tooltipText(AppLocalizations s) {
    final label = switch (_normOs) {
      'macos' => s.osMacos,
      'windows' => s.osWindows,
      'linux' => s.osLinux,
      _ => s.osUnknown,
    };
    final arch = osArch.trim();
    return arch.isNotEmpty ? '$label · $arch' : label;
  }

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final norm = _normOs;
    final frameColor = active ? p.brand : p.inkSecondary;
    final emblemColor = switch (norm) {
      'macos' => active ? p.brand : p.inkPrimary,
      'windows' => active
          ? p.brand
          : (isDark ? const Color(0xFF38BDF8) : const Color(0xFF0078D4)),
      'linux' => active
          ? p.brand
          : (isDark ? const Color(0xFF4ADE80) : const Color(0xFF15803D)),
      _ => p.inkMuted,
    };
    final screenFill = switch (norm) {
      'windows' => emblemColor.withValues(alpha: isDark ? 0.14 : 0.08),
      'linux' => emblemColor.withValues(alpha: isDark ? 0.14 : 0.08),
      'macos' => p.inkPrimary.withValues(alpha: isDark ? 0.09 : 0.05),
      _ => Colors.transparent,
    };

    return Tooltip(
      message: _tooltipText(s),
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: active ? p.brandSoft : p.recessed,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: active ? p.brand.withValues(alpha: 0.45) : p.border,
          ),
        ),
        child: CustomPaint(
          painter: _OsComputerPainter(
            os: norm,
            frameColor: frameColor,
            emblemColor: emblemColor,
            screenFill: screenFill,
          ),
        ),
      ),
    );
  }
}

class _OsComputerPainter extends CustomPainter {
  final String os;
  final Color frameColor;
  final Color emblemColor;
  final Color screenFill;

  const _OsComputerPainter({
    required this.os,
    required this.frameColor,
    required this.emblemColor,
    required this.screenFill,
  });

  @override
  void paint(Canvas canvas, Size size) {
    // Draw on a normalized 28x28 grid scaled cleanly into `size`.
    final scale = (size.width < size.height ? size.width : size.height) / 28.0;
    final dx = (size.width - 28.0 * scale) / 2.0;
    final dy = (size.height - 28.0 * scale) / 2.0;
    canvas.save();
    canvas.translate(dx, dy);
    canvas.scale(scale, scale);

    // 1. Monitor bezel + subtle screen fill
    final bezelRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(3.0, 3.4, 22.0, 15.8),
      const Radius.circular(2.8),
    );
    if (screenFill.a > 0) {
      canvas.drawRRect(
        bezelRect.deflate(1.0),
        Paint()
          ..color = screenFill
          ..style = PaintingStyle.fill,
      );
    }
    final framePaint = Paint()
      ..color = frameColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.65
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawRRect(bezelRect, framePaint);

    // Stand neck + sleek base
    canvas.drawLine(const Offset(14.0, 19.3), const Offset(14.0, 23.0), framePaint);
    canvas.drawLine(const Offset(9.6, 23.5), const Offset(18.4, 23.5), framePaint);

    // 2. OS Emblem inside monitor screen (center ~ 14.0, 11.3)
    switch (os) {
      case 'macos':
        _drawAppleEmblem(canvas, emblemColor);
      case 'windows':
        _drawWindowsEmblem(canvas, emblemColor);
      case 'linux':
        _drawLinuxEmblem(canvas, emblemColor);
      default:
        // Clean subtle horizon accent inside monitor
        canvas.drawLine(
          const Offset(9.5, 11.3),
          const Offset(18.5, 11.3),
          Paint()
            ..color = emblemColor.withValues(alpha: 0.45)
            ..strokeWidth = 1.4
            ..strokeCap = StrokeCap.round,
        );
    }

    canvas.restore();
  }

  void _drawAppleEmblem(Canvas canvas, Color color) {
    final fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    // Symmetric apple body + mathematically crisp circular right bite
    final body = Path()
      ..moveTo(14.0, 8.85)
      ..cubicTo(15.25, 8.15, 17.25, 8.7, 17.25, 11.15)
      ..cubicTo(17.25, 13.55, 16.0, 15.6, 14.95, 15.6)
      ..cubicTo(14.4, 15.6, 14.28, 15.15, 14.0, 15.15)
      ..cubicTo(13.72, 15.15, 13.6, 15.6, 13.05, 15.6)
      ..cubicTo(12.0, 15.6, 10.75, 13.55, 10.75, 11.15)
      ..cubicTo(10.75, 8.7, 12.75, 8.15, 14.0, 8.85)
      ..close();

    final bite = Path()
      ..addOval(Rect.fromCircle(center: const Offset(17.55, 11.2), radius: 1.55));
    final apple = Path.combine(PathOperation.difference, body, bite);
    canvas.drawPath(apple, fill);

    // Classic tilted leaf
    final leaf = Path()
      ..moveTo(14.05, 8.25)
      ..cubicTo(14.05, 7.0, 14.95, 6.25, 15.85, 6.2)
      ..cubicTo(15.85, 7.35, 14.95, 8.2, 14.05, 8.25)
      ..close();
    canvas.drawPath(leaf, fill);
  }

  void _drawWindowsEmblem(Canvas canvas, Color color) {
    final fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    const r = Radius.circular(0.55);
    const s = 3.55;
    const gap = 1.05;
    const left = 14.0 - s - gap / 2;
    const top = 11.3 - s - gap / 2;
    canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(left, top, s, s), r), fill);
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(left + s + gap, top, s, s), r),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(left, top + s + gap, s, s), r),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(left + s + gap, top + s + gap, s, s), r),
      fill,
    );
  }

  void _drawLinuxEmblem(Canvas canvas, Color color) {
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.65
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final chevron = Path()
      ..moveTo(9.8, 9.0)
      ..lineTo(12.6, 11.3)
      ..lineTo(9.8, 13.6);
    canvas.drawPath(chevron, stroke);
    canvas.drawLine(const Offset(13.8, 13.6), const Offset(17.9, 13.6), stroke);
  }

  @override
  bool shouldRepaint(covariant _OsComputerPainter oldDelegate) =>
      oldDelegate.os != os ||
      oldDelegate.frameColor != frameColor ||
      oldDelegate.emblemColor != emblemColor ||
      oldDelegate.screenFill != screenFill;
}

/// 4-bar visual signal meter indicating live network quality.
class QSignalBars extends StatelessWidget {
  final int bars; // 0..4
  final Color activeColor;
  final Color inactiveColor;

  const QSignalBars({
    super.key,
    required this.bars,
    required this.activeColor,
    required this.inactiveColor,
  });

  @override
  Widget build(BuildContext context) {
    const heights = [5.0, 8.0, 11.0, 14.0];
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        for (var i = 0; i < 4; i++) ...[
          Container(
            width: 3.5,
            height: heights[i],
            decoration: BoxDecoration(
              color: i < bars ? activeColor : inactiveColor,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          if (i < 3) const SizedBox(width: 2.5),
        ],
      ],
    );
  }
}

/// Prompts the user with a security warning before connecting in unencrypted QUIC mode.
Future<bool> showUnencryptedConnectionWarningDialog({
  required BuildContext context,
  required String deviceName,
}) async {
  final s = context.l10n;
  final p = QlinkPalette.of(context);
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: p.warningSoft,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(Icons.warning_amber_rounded, size: 19, color: p.warning),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              s.dialogPlaintextWarningTitle,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: p.warningSoft,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.warning.withValues(alpha: 0.45)),
              ),
              child: Text(
                s.dialogPlaintextWarningBody(deviceName),
                style: TextStyle(
                  fontSize: 13,
                  height: 1.45,
                  color: p.inkPrimary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(height: 10),
            Text(
              s.dialogPlaintextWarningHint,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.45,
                color: p.inkSecondary,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: Text(s.btnCancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: p.warning,
            foregroundColor: Colors.white,
          ),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(s.btnContinueConnect),
        ),
      ],
    ),
  );
  return confirmed == true;
}

/// Streamlined, 3-state Remote Device Card:
/// - Online: OS computer icon + green dot + route/quality/RTT/speed + Remote Control & Speed Test
/// - Online · Auth Failed: OS icon + amber dot + clear auth error reason + 「更新 PIN / 密码」 & 「重测」
/// - Offline / Unknown: OS icon + red/muted dot + hides remote controls, keeps ONLY 「测试连接」
class RemoteDeviceCard extends StatelessWidget {
  final RemoteDevice device;
  final bool isControlling;
  final bool isControlLaunching;
  final VoidCallback onControl;
  final VoidCallback onSpeedTest;
  final VoidCallback onUpdatePin;
  final VoidCallback onFiles;
  final VoidCallback onTerminal;
  final VoidCallback onClipboard;
  final VoidCallback onPresent;
  final VoidCallback onTogglePin;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final ValueChanged<String> onCopyText;

  const RemoteDeviceCard({
    super.key,
    required this.device,
    required this.isControlling,
    this.isControlLaunching = false,
    required this.onControl,
    required this.onSpeedTest,
    required this.onUpdatePin,
    required this.onFiles,
    required this.onTerminal,
    required this.onClipboard,
    required this.onPresent,
    required this.onTogglePin,
    required this.onEdit,
    required this.onDelete,
    required this.onCopyText,
  });

  Future<void> _guardPlaintextThen(BuildContext context, VoidCallback action) async {
    if (!device.preferPlaintext) {
      action();
      return;
    }
    final confirmed = await showUnencryptedConnectionWarningDialog(
      context: context,
      deviceName: device.displayTitle,
    );
    if (confirmed && context.mounted) {
      action();
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    final isOnline = device.onlineState == DeviceOnlineState.online;
    final isAuthFailed =
        !isControlling &&
        !isControlLaunching &&
        device.onlineState == DeviceOnlineState.authFailed;
    final canOperateRemote = isOnline || isControlling || isControlLaunching;
    final isChecking = device.onlineState == DeviceOnlineState.checking;
    final isOffline = device.onlineState == DeviceOnlineState.offline;

    final onlineDotColor = switch (device.onlineState) {
      DeviceOnlineState.online => p.success,
      DeviceOnlineState.authFailed => p.warning,
      DeviceOnlineState.offline => p.danger,
      DeviceOnlineState.checking => p.brand,
      DeviceOnlineState.unknown => p.inkMuted,
    };

    final (routeLabel, routeIcon, routeColor) = switch (device.linkType) {
      LinkRouteType.lanDirect => (s.routeLan, Icons.lan_rounded, p.success),
      LinkRouteType.p2pPunch => (s.routePunch, Icons.hub_rounded, p.brand),
      LinkRouteType.relay => (s.routeRelay, Icons.cloud_sync_rounded, p.warning),
      LinkRouteType.unknown => (null, null, p.inkMuted),
    };

    final (qualLabel, qualColor) = switch (device.qualityGrade) {
      NetworkQualityGrade.excellent => (s.qualExcellent, p.success),
      NetworkQualityGrade.good => (s.qualGood, p.success),
      NetworkQualityGrade.fair => (s.qualFair, p.warning),
      NetworkQualityGrade.poor => (s.qualPoor, p.danger),
      NetworkQualityGrade.offline => (s.statusOffline, p.danger),
      NetworkQualityGrade.unknown => (
        isChecking ? s.statusChecking : s.qualUnknown,
        isChecking ? p.brand : p.inkMuted,
      ),
    };

    final metricParts = <String>[
      if (device.rttMs != null)
        '${device.rttMs! < 10 ? device.rttMs!.toStringAsFixed(1) : device.rttMs!.round()}ms',
      if (device.lossPct != null && device.lossPct! > 0)
        s.metricLossPct(device.lossPct!.toStringAsFixed(0)),
      if (device.throughputMbps != null && device.throughputMbps! > 0)
        '${device.throughputMbps!.toStringAsFixed(0)} Mbps',
    ];

    final authReasonLabel = switch (device.authError) {
      'cert_mismatch' => s.errCertMismatch,
      'missing_pin' => s.errMissingPin,
      _ => s.errBadSecret,
    };

    final isPlain = device.preferPlaintext || device.lastPlaintext;
    final hasNotes = device.notes.trim().isNotEmpty;
    final hasGroup = device.group.trim().isNotEmpty;

    final subtitleText = (device.deviceId.trim().isNotEmpty &&
            device.address.trim().isNotEmpty &&
            device.address.trim() != device.deviceId.trim())
        ? '${device.deviceId.trim()} · ${device.address.trim()}'
        : device.connectTarget;

    return AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: (isControlling || isControlLaunching)
              ? p.brand
              : isAuthFailed
                  ? p.warning.withValues(alpha: 0.55)
                  : (device.pinned
                      ? p.brand.withValues(alpha: 0.35)
                      : p.border),
          width: (isControlling || isControlLaunching) ? 1.6 : 1,
        ),
        boxShadow: [
          BoxShadow(
            color: p.shadow,
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 15, 14, 15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 1. Minimal Header: OS Computer Icon + Online Status Dot + DisplayTitle + single `⋮` menu
              Row(
                children: [
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      QOsComputerIcon(
                        osType: device.osType,
                        osArch: device.osArch,
                        active: isControlling || isControlLaunching,
                        size: 38,
                      ),
                      Positioned(
                        right: -2,
                        bottom: -2,
                        child: Container(
                          width: 11,
                          height: 11,
                          decoration: BoxDecoration(
                            color: onlineDotColor,
                            shape: BoxShape.circle,
                            border: Border.all(color: p.surface, width: 2),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                device.displayTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w700,
                                  color: p.inkPrimary,
                                ),
                              ),
                            ),
                            if (device.pinned) ...[
                              const SizedBox(width: 5),
                              Icon(Icons.star_rounded, size: 14, color: p.warning),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitleText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: QlinkFonts.mono(
                            fontSize: 11.2,
                            color: p.inkSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  PopupMenuButton<String>(
                    padding: EdgeInsets.zero,
                    iconSize: 19,
                    icon: Icon(Icons.more_vert_rounded, size: 19, color: p.inkMuted),
                    onSelected: (v) {
                      switch (v) {
                        case 'update_pin':
                          onUpdatePin();
                        case 'files':
                          _guardPlaintextThen(context, onFiles);
                        case 'terminal':
                          _guardPlaintextThen(context, onTerminal);
                        case 'clipboard':
                          _guardPlaintextThen(context, onClipboard);
                        case 'present':
                          onPresent();
                        case 'edit':
                          onEdit();
                        case 'pin':
                          onTogglePin();
                        case 'copy_addr':
                          onCopyText(device.connectTarget);
                        case 'copy_id':
                          if (device.deviceId.isNotEmpty) {
                            onCopyText(device.deviceId);
                          }
                        case 'copy_fp':
                          if (device.hasPinnedCert) {
                            onCopyText(device.certFingerprint);
                          }
                        case 'delete':
                          onDelete();
                      }
                    },
                    itemBuilder: (_) => [
                      if (isAuthFailed) ...[
                        PopupMenuItem(
                          value: 'update_pin',
                          child: _menuRow(
                            Icons.key_rounded,
                            s.btnUpdatePin,
                            p.warning,
                          ),
                        ),
                        const PopupMenuDivider(),
                      ],
                      if (canOperateRemote) ...[
                        PopupMenuItem(
                          value: 'files',
                          child: _menuRow(Icons.folder_open_rounded, s.btnFiles, p.inkPrimary),
                        ),
                        PopupMenuItem(
                          value: 'terminal',
                          child: _menuRow(Icons.terminal_rounded, s.btnTerminal, p.inkPrimary),
                        ),
                        PopupMenuItem(
                          value: 'clipboard',
                          child: _menuRow(Icons.content_paste_go_rounded, s.btnClipboard, p.inkPrimary),
                        ),
                        PopupMenuItem(
                          value: 'present',
                          child: _menuRow(Icons.cast_for_education_rounded, s.navPresent, p.inkPrimary),
                        ),
                        const PopupMenuDivider(),
                      ],
                      PopupMenuItem(
                        value: 'edit',
                        child: _menuRow(Icons.edit_outlined, s.dialogEditDevice, p.inkPrimary),
                      ),
                      PopupMenuItem(
                        value: 'pin',
                        child: _menuRow(
                          device.pinned ? Icons.star_outline_rounded : Icons.star_rounded,
                          device.pinned ? s.btnUnpin : s.btnPin,
                          p.inkPrimary,
                        ),
                      ),
                      PopupMenuItem(
                        value: 'copy_addr',
                        child: _menuRow(
                          Icons.copy_rounded,
                          s.menuCopyAddress,
                          p.inkPrimary,
                        ),
                      ),
                      if (device.deviceId.isNotEmpty)
                        PopupMenuItem(
                          value: 'copy_id',
                          child: _menuRow(
                            Icons.tag_rounded,
                            s.menuCopyDeviceId(device.deviceId),
                            p.inkPrimary,
                          ),
                        ),
                      if (device.hasPinnedCert)
                        PopupMenuItem(
                          value: 'copy_fp',
                          child: _menuRow(
                            Icons.verified_user_outlined,
                            s.menuCopyCertFp(device.certFingerprint.substring(0, 8)),
                            p.success,
                          ),
                        ),
                      const PopupMenuDivider(),
                      PopupMenuItem(
                        value: 'delete',
                        child: _menuRow(Icons.delete_outline_rounded, s.btnDelete, p.danger),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 11),

              // 2. 3-State Status Bar:
              //    - Online: route + signal + quality + RTT/speed
              //    - Online · Auth Failed: amber status + exact failure reason
              //    - Offline / Unknown: clean status pill
              if (isAuthFailed)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(
                    color: p.warningSoft,
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(color: p.warning.withValues(alpha: 0.45)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.gpp_maybe_rounded, size: 15, color: p.warning),
                      const SizedBox(width: 6),
                      Text(
                        s.statusAuthFailed,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: p.warning,
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Text('·', style: TextStyle(color: p.warning)),
                      ),
                      Expanded(
                        child: Text(
                          authReasonLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: p.inkPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              else
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(
                    color: p.recessed,
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(color: p.border),
                  ),
                  child: Row(
                    children: [
                      if (canOperateRemote && routeLabel != null && routeIcon != null) ...[
                        Icon(routeIcon, size: 13.5, color: routeColor),
                        const SizedBox(width: 4),
                        Text(
                          routeLabel,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: routeColor,
                          ),
                        ),
                        if (isPlain) ...[
                          const SizedBox(width: 3),
                          Tooltip(
                            message: s.modeQuicPlain,
                            child: Icon(Icons.bolt_rounded, size: 13, color: p.warning),
                          ),
                        ],
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 7),
                          child: Text('·', style: TextStyle(color: p.inkMuted)),
                        ),
                      ],
                      QSignalBars(
                        bars: canOperateRemote ? device.signalBars : 0,
                        activeColor: qualColor,
                        inactiveColor: p.border,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        qualLabel,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: qualColor,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          canOperateRemote
                              ? metricParts.join(' · ')
                              : (isChecking
                                  ? s.btnProbing
                                  : (isOffline ? s.offlineHint : s.uncheckedHint)),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: canOperateRemote && metricParts.isNotEmpty
                                ? QlinkFonts.monoFamily
                                : null,
                            fontFamilyFallback:
                                canOperateRemote && metricParts.isNotEmpty
                                    ? QlinkFonts.monoFallback
                                    : null,
                            fontSize: 11,
                            color: isOffline ? p.danger : p.inkSecondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

              // 3. Optional Notes / Group (hidden completely when empty — zero clutter!)
              if (hasNotes || hasGroup) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    if (hasGroup) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: p.brandSoft,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          '#${device.group.trim()}',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: p.brand,
                          ),
                        ),
                      ),
                      if (hasNotes) const SizedBox(width: 7),
                    ],
                    if (hasNotes)
                      Expanded(
                        child: Text(
                          device.notes.trim(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: p.inkSecondary),
                        ),
                      ),
                  ],
                ),
              ],

              const SizedBox(height: 14),

              // 4. Adaptive 3-State Footer:
              // - Online / Controlling: Remote Control + Speed Test
              // - Online · Auth Failed: 「更新 PIN / 密码」 + 「重测」 (NO Remote Control button!)
              // - Offline / Unknown: ONLY 「测试连接」
              if (canOperateRemote)
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: isControlLaunching
                              ? p.brand
                              : (isControlling ? p.danger : p.brand),
                          disabledBackgroundColor:
                              p.brand.withValues(alpha: 0.78),
                          disabledForegroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                          minimumSize: const Size(0, 40),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: isControlLaunching
                            ? null
                            : (isControlling
                                ? onControl
                                : () => _guardPlaintextThen(context, onControl)),
                        icon: isControlLaunching
                            ? const SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : Icon(
                                isControlling
                                    ? Icons.stop_rounded
                                    : Icons.desktop_windows_rounded,
                                size: 17,
                              ),
                        label: Text(
                          isControlLaunching
                              ? s.btnStartingControl
                              : (isControlling
                                  ? s.btnStopControl
                                  : s.btnStartControl),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        minimumSize: const Size(0, 40),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: isChecking ? null : onSpeedTest,
                      icon: isChecking
                          ? SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: p.brand,
                              ),
                            )
                          : Icon(Icons.speed_rounded, size: 17, color: p.brand),
                      label: Text(
                        s.btnSpeedTest,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                )
              else if (isAuthFailed)
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: p.warning,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                          minimumSize: const Size(0, 40),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: onUpdatePin,
                        icon: const Icon(Icons.key_rounded, size: 17),
                        label: Text(
                          s.btnUpdatePin,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        minimumSize: const Size(0, 40),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: isChecking ? null : onSpeedTest,
                      icon: Icon(Icons.refresh_rounded, size: 17, color: p.warning),
                      label: Text(
                        s.btnRetest,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                )
              else
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      minimumSize: const Size(0, 40),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: isChecking ? null : onSpeedTest,
                    icon: isChecking
                        ? SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: p.brand,
                            ),
                          )
                        : Icon(Icons.radar_rounded, size: 17, color: p.brand),
                    label: Text(
                      isChecking ? s.btnProbing : s.btnProbeTest,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _menuRow(IconData icon, String text, Color color) {
    return Row(
      children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 10),
        Text(text, style: TextStyle(fontSize: 13, color: color)),
      ],
    );
  }
}

class AddConnectDialogResult {
  final RemoteDevice device;
  final bool connectNow;
  final String connectPin;

  const AddConnectDialogResult({
    required this.device,
    required this.connectNow,
    this.connectPin = '',
  });
}

/// Unified modal for 「新增连接设备」 supporting `ql://` smart paste AND manual Target + 256-bit PIN.
Future<AddConnectDialogResult?> showAddOrConnectDeviceDialog({
  required BuildContext context,
  String initialTarget = '',
  String initialPin = '',
  String initialHostname = '',
  String initialOsType = '',
  bool initialPlaintext = false,
}) {
  final addrCtrl = TextEditingController(text: initialTarget);
  final lanHintCtrl = TextEditingController();
  final pinCtrl = TextEditingController(text: initialPin);
  final remarkCtrl = TextEditingController();
  final hostCtrl = TextEditingController(text: initialHostname);
  final notesCtrl = TextEditingController();
  final groupCtrl = TextEditingController();
  var rememberSecret = true;
  var preferPlain = initialPlaintext;
  var pinned = false;
  var showMore = false;
  String? qlSuccessMsg;
  String? qlErrMsg;

  bool tryApplyQlText(String raw, AppLocalizations s) {
    final extracted = extractQlUri(raw);
    if (extracted == null) return false;
    final res = parseQlUri(extracted, l10n: s);
    if (res.isValid && res.parsed != null) {
      final parsed = res.parsed!;
      addrCtrl.text = parsed.target;
      lanHintCtrl.text = parsed.lanHint ?? '';
      pinCtrl.text = parsed.fullPin;
      qlSuccessMsg = s.qlParsedBanner;
      qlErrMsg = null;
      return true;
    } else {
      qlSuccessMsg = null;
      qlErrMsg = res.error;
      return true;
    }
  }

  return showDialog<AddConnectDialogResult>(
    context: context,
    builder: (ctx) {
      final s = ctx.l10n;
      final p = QlinkPalette.of(ctx);
      return StatefulBuilder(
        builder: (ctx, setModalState) {
          final pinRaw = pinCtrl.text.trim();
          final pinRes = validateConnectionPin(pinRaw, l10n: s);
          final targetRaw = addrCtrl.text.trim();
          final canSaveOnly =
              targetRaw.isNotEmpty && (pinRaw.isEmpty || pinRes.isValid);
          final canConnectNow = targetRaw.isNotEmpty && pinRes.isValid;

          RemoteDevice buildDevice() {
            final t = addrCtrl.text.trim();
            final lan = lanHintCtrl.text.trim();
            final parsed = pinRes.parsed;
            final isDirect = t.contains(':') ||
                t.toLowerCase() == 'localhost' ||
                RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(t);
            final devId = isDirect ? '' : t;
            final addr = lan.isNotEmpty ? lan : (isDirect ? t : '');
            return RemoteDevice(
              id: devId.isNotEmpty
                  ? devId
                  : (addr.isNotEmpty
                      ? addr
                      : DateTime.now().millisecondsSinceEpoch.toString()),
              deviceId: devId,
              hostname: hostCtrl.text.trim(),
              osType: initialOsType,
              remark: remarkCtrl.text.trim(),
              notes: notesCtrl.text.trim(),
              group: groupCtrl.text.trim(),
              address: addr,
              certFingerprint: parsed?.certFingerprint ?? '',
              accessSecret:
                  rememberSecret ? (parsed?.accessSecret ?? '') : '',
              rememberSecret: rememberSecret,
              preferPlaintext: preferPlain,
              pinned: pinned,
            );
          }

          final preview = buildDevice();
          return AlertDialog(
            title: Row(
              children: [
                Icon(Icons.add_to_queue_rounded, size: 20, color: p.brand),
                const SizedBox(width: 8),
                Expanded(child: Text(s.btnAddDevice)),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: Icon(Icons.link_rounded, size: 15, color: p.brand),
                  label: Text(
                    s.btnPasteQlUri,
                    style: const TextStyle(fontSize: 12),
                  ),
                  onPressed: () async {
                    final d = await Clipboard.getData(Clipboard.kTextPlain);
                    final clip = d?.text?.trim() ?? '';
                    setModalState(() {
                      if (extractQlUri(clip) != null) {
                        tryApplyQlText(clip, s);
                      } else {
                        qlSuccessMsg = null;
                        qlErrMsg = s.qlInvalidToast;
                      }
                    });
                  },
                ),
              ],
            ),
            content: SizedBox(
              width: 490,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (qlSuccessMsg != null) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: p.successSoft,
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                            color: p.success.withValues(alpha: 0.4),
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(Icons.bolt_rounded, size: 16, color: p.success),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                lanHintCtrl.text.trim().isNotEmpty
                                    ? '$qlSuccessMsg · LAN ${lanHintCtrl.text.trim()}'
                                    : qlSuccessMsg!,
                                style: TextStyle(
                                  fontSize: 11.8,
                                  fontWeight: FontWeight.w600,
                                  color: p.success,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                    ] else if (qlErrMsg != null) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: p.dangerSoft,
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                            color: p.danger.withValues(alpha: 0.4),
                          ),
                        ),
                        child: Text(
                          qlErrMsg!,
                          style: TextStyle(
                            fontSize: 11.8,
                            fontWeight: FontWeight.w600,
                            color: p.danger,
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                    ],
                    TextField(
                      controller: addrCtrl,
                      autofocus: initialTarget.isEmpty,
                      onChanged: (v) {
                        setModalState(() {
                          if (!tryApplyQlText(v, s)) {
                            qlSuccessMsg = null;
                            qlErrMsg = null;
                          }
                        });
                      },
                      style: QlinkFonts.mono(),
                      decoration: InputDecoration(
                        labelText: s.labelTarget,
                        hintText: s.hintTarget,
                        prefixIcon: const Icon(Icons.computer_rounded, size: 18),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: pinCtrl,
                      autofocus: initialTarget.isNotEmpty,
                      maxLines: 2,
                      minLines: 1,
                      onChanged: (v) {
                        setModalState(() {
                          if (!tryApplyQlText(v, s)) {
                            qlErrMsg = null;
                          }
                        });
                      },
                      style: QlinkFonts.mono(fontSize: 12.5),
                      decoration: InputDecoration(
                        labelText: s.labelPassword,
                        hintText: s.hintConnectionPin,
                        prefixIcon: const Icon(Icons.verified_user_outlined, size: 18),
                        suffixIcon: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: s.tooltipPastePinOrQl,
                              icon: const Icon(Icons.paste_rounded, size: 17),
                              onPressed: () async {
                                final d = await Clipboard.getData(
                                  Clipboard.kTextPlain,
                                );
                                if (d?.text != null && d!.text!.trim().isNotEmpty) {
                                  final txt = d.text!.trim();
                                  setModalState(() {
                                    if (!tryApplyQlText(txt, s)) {
                                      pinCtrl.text = txt;
                                      qlErrMsg = null;
                                    }
                                  });
                                }
                              },
                            ),
                            if (pinCtrl.text.isNotEmpty)
                              IconButton(
                                icon: const Icon(Icons.clear_rounded, size: 16),
                                onPressed: () =>
                                    setModalState(() => pinCtrl.clear()),
                              ),
                          ],
                        ),
                      ),
                    ),
                    if (lanHintCtrl.text.trim().isNotEmpty) ...[
                      const SizedBox(height: 10),
                      TextField(
                        controller: lanHintCtrl,
                        onChanged: (_) => setModalState(() {}),
                        style: QlinkFonts.mono(fontSize: 12.5),
                        decoration: InputDecoration(
                          labelText: s.labelLanHint,
                          prefixIcon: const Icon(Icons.lan_rounded, size: 17),
                          suffixIcon: IconButton(
                            icon: const Icon(Icons.clear_rounded, size: 16),
                            onPressed: () =>
                                setModalState(() => lanHintCtrl.clear()),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 6),
                    if (pinRaw.isNotEmpty)
                      Row(
                        children: [
                          Icon(
                            pinRes.isValid
                                ? Icons.check_circle_rounded
                                : Icons.error_outline_rounded,
                            size: 14,
                            color: pinRes.isValid ? p.success : p.danger,
                          ),
                          const SizedBox(width: 5),
                          Expanded(
                            child: Text(
                              pinRes.isValid
                                  ? s.pinValidSummary(
                                      pinRes.parsed!.accessSecret.runes.length,
                                    )
                                  : (pinRes.error ?? ''),
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: pinRes.isValid ? p.success : p.danger,
                              ),
                            ),
                          ),
                        ],
                      )
                    else
                      Text(
                        s.dialogPromptPinSubtitle,
                        style: TextStyle(fontSize: 11.5, color: p.inkSecondary),
                      ),
                    const SizedBox(height: 12),
                    // Compact QUIC-TLS vs QUIC-Plain selector
                    Row(
                      children: [
                        Expanded(
                          child: ChoiceChip(
                            selected: !preferPlain,
                            avatar: Icon(
                              Icons.lock_rounded,
                              size: 15,
                              color: !preferPlain ? p.success : p.inkMuted,
                            ),
                            label: Text(s.modeQuicEncrypted),
                            onSelected: (_) =>
                                setModalState(() => preferPlain = false),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: ChoiceChip(
                            selected: preferPlain,
                            avatar: Icon(
                              Icons.bolt_rounded,
                              size: 15,
                              color: preferPlain ? p.warning : p.inkMuted,
                            ),
                            label: Text(s.modeQuicPlain),
                            onSelected: (_) =>
                                setModalState(() => preferPlain = true),
                          ),
                        ),
                      ],
                    ),
                    if (preferPlain) ...[
                      const SizedBox(height: 8),
                      Text(
                        s.plainWarning,
                        style: TextStyle(fontSize: 11.5, color: p.warning),
                      ),
                    ],
                    const SizedBox(height: 6),
                    SwitchListTile.adaptive(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        s.labelRememberPass,
                        style: const TextStyle(fontSize: 13),
                      ),
                      value: rememberSecret,
                      onChanged: (v) => setModalState(() => rememberSecret = v),
                    ),
                    const SizedBox(height: 4),
                    InkWell(
                      onTap: () => setModalState(() => showMore = !showMore),
                      borderRadius: BorderRadius.circular(8),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Row(
                          children: [
                            Icon(
                              showMore
                                  ? Icons.expand_less_rounded
                                  : Icons.expand_more_rounded,
                              size: 18,
                              color: p.brand,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              s.labelMoreOptions,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: p.brand,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (showMore) ...[
                      const SizedBox(height: 8),
                      if (remarkCtrl.text.trim().isNotEmpty ||
                          hostCtrl.text.trim().isNotEmpty) ...[
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: p.brandSoft,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            '${s.labelTitlePreview}: ${preview.displayTitle}',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: p.inkPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                      ],
                      TextField(
                        controller: remarkCtrl,
                        onChanged: (_) => setModalState(() {}),
                        decoration: InputDecoration(
                          labelText: s.labelRemark,
                          prefixIcon: const Icon(Icons.badge_outlined, size: 18),
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: notesCtrl,
                        decoration: InputDecoration(
                          labelText: s.labelNotes,
                          prefixIcon: const Icon(Icons.notes_rounded, size: 18),
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: groupCtrl,
                        decoration: InputDecoration(
                          labelText: s.labelGroup,
                          prefixIcon: const Icon(Icons.tag_rounded, size: 18),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        children: [
                          for (final g in [
                            s.groupPresetLab,
                            s.groupPresetOffice,
                            s.groupPresetPersonal,
                            s.groupPresetServer,
                          ])
                            ActionChip(
                              label: Text(g, style: const TextStyle(fontSize: 11.5)),
                              onPressed: () =>
                                  setModalState(() => groupCtrl.text = g),
                            ),
                        ],
                      ),
                      SwitchListTile.adaptive(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          s.labelPinDevice,
                          style: const TextStyle(fontSize: 13),
                        ),
                        value: pinned,
                        onChanged: (v) => setModalState(() => pinned = v),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(s.btnCancel),
              ),
              OutlinedButton(
                onPressed: canSaveOnly
                    ? () => Navigator.of(ctx).pop(
                          AddConnectDialogResult(
                            device: buildDevice(),
                            connectNow: false,
                            connectPin: pinRes.parsed?.fullPin ?? '',
                          ),
                        )
                    : null,
                child: Text(s.btnSaveOnly),
              ),
              FilledButton.icon(
                onPressed: canConnectNow
                    ? () => Navigator.of(ctx).pop(
                          AddConnectDialogResult(
                            device: buildDevice(),
                            connectNow: true,
                            connectPin: pinRes.parsed!.fullPin,
                          ),
                        )
                    : null,
                icon: const Icon(Icons.desktop_windows_rounded, size: 16),
                label: Text(s.btnConnectNow),
              ),
            ],
          );
        },
      );
    },
  );
}

/// Modal dialog for editing an existing saved RemoteDevice card & updating its 256-bit PIN / rotated secret.
Future<RemoteDevice?> showDeviceEditDialog({
  required BuildContext context,
  required RemoteDevice existing,
}) {
  final remarkCtrl = TextEditingController(text: existing.remark);
  final hostCtrl = TextEditingController(text: existing.hostname);
  final addrCtrl = TextEditingController(text: existing.address);
  final notesCtrl = TextEditingController(text: existing.notes);
  final groupCtrl = TextEditingController(text: existing.group);
  final pinCtrl = TextEditingController(
    text: existing.accessSecret.isNotEmpty
        ? existing.accessSecret
        : (existing.connectionPin),
  );
  var pinnedCertFp = existing.hasPinnedCert ? existing.certFingerprint : '';
  var rememberSecret = existing.rememberSecret;
  var preferPlain = existing.preferPlaintext;
  var pinned = existing.pinned;

  return showDialog<RemoteDevice>(
    context: context,
    builder: (ctx) {
      final s = ctx.l10n;
      final p = QlinkPalette.of(ctx);
      return StatefulBuilder(
        builder: (ctx, setModalState) {
          final pinRaw = pinCtrl.text.trim();
          final pinRes = pinRaw.isNotEmpty
              ? validateConnectionPin(
                  pinRaw,
                  pinnedCertFp: pinnedCertFp.isNotEmpty ? pinnedCertFp : null,
                  l10n: s,
                )
              : null;
          final pinOkay = !rememberSecret || pinRaw.isEmpty || (pinRes?.isValid == true);

          final previewDev = RemoteDevice(
            id: existing.id,
            deviceId: existing.deviceId,
            hostname: hostCtrl.text,
            remark: remarkCtrl.text,
            address: addrCtrl.text,
          );
          return AlertDialog(
            title: Text(s.dialogEditDevice),
            content: SizedBox(
              width: 470,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      decoration: BoxDecoration(
                        color: p.brandSoft,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: p.brand.withValues(alpha: 0.35)),
                      ),
                      child: Row(
                        children: [
                          QOsComputerIcon(
                            osType: existing.osType,
                            osArch: existing.osArch,
                            active: true,
                            size: 28,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '${s.labelTitlePreview}: ${previewDev.displayTitle.isEmpty ? '—' : previewDev.displayTitle}',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: p.inkPrimary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: remarkCtrl,
                      onChanged: (_) => setModalState(() {}),
                      decoration: InputDecoration(
                        labelText: s.labelRemark,
                        prefixIcon: const Icon(Icons.badge_outlined, size: 18),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: hostCtrl,
                            onChanged: (_) => setModalState(() {}),
                            decoration: InputDecoration(
                              labelText: s.labelHostname,
                              prefixIcon: const Icon(Icons.computer_rounded, size: 18),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: TextField(
                            controller: addrCtrl,
                            onChanged: (v) => setModalState(() {
                          final ql = tryParseQlUri(v);
                          if (ql != null) {
                            pinCtrl.text = ql.fullPin;
                            if (ql.address.isNotEmpty) addrCtrl.text = ql.address;
                          }
                        }),
                            decoration: InputDecoration(
                              labelText: s.labelTarget,
                              hintText: '192.168.1.20:21116',
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: notesCtrl,
                      decoration: InputDecoration(
                        labelText: s.labelNotes,
                        prefixIcon: const Icon(Icons.notes_rounded, size: 18),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: groupCtrl,
                      decoration: InputDecoration(
                        labelText: s.labelGroup,
                        prefixIcon: const Icon(Icons.tag_rounded, size: 18),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      children: [
                        for (final g in [
                          s.groupPresetLab,
                          s.groupPresetOffice,
                          s.groupPresetPersonal,
                          s.groupPresetServer,
                        ])
                          ActionChip(
                            label: Text(g, style: const TextStyle(fontSize: 11.5)),
                            onPressed: () =>
                                setModalState(() => groupCtrl.text = g),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (pinnedCertFp.isNotEmpty) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: p.successSoft,
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                            color: p.success.withValues(alpha: 0.35),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.verified_user_rounded, size: 14, color: p.success),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    s.labelPinnedCert,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                      color: p.success,
                                    ),
                                  ),
                                ),
                                TextButton(
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(horizontal: 6),
                                    minimumSize: Size.zero,
                                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  onPressed: () => setModalState(() {
                                    pinnedCertFp = '';
                                    pinCtrl.clear();
                                  }),
                                  child: Text(
                                    s.btnClearCertPin,
                                    style: TextStyle(fontSize: 11, color: p.danger),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            SelectableText(
                              pinnedCertFp,
                              style: QlinkFonts.mono(
                                fontSize: 10.5,
                                color: p.inkPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    SwitchListTile.adaptive(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        s.labelRememberPass,
                        style: const TextStyle(fontSize: 13),
                      ),
                      value: rememberSecret,
                      onChanged: (v) => setModalState(() {
                        rememberSecret = v;
                        if (!v) pinCtrl.clear();
                      }),
                    ),
                    if (rememberSecret) ...[
                      TextField(
                        controller: pinCtrl,
                        maxLines: 2,
                        minLines: 1,
                        style: QlinkFonts.mono(fontSize: 12.5),
                        decoration: InputDecoration(
                          labelText: pinnedCertFp.isNotEmpty
                              ? s.labelSecretOrFullPin
                              : s.labelPassword,
                          hintText: pinnedCertFp.isNotEmpty
                              ? s.hintSecretOrPin
                              : s.hintConnectionPin,
                          prefixIcon: const Icon(Icons.key_rounded, size: 18),
                          suffixIcon: pinCtrl.text.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(Icons.clear, size: 16),
                                  onPressed: () =>
                                      setModalState(() => pinCtrl.clear()),
                                )
                              : null,
                        ),
                        onChanged: (v) => setModalState(() {
                          final ql = tryParseQlUri(v);
                          if (ql != null) {
                            pinCtrl.text = ql.fullPin;
                            if (ql.address.isNotEmpty) addrCtrl.text = ql.address;
                          }
                        }),
                      ),
                      if (pinRes != null) ...[
                        const SizedBox(height: 5),
                        Text(
                          pinRes.isValid
                              ? s.pinValidSummary(
                                  pinRes.parsed!.accessSecret.runes.length,
                                )
                              : (pinRes.error ?? ''),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: pinRes.isValid ? p.success : p.danger,
                          ),
                        ),
                      ],
                      const SizedBox(height: 6),
                    ],
                    SwitchListTile.adaptive(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        s.modeQuicPlain,
                        style: const TextStyle(fontSize: 13),
                      ),
                      value: preferPlain,
                      onChanged: (v) => setModalState(() => preferPlain = v),
                    ),
                    SwitchListTile.adaptive(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        s.labelPinDevice,
                        style: const TextStyle(fontSize: 13),
                      ),
                      value: pinned,
                      onChanged: (v) => setModalState(() => pinned = v),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(s.btnCancel),
              ),
              FilledButton(
                onPressed: pinOkay
                    ? () {
                        final addr = addrCtrl.text.trim();
                        if (addr.isEmpty && existing.deviceId.isEmpty) return;
                        final parsed = pinRes?.parsed;
                        Navigator.of(ctx).pop(
                          RemoteDevice(
                            id: existing.id,
                            deviceId: existing.deviceId,
                            hostname: hostCtrl.text.trim(),
                            osType: existing.osType,
                            osArch: existing.osArch,
                            remark: remarkCtrl.text.trim(),
                            notes: notesCtrl.text.trim(),
                            group: groupCtrl.text.trim(),
                            address: addr,
                            accessSecret: rememberSecret
                                ? (parsed?.accessSecret ?? '')
                                : '',
                            rememberSecret: rememberSecret,
                            preferPlaintext: preferPlain,
                            pinned: pinned,
                            certFingerprint:
                                parsed?.certFingerprint ?? pinnedCertFp,
                            onlineState: existing.onlineState,
                            authError: existing.authError,
                            linkType: existing.linkType,
                            lastPlaintext: existing.lastPlaintext,
                            rttMs: existing.rttMs,
                            jitterMs: existing.jitterMs,
                            lossPct: existing.lossPct,
                            throughputMbps: existing.throughputMbps,
                            lastCheckedAt: existing.lastCheckedAt,
                            lastConnectedAt: existing.lastConnectedAt,
                            lastError: existing.lastError,
                          ),
                        );
                      }
                    : null,
                child: Text(s.btnSave),
              ),
            ],
          );
        },
      );
    },
  );
}

/// Lightweight one-shot prompt asking for a fresh >=14-char secret, full 256-bit PIN,
/// or `ql://` quick-link URI when connecting or updating credentials after auth failure / cert reset.
Future<ParsedConnectionPin?> showPromptPinDialog({
  required BuildContext context,
  required RemoteDevice device,
  String? confirmLabel,
}) {
  final pinCtrl = TextEditingController();
  final origPinnedFp = device.hasPinnedCert ? device.certFingerprint : null;
  var allowReplaceCert = device.authError == 'cert_mismatch';
  String? qlBanner;

  return showDialog<ParsedConnectionPin>(
    context: context,
    builder: (ctx) {
      final s = ctx.l10n;
      final p = QlinkPalette.of(ctx);
      return StatefulBuilder(
        builder: (ctx, setModalState) {
          final effectivePinnedFp = allowReplaceCert ? null : origPinnedFp;
          final rawInput = pinCtrl.text.trim();
          final qlParsed = tryParseQlUri(rawInput);
          final res = qlParsed != null
              ? validateConnectionPin(
                  qlParsed.fullPin,
                  pinnedCertFp: effectivePinnedFp,
                  l10n: s,
                )
              : validateConnectionPin(
                  rawInput,
                  pinnedCertFp: effectivePinnedFp,
                  l10n: s,
                );
          return AlertDialog(
            title: Row(
              children: [
                Icon(Icons.verified_user_rounded, size: 20, color: p.brand),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${s.dialogPromptPinTitle} · ${device.displayTitle}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: 470,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    s.dialogPromptPinSubtitle,
                    style: TextStyle(fontSize: 12, color: p.inkSecondary),
                  ),
                  if (origPinnedFp != null) ...[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: allowReplaceCert ? p.warningSoft : p.successSoft,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        '🔒 256-bit SHA-256: $origPinnedFp',
                        style: QlinkFonts.mono(
                          fontSize: 10.5,
                          color: allowReplaceCert ? p.warning : p.success,
                        ),
                      ),
                    ),
                    const SizedBox(height: 4),
                    CheckboxListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: allowReplaceCert,
                      onChanged: (v) =>
                          setModalState(() => allowReplaceCert = v == true),
                      title: Text(
                        s.trustNewCertLabel,
                        style: TextStyle(fontSize: 11.8, color: p.inkSecondary),
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  TextField(
                    controller: pinCtrl,
                    autofocus: true,
                    maxLines: 2,
                    minLines: 1,
                    onChanged: (v) => setModalState(() {
                      final ql = tryParseQlUri(v);
                      if (ql != null) {
                        qlBanner = s.qlParsedBanner;
                      } else {
                        qlBanner = null;
                      }
                    }),
                    style: QlinkFonts.mono(fontSize: 12.5),
                    decoration: InputDecoration(
                      labelText: effectivePinnedFp != null
                          ? s.labelSecretFullPinOrQl
                          : s.labelFullPinOrQl,
                      hintText: effectivePinnedFp != null
                          ? s.hintSecretOrPin
                          : s.hintConnectionPin,
                      suffixIcon: IconButton(
                        tooltip: s.btnPasteQlUri,
                        icon: const Icon(Icons.paste_rounded, size: 17),
                        onPressed: () async {
                          final d = await Clipboard.getData(Clipboard.kTextPlain);
                          if (d?.text != null && d!.text!.trim().isNotEmpty) {
                            final txt = d.text!.trim();
                            setModalState(() {
                              pinCtrl.text = txt;
                              qlBanner =
                                  tryParseQlUri(txt) != null ? s.qlParsedBanner : null;
                            });
                          }
                        },
                      ),
                    ),
                  ),
                  if (qlBanner != null && res.isValid) ...[
                    const SizedBox(height: 6),
                    Text(
                      qlBanner!,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: p.success,
                      ),
                    ),
                  ] else if (rawInput.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      res.isValid
                          ? s.pinValidSummary(
                              res.parsed!.accessSecret.runes.length,
                            )
                          : (res.error ?? ''),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: res.isValid ? p.success : p.danger,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(s.btnCancel),
              ),
              FilledButton(
                onPressed: res.isValid
                    ? () => Navigator.of(ctx).pop(res.parsed)
                    : null,
                child: Text(confirmLabel ?? s.btnConnectNow),
              ),
            ],
          );
        },
      );
    },
  );
}
