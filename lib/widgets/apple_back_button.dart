import 'package:material_ui/material_ui.dart';

/// Returns an iOS-style chevron for routes that can be popped. Keeping the
/// check here preserves root app bars without a back affordance.
Widget? fileBeamBackButton(BuildContext context) {
  if (ModalRoute.of(context)?.canPop != true) return null;
  return const FileBeamBackButton();
}

class FileBeamBackButton extends StatelessWidget {
  const FileBeamBackButton({super.key});

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: MaterialLocalizations.of(context).backButtonTooltip,
      icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
      onPressed: () => Navigator.maybePop(context),
    );
  }
}
