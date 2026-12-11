import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'l10n/l10n.dart';
import 'remote_native_bridge.dart';
import 'theme.dart';

enum AppLogLevel { info, warn, error }

class AppLogEntry {
  final DateTime timestamp;
  final AppLogLevel level;
  final String source;
  final String message;

  const AppLogEntry({
    required this.timestamp,
    required this.level,
    required this.source,
    required this.message,
  });

  String get levelTag => switch (level) {
    AppLogLevel.info => 'INFO',
    AppLogLevel.warn => 'WARN',
    AppLogLevel.error => 'ERROR',
  };

  String formatLine() {
    final h = timestamp.hour.toString().padLeft(2, '0');
    final m = timestamp.minute.toString().padLeft(2, '0');
    final s = timestamp.second.toString().padLeft(2, '0');
    final ms = timestamp.millisecond.toString().padLeft(3, '0');
    return '[$h:$m:$s.$ms] [$levelTag] [$source] $message';
  }
}

/// Shared in-memory + persistent diagnostic log buffer across the main QLink
/// window and standalone desktop tool windows (`qlink_ui.log`).
class AppLogStore {
  static const int maxEntries = 600;
  static const int maxFileBytes = 512 * 1024;
  static final AppLogStore instance = AppLogStore._();

  AppLogStore._();

  final ValueNotifier<List<AppLogEntry>> entries = ValueNotifier(const []);
  final ValueNotifier<int> errorCount = ValueNotifier(0);

  File? resolveLogFile() {
    try {
      String baseDir = '';
      if (Platform.isAndroid && AndroidRemoteController.cachedDataDir.isNotEmpty) {
        baseDir = AndroidRemoteController.cachedDataDir;
      } else {
        final home = Platform.environment['HOME'] ??
            Platform.environment['USERPROFILE'] ??
            '';
        if (home.isNotEmpty) {
          baseDir = '$home/.qlink';
        }
      }
      if (baseDir.isEmpty) return null;
      return File('$baseDir/qlink_ui.log');
    } catch (_) {
      return null;
    }
  }

  void info(String source, String message, {bool writeToDisk = true}) =>
      log(source, message, level: AppLogLevel.info, writeToDisk: writeToDisk);

  void warn(String source, String message, {bool writeToDisk = true}) =>
      log(source, message, level: AppLogLevel.warn, writeToDisk: writeToDisk);

  void error(String source, String message, {bool writeToDisk = true}) =>
      log(source, message, level: AppLogLevel.error, writeToDisk: writeToDisk);

  void log(
    String source,
    String message, {
    AppLogLevel level = AppLogLevel.info,
    bool writeToDisk = true,
  }) {
    final cleanMsg = message.trim();
    if (cleanMsg.isEmpty) return;
    final entry = AppLogEntry(
      timestamp: DateTime.now(),
      level: level,
      source: source.trim().isEmpty ? 'app' : source.trim(),
      message: cleanMsg,
    );
    final next = List<AppLogEntry>.of(entries.value)..add(entry);
    if (next.length > maxEntries) {
      next.removeRange(0, next.length - maxEntries);
    }
    entries.value = List.unmodifiable(next);
    if (level == AppLogLevel.error) {
      errorCount.value = errorCount.value + 1;
    }
    if (writeToDisk) {
      _appendToDisk(entry);
    }
  }

  void _appendToDisk(AppLogEntry entry) {
    final file = resolveLogFile();
    if (file == null) return;
    try {
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      if (file.existsSync() && file.lengthSync() > maxFileBytes) {
        final raw = file.readAsStringSync();
        final lines = raw.split('\n');
        final kept = lines.length > 250 ? lines.sublist(lines.length - 250) : lines;
        file.writeAsStringSync('${kept.join('\n')}\n');
      }
      final date = entry.timestamp.toIso8601String();
      file.writeAsStringSync(
        '[$date] [${entry.levelTag}] [${entry.source}] ${entry.message}\n',
        mode: FileMode.append,
      );
    } catch (_) {
      // Ignore disk logging failures (e.g. sandboxed test environments)
    }
  }

