import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../bridge.dart';
import '../l10n/l10n.dart';
import '../theme.dart';
import '../widgets.dart';
import '../widgets/device_card.dart';

/// Pure, focused 「主页」 Tab dedicated to 「本机被控设置」:
/// - Shows ONLY Local Device (OS icon + hostname + ID), Public IP ("没有" when absent),
///   and LAN IP (hidden automatically if host ONLY has a public IP).
/// - Hides raw PIN and raw password completely; keeps ONLY ONE copy button: 「复制快速连接码」,
///   which opens the validity picker (1h / 1d / 1w / 1m / Permanent) and copies a ready-to-share
///   message including device name, exact expiry (`至 YYYY-MM-DD HH:MM 失效`), code, and paste hint!
class HomePage extends StatefulWidget {
  final HostConfig hostConfig;
  final LocalAgentInfo hostInfo;
  final bool hostRunning;
  final bool hostStarting;
  final String? hostError;
  final bool hostPortInUse;
  final String? hostCaptureAlert;
  final String? hostCaptureHint;
  final bool macScreenRecordingMissing;
  final bool macAccessibilityMissing;
  final VoidCallback? onOpenScreenRecordingSettings;
  final VoidCallback? onOpenAccessibilitySettings;
  final VoidCallback? onRecheckPermissions;
  final Future<IssuedQuickCode?> Function(QuickCodeDuration duration)
      onIssueQuickCode;
  final VoidCallback onRevokeQuickCodes;
  final VoidCallback onResetHostCert;
  final VoidCallback onToggleHostRunning;
  final VoidCallback onStartHostFreePort;
  final ValueChanged<int> onHostPortChanged;
  final ValueChanged<HostConfig> onHostConfigChanged;

  const HomePage({
    super.key,
    required this.hostConfig,
    required this.hostInfo,
    required this.hostRunning,
    this.hostStarting = false,
    this.hostError,
    this.hostPortInUse = false,
    this.hostCaptureAlert,
    this.hostCaptureHint,
    this.macScreenRecordingMissing = false,
    this.macAccessibilityMissing = false,
    this.onOpenScreenRecordingSettings,
    this.onOpenAccessibilitySettings,
    this.onRecheckPermissions,
    required this.onIssueQuickCode,
    required this.onRevokeQuickCodes,
    required this.onResetHostCert,
    required this.onToggleHostRunning,
    required this.onStartHostFreePort,
    required this.onHostPortChanged,
    required this.onHostConfigChanged,
  });

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _hostPortCtrl = TextEditingController();
  bool _showHostPerms = false;
  bool _issuingQuickCode = false;

  @override
  void initState() {
    super.initState();
    _hostPortCtrl.text = widget.hostConfig.port.toString();
  }

