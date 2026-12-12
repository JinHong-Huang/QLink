import 'package:material_ui/material_ui.dart';

import 'bridge.dart';
import 'device_store.dart';
import 'l10n/l10n.dart';
import 'theme.dart';

class QCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;

  const QCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(20),
  });

  @override
  Widget build(BuildContext context) {
    final p = QlinkPalette.of(context);
    return Container(
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: p.border),
        boxShadow: [
          BoxShadow(
            color: p.shadow,
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      padding: padding,
      child: Material(type: MaterialType.transparency, child: child),
    );
  }
}

class QPageHeader extends StatelessWidget {
  final String title;
  final String subtitle;
  final Widget? trailing;

  const QPageHeader({
    super.key,
    required this.title,
    required this.subtitle,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final p = QlinkPalette.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.4,
                    color: p.inkPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  style: TextStyle(fontSize: 13, color: p.inkSecondary),
                ),
              ],
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: 12),
            trailing!,
          ],
        ],
      ),
    );
  }
}

class QSectionHeader extends StatelessWidget {
  final IconData icon;
  final String title;
  final Color? accent;
  final Widget? trailing;

  const QSectionHeader({
    super.key,
    required this.icon,
    required this.title,
    this.accent,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final p = QlinkPalette.of(context);
    final color = accent ?? p.brand;
    return Row(
      children: [
        Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(icon, size: 17, color: color),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            title,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: p.inkPrimary,
            ),
          ),
        ),
        ?trailing,
      ],
    );
  }
}

class QStatusPill extends StatelessWidget {
  final String label;
  final Color foreground;
  final Color background;
  final IconData? icon;
  final bool dot;

