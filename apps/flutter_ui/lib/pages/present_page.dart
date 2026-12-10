import 'package:material_ui/material_ui.dart';

import '../bridge.dart';
import '../l10n/l10n.dart';
import '../theme.dart';
import '../widgets.dart';

class PresentTargetOption {
  final String addressOrId;
  final String label;
  final String subtitle;

  const PresentTargetOption({
    required this.addressOrId,
    required this.label,
    required this.subtitle,
  });
}

class PresentPage extends StatelessWidget {
  final PresentMode mode;
  final ValueChanged<PresentMode> onModeChanged;
  final bool multiSelectSources;
  final ValueChanged<bool> onMultiSelectSourcesChanged;
  final Set<String> selectedSources;
  final ValueChanged<String> onToggleSource;
  final bool multiSelectTargets;
  final ValueChanged<bool> onMultiSelectTargetsChanged;
  final List<PresentTargetOption> allTargets;
  final Set<String> selectedTargets;
  final ValueChanged<String> onToggleTarget;
  final VoidCallback onSelectAllOrClear;
  final VoidCallback onScanLan;
  final TextEditingController addTargetCtrl;
  final VoidCallback onAddTarget;
  final TextEditingController presenterNameCtrl;
  final int fps;
  final ValueChanged<int> onFpsChanged;
  final int width;
  final ValueChanged<int> onWidthChanged;
  final ValueChanged<String> onPreset;
  final LiveTelemetry? telemetry;
  final bool useMulticast;
  final ValueChanged<bool> onMulticastChanged;
  final bool openPreview;
  final ValueChanged<bool> onOpenPreviewChanged;
  final bool presenting;
  final VoidCallback onStart;
  final VoidCallback onStop;
  final String? previewUrl;
  final List<String> logs;
  final VoidCallback? onClose;

  const PresentPage({
    super.key,
    required this.mode,
    required this.onModeChanged,
    required this.multiSelectSources,
    required this.onMultiSelectSourcesChanged,
    required this.selectedSources,
    required this.onToggleSource,
    required this.multiSelectTargets,
    required this.onMultiSelectTargetsChanged,
    required this.allTargets,
    required this.selectedTargets,
    required this.onToggleTarget,
    required this.onSelectAllOrClear,
    required this.onScanLan,
    required this.addTargetCtrl,
    required this.onAddTarget,
    required this.presenterNameCtrl,
    required this.fps,
    required this.onFpsChanged,
    required this.width,
    required this.onWidthChanged,
    required this.onPreset,
    required this.telemetry,
    required this.useMulticast,
    required this.onMulticastChanged,
    required this.openPreview,
    required this.onOpenPreviewChanged,
    required this.presenting,
    required this.onStart,
    required this.onStop,
    required this.previewUrl,
    required this.logs,
    this.onClose,
  });

  List<(String, String)> _sources(AppLocalizations s) => [
    ('screen:0', s.sourcePrimaryScreen),
    ('screen:1', s.sourceSecondaryScreen),
    ('synthetic', s.sourceSyntheticPattern),
  ];

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final p = QlinkPalette.of(context);

