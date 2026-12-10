import 'dart:ui';

import 'package:flutter/material.dart';

import 'app_colors.dart';

/// Full-bleed tinted Enish venue photography backdrop behind frosted spatial-glass
/// screens. Uses the daylight marble conservatory in Light Mode (Prism Titanium)
/// and the dark marble lounge in Dark Mode (Liquid Obsidian), with a soft blur
/// and chromatic tint scrim so text and controls stay crisp and WCAG-readable.
class EnishSpatialBackdrop extends StatelessWidget {
  const EnishSpatialBackdrop({
    super.key,
    required this.child,
    this.assetOverride,
  });

  static const daylightAsset = 'assets/backgrounds/enish_daylight.jpg';
  static const loungeAsset = 'assets/backgrounds/enish_lounge.jpg';
  static const barAsset = 'assets/backgrounds/enish_bar.jpg';

  final Widget child;
  final String? assetOverride;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final asset = assetOverride ?? (isDark ? loungeAsset : daylightAsset);

    final transparentTheme = theme.copyWith(
      scaffoldBackgroundColor: Colors.transparent,
      appBarTheme: theme.appBarTheme.copyWith(
        backgroundColor: Colors.transparent,
      ),
    );

    return ColoredBox(
      color: theme.colorScheme.surface,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Layers 1-3 are decorative and never change while a screen is open: one
          // RepaintBoundary keeps content updates from re-running the blur, and
          // ExcludeSemantics keeps them away from screen readers.
          RepaintBoundary(
            child: ExcludeSemantics(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // 1. Softly blurred Enish venue photography
                  IgnorePointer(
                    child: ImageFiltered(
                      imageFilter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
                      child: Image.asset(
                        asset,
                        fit: BoxFit.cover,
                        alignment: Alignment.center,
                        // Blurred at sigma 10, so half resolution looks the same and
                        // decodes in a quarter of the memory.
                        cacheWidth: 512,
                        excludeFromSemantics: true,
                        errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                      ),
                    ),
                  ),
                  // 2. Prism Titanium (Light) / Liquid Obsidian (Dark) chromatic tint scrim
                  IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: isDark
                              ? const [
                                  Color(0xCC060912),
                                  Color(0xBA090D18),
                                  Color(0xD405060A),
                                ]
                              : const [
                                  Color(0xC8F4F7FB),
                                  Color(0xBDF1F5FB),
                                  Color(0xD2EEF2F9),
                                ],
                        ),
                      ),
                    ),
                  ),
                  // 3. Subtle cyan + violet prism refraction glow
                  IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: RadialGradient(
                          center: const Alignment(0.85, -0.85),
                          radius: 1.1,
                          colors: isDark
                              ? [
                                  AppColors.accent400.withValues(alpha: 0.14),
                                  Colors.transparent,
                                ]
                              : [
                                  const Color(0x240284C7),
                                  Colors.transparent,
                                ],
                        ),
                      ),
                    ),
                  ),
                  IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: RadialGradient(
                          center: const Alignment(-0.85, 0.9),
                          radius: 1.0,
                          colors: isDark
                              ? [
                                  AppColors.sage500.withValues(alpha: 0.14),
                                  Colors.transparent,
                                ]
                              : [
                                  const Color(0x1C7C3AED),
                                  Colors.transparent,
                                ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          // 4. App content with transparent Scaffold/AppBar so the backdrop shows through
          Theme(
            data: transparentTheme,
            child: child,
          ),
        ],
      ),
    );
  }
}
