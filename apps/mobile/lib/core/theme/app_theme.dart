import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import 'app_colors.dart';
import 'app_radii.dart';
import 'ops_colors.dart';

/// Venue Wrangler on the Prism Titanium (Light) & Liquid Obsidian (Dark) spatial-glass
/// system: frosted translucent panels over tinted Enish venue photography, obsidian &
/// ice-cyan controls, electric violet VIP highlights, and crisp geometric Figtree type.
class AppTheme {
  const AppTheme._();

  static ThemeData light() => _build(Brightness.light);
  static ThemeData dark() => _build(Brightness.dark);

  static const _touchHeight = 48.0;

  static ThemeData _build(Brightness brightness) {
    final isDark = brightness == Brightness.dark;
    final ops = isDark ? OpsColors.dark : OpsColors.light;
    final scheme = isDark ? _darkScheme : _lightScheme;
    final textTheme = _textTheme(scheme);

    final border = BorderSide(color: ops.panelBorder);
    final glassBorder = BorderSide(
      color: isDark ? AppColors.glassDarkBorder : AppColors.glassLightBorder,
    );
    final cardShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadii.card),
      side: glassBorder,
    );
    final fieldRadius = BorderRadius.circular(AppRadii.tile);
    const pill = StadiumBorder();

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surface,
      canvasColor: scheme.surface,
      textTheme: textTheme,
      extensions: [ops],
      dividerTheme:
          DividerThemeData(color: ops.panelBorder, thickness: 1, space: 1),
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: textTheme.headlineSmall,
        iconTheme: IconThemeData(color: scheme.onSurface),
        actionsIconTheme: IconThemeData(color: scheme.onSurface),
      ),
      cardTheme: CardThemeData(
        color: isDark ? AppColors.glassDark : AppColors.glassLight,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: cardShape,
      ),
      listTileTheme: ListTileThemeData(
        iconColor: scheme.onSurfaceVariant,
        minVerticalPadding: 8,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadii.tile),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: isDark ? AppColors.glassDark : AppColors.glassLight,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        border: OutlineInputBorder(
          borderRadius: fieldRadius,
          borderSide: border,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: fieldRadius,
          borderSide: border,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: fieldRadius,
          borderSide: BorderSide(color: ops.primaryStrong, width: 1.8),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: fieldRadius,
          borderSide: BorderSide(color: scheme.error),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: fieldRadius,
          borderSide: BorderSide(color: scheme.error, width: 1.8),
        ),
        labelStyle: TextStyle(color: scheme.onSurfaceVariant),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(64, _touchHeight),
          shape: pill,
          textStyle: GoogleFonts.figtree(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.4,
          ),
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          minimumSize: const Size(64, _touchHeight),
          backgroundColor: scheme.primary,
          foregroundColor: scheme.onPrimary,
          elevation: 0,
          shape: pill,
          textStyle: GoogleFonts.figtree(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.4,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(64, _touchHeight),
          foregroundColor: scheme.onSurface,
          backgroundColor:
              isDark ? const Color(0x40FFFFFF) : const Color(0x99FFFFFF),
          side: border,
          shape: pill,
          textStyle: GoogleFonts.figtree(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.2,
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: const Size(48, _touchHeight),
          foregroundColor: ops.primaryStrong,
          shape: pill,
          textStyle: GoogleFonts.figtree(
            fontSize: 14,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          minimumSize: const Size(_touchHeight, _touchHeight),
        ),
      ),
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: scheme.primary,
        foregroundColor: scheme.onPrimary,
        elevation: 2,
        shape: const CircleBorder(),
      ),
      chipTheme: ChipThemeData(
        backgroundColor:
            isDark ? const Color(0x24FFFFFF) : const Color(0xB8FFFFFF),
        selectedColor: scheme.primary,
        secondarySelectedColor: scheme.primary,
        side: border,
        labelStyle: textTheme.labelLarge,
        secondaryLabelStyle:
            textTheme.labelLarge?.copyWith(color: scheme.onPrimary),
        checkmarkColor: scheme.onPrimary,
        shape: pill,
      ),
      tabBarTheme: TabBarThemeData(
        labelColor: scheme.onSurface,
        unselectedLabelColor: scheme.onSurfaceVariant,
        indicatorColor: ops.primaryStrong,
        dividerColor: ops.panelBorder,
        labelStyle: textTheme.labelLarge,
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: SegmentedButton.styleFrom(
          side: border,
          shape: pill,
          selectedBackgroundColor: scheme.primary,
          selectedForegroundColor: scheme.onPrimary,
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.all(
          isDark ? AppColors.inkOnDark : AppColors.white,
        ),
        trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
        trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected)
              ? (isDark ? AppColors.accent400 : AppColors.accent600)
              : AppColors.neutral400,
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor:
            isDark ? const Color(0xF00F1420) : const Color(0xF5FFFFFF),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadii.dialog),
          side: glassBorder,
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor:
            isDark ? const Color(0xF20F1420) : const Color(0xF5FFFFFF),
        showDragHandle: true,
        shape: const RoundedRectangleBorder(
          borderRadius:
              BorderRadius.vertical(top: Radius.circular(AppRadii.sheet)),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: isDark ? AppColors.neutral800 : AppColors.inkOnLight,
        contentTextStyle:
            textTheme.bodyMedium?.copyWith(color: AppColors.inkOnDark),
        shape: pill,
      ),
      // Sleek frosted spatial dock: pearlescent obsidian glass in light mode,
      // deep smoked glass with ice-cyan active glow in dark mode.
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor:
            isDark ? const Color(0xCC0A0E17) : const Color(0xD90B101B),
        indicatorColor: isDark
            ? AppColors.accent400.withValues(alpha: 0.22)
            : AppColors.accent400.withValues(alpha: 0.20),
        indicatorShape: pill,
        height: 66,
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        iconTheme: WidgetStateProperty.resolveWith(
          (states) => IconThemeData(
            color: states.contains(WidgetState.selected)
                ? AppColors.accent400
                : AppColors.neutral400,
          ),
        ),
        labelTextStyle: WidgetStateProperty.resolveWith(
          (states) => GoogleFonts.figtree(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.2,
            color: states.contains(WidgetState.selected)
                ? AppColors.accent400
                : AppColors.neutral400,
          ),
        ),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: FadeForwardsPageTransitionsBuilder(),
          TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
        },
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: isDark ? AppColors.inkOnDark : AppColors.inkOnLight,
          borderRadius: BorderRadius.circular(999),
        ),
        textStyle: textTheme.bodySmall?.copyWith(
          color: isDark ? AppColors.inkOnLight : AppColors.inkOnDark,
        ),
      ),
      progressIndicatorTheme:
          ProgressIndicatorThemeData(color: ops.primaryStrong),
    );
  }

  // Prism Titanium (Light)
  static final ColorScheme _lightScheme = const ColorScheme.light().copyWith(
    primary: AppColors.inkOnLight,
    onPrimary: AppColors.white,
    primaryContainer: AppColors.accent100,
    onPrimaryContainer: AppColors.accent900,
    secondary: AppColors.accent,
    onSecondary: AppColors.white,
    secondaryContainer: AppColors.sage100,
    onSecondaryContainer: AppColors.sage900,
    tertiary: AppColors.sage700,
    onTertiary: AppColors.white,
    error: AppColors.redOnLight,
    onError: AppColors.white,
    surface: AppColors.neutral100,
    onSurface: AppColors.inkOnLight,
    onSurfaceVariant: AppColors.mutedOnLight,
    surfaceContainerLowest: AppColors.white,
    surfaceContainerLow: AppColors.white,
    surfaceContainer: AppColors.neutral100,
    surfaceContainerHigh: AppColors.neutral200,
    surfaceContainerHighest: AppColors.neutral200,
    outline: AppColors.neutral500,
    outlineVariant: AppColors.neutral300,
  );

  // Liquid Obsidian (Dark)
  static final ColorScheme _darkScheme = const ColorScheme.dark().copyWith(
    primary: AppColors.accent400,
    onPrimary: AppColors.neutral900,
    primaryContainer: AppColors.accent900,
    onPrimaryContainer: AppColors.accent200,
    secondary: AppColors.sage400,
    onSecondary: AppColors.neutral900,
    secondaryContainer: AppColors.sage800,
    onSecondaryContainer: AppColors.sage200,
    tertiary: AppColors.accent300,
    onTertiary: AppColors.neutral900,
    error: AppColors.redOnDark,
    onError: AppColors.neutral900,
    surface: AppColors.charcoal,
    onSurface: AppColors.inkOnDark,
    onSurfaceVariant: AppColors.mutedOnDark,
    surfaceContainerLowest: const Color(0xFF04050A),
    surfaceContainerLow: AppColors.charcoalRaised,
    surfaceContainer: AppColors.charcoalRaised,
    surfaceContainerHigh: AppColors.charcoalPanel,
    surfaceContainerHighest: AppColors.charcoalPanel,
    outline: AppColors.neutral500,
    outlineVariant: AppColors.charcoalLine,
  );

  /// Sleek geometric Figtree across headings and body with tight display tracking
  /// and tabular figures so covers, times, and metrics align cleanly.
  static TextTheme _textTheme(ColorScheme scheme) {
    const tabular = [FontFeature.tabularFigures()];
    TextStyle head(
      double size, {
      FontWeight weight = FontWeight.w700,
      double height = 1.12,
    }) =>
        GoogleFonts.figtree(
          fontSize: size,
          fontWeight: weight,
          height: height,
          letterSpacing: -0.025 * size,
          color: scheme.onSurface,
          fontFeatures: tabular,
        );
    TextStyle body(
      double size,
      FontWeight w, {
      double height = 1.4,
      double letter = 0,
    }) =>
        GoogleFonts.figtree(
          fontSize: size,
          fontWeight: w,
          height: height,
          letterSpacing: letter,
          color: scheme.onSurface,
          fontFeatures: tabular,
        );
    return TextTheme(
      displayLarge: head(42, weight: FontWeight.w600),
      displayMedium: head(34, weight: FontWeight.w600),
      displaySmall: head(28, weight: FontWeight.w600),
      headlineLarge: head(26),
      headlineMedium: head(22),
      headlineSmall: head(20),
      titleLarge: head(18),
      titleMedium: body(15, FontWeight.w700),
      titleSmall: body(13, FontWeight.w700),
      bodyLarge: body(15, FontWeight.w400),
      bodyMedium: body(14, FontWeight.w400),
      bodySmall: body(12, FontWeight.w400, height: 1.35)
          .copyWith(color: scheme.onSurfaceVariant),
      labelLarge: body(14, FontWeight.w600, height: 1.3, letter: 0.15),
      labelMedium: body(12, FontWeight.w600, height: 1.3, letter: 0.25),
      labelSmall: body(11, FontWeight.w700, height: 1.3, letter: 0.8)
          .copyWith(color: scheme.onSurfaceVariant),
    );
  }
}