    final bodyList = ListView(
      padding: EdgeInsets.fromLTRB(24, onClose != null ? 16 : 24, 24, 24),
      children: [
        if (onClose == null)
          QPageHeader(
            title: s.presentTitle,
            subtitle: s.presentSubtitle,
            trailing: presenting
                ? QStatusPill(
                    label: '${s.statusPresenting} · ${selectedTargets.length}',
                    foreground: p.danger,
                    background: p.dangerSoft,
                    dot: true,
                  )
                : null,
          ),
        // 1. Visual Mode Selector Cards (Windowed vs Fullscreen Locked)
        QCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              QSectionHeader(
                icon: Icons.cast_for_education_rounded,
                title: s.presentStepMode,
              ),
              const SizedBox(height: 14),
              LayoutBuilder(
                builder: (context, box) {
                  final stack = box.maxWidth < 560;
                  final winCard = QSelectableCard(
                    selected: mode == PresentMode.windowed,
                    icon: Icons.picture_in_picture_alt_rounded,
                    title: s.modeWindowedTitle,
                    description: s.modeWindowedDesc,
                    activeColor: p.brand,
                    onTap: presenting
                        ? null
                        : () => onModeChanged(PresentMode.windowed),
                  );
                  final fsCard = QSelectableCard(
                    selected: mode == PresentMode.fullscreen,
                    icon: Icons.fullscreen_rounded,
                    title: s.modeFullscreenTitle,
                    description: s.modeFullscreenDesc,
                    activeColor: p.danger,
                    onTap: presenting
                        ? null
                        : () => onModeChanged(PresentMode.fullscreen),
                  );
                  if (stack) {
                    return Column(
                      children: [winCard, const SizedBox(height: 12), fsCard],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: winCard),
                      const SizedBox(width: 14),
                      Expanded(child: fsCard),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        // 2. Sources & Targets
        QCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              QSectionHeader(
                icon: Icons.monitor_rounded,
                title: s.presentStepSources,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      s.multiStitch,
                      style: TextStyle(fontSize: 12, color: p.inkSecondary),
                    ),
                    const SizedBox(width: 6),
                    Switch.adaptive(
                      value: multiSelectSources,
                      onChanged: presenting ? null : onMultiSelectSourcesChanged,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final (spec, label) in _sources(s))
                    FilterChip(
                      selected: selectedSources.contains(spec),
                      label: Text(label),
                      onSelected:
                          presenting ? null : (_) => onToggleSource(spec),
                    ),
                ],
              ),
              Divider(height: 28, color: p.border),
              QSectionHeader(
                icon: Icons.groups_rounded,
                title:
                    '${s.presentStepTargets} (${selectedTargets.length}/${allTargets.length})',
                accent: p.success,
                trailing: Wrap(
                  spacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    ChoiceChip(
                      label: Text(s.singleSelect),
                      selected: !multiSelectTargets,
                      onSelected: presenting
                          ? null
                          : (_) => onMultiSelectTargetsChanged(false),
                    ),
                    ChoiceChip(
                      label: Text(s.multiSelect),
                      selected: multiSelectTargets,
                      onSelected: presenting
                          ? null
                          : (_) => onMultiSelectTargetsChanged(true),
                    ),
                    if (multiSelectTargets)
                      TextButton(
                        onPressed: presenting ? null : onSelectAllOrClear,
                        child: Text(
                          selectedTargets.length == allTargets.length
                              ? s.clearAll
                              : s.selectAll,
                        ),
                      ),
                    OutlinedButton.icon(
                      onPressed: presenting ? null : onScanLan,
                      icon: const Icon(Icons.radar_rounded, size: 15),
                      label: Text(s.btnScanLan),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: addTargetCtrl,
                      enabled: !presenting,
                      decoration: InputDecoration(
                        hintText: s.hintAddTarget,
                        prefixIcon: const Icon(Icons.add_circle_outline, size: 18),
                      ),
                      onSubmitted: (_) => onAddTarget(),
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.tonal(
                    onPressed: presenting ? null : onAddTarget,
                    child: Text(s.btnAdd),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              for (final t in allTargets)
                Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  decoration: BoxDecoration(
                    color: selectedTargets.contains(t.addressOrId)
                        ? p.brandSoft
                        : p.recessed,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: selectedTargets.contains(t.addressOrId)
                          ? p.brand.withValues(alpha: 0.45)
                          : p.border,
                    ),
                  ),
                  child: Material(
                    type: MaterialType.transparency,
                    child: CheckboxListTile(
                      dense: true,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: selectedTargets.contains(t.addressOrId),
                      onChanged: presenting
                          ? null
                          : (_) => onToggleTarget(t.addressOrId),
                      title: Text(
                        t.label,
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: p.inkPrimary,
                        ),
                      ),
                      subtitle: Text(
                        t.subtitle,
                        style: TextStyle(fontSize: 12, color: p.inkSecondary),
                      ),
                    ),
                  ),
                ),
              Divider(height: 28, color: p.border),
              Wrap(
                spacing: 12,
                runSpacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SizedBox(
                    width: 170,
                    child: TextField(
                      controller: presenterNameCtrl,
                      enabled: !presenting,
                      decoration: InputDecoration(
                        labelText: s.labelPresenterName,
                      ),
                    ),
                  ),
                  FilterChip(
                    label: Text(s.optMulticast),
                    selected: useMulticast,
                    onSelected: presenting ? null : onMulticastChanged,
                  ),
                  FilterChip(
                    label: Text(s.optTeacherPreview),
                    selected: openPreview,
                    onSelected: presenting ? null : onOpenPreviewChanged,
                  ),
                ],
              ),
              const SizedBox(height: 14),
              QLiveStrategyPanel(
                active: presenting,
                telemetry: telemetry,
                fps: fps,
                width: width,
                onPreset: onPreset,
                onFpsChanged: onFpsChanged,
                onWidthChanged: onWidthChanged,
              ),
              const SizedBox(height: 18),
              Wrap(
                spacing: 14,
                runSpacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (!presenting)
                    FilledButton.icon(
                      onPressed: onStart,
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: Text(
                        '${s.btnStartPresent} (${selectedTargets.length})',
                      ),
                    )
                  else
                    FilledButton.icon(
                      style: FilledButton.styleFrom(backgroundColor: p.danger),
                      onPressed: onStop,
                      icon: const Icon(Icons.stop_rounded),
                      label: Text(s.btnStopPresent),
                    ),
                  if (previewUrl != null)
                    SelectableText(
                      previewUrl!,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                        color: p.brand,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        QCard(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              QSectionHeader(
                icon: Icons.article_outlined,
                title: s.presentLogs,
                accent: p.inkSecondary,
              ),
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: p.recessed,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: p.border),
                ),
                child: SelectableText(
                  logs.isEmpty ? '—' : logs.join('\n'),
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: p.inkPrimary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );

    if (onClose == null) return bodyList;

    return Column(
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(22, 16, 14, 14),
          decoration: BoxDecoration(
            color: p.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
            border: Border(bottom: BorderSide(color: p.border)),
          ),
          child: Row(
            children: [
              Icon(Icons.cast_for_education_rounded, size: 20, color: p.brand),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.presentTitle,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: p.inkPrimary,
                      ),
                    ),
                    Text(
                      s.presentSubtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: p.inkSecondary),
                    ),
                  ],
                ),
              ),
              if (presenting) ...[
                QStatusPill(
                  label: '${s.statusPresenting} · ${selectedTargets.length}',
                  foreground: p.danger,
                  background: p.dangerSoft,
                  dot: true,
                ),
                const SizedBox(width: 8),
              ],
              IconButton(
                onPressed: onClose,
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
        ),
        Expanded(child: bodyList),
      ],
    );
  }
}