  const QStatusPill({
    super.key,
    required this.label,
    required this.foreground,
    required this.background,
    this.icon,
    this.dot = false,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: foreground.withValues(alpha: 0.3)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dot) ...[
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: foreground,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
          ],
          if (icon != null) ...[
            Icon(icon, size: 13, color: foreground),
            const SizedBox(width: 5),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: foreground,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum QAlertTone { warning, danger, info }

({Color accent, Color softBg}) _resolveAlertToneColors(
  QlinkPalette p,
  QAlertTone tone,
) {
  switch (tone) {
    case QAlertTone.warning:
      return (accent: p.warning, softBg: p.warningSoft);
    case QAlertTone.danger:
      return (accent: p.danger, softBg: p.dangerSoft);
    case QAlertTone.info:
      return (accent: p.brand, softBg: p.brandSoft);
  }
}

/// Reusable warning / danger / info alert banner box used across host
/// permissions, host/connect errors, warning dialogs, and remote overlays.
class QAlertBanner extends StatelessWidget {
  final QAlertTone tone;
  final IconData? icon;
  final String? title;
  final String? message;
  final Widget? body;
  final List<Widget> actions;
  final Widget? fullWidthAction;
  final WrapAlignment actionsAlignment;
  final bool darkSurface;
  final bool selectable;
  final EdgeInsetsGeometry? margin;
  final EdgeInsetsGeometry padding;
  final double borderRadius;

  const QAlertBanner({
    super.key,
    this.tone = QAlertTone.warning,
    this.icon,
    this.title,
    this.message,
    this.body,
    this.actions = const [],
    this.fullWidthAction,
    this.actionsAlignment = WrapAlignment.start,
    this.darkSurface = false,
    this.selectable = false,
    this.margin,
    this.padding = const EdgeInsets.all(12),
    this.borderRadius = 11,
  });

  @override
  Widget build(BuildContext context) {
    final p = QlinkPalette.of(context);
    final Color accent;
    final Color bg;
    final Color border;
    final Color titleColor;
    final Color messageColor;

    if (darkSurface) {
      switch (tone) {
        case QAlertTone.warning:
          accent = const Color(0xFFFBBF24);
          bg = const Color(0xE60F172A);
          border = const Color(0xFFFBBF24).withValues(alpha: 0.55);
        case QAlertTone.danger:
          accent = const Color(0xFFF87171);
          bg = const Color(0xEB0F172A);
          border = const Color(0xFFF87171).withValues(alpha: 0.65);
        case QAlertTone.info:
          accent = p.brand;
          bg = const Color(0xE60F172A);
          border = p.brand.withValues(alpha: 0.5);
      }
      titleColor = Colors.white;
      messageColor = Colors.white.withValues(alpha: 0.82);
    } else {
      final resolved = _resolveAlertToneColors(p, tone);
      accent = resolved.accent;
      bg = resolved.softBg;
      switch (tone) {
        case QAlertTone.warning:
          border = p.warning.withValues(alpha: 0.48);
          titleColor = p.inkPrimary;
          messageColor = title == null ? p.inkPrimary : p.inkSecondary;
        case QAlertTone.danger:
          border = p.danger.withValues(alpha: 0.45);
          titleColor = p.danger;
          messageColor = title == null ? p.danger : p.inkSecondary;
        case QAlertTone.info:
          border = p.brand.withValues(alpha: 0.28);
          titleColor = p.inkPrimary;
          messageColor = p.inkPrimary;
      }
    }

    Widget buildText(String text, TextStyle style) {
      return selectable
          ? SelectableText(text, style: style)
          : Text(text, style: style);
    }

    final hasMessage = message != null && message!.isNotEmpty;

    return Container(
      width: double.infinity,
      margin: margin,
      padding: padding,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(borderRadius),
        border: Border.all(color: border),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (title != null) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: darkSurface ? 20 : 17, color: accent),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Text(
                    title!,
                    style: TextStyle(
                      fontSize: darkSurface ? 14.5 : 12.5,
                      fontWeight: FontWeight.w700,
                      color: titleColor,
                    ),
                  ),
                ),
              ],
            ),
            if (hasMessage) ...[
              const SizedBox(height: 6),
              buildText(
                message!,
                TextStyle(
                  fontSize: darkSurface ? 12 : 11.5,
                  height: 1.45,
                  color: messageColor,
                ),
              ),
            ],
            if (body != null) ...[
              const SizedBox(height: 6),
              body!,
            ],
          ] else ...[
            if (hasMessage)
              if (icon != null)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(icon, size: 16, color: accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: buildText(
                        message!,
                        TextStyle(
                          fontSize: 12.5,
                          fontWeight: tone == QAlertTone.danger
                              ? FontWeight.w600
                              : FontWeight.w500,
                          height: 1.45,
                          color: messageColor,
                        ),
                      ),
                    ),
                  ],
                )
              else
                buildText(
                  message!,
                  TextStyle(
                    fontSize: 12.5,
                    fontWeight: tone == QAlertTone.danger
                        ? FontWeight.w600
                        : FontWeight.w500,
                    height: 1.45,
                    color: messageColor,
                  ),
                ),
            if (body != null) ...[
              if (hasMessage) const SizedBox(height: 6),
              body!,
            ],
          ],
          if (fullWidthAction != null) ...[
            const SizedBox(height: 8),
            SizedBox(width: double.infinity, child: fullWidthAction!),
          ] else if (actions.isNotEmpty) ...[
            const SizedBox(height: 10),
            Align(
              alignment: actionsAlignment == WrapAlignment.end
                  ? Alignment.centerRight
                  : Alignment.centerLeft,
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: actionsAlignment,
                children: actions,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Reusable warning / confirmation dialog with consistent icon badge,
/// optional highlighted [QAlertBanner] body, optional secondary hint, and actions.
Future<bool> showQWarningDialog({
  required BuildContext context,
  required String title,
  required String message,
  required String confirmLabel,
  String? cancelLabel,
  String? hint,
  QAlertTone tone = QAlertTone.warning,
  IconData icon = Icons.warning_amber_rounded,
  bool highlightBanner = false,
  Color? confirmColor,
}) async {
  final p = QlinkPalette.of(context);
  final s = context.l10n;
  final resolved = _resolveAlertToneColors(p, tone);
  final accent = resolved.accent;
  final softBg = resolved.softBg;

  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: softBg,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(icon, size: 19, color: accent),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              title,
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
            if (highlightBanner)
              QAlertBanner(
                tone: tone,
                message: message,
                borderRadius: 10,
              )
            else
              Text(
                message,
                style: TextStyle(
                  fontSize: 13.5,
                  height: 1.45,
                  color: p.inkPrimary,
                ),
              ),
            if (hint != null && hint.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(
                hint,
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.45,
                  color: p.inkSecondary,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: Text(cancelLabel ?? s.btnCancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: confirmColor ?? accent,
            foregroundColor: Colors.white,
          ),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  return confirmed == true;
}

class QSelectableCard extends StatelessWidget {
  final bool selected;
  final IconData icon;
  final String title;
  final String? description;
  final Color? activeColor;
  final VoidCallback? onTap;

  const QSelectableCard({
    super.key,
    required this.selected,
    required this.icon,
    required this.title,
    this.description,
    this.activeColor,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final p = QlinkPalette.of(context);
    final accent = activeColor ?? p.brand;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: selected ? accent.withValues(alpha: 0.08) : p.recessed,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? accent : p.border,
            width: selected ? 1.6 : 1,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: selected
                    ? accent.withValues(alpha: 0.16)
                    : p.surface,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Icon(
                icon,
                size: 18,
                color: selected ? accent : p.inkSecondary,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          title,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: p.inkPrimary,
                          ),
                        ),
                      ),
                      if (selected)
                        Icon(Icons.check_circle_rounded, size: 18, color: accent),
                    ],
                  ),
                  if (description != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      description!,
                      style: TextStyle(fontSize: 12, color: p.inkSecondary),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String formatByteRate(int bytesPerSec) {
  if (bytesPerSec < 1024) return '0 KB/s';
  if (bytesPerSec < 1024 * 1024) return '${(bytesPerSec / 1024).round()} KB/s';
  return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
}

String formatTrafficBytes(int bytes) {
  if (bytes < 1024) return '0 KB';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).round()} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

/// Maps a pixel width (or policy code `-1`=Auto, `0`=Original) to familiar video quality terminology
/// (`360p 极省流` / `480p 标清` / `720p 准清` / `1080p 高清` / `2K 超清` / `4K 极清` / `原画`).
String formatVideoQualityLabel(
  AppLocalizations s,
  int width, {
  bool isPolicyOriginal = false,
}) {
  if (isPolicyOriginal || width == 0) return s.clarityOriginal;
  if (width < 0) return s.clarityAuto;
  if (width <= 720) return s.clarity360p;
  if (width <= 1024) return s.clarity480p;
  if (width <= 1500) return s.clarity720p;
  if (width <= 2100) return s.clarity1080p;
  if (width <= 2800) return s.clarity2k;
  if (width <= 4096) return s.clarity4k;
  return s.clarityOriginal;
}

/// Concise quality badge label for compact HUDs (`360p` / `480p` / `720p` / `1080p` / `2K` / `4K` / `原画`).
String formatShortVideoQualityLabel(AppLocalizations s, int width) {
  if (width <= 0) return s.clarityOriginal;
  if (width <= 720) return '360p';
  if (width <= 1024) return '480p';
  if (width <= 1500) return '720p';
  if (width <= 2100) return '1080p';
  if (width <= 2800) return '2K';
  if (width <= 4096) return '4K';
  return s.clarityOriginal;
}

/// Localized link-route label (`局域网直连` / `P2P 打洞` / `公网中转`).
String? formatLinkRouteLabel(AppLocalizations s, LinkRouteType type) {
  return switch (type) {
    LinkRouteType.lanDirect => s.routeLan,
    LinkRouteType.p2pPunch => s.routePunch,
    LinkRouteType.relay => s.routeRelay,
    LinkRouteType.unknown => null,
  };
}

/// Shared `(label, icon, color)` tuple for link-route badges across cards and HUDs.
(String?, IconData?, Color) resolveLinkRouteBadge(
  AppLocalizations s,
  QlinkPalette p,
  LinkRouteType type,
) {
  return switch (type) {
    LinkRouteType.lanDirect => (s.routeLan, Icons.lan_rounded, p.success),
    LinkRouteType.p2pPunch => (s.routePunch, Icons.hub_rounded, p.brand),
    LinkRouteType.relay => (s.routeRelay, Icons.cloud_sync_rounded, p.warning),
    LinkRouteType.unknown => (null, null, p.inkMuted),
  };
}

/// Reusable live telemetry dashboard + real-time strategy tuner
/// shared by BOTH the Remote Control panel (Home) and Screen Presentation dialog.
class QLiveStrategyPanel extends StatelessWidget {
  final bool active;
  final LiveTelemetry? telemetry;
  final int fps;
  final int width;
  final ValueChanged<String> onPreset;
  final ValueChanged<int> onFpsChanged;
  final ValueChanged<int> onWidthChanged;

  const QLiveStrategyPanel({
    super.key,
    required this.active,
    required this.telemetry,
    required this.fps,
    required this.width,
    required this.onPreset,
    required this.onFpsChanged,
    required this.onWidthChanged,
  });

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    final tel = telemetry;

    final fpsVal = tel?.actualFps ?? 0.0;
    final tgtFps = tel?.targetFps ?? (fps == 0 ? 60 : fps);
    final tgtFpsStr = tgtFps >= 999 ? s.fpsMaxShort : '$tgtFps';
    final rttMs = tel?.rttMs ?? 0;

    final qualityText = (tel != null && tel.width > 0)
        ? formatVideoQualityLabel(
            s,
            tel.width,
            isPolicyOriginal: tel.policyWidth == 0,
          )
        : formatVideoQualityLabel(s, width);

    final qualityTooltip = (tel != null && tel.width > 0)
        ? '${tel.width}×${tel.height}'
            '${tel.quality > 0 ? ' · Q${tel.quality}' : ''}'
            '${tel.lastFrameKb > 0 ? ' · ${tel.lastFrameKb}KB' : ''}'
        : qualityText;

    final stratStr = (tel != null && tel.strategyLabel.isNotEmpty)
        ? tel.strategyLabel
        : ((fps == 0 && width < 0) ? s.presetAuto : s.strategyManual);

    final goodCut =
        (tgtFps > 0 && tgtFps < 30) ? (tgtFps * 0.78).clamp(1.0, 24.0) : 24.0;
    final warnCut =
        (tgtFps > 0 && tgtFps < 30) ? (tgtFps * 0.45).clamp(1.0, 12.0) : 12.0;
    final fpsColor = fpsVal >= goodCut || !active || fpsVal == 0
        ? p.success
        : (fpsVal >= warnCut ? p.warning : p.danger);
    final rttColor =
        rttMs <= 20 ? p.success : (rttMs <= 60 ? p.warning : p.danger);

    final fpsOptions = <int>[0, 5, 10, 15, 30, 60, 120, 240, 999];
    if (!fpsOptions.contains(fps)) fpsOptions.add(fps);

    final widthOptions = <int>[-1, 640, 854, 1280, 1920, 2560, 3840, 0];
    if (!widthOptions.contains(width)) widthOptions.add(width);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 1. Live 4-Metric Telemetry Strip (FPS · Latency · Intuitive Video Quality · Strategy)
        if (active) ...[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: p.recessed,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: p.brand.withValues(alpha: 0.35)),
            ),
            child: Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                _metricTile(
                  p: p,
                  icon: Icons.speed_rounded,
                  label: s.metricFps,
                  value: '${fpsVal.toStringAsFixed(1)} / $tgtFpsStr fps',
                  color: fpsColor,
                ),
                _metricTile(
                  p: p,
                  icon: Icons.network_ping_rounded,
                  label: s.metricLatency,
                  value: '$rttMs ms',
                  color: rttColor,
                ),
                Tooltip(
                  message: qualityTooltip,
                  child: _metricTile(
                    p: p,
                    icon: Icons.hd_rounded,
                    label: s.metricQuality,
                    value: qualityText,
                    color: p.inkPrimary,
                  ),
                ),
                _metricTile(
                  p: p,
                  icon: Icons.swap_vert_rounded,
                  label: s.metricSpeed,
                  value: formatByteRate(tel?.bytesPerSec ?? 0),
                  color: p.inkPrimary,
                ),
                _metricTile(
                  p: p,
                  icon: Icons.data_usage_rounded,
                  label: s.metricTraffic,
                  value: formatTrafficBytes(tel?.totalBytes ?? 0),
                  color: p.inkSecondary,
                ),
                _metricTile(
                  p: p,
                  icon: Icons.auto_awesome_rounded,
                  label: s.metricStrategy,
                  value: stratStr,
                  color: p.brand,
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],

        // 2. Quick Strategy Presets (Live-clickable anytime!)
        Row(
          children: [
            Icon(Icons.tune_rounded, size: 15, color: p.brand),
            const SizedBox(width: 6),
            Text(
              s.livePolicyTitle,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: p.inkSecondary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ChoiceChip(
              label: Text(s.presetAuto),
              selected: fps == 0 && width < 0,
              onSelected: (_) => onPreset('auto'),
            ),
            ChoiceChip(
              label: Text(s.presetOriginal),
              selected: fps == 60 && width == 0,
              onSelected: (_) => onPreset('original'),
            ),
            ChoiceChip(
              label: Text(s.presetHighFps),
              selected: fps == 120 && width == 1920,
              onSelected: (_) => onPreset('high_fps'),
            ),
            ChoiceChip(
              label: Text(s.presetEco),
              selected: fps == 30 && width == 854,
              onSelected: (_) => onPreset('eco'),
            ),
          ],
        ),
        const SizedBox(height: 10),

        // 3. Clean 2-Selector Row: Video Quality (360p–4K/原画) + Target FPS
        Wrap(
          spacing: 10,
          runSpacing: 10,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _styledDropdown(
              p: p,
              highlight: width < 0,
              child: DropdownButton<int>(
                value: width,
                isDense: true,
                underline: const SizedBox.shrink(),
                borderRadius: BorderRadius.circular(10),
                items: [
                  for (final w in widthOptions)
                    DropdownMenuItem(
                      value: w,
                      child: Text(formatVideoQualityLabel(s, w)),
                    ),
                ],
                onChanged: (v) => onWidthChanged(v ?? -1),
              ),
            ),
            _styledDropdown(
              p: p,
              highlight: fps == 0,
              child: DropdownButton<int>(
                value: fps,
                isDense: true,
                underline: const SizedBox.shrink(),
                borderRadius: BorderRadius.circular(10),
                items: [
                  for (final v in fpsOptions)
                    DropdownMenuItem(
                      value: v,
                      child: Text(
                        v == 0
                            ? s.fpsAuto
                            : (v >= 999 ? s.fpsUnlimited : '$v fps'),
                      ),
                    ),
                ],
                onChanged: (v) => onFpsChanged(v ?? 0),
              ),
            ),
          ],
        ),
        if (fps == 0 || width < 0) ...[
          const SizedBox(height: 10),
          QAlertBanner(
            tone: QAlertTone.info,
            icon: Icons.auto_awesome_rounded,
            message: s.autoAbrHint,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            borderRadius: 10,
          ),
        ],
      ],
    );
  }

  Widget _styledDropdown({
    required QlinkPalette p,
    required bool highlight,
    required Widget child,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
      decoration: BoxDecoration(
        color: highlight ? p.brandSoft : p.recessed,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: highlight ? p.brand.withValues(alpha: 0.45) : p.border,
        ),
      ),
      child: child,
    );
  }

  Widget _metricTile({
    required QlinkPalette p,
    required IconData icon,
    required String label,
    required String value,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: p.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 6),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: TextStyle(fontSize: 10.5, color: p.inkMuted),
              ),
              Text(
                value,
                style: QlinkFonts.mono(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: color,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