  @override
  void didUpdateWidget(covariant HomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_hostPortCtrl.text != widget.hostConfig.port.toString() &&
        widget.hostConfig.port != oldWidget.hostConfig.port) {
      _hostPortCtrl.text = widget.hostConfig.port.toString();
    }
  }

  @override
  void dispose() {
    _hostPortCtrl.dispose();
    super.dispose();
  }

  String _ttlLabel(AppLocalizations s, QuickCodeDuration d) => switch (d) {
    QuickCodeDuration.oneHour => s.ttl1h,
    QuickCodeDuration.oneDay => s.ttl1d,
    QuickCodeDuration.oneWeek => s.ttl7d,
    QuickCodeDuration.oneMonth => s.ttl30d,
    QuickCodeDuration.permanent => s.ttlPerm,
  };

  Future<void> _pickAndCopyQuickCode(BuildContext context) async {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    final options = [
      (QuickCodeDuration.oneHour, Icons.timer_outlined, s.ttl1h, s.ttl1hDesc, p.brand),
      (QuickCodeDuration.oneDay, Icons.today_rounded, s.ttl1d, s.ttl1dDesc, p.brand),
      (QuickCodeDuration.oneWeek, Icons.date_range_rounded, s.ttl7d, s.ttl7dDesc, p.brand),
      (QuickCodeDuration.oneMonth, Icons.calendar_month_rounded, s.ttl30d, s.ttl30dDesc, p.warning),
      (QuickCodeDuration.permanent, Icons.all_inclusive_rounded, s.ttlPerm, s.ttlPermDesc, p.success),
    ];

    final chosen = await showDialog<QuickCodeDuration>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.link_rounded, size: 20, color: p.brand),
            const SizedBox(width: 8),
            Expanded(child: Text(s.dialogQuickCodeTitle)),
          ],
        ),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.dialogQuickCodeSubtitle,
                style: TextStyle(fontSize: 12, color: p.inkSecondary),
              ),
              const SizedBox(height: 12),
              for (final (dur, icon, title, desc, accent) in options)
                Padding(
                  padding: const EdgeInsets.only(bottom: 7),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(11),
                    onTap: () => Navigator.of(ctx).pop(dur),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: p.recessed,
                        borderRadius: BorderRadius.circular(11),
                        border: Border.all(color: p.border),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 32,
                            height: 32,
                            decoration: BoxDecoration(
                              color: accent.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Icon(icon, size: 17, color: accent),
                          ),
                          const SizedBox(width: 11),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  title,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w700,
                                    color: p.inkPrimary,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  desc,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: p.inkSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 18,
                            color: p.inkMuted,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.btnCancel),
          ),
        ],
      ),
    );

    if (chosen == null || !mounted) return;
    setState(() => _issuingQuickCode = true);
    final issued = await widget.onIssueQuickCode(chosen);
    if (!mounted) return;
    setState(() => _issuingQuickCode = false);
    if (!context.mounted) return;
    if (issued != null && issued.qlUri.isNotEmpty) {
      final ttlLabel = _ttlLabel(s, chosen);
      final devName = widget.hostInfo.displayDeviceName;
      final shareText = formatQuickCodeShareText(
        deviceName: devName,
        ttlLabel: ttlLabel,
        qlUri: issued.qlUri,
        expiresAtUnix: issued.expiresAtUnix,
        l10n: s,
      );
      await Clipboard.setData(ClipboardData(text: shareText));
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.quickInviteCopiedToast(devName, ttlLabel))),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.quickCodeFailedToast)),
      );
    }
  }

  Future<void> _confirmRevokeCodes(BuildContext context) async {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.link_off_rounded, color: p.warning, size: 22),
            const SizedBox(width: 8),
            Expanded(child: Text(s.revokeCodesTitle)),
          ],
        ),
        content: Text(s.revokeCodesDesc),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.btnCancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: p.warning),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.btnRevokeCodes),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      widget.onRevokeQuickCodes();
    }
  }

  Future<void> _confirmResetCert(BuildContext context) async {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: p.danger, size: 22),
            const SizedBox(width: 8),
            Expanded(child: Text(s.resetCertTitle)),
          ],
        ),
        content: Text(s.resetCertDesc),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.btnCancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: p.danger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.btnResetCert),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      widget.onResetHostCert();
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = QlinkPalette.of(context);
    final s = context.l10n;

    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                QPageHeader(
                  title: s.homeHostTitle,
                  subtitle: s.homeHostSubtitle,
                ),
                _buildHostCard(context, p),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildHostCard(BuildContext context, QlinkPalette p) {
    final s = context.l10n;
    final enabledPerms = [
      widget.hostConfig.allowInput,
      widget.hostConfig.allowClipboard,
      widget.hostConfig.allowFile,
      widget.hostConfig.allowTerminal,
      widget.hostConfig.allowPlaintext,
    ].where((b) => b).length;

    final info = widget.hostInfo;
    final statusLabel = widget.hostStarting
        ? s.hostStarting
        : (widget.hostRunning ? s.hostRunning : s.hostStopped);
    final statusFg = widget.hostStarting
        ? p.brand
        : (widget.hostRunning ? p.success : p.inkMuted);
    final statusBg = widget.hostStarting
        ? p.brandSoft
        : (widget.hostRunning ? p.successSoft : p.recessed);

    final lanValue = info.hasLanIp
        ? info.lanAddrs
        : '127.0.0.1:${widget.hostConfig.port}';

    return QCard(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          QSectionHeader(
            icon: Icons.shield_outlined,
            title: s.sectionHost,
            accent: widget.hostRunning ? p.success : p.inkSecondary,
            trailing: QStatusPill(
              label: statusLabel,
              foreground: statusFg,
              background: statusBg,
              dot: true,
            ),
          ),

          if (widget.hostError != null && widget.hostError!.isNotEmpty) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(11),
              decoration: BoxDecoration(
                color: p.dangerSoft,
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: p.danger.withValues(alpha: 0.45)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.error_outline_rounded, size: 16, color: p.danger),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          widget.hostError!,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: p.danger,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (widget.hostPortInUse) ...[
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 7),
                          minimumSize: Size.zero,
                        ),
                        onPressed: widget.hostStarting
                            ? null
                            : widget.onStartHostFreePort,
                        icon: const Icon(Icons.auto_fix_high_rounded, size: 15),
                        label: Text(
                          s.btnRetryFreePort,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],

          if ((widget.hostCaptureAlert != null &&
                  widget.hostCaptureAlert!.isNotEmpty) ||
              widget.macScreenRecordingMissing ||
              widget.macAccessibilityMissing) ...[
            const SizedBox(height: 12),
            _buildPermissionGuidanceBanner(p),
          ],

          const SizedBox(height: 16),
          // Clean Local Device + Public IP + conditional LAN IP Info Card
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(15),
            decoration: BoxDecoration(
              color: p.recessed,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: p.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    QOsComputerIcon(
                      osType: info.osType,
                      osArch: info.osArch,
                      active: widget.hostRunning,
                      size: 40,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.labelLocalDevice,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              color: p.inkSecondary,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            info.displayDeviceName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                              color: p.inkPrimary,
                            ),
                          ),
                          if (info.deviceId.trim().isNotEmpty &&
                              info.deviceId.trim() != '---')
                            Text(
                              'ID ${info.deviceId}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: QlinkFonts.mono(
                                fontSize: 11.8,
                                color: p.brand,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                Divider(height: 22, color: p.border),
                // 公网 IP
                Row(
                  children: [
                    Icon(
                      Icons.public_rounded,
                      size: 15,
                      color: info.hasPublicIp ? p.success : p.inkMuted,
                    ),
                    const SizedBox(width: 7),
                    Text(
                      s.labelPublicIp,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: p.inkSecondary,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        info.hasPublicIp ? info.publicAddr : s.publicIpNone,
                        textAlign: TextAlign.right,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: info.hasPublicIp ? QlinkFonts.monoFamily : null,
                          fontFamilyFallback:
                              info.hasPublicIp ? QlinkFonts.monoFallback : null,
                          fontSize: 12.5,
                          fontWeight: info.hasPublicIp
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: info.hasPublicIp ? p.success : p.inkMuted,
                        ),
                      ),
                    ),
                  ],
                ),
                // 局域网 IP (hidden completely if host ONLY has a public IP!)
                if (info.shouldShowLanIp) ...[
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Icon(
                        Icons.lan_outlined,
                        size: 15,
                        color: p.inkSecondary,
                      ),
                      const SizedBox(width: 7),
                      Text(
                        s.labelLanIp,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: p.inkSecondary,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          lanValue,
                          textAlign: TextAlign.right,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: QlinkFonts.mono(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: p.inkPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),

          const SizedBox(height: 14),
          // The ONLY copy button: 「复制快速连接码」 -> duration picker + formatted share invitation!
          SizedBox(
            width: double.infinity,
            child: FilledButton.tonalIcon(
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
              onPressed: _issuingQuickCode
                  ? null
                  : () => _pickAndCopyQuickCode(context),
              icon: _issuingQuickCode
                  ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.link_rounded, size: 17),
              label: Text(
                s.btnCopyQuickCode,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            info.activeGrants > 0
                ? s.activeCodesHint(info.activeGrants)
                : s.quickCodeHelper,
            style: TextStyle(fontSize: 11.5, color: p.inkMuted),
          ),

          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: widget.hostStarting
                ? FilledButton.icon(
                    onPressed: null,
                    icon: const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    label: Text(s.hostStarting),
                  )
                : (widget.hostRunning
                    ? FilledButton.icon(
                        style: FilledButton.styleFrom(backgroundColor: p.danger),
                        onPressed: widget.onToggleHostRunning,
                        icon: const Icon(Icons.stop_circle_outlined, size: 17),
                        label: Text(s.btnStopHost),
                      )
                    : FilledButton.icon(
                        onPressed: widget.onToggleHostRunning,
                        icon: const Icon(
                          Icons.play_circle_outline_rounded,
                          size: 17,
                        ),
                        label: Text(s.btnStartHost),
                      )),
          ),

          const SizedBox(height: 12),
          // Collapsible Permissions, UDP Port, Revoke Codes & Cert Reset
          InkWell(
            onTap: () => setState(() => _showHostPerms = !_showHostPerms),
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
              child: Row(
                children: [
                  Icon(Icons.tune_rounded, size: 15, color: p.inkSecondary),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      '${s.permSummary(enabledPerms, 5)} · :${widget.hostConfig.port}',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: p.inkSecondary,
                      ),
                    ),
                  ),
                  Icon(
                    _showHostPerms
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                    color: p.inkMuted,
                  ),
                ],
              ),
            ),
          ),
          if (_showHostPerms) ...[
            const SizedBox(height: 8),
            TextField(
              controller: _hostPortCtrl,
              enabled: !widget.hostRunning && !widget.hostStarting,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              style: QlinkFonts.mono(fontSize: 12.5),
              decoration: InputDecoration(
                isDense: true,
                labelText: s.labelHostPort,
                prefixIcon: const Icon(Icons.settings_ethernet_rounded, size: 16),
              ),
              onChanged: (v) {
                final parsed = int.tryParse(v.trim());
                if (parsed != null && parsed >= 1024 && parsed <= 65535) {
                  widget.onHostPortChanged(parsed);
                }
              },
            ),
            const SizedBox(height: 6),
            _permRow(
              p,
              Icons.mouse_outlined,
              s.permInput,
              widget.hostConfig.allowInput,
              widget.hostRunning
                  ? null
                  : (v) {
                      widget.hostConfig.allowInput = v;
                      widget.onHostConfigChanged(widget.hostConfig);
                    },
            ),
            _permRow(
              p,
              Icons.content_paste_go_rounded,
              s.permClipboard,
              widget.hostConfig.allowClipboard,
              widget.hostRunning
                  ? null
                  : (v) {
                      widget.hostConfig.allowClipboard = v;
                      widget.onHostConfigChanged(widget.hostConfig);
                    },
            ),
            _permRow(
              p,
              Icons.folder_outlined,
              s.permFile,
              widget.hostConfig.allowFile,
              widget.hostRunning
                  ? null
                  : (v) {
                      widget.hostConfig.allowFile = v;
                      widget.onHostConfigChanged(widget.hostConfig);
                    },
            ),
            _permRow(
              p,
              Icons.terminal_rounded,
              s.permTerminal,
              widget.hostConfig.allowTerminal,
              widget.hostRunning
                  ? null
                  : (v) {
                      widget.hostConfig.allowTerminal = v;
                      widget.onHostConfigChanged(widget.hostConfig);
                    },
            ),
            _permRow(
              p,
              Icons.bolt_rounded,
              s.permPlaintext,
              widget.hostConfig.allowPlaintext,
              widget.hostRunning
                  ? null
                  : (v) {
                      widget.hostConfig.allowPlaintext = v;
                      widget.onHostConfigChanged(widget.hostConfig);
                    },
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: p.warning,
                      side: BorderSide(color: p.warning.withValues(alpha: 0.45)),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      minimumSize: Size.zero,
                    ),
                    onPressed: () => _confirmRevokeCodes(context),
                    icon: const Icon(Icons.link_off_rounded, size: 15),
                    label: Text(
                      s.btnRevokeCodes,
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: p.danger,
                      side: BorderSide(color: p.danger.withValues(alpha: 0.4)),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      minimumSize: Size.zero,
                    ),
                    onPressed: () => _confirmResetCert(context),
                    icon: const Icon(Icons.key_off_rounded, size: 15),
                    label: Text(
                      s.btnResetCert,
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPermissionGuidanceBanner(QlinkPalette p) {
    final hasCaptureErr =
        widget.hostCaptureAlert != null && widget.hostCaptureAlert!.isNotEmpty;
    final needScreen = hasCaptureErr || widget.macScreenRecordingMissing;
    final needAccess = widget.macAccessibilityMissing;

    final String title;
    if (hasCaptureErr) {
      title = widget.hostCaptureAlert!;
    } else if (needScreen) {
      title = '需要开启 macOS 屏幕录制权限才能被远程观看';
    } else {
      title = '需要开启 macOS 辅助功能权限以支持远程键鼠控制';
    }

    final String detail;
    if (widget.hostCaptureHint != null && widget.hostCaptureHint!.isNotEmpty) {
      detail = widget.hostCaptureHint!;
    } else if (needScreen && needAccess) {
      detail =
          '请在「系统设置 → 隐私与安全性」中开启「录屏与系统录音」和「辅助功能」；若刚刚重新编译过应用，请先删掉旧的 qlink_ui 条目再重新勾选并重启。';
    } else if (needScreen) {
      detail =
          '请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中开启授权；若刚刚重新编译过应用，请先删除旧的 qlink_ui 条目再重新勾选并重启。';
    } else {
      detail = '请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 qlink_ui 控制电脑，否则远端无法点击或输入按键。';
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: p.warningSoft,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: p.warning.withValues(alpha: 0.48)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.shield_outlined, size: 17, color: p.warning),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: p.inkPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            detail,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.4,
              color: p.inkSecondary,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              if (needScreen && widget.onOpenScreenRecordingSettings != null)
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    minimumSize: Size.zero,
                  ),
                  onPressed: widget.onOpenScreenRecordingSettings,
                  icon: const Icon(Icons.desktop_windows_outlined, size: 15),
                  label: const Text('前往开启录屏权限', style: TextStyle(fontSize: 11.5)),
                ),
              if (needAccess && widget.onOpenAccessibilitySettings != null)
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    minimumSize: Size.zero,
                  ),
                  onPressed: widget.onOpenAccessibilitySettings,
                  icon: const Icon(Icons.accessibility_new_rounded, size: 15),
                  label: const Text('前往开启辅助功能', style: TextStyle(fontSize: 11.5)),
                ),
              if (widget.onRecheckPermissions != null)
                TextButton.icon(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    minimumSize: Size.zero,
                  ),
                  onPressed: widget.onRecheckPermissions,
                  icon: const Icon(Icons.refresh_rounded, size: 15),
                  label: const Text('重新检测', style: TextStyle(fontSize: 11.5)),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _permRow(
    QlinkPalette p,
    IconData icon,
    String title,
    bool value,
    ValueChanged<bool>? onChanged,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Icon(icon, size: 16, color: p.inkSecondary),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              title,
              style: TextStyle(fontSize: 12.5, color: p.inkPrimary),
            ),
          ),
          Switch.adaptive(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}
