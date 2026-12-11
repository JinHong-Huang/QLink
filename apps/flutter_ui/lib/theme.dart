import 'dart:io';

import 'package:material_ui/material_ui.dart';

/// Cross-platform typography stack so Windows (`Microsoft YaHei UI` + `Segoe UI`),
/// Linux (`Noto Sans CJK SC` + `JetBrains Mono` / `DejaVu Sans Mono`), and macOS
/// (`SF Pro` + `PingFang SC` + `Menlo`) render crisp Latin + Simplified Chinese glyphs
/// without falling back to SimSun or Japanese CJK variants.
abstract final class QlinkFonts {
  static String? get uiFamily {
    if (Platform.isWindows) return 'Microsoft YaHei UI';
    if (Platform.isLinux) return 'Noto Sans CJK SC';
    return null;
  }

  static List<String> get uiFallback {
    if (Platform.isWindows) {
      return const [
        'Microsoft YaHei',
        'Segoe UI',
        'Segoe UI Emoji',
        'Segoe UI Symbol',
        'SimHei',
      ];
    }
    if (Platform.isLinux) {
      return const [
        'Noto Sans CJK SC',
        'Source Han Sans SC',
        'WenQuanYi Micro Hei',
        'WenQuanYi Zen Hei',
        'Ubuntu',
        'Cantarell',
        'Noto Color Emoji',
        'Noto Sans',
        'DejaVu Sans',
      ];
    }
    if (Platform.isMacOS) {
      return const ['PingFang SC', 'Hiragino Sans GB', 'Apple Color Emoji'];
    }
    return const ['Noto Sans CJK SC', 'Roboto'];
  }

  static String get monoFamily {
    if (Platform.isMacOS) return 'Menlo';
    if (Platform.isWindows) return 'Cascadia Mono';
    if (Platform.isLinux) return 'JetBrains Mono';
    return 'monospace';
  }

  static List<String> get monoFallback {
    if (Platform.isMacOS) {
      return const ['SF Mono', 'Menlo', 'PingFang SC', 'Apple Color Emoji', 'monospace'];
    }
    if (Platform.isWindows) {
      return const [
        'Consolas',
        'Microsoft YaHei UI',
        'Microsoft YaHei',
        'Segoe UI Emoji',
        'Courier New',
      ];
    }
    if (Platform.isLinux) {
      return const [
        'Noto Sans Mono CJK SC',
        'Ubuntu Mono',
        'DejaVu Sans Mono',
        'Noto Sans CJK SC',
        'WenQuanYi Micro Hei',
        'Noto Color Emoji',
        'monospace',
      ];
    }
    return const ['Noto Sans Mono CJK SC', 'Noto Sans CJK SC', 'monospace'];
  }

  static TextStyle mono({
    double? fontSize,
    FontWeight? fontWeight,
    Color? color,
    double? height,
    double? letterSpacing,
  }) =>
      TextStyle(
        fontFamily: monoFamily,
        fontFamilyFallback: monoFallback,
        fontSize: fontSize,
        fontWeight: fontWeight,
        color: color,
        height: height,
        letterSpacing: letterSpacing,
      );
}

/// Custom semantic color tokens ensuring razor-sharp hierarchy in both Day (Light) & Night (Dark).
@immutable
class QlinkPalette extends ThemeExtension<QlinkPalette> {
  final Color canvas;
  final Color sidebar;
  final Color surface;
  final Color surfaceHover;
  final Color recessed;
  final Color border;
  final Color inkPrimary;
  final Color inkSecondary;
  final Color inkMuted;
  final Color brand;
  final Color brandSoft;
  final Color success;
  final Color successSoft;
  final Color warning;
  final Color warningSoft;
  final Color danger;
  final Color dangerSoft;
  final Color shadow;

  const QlinkPalette({
    required this.canvas,
    required this.sidebar,
    required this.surface,
    required this.surfaceHover,
    required this.recessed,
    required this.border,
    required this.inkPrimary,
    required this.inkSecondary,
    required this.inkMuted,
    required this.brand,
    required this.brandSoft,
    required this.success,
    required this.successSoft,
    required this.warning,
    required this.warningSoft,
    required this.danger,
    required this.dangerSoft,
    required this.shadow,
  });

  static const light = QlinkPalette(
    canvas: Color(0xFFF5F7FB),
    sidebar: Color(0xFFFFFFFF),
    surface: Color(0xFFFFFFFF),
    surfaceHover: Color(0xFFF8FAFC),
    recessed: Color(0xFFF1F5F9),
    border: Color(0xFFE2E8F0),
    inkPrimary: Color(0xFF0F172A),
    inkSecondary: Color(0xFF475569),
    inkMuted: Color(0xFF94A3B8),
    brand: Color(0xFF2563EB),
    brandSoft: Color(0xFFEFF6FF),
    success: Color(0xFF059669),
    successSoft: Color(0xFFECFDF5),
    warning: Color(0xFFD97706),
    warningSoft: Color(0xFFFFFBEB),
    danger: Color(0xFFDC2626),
    dangerSoft: Color(0xFFFEF2F2),
    shadow: Color(0x0D0F172A),
  );

