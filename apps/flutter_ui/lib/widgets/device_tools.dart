import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart';

import '../bridge.dart';
import '../device_store.dart';
import '../l10n/l10n.dart';
import '../theme.dart';
import '../widgets.dart';
import 'device_card.dart';

/// Full-window interactive VT100/xterm-256color SSH/PTY terminal page for standalone OS windows.
/// Type directly with live keystrokes, Tab completion, history, Ctrl+C, colors, vim/top & live PTY resize!
class DeviceTerminalWindowPage extends StatefulWidget {
  final QlinkBridge bridge;
  final SelfHostedSettings settings;
  final RemoteDevice device;
  final ParsedConnectionPin credentials;
  final void Function(PeerMetadata meta)? onPeerConnected;
  final bool autoConnect;

  const DeviceTerminalWindowPage({
    super.key,
    required this.bridge,
    required this.settings,
    required this.device,
    required this.credentials,
    this.onPeerConnected,
    this.autoConnect = true,
  });

  @override
  State<DeviceTerminalWindowPage> createState() =>
      _DeviceTerminalWindowPageState();
}

class _DeviceTerminalWindowPageState extends State<DeviceTerminalWindowPage> {
  late final Terminal _terminal;
  final _termCtrl = TerminalController();
  InteractiveShellSession? _session;
  bool _didAutoConnect = false;
  bool _connecting = false;
  bool _connected = false;
  String? _badge;
  String? _statusMsg;
  double _fontSize = 13.5;

