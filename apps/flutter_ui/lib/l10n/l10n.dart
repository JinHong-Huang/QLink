import 'package:material_ui/material_ui.dart';

import 'generated/app_localizations.dart';

export 'generated/app_localizations.dart';

const Locale kZhCnLocale = Locale('zh', 'CN');
const Locale kEnUsLocale = Locale('en', 'US');

const List<LocalizationsDelegate<dynamic>> qlinkLocalizationsDelegates =
    <LocalizationsDelegate<dynamic>>[
  AppLocalizations.delegate,
  ...GlobalMaterialLocalizations.delegates,
];

const List<Locale> qlinkSupportedLocales = <Locale>[
  kZhCnLocale,
  Locale.fromSubtags(
    languageCode: 'zh',
    scriptCode: 'Hans',
    countryCode: 'CN',
  ),
  Locale('zh'),
  kEnUsLocale,
  Locale('en'),
];

Locale resolveQlinkLocale(
  Locale? locale,
  Iterable<Locale> supportedLocales,
) {
  if (locale == null) return kZhCnLocale;
  if (locale.languageCode == 'en') return kEnUsLocale;
  if (locale.languageCode == 'zh') return kZhCnLocale;
  return kZhCnLocale;
}

extension AppLocalizationsX on BuildContext {
  AppLocalizations get l10n => AppLocalizations.of(this);
}
