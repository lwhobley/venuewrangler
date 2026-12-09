import 'package:flutter/material.dart';

/// Raw palette for the Prism Titanium (Light) & Liquid Obsidian (Dark) spatial-glass
/// design system. Screens should read `Theme.of(context).colorScheme` or `context.ops`
/// rather than referencing raw tokens directly.
///
/// Legacy token names (`charcoal*`, `ivory*`, `teal*`, `coral*`, `cobalt*`, `sage*`)
/// are preserved so existing call sites keep compiling cleanly.
class AppColors {
  const AppColors._();

  // Titanium & Obsidian neutral ramp (100..900)
  static const neutral100 = Color(0xFFF4F7FB);
  static const neutral200 = Color(0xFFE8EEF5);
  static const neutral300 = Color(0xFFD2DCE8);
  static const neutral400 = Color(0xFF9AB0C8);
  static const neutral500 = Color(0xFF7B90A8);
  static const neutral600 = Color(0xFF5B6B82);
  static const neutral700 = Color(0xFF475569);
  static const neutral800 = Color(0xFF182032);
  static const neutral900 = Color(0xFF06080E);

  // Hyper-cyan / titanium accent ramp
  static const accent100 = Color(0xFFE0F7FF);
  static const accent200 = Color(0xFFBAE6FD);
  static const accent300 = Color(0xFF7DD3FC);
  static const accent400 = Color(0xFF38F2FF);
  static const accent = Color(0xFF0369A1);
  static const accent600 = Color(0xFF0284C7);
  static const accent700 = Color(0xFF075985);
  static const accent800 = Color(0xFF0C4A6E);
  static const accent900 = Color(0xFF082F49);

  // Iridescent prism violet ramp (mapped to legacy `sage*` tokens for compatibility)
  static const sage100 = Color(0xFFF3E8FF);
  static const sage200 = Color(0xFFE9D5FF);
  static const sage300 = Color(0xFFD4BFFF);
  static const sage400 = Color(0xFFB89CFF);
  static const sage500 = Color(0xFF9D7BFF);
  static const sage600 = Color(0xFF7C3AED);
  static const sage700 = Color(0xFF6D28D9);
  static const sage800 = Color(0xFF5B21B6);
  static const sage900 = Color(0xFF3B0764);

  // Workspace + surfaces
  static const charcoal = neutral900;
  static const charcoalRaised = Color(0xFF0F1420);
  static const charcoalPanel = neutral800;
  static const charcoalLine = Color(0xFF243047);
  static const ivory = neutral100;
  static const ivoryDeep = Color(0xFFFFFFFF);
  static const ivoryLine = neutral300;
  static const white = Color(0xFFFFFFFF);

  // Frosted glass card surfaces (let tinted Enish backdrop glow through)
  static const glassLight = Color(0xCCFFFFFF);
  static const glassLightBorder = Color(0xE6FFFFFF);
  static const glassDark = Color(0xC20F1420);
  static const glassDarkBorder = Color(0x24FFFFFF);

  // Text
  static const inkOnLight = Color(0xFF0B101B);
  static const mutedOnLight = neutral700;
  static const inkOnDark = Color(0xFFF2F7FF);
  static const mutedOnDark = neutral400;

  // Primary & interactive accents (legacy names preserved)
  static const teal = accent;
  static const tealLight = accent400;
  static const tealContainer = accent200;

  static const coral = accent;
  static const coralStrongOnLight = accent;
  static const cobalt = sage600;
  static const cobaltOnDark = sage400;
  static const cobaltStrongOnLight = sage700;

  // Semantic status tones (WCAG AA >= 4.5:1 verified)
  static const greenOnDark = Color(0xFF5EEAD4);
  static const greenOnLight = Color(0xFF0F6B4E);
  static const amberOnDark = Color(0xFFFCD34D);
  static const amberOnLight = Color(0xFF92400E);
  static const purpleOnDark = sage300;
  static const purpleOnLight = sage700;
  static const redOnDark = Color(0xFFFF8FA3);
  static const redOnLight = Color(0xFFBE123C);
}