  @override
  void initState() {
    super.initState();
    _terminal = Terminal(maxLines: 10000);
    _terminal.onOutput = (data) {
      _session?.writeInput(data);
    };
    _terminal.onResize = (w, h, pw, ph) {
      _session?.resize(w, h);
    };
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_didAutoConnect) {
      _didAutoConnect = true;
      if (widget.autoConnect) {
        _connect();
      }
    }
  }

  @override
  void dispose() {
    _session?.close();
    _termCtrl.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    final s = context.l10n;
    _session?.close();
    _session = null;
    setState(() {
      _connecting = true;
      _connected = false;
      _statusMsg = s.termConnecting;
    });
    _terminal.write('\x1b[90m[${s.termConnecting}]\x1b[0m\r\n');

    try {
      final cols = _terminal.viewWidth > 0 ? _terminal.viewWidth : 120;
      final rows = _terminal.viewHeight > 0 ? _terminal.viewHeight : 36;
      final sess = await widget.bridge.startInteractiveShell(
        target: widget.device.connectTarget,
        pin: widget.credentials.fullPin,
        certFingerprint: widget.credentials.certFingerprint,
        lanHint: widget.device.lanAddressHint,
        plaintext: widget.device.preferPlaintext,
        settings: widget.settings,
        cols: cols,
        rows: rows,
        onOutput: (chunk) {
          if (!mounted) return;
          if (!_connected) {
            setState(() {
              _connecting = false;
              _connected = true;
              _statusMsg = null;
            });
          }
          _terminal.write(chunk);
        },
        onConnectedBadge: (badge) {
          if (!mounted) return;
          setState(() {
            _connecting = false;
            _connected = true;
            _badge = badge;
            _statusMsg = null;
          });
        },
        onPeerConnected: widget.onPeerConnected,
        onStatusLog: (line) {
          if (!mounted) return;
          if (!_connected) {
            _terminal.write('\x1b[90m$line\x1b[0m\r\n');
          }
        },
        onExit: (code) {
          if (!mounted) return;
          final exitS = context.l10n;
          _terminal.write(
            '\r\n\x1b[33m[${exitS.termDisconnected} (exit=$code)]\x1b[0m\r\n',
          );
          setState(() {
            _connecting = false;
            _connected = false;
            _session = null;
            _statusMsg = '${exitS.termDisconnected} (exit=$code)';
          });
        },
      );
      if (!mounted) {
        sess.close();
        return;
      }
      _session = sess;
    } catch (e) {
      if (!mounted) return;
      _terminal.write('\r\n\x1b[31m[ERR] $e\x1b[0m\r\n');
      setState(() {
        _connecting = false;
        _connected = false;
        _statusMsg = e.toString();
      });
    }
  }

  Future<void> _pasteToTerminal() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    final txt = d?.text;
    if (txt != null && txt.isNotEmpty) {
      _terminal.paste(txt);
    }
  }

  void _copySelection() {
    final sel = _termCtrl.selection;
    if (sel == null) return;
    final text = _terminal.buffer.getText(sel);
    if (text.isNotEmpty) {
      Clipboard.setData(ClipboardData(text: text));
      _termCtrl.clearSelection();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.copiedToast)),
      );
    }
  }

  TerminalTheme _buildTerminalTheme(bool isDark) {
    if (isDark) {
      return const TerminalTheme(
        cursor: Color(0xFF60A5FA),
        selection: Color(0x553B82F6),
        foreground: Color(0xFFE6EDF3),
        background: Color(0xFF0B1120),
        black: Color(0xFF1E293B),
        red: Color(0xFFF87171),
        green: Color(0xFF4ADE80),
        yellow: Color(0xFFFBBF24),
        blue: Color(0xFF60A5FA),
        magenta: Color(0xFFC084FC),
        cyan: Color(0xFF22D3EE),
        white: Color(0xFFE2E8F0),
        brightBlack: Color(0xFF64748B),
        brightRed: Color(0xFFFCA5A5),
        brightGreen: Color(0xFF86EFAC),
        brightYellow: Color(0xFFFDE047),
        brightBlue: Color(0xFF93C5FD),
        brightMagenta: Color(0xFFD8B4FE),
        brightCyan: Color(0xFF67E8F9),
        brightWhite: Color(0xFFFFFFFF),
        searchHitBackground: Color(0x66FBBF24),
        searchHitBackgroundCurrent: Color(0xAAFB923C),
        searchHitForeground: Color(0xFF0F172A),
      );
    }
    return const TerminalTheme(
      cursor: Color(0xFF2563EB),
      selection: Color(0x442563EB),
      foreground: Color(0xFF0F172A),
      background: Color(0xFFFAFBFD),
      black: Color(0xFF1E293B),
      red: Color(0xFFDC2626),
      green: Color(0xFF15803D),
      yellow: Color(0xFFB45309),
      blue: Color(0xFF1D4ED8),
      magenta: Color(0xFF7E22CE),
      cyan: Color(0xFF0E7490),
      white: Color(0xFF64748B),
      brightBlack: Color(0xFF475569),
      brightRed: Color(0xFFEF4444),
      brightGreen: Color(0xFF16A34A),
      brightYellow: Color(0xFFD97706),
      brightBlue: Color(0xFF2563EB),
      brightMagenta: Color(0xFF9333EA),
      brightCyan: Color(0xFF0891B2),
      brightWhite: Color(0xFF0F172A),
      searchHitBackground: Color(0x55FBBF24),
      searchHitBackgroundCurrent: Color(0x99F59E0B),
      searchHitForeground: Color(0xFF0F172A),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: p.surface,
      body: Column(
        children: [
          // Terminal Header Toolbar
          Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
            decoration: BoxDecoration(
              color: p.sidebar,
              border: Border(bottom: BorderSide(color: p.border)),
            ),
            child: Row(
              children: [
                QOsComputerIcon(
                  osType: widget.device.osType,
                  osArch: widget.device.osArch,
                  active: _connected,
                  size: 30,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              '${s.btnTerminal} · ${widget.device.displayTitle}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                                color: p.inkPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          QStatusPill(
                            label: _connected
                                ? (_badge ?? s.termConnected)
                                : (_connecting
                                    ? s.statusChecking
                                    : (_statusMsg ?? s.termDisconnected)),
                            foreground: _connected
                                ? p.success
                                : (_connecting ? p.brand : p.warning),
                            background: _connected
                                ? p.successSoft
                                : (_connecting ? p.brandSoft : p.warningSoft),
                            dot: true,
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        s.termFooterHint,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: p.inkMuted),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: s.termCopySel,
                  onPressed: _copySelection,
                  icon: const Icon(Icons.copy_rounded, size: 17),
                ),
                IconButton(
                  tooltip: s.termPaste,
                  onPressed: _pasteToTerminal,
                  icon: const Icon(Icons.paste_rounded, size: 17),
                ),
                IconButton(
                  tooltip: s.termClear,
                  onPressed: () {
                    _terminal.buffer.clear();
                    _terminal.buffer.setCursor(0, 0);
                  },
                  icon: const Icon(Icons.cleaning_services_outlined, size: 17),
                ),
                IconButton(
                  tooltip: 'A-',
                  onPressed: () => setState(
                    () => _fontSize = (_fontSize - 1).clamp(10.0, 24.0),
                  ),
                  icon: const Icon(Icons.text_decrease_rounded, size: 17),
                ),
                IconButton(
                  tooltip: 'A+',
                  onPressed: () => setState(
                    () => _fontSize = (_fontSize + 1).clamp(10.0, 24.0),
                  ),
                  icon: const Icon(Icons.text_increase_rounded, size: 17),
                ),
                if (!_connected && !_connecting)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        minimumSize: Size.zero,
                      ),
                      onPressed: _connect,
                      icon: const Icon(Icons.refresh_rounded, size: 15),
                      label: Text(
                        s.termReconnect,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ),
              ],
            ),
          ),

          // Live Interactive VT100/xterm-256color Terminal Canvas filling window
          Expanded(
            child: Container(
              color: isDark ? const Color(0xFF0B1120) : const Color(0xFFFAFBFD),
              child: TerminalView(
                _terminal,
                controller: _termCtrl,
                autofocus: true,
                deleteDetection: true,
                theme: _buildTerminalTheme(isDark),
                padding: const EdgeInsets.all(12),
                textStyle: TerminalStyle(
                  fontSize: _fontSize,
                  fontFamily: Platform.isMacOS
                      ? 'Menlo'
                      : (Platform.isWindows ? 'Consolas' : 'monospace'),
                  fontFamilyFallback: const [
                    'SF Mono',
                    'Menlo',
                    'Consolas',
                    'DejaVu Sans Mono',
                    'monospace',
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Full-window File Transfer & Directory Browser page (Pure QUIC + BLAKE3 resumable).
class DeviceFilesWindowPage extends StatefulWidget {
  final QlinkBridge bridge;
  final SelfHostedSettings settings;
  final RemoteDevice device;
  final ParsedConnectionPin credentials;
  final void Function(PeerMetadata meta)? onPeerConnected;
  final bool autoLoad;

  const DeviceFilesWindowPage({
    super.key,
    required this.bridge,
    required this.settings,
    required this.device,
    required this.credentials,
    this.onPeerConnected,
    this.autoLoad = true,
  });

  @override
  State<DeviceFilesWindowPage> createState() => _DeviceFilesWindowPageState();
}

class _DeviceFilesWindowPageState extends State<DeviceFilesWindowPage> {
  final _pathCtrl = TextEditingController(text: '.');
  List<RemoteDirItem> _items = [];
  bool _busy = false;
  String? _statusMsg;

  @override
  void initState() {
    super.initState();
    if (widget.autoLoad) {
      _browse();
    }
  }

  @override
  void dispose() {
    _pathCtrl.dispose();
    super.dispose();
  }

  String _joinRemote(String dir, String name) {
    final d = dir.trim();
    if (d.isEmpty || d == '.') return name;
    if (d.endsWith('/') || d.endsWith('\\')) return '$d$name';
    return '$d/$name';
  }

  String _parentRemote(String dir) {
    final d = dir.trim();
    if (d.isEmpty || d == '.' || d == '/') return '.';
    final normalized = d.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    final idx = normalized.lastIndexOf('/');
    if (idx <= 0) return normalized.startsWith('/') ? '/' : '.';
    return normalized.substring(0, idx);
  }

  Future<void> _browse() async {
    setState(() {
      _busy = true;
      _statusMsg = null;
    });
    final path = _pathCtrl.text.trim().isEmpty ? '.' : _pathCtrl.text.trim();
    final (res, items) = await widget.bridge.listDir(
      target: widget.device.connectTarget,
      pin: widget.credentials.fullPin,
      certFingerprint: widget.credentials.certFingerprint,
      lanHint: widget.device.lanAddressHint,
      plaintext: widget.device.preferPlaintext,
      settings: widget.settings,
      path: path,
    );
    if (!mounted) return;
    if (res.ok && res.peerMeta != null) {
      widget.onPeerConnected?.call(res.peerMeta!);
    }
    setState(() {
      _busy = false;
      _items = items;
      _statusMsg = res.ok ? null : res.stderr.trim();
    });
  }

  Future<void> _uploadDialog() async {
    final s = context.l10n;
    final localCtrl = TextEditingController();
    final remoteCtrl = TextEditingController(text: _pathCtrl.text.trim());
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.filesUpload),
        content: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: localCtrl,
                autofocus: true,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                decoration: InputDecoration(labelText: s.filesLocalPath),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: remoteCtrl,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                decoration: InputDecoration(labelText: s.filesRemoteName),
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
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.filesUpload),
          ),
        ],
      ),
    );
    if (confirmed != true || localCtrl.text.trim().isEmpty || !mounted) return;
    final lp = localCtrl.text.trim();
    var rp = remoteCtrl.text.trim();
    if (rp.isEmpty || rp == '.') {
      rp = lp.split(RegExp(r'[/\\]')).last;
    }
    setState(() {
      _busy = true;
      _statusMsg = null;
    });
    final res = await widget.bridge.pushFile(
      target: widget.device.connectTarget,
      pin: widget.credentials.fullPin,
      certFingerprint: widget.credentials.certFingerprint,
      lanHint: widget.device.lanAddressHint,
      plaintext: widget.device.preferPlaintext,
      settings: widget.settings,
      localPath: lp,
      remotePath: rp,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _statusMsg = res.ok ? res.stdout.trim() : res.stderr.trim();
    });
    if (res.ok) _browse();
  }

  Future<void> _downloadItem(RemoteDirItem item) async {
    final s = context.l10n;
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.systemTemp.path;
    final sep = Platform.pathSeparator;
    final localCtrl = TextEditingController(
      text: '$home${sep}Downloads$sep${item.name}',
    );
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${s.filesDownload} · ${item.name}'),
        content: SizedBox(
          width: 440,
          child: TextField(
            controller: localCtrl,
            autofocus: true,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
            decoration: InputDecoration(labelText: s.filesLocalPath),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.btnCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.filesDownload),
          ),
        ],
      ),
    );
    if (confirmed != true || localCtrl.text.trim().isEmpty || !mounted) return;
    setState(() {
      _busy = true;
      _statusMsg = null;
    });
    final res = await widget.bridge.pullFile(
      target: widget.device.connectTarget,
      pin: widget.credentials.fullPin,
      certFingerprint: widget.credentials.certFingerprint,
      lanHint: widget.device.lanAddressHint,
      plaintext: widget.device.preferPlaintext,
      settings: widget.settings,
      remotePath: _joinRemote(_pathCtrl.text, item.name),
      localPath: localCtrl.text.trim(),
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _statusMsg = res.ok ? res.stdout.trim() : res.stderr.trim();
    });
  }

  String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    return Scaffold(
      backgroundColor: p.surface,
      body: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                QOsComputerIcon(
                  osType: widget.device.osType,
                  osArch: widget.device.osArch,
                  size: 32,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '${s.btnFiles} · ${widget.device.displayTitle}',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: p.inkPrimary,
                    ),
                  ),
                ),
                FilledButton.tonalIcon(
                  onPressed: _busy ? null : _uploadDialog,
                  icon: const Icon(Icons.upload_file_rounded, size: 16),
                  label: Text(s.filesUpload),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                IconButton(
                  tooltip: s.filesParentDir,
                  onPressed: _busy
                      ? null
                      : () {
                          _pathCtrl.text = _parentRemote(_pathCtrl.text);
                          _browse();
                        },
                  icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                ),
                Expanded(
                  child: TextField(
                    controller: _pathCtrl,
                    onSubmitted: (_) => _browse(),
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                    decoration: InputDecoration(
                      isDense: true,
                      labelText: s.labelRemoteDir,
                      prefixIcon: const Icon(Icons.folder_outlined, size: 17),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: _busy ? null : _browse,
                  icon: _busy
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh_rounded, size: 16),
                  label: Text(s.btnBrowse),
                ),
              ],
            ),
            if (_statusMsg != null && _statusMsg!.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: p.recessed,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: p.border),
                ),
                child: Text(
                  _statusMsg!,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11.5,
                    color: p.inkSecondary,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: p.recessed,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: p.border),
                ),
                child: _items.isEmpty
                    ? Center(
                        child: Text(
                          _busy ? s.btnProbing : s.filesEmpty,
                          style: TextStyle(fontSize: 13, color: p.inkMuted),
                        ),
                      )
                    : ListView.separated(
                        itemCount: _items.length,
                        separatorBuilder: (_, _) =>
                            Divider(height: 1, color: p.border),
                        itemBuilder: (_, i) {
                          final item = _items[i];
                          return ListTile(
                            dense: true,
                            leading: Icon(
                              item.isDir
                                  ? Icons.folder_rounded
                                  : Icons.insert_drive_file_outlined,
                              color: item.isDir ? p.brand : p.inkSecondary,
                              size: 20,
                            ),
                            title: Text(
                              item.name,
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 13,
                              ),
                            ),
                            trailing: item.isDir
                                ? Icon(
                                    Icons.chevron_right_rounded,
                                    size: 18,
                                    color: p.inkMuted,
                                  )
                                : Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        _fmtBytes(item.size),
                                        style: TextStyle(
                                          fontFamily: 'monospace',
                                          fontSize: 11.5,
                                          color: p.inkMuted,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      IconButton(
                                        tooltip: s.filesDownload,
                                        icon: Icon(
                                          Icons.download_rounded,
                                          size: 18,
                                          color: p.brand,
                                        ),
                                        onPressed: _busy
                                            ? null
                                            : () => _downloadItem(item),
                                      ),
                                    ],
                                  ),
                            onTap: item.isDir && !_busy
                                ? () {
                                    _pathCtrl.text = _joinRemote(
                                      _pathCtrl.text,
                                      item.name,
                                    );
                                    _browse();
                                  }
                                : null,
                          );
                        },
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Full-window Bidirectional Clipboard page (Pull, Push & Live Loop-Safe Auto-Sync).
class DeviceClipboardWindowPage extends StatefulWidget {
  final QlinkBridge bridge;
  final SelfHostedSettings settings;
  final RemoteDevice device;
  final ParsedConnectionPin credentials;
  final void Function(PeerMetadata meta)? onPeerConnected;

