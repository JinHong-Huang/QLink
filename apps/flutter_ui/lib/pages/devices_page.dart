import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../bridge.dart';
import '../device_store.dart';
import '../l10n/l10n.dart';
import '../theme.dart';
import '../widgets.dart';
import '../widgets/device_card.dart';

/// Dedicated 「设备列表」 Tab:
/// - Live Remote Control & Screen Presentation strategy banners (auto-dismiss on outside tap)
/// - 3-state Remote Device Card wall with OS computer icons
/// - Bottom-right Floating Action Button: `+ 新增远程设备`
/// - Top-right `⋮` menu WITHOUT "新增连接设备" (Present / Refresh / Scan LAN / Search & Filter / Logs)
class DevicesPage extends StatefulWidget {
  final bool busy;
  final String? activeBadge;
  final List<String> phases;
  final String consoleLog;
  final List<DiscoveredPeer> lanPeers;

  final List<RemoteDevice> savedDevices;
  final bool refreshingAll;
  final String? controllingTarget;
  final VoidCallback onRefreshAllDevices;
  final VoidCallback onAddConnectDevice;
  final ValueChanged<RemoteDevice> onControlDevice;
  final ValueChanged<RemoteDevice> onSpeedTestDevice;
  final ValueChanged<RemoteDevice> onUpdatePinDevice;
  final ValueChanged<RemoteDevice> onFilesDevice;
  final ValueChanged<RemoteDevice> onTerminalDevice;
  final ValueChanged<RemoteDevice> onClipboardDevice;
  final ValueChanged<RemoteDevice> onPresentDevice;
  final ValueChanged<RemoteDevice> onTogglePinDevice;
  final ValueChanged<RemoteDevice> onEditDevice;
  final ValueChanged<RemoteDevice> onDeleteDevice;

  // Live Remote Control Telemetry & Strategy
  final VoidCallback onStopControl;
  final bool controlling;
  final String? controlUrl;
  final LiveTelemetry? controlTelemetry;
  final int controlFps;
  final int controlWidth;
  final ValueChanged<String> onControlPreset;
  final ValueChanged<int> onControlFpsChanged;
  final ValueChanged<int> onControlWidthChanged;

  // Screen Presentation
  final VoidCallback onOpenPresentation;
  final VoidCallback onStopPresentation;
  final bool presenting;
  final int presentTargetCount;
  final LiveTelemetry? presentTelemetry;
  final int presentFps;
  final int presentWidth;
  final ValueChanged<String> onPresentPreset;
  final ValueChanged<int> onPresentFpsChanged;
  final ValueChanged<int> onPresentWidthChanged;

  // LAN Discovery
  final VoidCallback onScanLan;
  final ValueChanged<DiscoveredPeer> onSelectLanPeer;

  const DevicesPage({
    super.key,
    required this.busy,
    required this.activeBadge,
    required this.phases,
    required this.consoleLog,
    required this.lanPeers,
    required this.savedDevices,
    required this.refreshingAll,
    required this.controllingTarget,
    required this.onRefreshAllDevices,
    required this.onAddConnectDevice,
    required this.onControlDevice,
    required this.onSpeedTestDevice,
    required this.onUpdatePinDevice,
    required this.onFilesDevice,
    required this.onTerminalDevice,
    required this.onClipboardDevice,
    required this.onPresentDevice,
    required this.onTogglePinDevice,
    required this.onEditDevice,
    required this.onDeleteDevice,
    required this.onStopControl,
    required this.controlling,
    required this.controlUrl,
    required this.controlTelemetry,
    required this.controlFps,
    required this.controlWidth,
    required this.onControlPreset,
    required this.onControlFpsChanged,
    required this.onControlWidthChanged,
    required this.onOpenPresentation,
    required this.onStopPresentation,
    required this.presenting,
    required this.presentTargetCount,
    required this.presentTelemetry,
    required this.presentFps,
    required this.presentWidth,
    required this.onPresentPreset,
    required this.onPresentFpsChanged,
    required this.onPresentWidthChanged,
    required this.onScanLan,
    required this.onSelectLanPeer,
  });

