import 'package:material_ui/material_ui.dart';

import '../app_logger.dart';
import '../bridge.dart';
import '../l10n/l10n.dart';
import '../theme.dart';
import '../widgets.dart';

class SettingsPage extends StatelessWidget {
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;
  final Locale? locale;
  final ValueChanged<Locale?> onLocaleChanged;
  final SelfHostedSettings settings;
  final TextEditingController rvAddrCtrl;
  final TextEditingController rvKeyCtrl;
  final TextEditingController shareCodeCtrl;
  final ValueChanged<bool> onAllowRelayChanged;
  final VoidCallback onSaveSettings;
  final VoidCallback onImportShareCode;
  final VoidCallback onCopyShareCode;

  const SettingsPage({
    super.key,
    required this.themeMode,
    required this.onThemeModeChanged,
    required this.locale,
    required this.onLocaleChanged,
    required this.settings,
    required this.rvAddrCtrl,
    required this.rvKeyCtrl,
    required this.shareCodeCtrl,
    required this.onAllowRelayChanged,
    required this.onSaveSettings,
    required this.onImportShareCode,
    required this.onCopyShareCode,
  });

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final p = QlinkPalette.of(context);

    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        QPageHeader(title: s.settingsTitle, subtitle: s.settingsSubtitle),
        // 1. Appearance & Language
        QCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              QSectionHeader(
                icon: Icons.palette_outlined,
                title: s.sectionAppearance,
              ),
              const SizedBox(height: 16),
              Text(
                s.labelThemeMode,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: p.inkSecondary,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: QSelectableCard(
                      selected: themeMode == ThemeMode.light,
                      icon: Icons.light_mode_rounded,
                      title: s.themeDay,
                      activeColor: p.warning,
                      onTap: () => onThemeModeChanged(ThemeMode.light),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: QSelectableCard(
                      selected: themeMode == ThemeMode.dark,
                      icon: Icons.dark_mode_rounded,
                      title: s.themeNight,
                      activeColor: p.brand,
                      onTap: () => onThemeModeChanged(ThemeMode.dark),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: QSelectableCard(
                      selected: themeMode == ThemeMode.system,
                      icon: Icons.brightness_auto_rounded,
                      title: s.themeSystem,
                      activeColor: p.success,
                      onTap: () => onThemeModeChanged(ThemeMode.system),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              Text(
                s.labelLanguage,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: p.inkSecondary,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: QSelectableCard(
                      selected: locale?.languageCode == 'zh',
                      icon: Icons.translate_rounded,
                      title: '简体中文',
                      description: 'Chinese (Simplified)',
                      onTap: () => onLocaleChanged(kZhCnLocale),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: QSelectableCard(
                      selected: locale?.languageCode == 'en',
                      icon: Icons.language_rounded,
                      title: 'English',
                      description: 'International English',
                      onTap: () => onLocaleChanged(kEnUsLocale),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: QSelectableCard(
                      selected: locale == null,
                      icon: Icons.hdr_auto_rounded,
                      title: s.langSystemTitle,
                      description: s.langSystemDesc,
                      activeColor: p.success,
                      onTap: () => onLocaleChanged(null),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        // 2. Self-hosted Public Server
        QCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              QSectionHeader(
                icon: Icons.dns_rounded,
                title: s.sectionPublicServer,
                accent: p.brand,
              ),
              const SizedBox(height: 8),
              Text(
                s.publicServerDesc,
                style: TextStyle(fontSize: 13, color: p.inkSecondary),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: rvAddrCtrl,
                style: QlinkFonts.mono(),
                decoration: InputDecoration(
                  labelText: s.labelRvAddr,
                  hintText: 'rv.example.com:21115',
                  prefixIcon: const Icon(Icons.public_rounded, size: 18),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: rvKeyCtrl,
                decoration: InputDecoration(
                  labelText: s.labelRvKey,
                  prefixIcon: const Icon(Icons.vpn_key_outlined, size: 18),
                ),
              ),
              const SizedBox(height: 10),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  s.optAllowRelay,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: p.inkPrimary,
                  ),
                ),
                subtitle: Text(
                  s.optAllowRelayDesc,
                  style: TextStyle(fontSize: 12, color: p.inkSecondary),
                ),
                value: settings.allowRelay,
                onChanged: onAllowRelayChanged,
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: onSaveSettings,
                icon: const Icon(Icons.save_rounded, size: 18),
                label: Text(s.btnSaveSettings),
              ),
              Divider(height: 28, color: p.border),
              Text(
                s.sectionShareCode,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: p.inkPrimary,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: shareCodeCtrl,
                      style: QlinkFonts.mono(fontSize: 12),
                      decoration: const InputDecoration(hintText: 'qlink://...'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    onPressed: onImportShareCode,
                    child: Text(s.btnImportCode),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: onCopyShareCode,
                    child: Text(s.btnCopy),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        // 3. Engine Info
        QCard(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              QSectionHeader(
                icon: Icons.memory_rounded,
                title: s.sectionAbout,
                accent: p.inkSecondary,
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  QStatusPill(
                    label: 'Pure Rust · quinn QUIC',
                    foreground: p.brand,
                    background: p.brandSoft,
                  ),
                  QStatusPill(
                    label: 'TLS 1.3 + PlaintextCrypto',
                    foreground: p.success,
                    background: p.successSoft,
                  ),
                  QStatusPill(
                    label: 'RFC 9221 Datagram + XOR FEC',
                    foreground: p.brand,
                    background: p.brandSoft,
                  ),
                  QStatusPill(
                    label: 'x86 · ARM64 · LoongArch64',
                    foreground: p.inkSecondary,
                    background: p.recessed,
                  ),
                ],
              ),
              const SizedBox(height: 14),
              ValueListenableBuilder<int>(
                valueListenable: AppLogStore.instance.errorCount,
                builder: (_, errs, _) {
                  final l10n = context.l10n;
                  return OutlinedButton.icon(
                    onPressed: () => showAppLogDialog(context),
                    icon: Icon(
                      Icons.article_outlined,
                      size: 17,
                      color: errs > 0 ? p.danger : p.inkSecondary,
                    ),
                    label: Text(
                      errs > 0
                          ? l10n.btnSettingsViewLogsErrors(errs)
                          : l10n.btnSettingsViewLogs,
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}