  const DeviceClipboardWindowPage({
    super.key,
    required this.bridge,
    required this.settings,
    required this.device,
    required this.credentials,
    this.onPeerConnected,
  });

  @override
  State<DeviceClipboardWindowPage> createState() =>
      _DeviceClipboardWindowPageState();
}

class _DeviceClipboardWindowPageState extends State<DeviceClipboardWindowPage> {
  final _localCtrl = TextEditingController();
  final _remoteCtrl = TextEditingController();
  ManagedProcess? _syncProc;
  final List<String> _logs = [];
  bool _busy = false;

  @override
  void dispose() {
    _syncProc?.stop();
    _localCtrl.dispose();
    _remoteCtrl.dispose();
    super.dispose();
  }

  Future<void> _readLocal() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    setState(() => _localCtrl.text = d?.text ?? '');
  }

  Future<void> _push() async {
    if (_localCtrl.text.isEmpty) await _readLocal();
    setState(() => _busy = true);
    final res = await widget.bridge.clipSet(
      target: widget.device.connectTarget,
      pin: widget.credentials.fullPin,
      certFingerprint: widget.credentials.certFingerprint,
      lanHint: widget.device.lanAddressHint,
      plaintext: widget.device.preferPlaintext,
      settings: widget.settings,
      text: _localCtrl.text,
    );
    if (!mounted) return;
    if (res.ok && res.peerMeta != null) {
      widget.onPeerConnected?.call(res.peerMeta!);
    }
    setState(() {
      _busy = false;
      _logs.add(res.ok ? '→ ${res.stdout.trim()}' : 'ERR: ${res.stderr.trim()}');
    });
  }

  Future<void> _pull() async {
    setState(() => _busy = true);
    final res = await widget.bridge.clipGet(
      target: widget.device.connectTarget,
      pin: widget.credentials.fullPin,
      certFingerprint: widget.credentials.certFingerprint,
      lanHint: widget.device.lanAddressHint,
      plaintext: widget.device.preferPlaintext,
      settings: widget.settings,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (res.ok) {
        _remoteCtrl.text = res.stdout;
        _logs.add('← Pulled ${res.stdout.length} chars');
        if (res.peerMeta != null) widget.onPeerConnected?.call(res.peerMeta!);
      } else {
        _logs.add('ERR: ${res.stderr.trim()}');
      }
    });
  }

  Future<void> _toggleLiveSync() async {
    if (_syncProc != null) {
      _syncProc!.stop();
      setState(() {
        _syncProc = null;
        _logs.add('[stop] live clipboard sync stopped');
      });
      return;
    }
    try {
      final proc = await widget.bridge.startClipboardSync(
        target: widget.device.connectTarget,
        pin: widget.credentials.fullPin,
        certFingerprint: widget.credentials.certFingerprint,
        lanHint: widget.device.lanAddressHint,
        plaintext: widget.device.preferPlaintext,
        settings: widget.settings,
        onLog: (line) {
          if (!mounted) return;
          setState(() {
            _logs.add(line);
            if (_logs.length > 30) _logs.removeAt(0);
          });
        },
        onExit: (code) {
          if (!mounted) return;
          setState(() {
            _syncProc = null;
            _logs.add('[exit] code=$code');
          });
        },
      );
      if (!mounted) {
        proc.stop();
        return;
      }
      setState(() => _syncProc = proc);
    } catch (e) {
      if (!mounted) return;
      setState(() => _logs.add('ERR: $e'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    final syncOn = _syncProc != null;
    return Scaffold(
      backgroundColor: p.surface,
      body: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                QOsComputerIcon(
                  osType: widget.device.osType,
                  osArch: widget.device.osArch,
                  active: syncOn,
                  size: 32,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '${s.btnClipboard} · ${widget.device.displayTitle}',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: p.inkPrimary,
                    ),
                  ),
                ),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: syncOn ? p.danger : p.brand,
                  ),
                  onPressed: _toggleLiveSync,
                  icon: Icon(
                    syncOn ? Icons.stop_rounded : Icons.sync_rounded,
                    size: 16,
                  ),
                  label: Text(
                    syncOn ? s.btnStopClipSync : s.btnStartClipSync,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          s.clipLocalTitle,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: p.inkPrimary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Expanded(
                          child: TextField(
                            controller: _localCtrl,
                            maxLines: null,
                            expands: true,
                            textAlignVertical: TextAlignVertical.top,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            OutlinedButton(
                              onPressed: _readLocal,
                              child: Text(s.btnReadLocal),
                            ),
                            FilledButton(
                              onPressed: _busy ? null : _push,
                              child: Text(s.btnPushToRemote),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          s.clipRemoteTitle,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: p.inkPrimary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Expanded(
                          child: TextField(
                            controller: _remoteCtrl,
                            maxLines: null,
                            expands: true,
                            textAlignVertical: TextAlignVertical.top,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            FilledButton.tonal(
                              onPressed: _busy ? null : _pull,
                              child: Text(s.btnPullFromRemote),
                            ),
                            OutlinedButton(
                              onPressed: () {
                                Clipboard.setData(
                                  ClipboardData(text: _remoteCtrl.text),
                                );
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text(s.copiedToast)),
                                );
                              },
                              child: Text(s.btnWriteLocal),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (_logs.isNotEmpty) ...[
              const SizedBox(height: 12),
              Container(
                constraints: const BoxConstraints(maxHeight: 110),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: p.recessed,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: p.border),
                ),
                child: SingleChildScrollView(
                  child: Text(
                    _logs.join('\n'),
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      color: p.inkSecondary,
                      height: 1.4,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
