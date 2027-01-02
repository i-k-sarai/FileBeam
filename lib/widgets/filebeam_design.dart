import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

const fileBeamIndigo = Color(0xFF5146B5);
const fileBeamAccent = Color(0xFFC4C2FF);
const fileBeamOutline = Color(0xFF626477);
ButtonStyle fileBeamTonalButton(BuildContext context) {
  final colors = Theme.of(context).colorScheme;
  return FilledButton.styleFrom(
    backgroundColor: colors.secondaryContainer,
    foregroundColor: colors.onSecondaryContainer,
  );
}

ThemeData fileBeamDesign(ThemeData base) {
  final dark = base.brightness == Brightness.dark;
  final colors = dark
      ? base.colorScheme.copyWith(
          primary: fileBeamAccent,
          onPrimary: const Color(0xFF272459),
          primaryContainer: const Color(0xFF444584),
          onPrimaryContainer: const Color(0xFFE5E3FF),
          secondaryContainer: const Color(0xFF3C3D55),
          onSecondaryContainer: const Color(0xFFE5E3FF),
          tertiary: const Color(0xFF73DEC8),
          tertiaryContainer: const Color(0xFF284642),
          onTertiaryContainer: const Color(0xFFB2F2E5),
          error: const Color(0xFFFFB7AB),
          surface: const Color(0xFF111218),
          onSurface: const Color(0xFFEBEAF2),
          onSurfaceVariant: const Color(0xFFC0BFCE),
          surfaceContainerLow: const Color(0xFF1B1C25),
          surfaceContainer: const Color(0xFF1F2028),
          surfaceContainerHigh: const Color(0xFF22232D),
          surfaceContainerHighest: const Color(0xFF262730),
          outline: fileBeamOutline,
          outlineVariant: const Color(0xFF30323F),
        )
      : base.colorScheme.copyWith(
          primary: fileBeamIndigo,
          onPrimary: Colors.white,
          primaryContainer: const Color(0xFFE4E1FF),
          onPrimaryContainer: const Color(0xFF30287A),
          secondaryContainer: const Color(0xFFE6E5F6),
          onSecondaryContainer: const Color(0xFF38374E),
          tertiary: const Color(0xFF17695D),
          tertiaryContainer: const Color(0xFFCCEEE7),
          outline: fileBeamOutline,
        );
  return base.copyWith(
    colorScheme: colors,
    scaffoldBackgroundColor: dark
        ? colors.surface
        : base.scaffoldBackgroundColor,
    appBarTheme: AppBarTheme(
      centerTitle: false,
      titleSpacing: 20,
      scrolledUnderElevation: 0,
      backgroundColor: dark ? colors.surface : base.scaffoldBackgroundColor,
      titleTextStyle: base.textTheme.titleLarge?.copyWith(
        fontSize: 24,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.4,
        color: colors.onSurface,
      ),
    ),
    cardTheme: CardThemeData(
      color: dark ? colors.surfaceContainer : Colors.white,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: colors.outlineVariant),
      ),
    ),
    inputDecorationTheme: InputDecorationThemeData(
      filled: true,
      fillColor: colors.surfaceContainer,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide(color: colors.outlineVariant),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide(color: colors.primary, width: 2),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: dark ? colors.surfaceContainerLow : colors.surface,
      indicatorColor: colors.primaryContainer,
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          color: states.contains(WidgetState.selected)
              ? colors.onPrimaryContainer
              : colors.onSurfaceVariant,
        ),
      ),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => base.textTheme.labelMedium?.copyWith(
          color: states.contains(WidgetState.selected)
              ? colors.onSurface
              : colors.onSurfaceVariant,
        ),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: fileBeamIndigo,
        foregroundColor: Colors.white,
        elevation: 0,
        minimumSize: const Size(0, 48),
        shape: const StadiumBorder(),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: colors.onSecondaryContainer,
        side: BorderSide(color: colors.outline),
        minimumSize: const Size(0, 46),
        shape: const StadiumBorder(),
      ),
    ),
  );
}

enum FileBeamTransferGlyph {
  sendFile('send_file', Icons.drive_file_move_outlined, 20),
  sent('sent', Icons.upload_outlined, 19),
  received('received', Icons.download_outlined, 19);

  const FileBeamTransferGlyph(this.assetName, this.fallback, this.size);

  final String assetName;
  final IconData fallback;
  final double size;
}

class FileBeamTransferIcon extends StatelessWidget {
  const FileBeamTransferIcon({
    super.key,
    required this.glyph,
    required this.color,
  });

  final FileBeamTransferGlyph glyph;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final fallback = Icon(glyph.fallback, size: glyph.size, color: color);
    return SvgPicture.asset(
      'assets/transfer_icons/${glyph.assetName}.svg',
      width: glyph.size,
      height: glyph.size,
      colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
      excludeFromSemantics: true,
      placeholderBuilder: (_) => fallback,
      errorBuilder: (_, _, _) => fallback,
    );
  }
}

class FileBeamSummary extends StatelessWidget {
  const FileBeamSummary({
    super.key,
    required this.title,
    this.detail,
    this.child,
    this.centered = false,
  });

  final String title;
  final String? detail;
  final Widget? child;
  final bool centered;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              title,
              textAlign: centered ? TextAlign.center : TextAlign.start,
              style: theme.textTheme.titleMedium?.copyWith(
                fontSize: 19,
                fontWeight: FontWeight.w700,
              ),
            ),
            if (detail != null) ...[
              const SizedBox(height: 6),
              Text(
                detail!,
                textAlign: centered ? TextAlign.center : TextAlign.start,
                style: TextStyle(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontSize: 13,
                ),
              ),
            ],
            if (child != null) ...[const SizedBox(height: 12), child!],
          ],
        ),
      ),
    );
  }
}

/// Keeps the main action at the bottom while allowing content and actions
/// to scroll together on short screens or with large accessibility text.
class FileBeamFlow extends StatelessWidget {
  const FileBeamFlow({super.key, required this.content, required this.actions});

  final List<Widget> content;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => CustomScrollView(
    slivers: [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
        sliver: SliverList.list(children: content),
      ),
      SliverFillRemaining(
        hasScrollBody: false,
        child: Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: actions,
            ),
          ),
        ),
      ),
    ],
  );
}
