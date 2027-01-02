import 'package:material_ui/material_ui.dart';

/// Shows a back affordance only for routes that can be popped.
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
      icon: const Icon(Icons.arrow_back_rounded, size: 22),
      onPressed: () => Navigator.maybePop(context),
    );
  }
}