  @override
  State<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends State<DevicesPage> {
  final _searchCtrl = TextEditingController();
  bool _showSearchFilter = false;
  bool _showLiveStrategy = false;
  bool _showPresentStrategy = false;
  int _filterTab = 0; // 0=All, 1=Online, 2=LAN Discovered
  String? _selectedGroup;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  bool get _hasActiveFilter =>
      _searchCtrl.text.trim().isNotEmpty ||
      _filterTab != 0 ||
      _selectedGroup != null;

  void _copy(BuildContext context, String text) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('${context.l10n.copiedToast}: $text')),
    );
  }

  void _showConnectionLogsDialog(BuildContext context) {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.timeline_rounded, size: 19, color: p.brand),
            const SizedBox(width: 8),
            Text(s.sectionLinkTrace),
          ],
        ),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: p.recessed,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.phases.isNotEmpty) ...[
                    for (final ph in widget.phases)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 3),
                        child: Text(
                          ph,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12,
                            color: p.brand,
                          ),
                        ),
                      ),
                    Divider(height: 16, color: p.border),
                  ],
                  SelectableText(
                    widget.consoleLog,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      color: p.inkPrimary,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.btnClose),
          ),
        ],
      ),
    );
  }

  List<String> _allGroups() {
    final set = <String>{};
    for (final d in widget.savedDevices) {
      final g = d.group.trim();
      if (g.isNotEmpty) set.add(g);
    }
    return set.toList()..sort();
  }

  List<RemoteDevice> _filteredDevices() {
    final q = _searchCtrl.text.trim().toLowerCase();
    return widget.savedDevices.where((d) {
      if (_filterTab == 1 && d.onlineState != DeviceOnlineState.online) {
        return false;
      }
      if (_selectedGroup != null && d.group.trim() != _selectedGroup) {
        return false;
      }
      if (q.isEmpty) return true;
      return d.displayTitle.toLowerCase().contains(q) ||
          d.hostname.toLowerCase().contains(q) ||
          d.remark.toLowerCase().contains(q) ||
          d.notes.toLowerCase().contains(q) ||
          d.address.toLowerCase().contains(q) ||
          d.deviceId.toLowerCase().contains(q) ||
          d.group.toLowerCase().contains(q);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final p = QlinkPalette.of(context);
    final s = context.l10n;

    return Scaffold(
      backgroundColor: Colors.transparent,
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('fab_add_device'),
        backgroundColor: p.brand,
        foregroundColor: Colors.white,
        onPressed: widget.onAddConnectDevice,
        icon: const Icon(Icons.add_rounded, size: 20),
        label: Text(
          s.fabAddDevice,
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 96),
        children: [
          QPageHeader(
            title: s.devicesPageTitle,
            subtitle: s.devicesPageSubtitle,
            trailing: widget.activeBadge != null
                ? QStatusPill(
                    label: widget.activeBadge!,
                    foreground: p.success,
                    background: p.successSoft,
                    dot: true,
                  )
                : null,
          ),
          if (widget.presenting) ...[
            _buildLivePresentStrip(p),
            const SizedBox(height: 14),
          ],
          if (widget.controlling) ...[
            _buildLiveControlStrip(p),
            const SizedBox(height: 14),
          ],
          _buildDevicesSection(context, p),
        ],
      ),
    );
  }

  Widget _buildLivePresentStrip(QlinkPalette p) {
    final s = context.l10n;
    final tel = widget.presentTelemetry;
    final qualStr = (tel != null && tel.width > 0)
        ? formatVideoQualityLabel(
            s,
            tel.width,
            isPolicyOriginal: tel.policyWidth == 0,
          )
        : formatVideoQualityLabel(s, widget.presentWidth);
    final summary = tel != null
        ? '${tel.actualFps.toStringAsFixed(1)} fps · ${tel.rttMs} ms · $qualStr · ${formatByteRate(tel.bytesPerSec)} · ${formatTrafficBytes(tel.totalBytes)} · ${tel.strategyLabel}'
        : s.presentTargetsCount(widget.presentTargetCount);

    return TapRegion(
      onTapOutside: (_) {
        if (_showPresentStrategy && (ModalRoute.of(context)?.isCurrent ?? true)) {
          setState(() => _showPresentStrategy = false);
        }
      },
      child: QCard(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(color: p.danger, shape: BoxShape.circle),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${s.sectionLivePresent} (${widget.presentTargetCount})',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: p.inkPrimary,
                        ),
                      ),
                      Text(
                        summary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          color: p.inkSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () =>
                      setState(() => _showPresentStrategy = !_showPresentStrategy),
                  icon: Icon(
                    _showPresentStrategy
                        ? Icons.expand_less_rounded
                        : Icons.tune_rounded,
                    size: 15,
                  ),
                  label: Text(s.btnTuneStrategy, style: const TextStyle(fontSize: 12)),
                ),
                const SizedBox(width: 6),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: widget.onOpenPresentation,
                  child: Text(s.btnExpandPanel, style: const TextStyle(fontSize: 12)),
                ),
                const SizedBox(width: 6),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: p.danger,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: widget.onStopPresentation,
                  child: Text(s.btnStopPresent, style: const TextStyle(fontSize: 12)),
                ),
              ],
            ),
            if (_showPresentStrategy) ...[
              const SizedBox(height: 12),
              QLiveStrategyPanel(
                active: widget.presenting,
                telemetry: widget.presentTelemetry,
                fps: widget.presentFps,
                width: widget.presentWidth,
                onPreset: widget.onPresentPreset,
                onFpsChanged: widget.onPresentFpsChanged,
                onWidthChanged: widget.onPresentWidthChanged,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildLiveControlStrip(QlinkPalette p) {
    final s = context.l10n;
    final tel = widget.controlTelemetry;
    final qualStr = (tel != null && tel.width > 0)
        ? formatVideoQualityLabel(
            s,
            tel.width,
            isPolicyOriginal: tel.policyWidth == 0,
          )
        : formatVideoQualityLabel(s, widget.controlWidth);
    final summary = tel != null
        ? '${tel.actualFps.toStringAsFixed(1)} fps · ${tel.rttMs} ms · $qualStr · ${formatByteRate(tel.bytesPerSec)} · ${formatTrafficBytes(tel.totalBytes)} · ${tel.strategyLabel}'
        : (widget.controllingTarget ?? '');

    return TapRegion(
      onTapOutside: (_) {
        if (_showLiveStrategy && (ModalRoute.of(context)?.isCurrent ?? true)) {
          setState(() => _showLiveStrategy = false);
        }
      },
      child: QCard(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: p.success,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.sectionLiveControl,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: p.inkPrimary,
                        ),
                      ),
                      if (summary.isNotEmpty)
                        Text(
                          summary,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11.5,
                            color: p.inkSecondary,
                          ),
                        ),
                    ],
                  ),
                ),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 7,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () =>
                      setState(() => _showLiveStrategy = !_showLiveStrategy),
                  icon: Icon(
                    _showLiveStrategy
                        ? Icons.expand_less_rounded
                        : Icons.tune_rounded,
                    size: 15,
                  ),
                  label: Text(
                    s.btnTuneStrategy,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: p.danger,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 7,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: widget.onStopControl,
                  child: Text(
                    s.btnStopControl,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
            if (_showLiveStrategy) ...[
              const SizedBox(height: 12),
              QLiveStrategyPanel(
                active: widget.controlling,
                telemetry: widget.controlTelemetry,
                fps: widget.controlFps,
                width: widget.controlWidth,
                onPreset: widget.onControlPreset,
                onFpsChanged: widget.onControlFpsChanged,
                onWidthChanged: widget.onControlWidthChanged,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDevicesSection(BuildContext context, QlinkPalette p) {
    final s = context.l10n;
    final onlineCount = widget.savedDevices
        .where((d) => d.onlineState == DeviceOnlineState.online)
        .length;
    final groups = _allGroups();
    final filtered = _filteredDevices();

    return QCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: p.brand.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(Icons.devices_other_rounded, size: 17, color: p.brand),
              ),
              const SizedBox(width: 10),
              Text(
                s.sectionSavedDevices,
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: p.inkPrimary,
                ),
              ),
              if (widget.savedDevices.isNotEmpty) ...[
                const SizedBox(width: 10),
                QStatusPill(
                  label: s.onlineCount(onlineCount),
                  foreground: onlineCount > 0 ? p.success : p.inkMuted,
                  background: onlineCount > 0 ? p.successSoft : p.recessed,
                  dot: onlineCount > 0,
                ),
              ],
              if (widget.refreshingAll) ...[
                const SizedBox(width: 10),
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2, color: p.brand),
                ),
              ],
              const Spacer(),
              // Top-right `⋮` menu (Add Device moved to bottom-right FAB!)
              PopupMenuButton<String>(
                key: const ValueKey('devices_more_menu'),
                icon: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Icon(
                      Icons.more_vert_rounded,
                      size: 20,
                      color: _hasActiveFilter ? p.brand : p.inkPrimary,
                    ),
                    if (_hasActiveFilter)
                      Positioned(
                        right: -1,
                        top: -1,
                        child: Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: p.brand,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                  ],
                ),
                onSelected: (v) {
                  switch (v) {
                    case 'present':
                      widget.onOpenPresentation();
                    case 'refresh_all':
                      widget.onRefreshAllDevices();
                    case 'scan_lan':
                      setState(() {
                        _showSearchFilter = true;
                        _filterTab = 2;
                        _selectedGroup = null;
                      });
                      widget.onScanLan();
                    case 'toggle_filter':
                      setState(() {
                        if (_showSearchFilter && _hasActiveFilter) {
                          _searchCtrl.clear();
                          _filterTab = 0;
                          _selectedGroup = null;
                          _showSearchFilter = false;
                        } else {
                          _showSearchFilter = !_showSearchFilter;
                        }
                      });
                    case 'view_logs':
                      _showConnectionLogsDialog(context);
                  }
                },
                itemBuilder: (_) => [
                  PopupMenuItem(
                    value: 'present',
                    child: _menuRow(
                      Icons.cast_for_education_rounded,
                      s.navPresent,
                      widget.presenting ? p.danger : p.inkPrimary,
                      bold: widget.presenting,
                    ),
                  ),
                  PopupMenuItem(
                    value: 'refresh_all',
                    enabled: !widget.refreshingAll && widget.savedDevices.isNotEmpty,
                    child: _menuRow(
                      Icons.refresh_rounded,
                      s.btnRefreshAll,
                      p.inkPrimary,
                    ),
                  ),
                  PopupMenuItem(
                    value: 'scan_lan',
                    child: _menuRow(
                      Icons.radar_rounded,
                      s.btnScanLan,
                      p.inkPrimary,
                    ),
                  ),
                  const PopupMenuDivider(),
                  PopupMenuItem(
                    value: 'toggle_filter',
                    child: _menuRow(
                      Icons.search_rounded,
                      s.menuSearchFilter,
                      (_showSearchFilter || _hasActiveFilter)
                          ? p.brand
                          : p.inkPrimary,
                    ),
                  ),
                  PopupMenuItem(
                    value: 'view_logs',
                    child: _menuRow(
                      Icons.timeline_rounded,
                      s.menuViewLogs,
                      p.inkSecondary,
                    ),
                  ),
                ],
              ),
            ],
          ),

          // Collapsible Search & Filter Drawer
          if (_showSearchFilter) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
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
                      Expanded(
                        child: TextField(
                          controller: _searchCtrl,
                          onChanged: (_) => setState(() {}),
                          decoration: InputDecoration(
                            isDense: true,
                            hintText: s.hintSearchDevice,
                            prefixIcon: Icon(
                              Icons.search_rounded,
                              size: 17,
                              color: p.inkMuted,
                            ),
                            suffixIcon: _searchCtrl.text.isNotEmpty
                                ? IconButton(
                                    icon: const Icon(Icons.clear_rounded, size: 15),
                                    onPressed: () =>
                                        setState(() => _searchCtrl.clear()),
                                  )
                                : null,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: () => setState(() {
                          _searchCtrl.clear();
                          _filterTab = 0;
                          _selectedGroup = null;
                          _showSearchFilter = false;
                        }),
                        icon: Icon(Icons.close_rounded, size: 18, color: p.inkMuted),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      ChoiceChip(
                        label: Text('${s.filterAll} (${widget.savedDevices.length})'),
                        selected: _filterTab == 0 && _selectedGroup == null,
                        onSelected: (_) => setState(() {
                          _filterTab = 0;
                          _selectedGroup = null;
                        }),
                      ),
                      ChoiceChip(
                        label: Text('${s.filterOnline} ($onlineCount)'),
                        selected: _filterTab == 1,
                        onSelected: (_) => setState(() {
                          _filterTab = 1;
                          _selectedGroup = null;
                        }),
                      ),
                      ChoiceChip(
                        label: Text('${s.filterLan} (${widget.lanPeers.length})'),
                        selected: _filterTab == 2,
                        onSelected: (_) => setState(() {
                          _filterTab = 2;
                          _selectedGroup = null;
                        }),
                      ),
                      for (final g in groups)
                        ChoiceChip(
                          label: Text('#$g'),
                          selected: _filterTab == 0 && _selectedGroup == g,
                          onSelected: (_) => setState(() {
                            _filterTab = 0;
                            _selectedGroup = _selectedGroup == g ? null : g;
                          }),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],

          const SizedBox(height: 16),

          if (_filterTab == 2)
            _buildLanDiscoveredGrid(p)
          else if (widget.savedDevices.isEmpty)
            _buildEmptyDevicesGuide(p)
          else if (filtered.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: p.recessed,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.border),
              ),
              child: Text(
                s.emptyFilteredDevices,
                style: TextStyle(fontSize: 13, color: p.inkSecondary),
              ),
            )
          else
            LayoutBuilder(
              builder: (context, box) {
                final cols = box.maxWidth >= 980 ? 3 : (box.maxWidth >= 640 ? 2 : 1);
                const spacing = 12.0;
                final cardWidth = (box.maxWidth - spacing * (cols - 1)) / cols;
                return Wrap(
                  spacing: spacing,
                  runSpacing: spacing,
                  children: [
                    for (final dev in filtered)
                      SizedBox(
                        width: cardWidth,
                        child: RemoteDeviceCard(
                          device: dev,
                          isControlling: widget.controlling &&
                              (widget.controllingTarget == dev.connectTarget ||
                                  widget.controllingTarget == dev.deviceId ||
                                  widget.controllingTarget == dev.address),
                          onControl: () => widget.onControlDevice(dev),
                          onSpeedTest: () => widget.onSpeedTestDevice(dev),
                          onUpdatePin: () => widget.onUpdatePinDevice(dev),
                          onFiles: () => widget.onFilesDevice(dev),
                          onTerminal: () => widget.onTerminalDevice(dev),
                          onClipboard: () => widget.onClipboardDevice(dev),
                          onPresent: () => widget.onPresentDevice(dev),
                          onTogglePin: () => widget.onTogglePinDevice(dev),
                          onEdit: () => widget.onEditDevice(dev),
                          onDelete: () => widget.onDeleteDevice(dev),
                          onCopyText: (txt) => _copy(context, txt),
                        ),
                      ),
                  ],
                );
              },
            ),
        ],
      ),
    );
  }

  Widget _buildEmptyDevicesGuide(QlinkPalette p) {
    final s = context.l10n;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 36),
      decoration: BoxDecoration(
        color: p.recessed,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.border),
      ),
      child: Column(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: p.brandSoft,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Icon(Icons.devices_rounded, size: 26, color: p.brand),
          ),
          const SizedBox(height: 14),
          Text(
            s.emptyDevicesTitle,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: p.inkPrimary,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            s.emptyDevicesSubtitle,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: p.inkSecondary),
          ),
          const SizedBox(height: 18),
          OutlinedButton.icon(
            onPressed: widget.busy
                ? null
                : () {
                    setState(() {
                      _showSearchFilter = true;
                      _filterTab = 2;
                    });
                    widget.onScanLan();
                  },
            icon: const Icon(Icons.radar_rounded, size: 16),
            label: Text(s.btnScanLan),
          ),
        ],
      ),
    );
  }

  Widget _buildLanDiscoveredGrid(QlinkPalette p) {
    final s = context.l10n;
    if (widget.lanPeers.isEmpty) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: p.recessed,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: p.border),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                s.emptyLanDevices,
                style: TextStyle(fontSize: 13, color: p.inkSecondary),
              ),
            ),
            const SizedBox(width: 12),
            OutlinedButton.icon(
              onPressed: widget.busy ? null : widget.onScanLan,
              icon: const Icon(Icons.radar_rounded, size: 15),
              label: Text(s.btnScanLan),
            ),
          ],
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, box) {
        final cols = box.maxWidth >= 600 ? 2 : 1;
        const spacing = 12.0;
        final w = (box.maxWidth - spacing * (cols - 1)) / cols;
        return Wrap(
          spacing: spacing,
          runSpacing: spacing,
          children: [
            for (final peer in widget.lanPeers)
              SizedBox(
                width: w,
                child: Container(
                  padding: const EdgeInsets.all(14),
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
                            osType: peer.osType,
                            active: false,
                            size: 32,
                          ),
                          const SizedBox(width: 9),
                          Expanded(
                            child: Text(
                              peer.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                color: p.inkPrimary,
                              ),
                            ),
                          ),
                          QStatusPill(
                            label: s.routeLan,
                            foreground: p.success,
                            background: p.successSoft,
                            dot: true,
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '${peer.address} · ID ${peer.deviceId}',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          color: p.inkSecondary,
                        ),
                      ),
                      const SizedBox(height: 10),
                      FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 7,
                          ),
                          minimumSize: Size.zero,
                        ),
                        onPressed: () {
                          setState(() {
                            _filterTab = 0;
                            _showSearchFilter = false;
                          });
                          widget.onSelectLanPeer(peer);
                        },
                        icon: const Icon(Icons.bolt_rounded, size: 15),
                        label: Text(s.btnSaveCard),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _menuRow(IconData icon, String label, Color color, {bool bold = false}) {
    return Row(
      children: [
        Icon(icon, size: 17, color: color),
        const SizedBox(width: 10),
        Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
            color: color,
          ),
        ),
      ],
    );
  }
}