  static const dark = QlinkPalette(
    canvas: Color(0xFF090D16),
    sidebar: Color(0xFF0D1322),
    surface: Color(0xFF111827),
    surfaceHover: Color(0xFF172033),
    recessed: Color(0xFF0A0F1C),
    border: Color(0xFF1F2A40),
    inkPrimary: Color(0xFFF8FAFC),
    inkSecondary: Color(0xFF94A3B8),
    inkMuted: Color(0xFF64748B),
    brand: Color(0xFF38BDF8),
    brandSoft: Color(0xFF0C2338),
    success: Color(0xFF34D399),
    successSoft: Color(0xFF072822),
    warning: Color(0xFFFBBF24),
    warningSoft: Color(0xFF2A2009),
    danger: Color(0xFFF87171),
    dangerSoft: Color(0xFF2E1216),
    shadow: Color(0x40000000),
  );

  static QlinkPalette of(BuildContext context) {
    return Theme.of(context).extension<QlinkPalette>() ?? light;
  }

  @override
  QlinkPalette copyWith({
    Color? canvas,
    Color? sidebar,
    Color? surface,
    Color? surfaceHover,
    Color? recessed,
    Color? border,
    Color? inkPrimary,
    Color? inkSecondary,
    Color? inkMuted,
    Color? brand,
    Color? brandSoft,
    Color? success,
    Color? successSoft,
    Color? warning,
    Color? warningSoft,
    Color? danger,
    Color? dangerSoft,
    Color? shadow,
  }) {
    return QlinkPalette(
      canvas: canvas ?? this.canvas,
      sidebar: sidebar ?? this.sidebar,
      surface: surface ?? this.surface,
      surfaceHover: surfaceHover ?? this.surfaceHover,
      recessed: recessed ?? this.recessed,
      border: border ?? this.border,
      inkPrimary: inkPrimary ?? this.inkPrimary,
      inkSecondary: inkSecondary ?? this.inkSecondary,
      inkMuted: inkMuted ?? this.inkMuted,
      brand: brand ?? this.brand,
      brandSoft: brandSoft ?? this.brandSoft,
      success: success ?? this.success,
      successSoft: successSoft ?? this.successSoft,
      warning: warning ?? this.warning,
      warningSoft: warningSoft ?? this.warningSoft,
      danger: danger ?? this.danger,
      dangerSoft: dangerSoft ?? this.dangerSoft,
      shadow: shadow ?? this.shadow,
    );
  }

  @override
  QlinkPalette lerp(ThemeExtension<QlinkPalette>? other, double t) {
    if (other is! QlinkPalette) return this;
    return QlinkPalette(
      canvas: Color.lerp(canvas, other.canvas, t)!,
      sidebar: Color.lerp(sidebar, other.sidebar, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceHover: Color.lerp(surfaceHover, other.surfaceHover, t)!,
      recessed: Color.lerp(recessed, other.recessed, t)!,
      border: Color.lerp(border, other.border, t)!,
      inkPrimary: Color.lerp(inkPrimary, other.inkPrimary, t)!,
      inkSecondary: Color.lerp(inkSecondary, other.inkSecondary, t)!,
      inkMuted: Color.lerp(inkMuted, other.inkMuted, t)!,
      brand: Color.lerp(brand, other.brand, t)!,
      brandSoft: Color.lerp(brandSoft, other.brandSoft, t)!,
      success: Color.lerp(success, other.success, t)!,
      successSoft: Color.lerp(successSoft, other.successSoft, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      warningSoft: Color.lerp(warningSoft, other.warningSoft, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
      dangerSoft: Color.lerp(dangerSoft, other.dangerSoft, t)!,
      shadow: Color.lerp(shadow, other.shadow, t)!,
    );
  }
}

ThemeData buildQlinkTheme(Brightness brightness) {
  final isDark = brightness == Brightness.dark;
  final p = isDark ? QlinkPalette.dark : QlinkPalette.light;

  final scheme = ColorScheme.fromSeed(
    seedColor: p.brand,
    brightness: brightness,
    primary: p.brand,
    surface: p.surface,
    error: p.danger,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    fontFamily: QlinkFonts.uiFamily,
    fontFamilyFallback: QlinkFonts.uiFallback,
    scaffoldBackgroundColor: p.canvas,
    dividerColor: p.border,
    extensions: [p],
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: p.recessed,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      labelStyle: TextStyle(color: p.inkSecondary, fontSize: 13),
      hintStyle: TextStyle(color: p.inkMuted, fontSize: 13),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: p.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: p.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: p.brand, width: 1.5),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        side: BorderSide(color: p.border),
        foregroundColor: p.inkPrimary,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 13),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: isDark ? const Color(0xFF1E293B) : const Color(0xFF0F172A),
      contentTextStyle: const TextStyle(color: Colors.white, fontSize: 13),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
    ),
  );
}