  Future<void> reloadFromDisk() async {
    final file = resolveLogFile();
    if (file == null) return;
    try {
      if (!await file.exists()) return;
      final content = await file.readAsString();
      final parsed = <AppLogEntry>[];
      int errs = 0;
      for (final rawLine in content.split('\n')) {
        final line = rawLine.trim();
        if (line.isEmpty) continue;
        final m = RegExp(
          r'^\[([^\]]+)\]\s+\[(INFO|WARN|ERROR)\]\s+\[([^\]]+)\]\s+(.*)$',
        ).firstMatch(line);
        if (m != null) {
          final ts = DateTime.tryParse(m.group(1)!) ?? DateTime.now();
          final lvl = switch (m.group(2)) {
            'ERROR' => AppLogLevel.error,
            'WARN' => AppLogLevel.warn,
            _ => AppLogLevel.info,
          };
          if (lvl == AppLogLevel.error) errs++;
          parsed.add(
            AppLogEntry(
              timestamp: ts,
              level: lvl,
              source: m.group(3)!,
              message: m.group(4)!,
            ),
          );
        } else {
          parsed.add(
            AppLogEntry(
              timestamp: DateTime.now(),
              level: AppLogLevel.info,
              source: 'disk',
              message: line,
            ),
          );
        }
      }
      if (parsed.length > maxEntries) {
        parsed.removeRange(0, parsed.length - maxEntries);
      }
      entries.value = List.unmodifiable(parsed);
      errorCount.value = errs;
    } catch (_) {}
  }

  String exportText({bool errorsOnly = false}) {
    final list = errorsOnly
        ? entries.value.where((e) => e.level == AppLogLevel.error).toList()
        : entries.value;
    final header = StringBuffer()
      ..writeln('QLink 诊断日志')
      ..writeln(
        'Platform: ${Platform.operatingSystem} (${Platform.operatingSystemVersion})',
      )
      ..writeln('Exported: ${DateTime.now().toIso8601String()}')
      ..writeln('Count: ${list.length}')
      ..writeln('----------------------------------------');
    if (list.isEmpty) {
      header.writeln('(暂无日志记录)');
    } else {
      for (final e in list) {
        header.writeln(e.formatLine());
      }
    }
    return header.toString();
  }

  void clear({bool clearDisk = false}) {
    entries.value = const [];
    errorCount.value = 0;
    if (clearDisk) {
      try {
        final f = resolveLogFile();
        if (f != null && f.existsSync()) {
          f.writeAsStringSync('');
        }
      } catch (_) {}
    }
  }
}

Future<void> showAppLogDialog(BuildContext context, {String? title}) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => _AppLogViewerDialog(title: title),
  );
}

class _AppLogViewerDialog extends StatefulWidget {
  final String? title;

  const _AppLogViewerDialog({this.title});

  @override
  State<_AppLogViewerDialog> createState() => _AppLogViewerDialogState();
}

class _AppLogViewerDialogState extends State<_AppLogViewerDialog> {
  bool _errorsOnly = false;

  @override
  Widget build(BuildContext context) {
    final p = QlinkPalette.of(context);
    final s = context.l10n;
    return Dialog(
      insetPadding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780, maxHeight: 560),
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.article_outlined, color: p.brand, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.title ?? s.logDialogTitle,
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        color: p.inkPrimary,
                      ),
                    ),
                  ),
                  FilterChip(
                    label: Text(s.logFilterErrorsOnly),
                    selected: _errorsOnly,
                    onSelected: (v) => setState(() => _errorsOnly = v),
                  ),
                  const SizedBox(width: 6),
                  IconButton(
                    tooltip: s.logTooltipReload,
                    icon: const Icon(Icons.refresh_rounded, size: 19),
                    onPressed: () => AppLogStore.instance.reloadFromDisk(),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFF090D16),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: p.border),
                  ),
                  child: ValueListenableBuilder<List<AppLogEntry>>(
                    valueListenable: AppLogStore.instance.entries,
                    builder: (_, all, _) {
                      final visible = _errorsOnly
                          ? all.where((e) => e.level == AppLogLevel.error).toList()
                          : all;
                      if (visible.isEmpty) {
                        return Center(
                          child: Text(
                            s.logEmptyHint,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Color(0xFF94A3B8),
                              fontSize: 12.5,
                            ),
                          ),
                        );
                      }
                      final text = visible.map((e) => e.formatLine()).join('\n');
                      return SingleChildScrollView(
                        reverse: true,
                        child: SelectableText(
                          text,
                          style: QlinkFonts.mono(
                            fontSize: 12,
                            height: 1.45,
                            color: const Color(0xFFE2E8F0),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  TextButton(
                    onPressed: () => AppLogStore.instance.clear(clearDisk: true),
                    child: Text(s.btnClearLogs),
                  ),
                  const Spacer(),
                  FilledButton.tonalIcon(
                    onPressed: () async {
                      final messenger = ScaffoldMessenger.of(context);
                      final toast = s.toastLogsCopied;
                      final report = AppLogStore.instance.exportText(
                        errorsOnly: _errorsOnly,
                      );
                      await Clipboard.setData(ClipboardData(text: report));
                      if (!mounted) return;
                      messenger.showSnackBar(
                        SnackBar(content: Text(toast)),
                      );
                    },
                    icon: const Icon(Icons.copy_all_rounded, size: 17),
                    label: Text(s.btnCopyLogs),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(s.btnClose),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
