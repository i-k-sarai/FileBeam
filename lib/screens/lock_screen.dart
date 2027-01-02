import 'package:material_ui/material_ui.dart';

import '../services/auth_service.dart';
import '../widgets/filebeam_design.dart';

class LockScreen extends StatefulWidget {
  final VoidCallback onUnlocked;
  const LockScreen({super.key, required this.onUnlocked});

  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen> {
  final _controller = TextEditingController();
  bool _obscure = true;
  String? _error;
  bool _loading = false;
  bool _biometricAvailable = false;

  @override
  void initState() {
    super.initState();
    _checkBiometric();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _checkBiometric() async {
    final available = await AuthService.isBiometricAvailable();
    final enabled = await AuthService.isBiometricEnabled();
    if (available && enabled) {
      setState(() => _biometricAvailable = true);
      _tryBiometric();
    }
  }

  Future<void> _tryBiometric() async {
    final success = await AuthService.authenticateWithBiometrics();
    if (success && mounted) {
      widget.onUnlocked();
    }
  }

  Future<void> _submit() async {
    final password = _controller.text;
    if (password.isEmpty) {
      setState(() => _error = 'Enter your password');
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });

    final valid = await AuthService.verifyPassword(password);
    if (!mounted) return;

    if (valid) {
      widget.onUnlocked();
    } else {
      setState(() {
        _loading = false;
        _error = 'Incorrect password';
        _controller.clear();
      });
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      automaticallyImplyLeading: false,
      title: const Text('FileBeam locked'),
    ),
    body: SafeArea(
      child: FileBeamFlow(
        content: [
          const FileBeamSummary(
            title: 'Unlock FileBeam',
            detail: 'Enter your app password to continue.',
            child: Align(
              alignment: Alignment.centerLeft,
              child: Icon(Icons.lock_outline),
            ),
          ),
          const SizedBox(height: 20),
          TextField(
            controller: _controller,
            obscureText: _obscure,
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: 'Password',
              prefixIcon: const Icon(Icons.lock_outline),
              suffixIcon: IconButton(
                tooltip: _obscure ? 'Show password' : 'Hide password',
                icon: Icon(_obscure ? Icons.visibility_off : Icons.visibility),
                onPressed: () => setState(() => _obscure = !_obscure),
              ),
              errorText: _error,
            ),
          ),
        ],
        actions: [
          FilledButton(
            onPressed: _loading ? null : _submit,
            child: _loading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('Unlock'),
          ),
          if (_biometricAvailable)
            OutlinedButton(
              onPressed: _loading ? null : _tryBiometric,
              child: const Text('Use biometrics'),
            ),
        ],
      ),
    ),
  );
}
