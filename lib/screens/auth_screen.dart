import 'package:firebase_auth/firebase_auth.dart';
import 'package:material_ui/material_ui.dart';

import '../services/user_service.dart';
import '../widgets/apple_back_button.dart';

/// Maps Firebase Auth error codes and common exceptions to user-friendly text.
String _friendlyAuthError(Object error) {
  // FirebaseAuthException carries a code we can match on.
  if (error is FirebaseAuthException) {
    switch (error.code) {
      // Login
      case 'user-not-found':
        return 'No account found with this email. Check the address or sign up.';
      case 'wrong-password':
      case 'invalid-credential':
        return 'Incorrect email or password. Please try again.';
      case 'user-disabled':
        return 'This account has been disabled. Contact support.';
      case 'too-many-requests':
        return 'Too many attempts. Please wait a moment and try again.';
      case 'invalid-email':
        return 'That email address is not valid.';

      // Signup
      case 'email-already-in-use':
        return 'An account with this email already exists. Try logging in.';
      case 'weak-password':
        return 'Password is too weak. Use at least 6 characters.';
      case 'operation-not-allowed':
        return 'This sign-in method is not enabled. Contact support.';

      // Phone auth
      case 'invalid-phone-number':
        return 'The phone number is not valid. Include the country code (e.g. +1).';
      case 'invalid-verification-code':
        return 'The code you entered is incorrect. Check and try again.';
      case 'session-expired':
        return 'The verification code has expired. Request a new one.';
      case 'quota-exceeded':
        return 'SMS quota exceeded. Please try again later.';

      // Linking (anonymous → email)
      case 'credential-already-in-use':
        return 'This credential is already linked to another account.';
      case 'provider-already-linked':
        return 'This account is already linked.';

      // Network
      case 'network-request-failed':
        return 'Network error. Check your internet connection and try again.';
    }
  }

  // Generic Exception with a message
  final msg = error.toString().replaceAll('Exception: ', '');

  // Strip the Firebase "[code] " prefix if present
  final bracketMatch = RegExp(r'^\[[\w-]+\]\s*').firstMatch(msg);
  if (bracketMatch != null) {
    return msg.substring(bracketMatch.end);
  }
  return msg;
}

class AuthScreen extends StatefulWidget {
  const AuthScreen({super.key});

  @override
  State<AuthScreen> createState() => _AuthScreenState();
}

class _AuthScreenState extends State<AuthScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  bool _isLogin = true;

  // Email fields
  final _emailCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _usernameCtrl = TextEditingController();
  final _displayNameCtrl = TextEditingController();

  // Phone fields
  final _phoneCtrl = TextEditingController();
  final _smsCodeCtrl = TextEditingController();
  String? _verificationId;
  bool _codeSent = false;

  String? _error;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    _emailCtrl.dispose();
    _passwordCtrl.dispose();
    _usernameCtrl.dispose();
    _displayNameCtrl.dispose();
    _phoneCtrl.dispose();
    _smsCodeCtrl.dispose();
    super.dispose();
  }

  Future<void> _handleEmailSubmit() async {
    setState(() {
      _error = null;
      _loading = true;
    });

    try {
      if (_isLogin) {
        await UserService.loginWithEmail(
          email: _emailCtrl.text.trim(),
          password: _passwordCtrl.text,
        );
        final hasProfile = await UserService.hasProfile();
        if (!hasProfile && mounted) {
          setState(() => _loading = false);
          _showProfileSetupDialog(_emailCtrl.text.trim());
          return;
        }
      } else {
        if (_usernameCtrl.text.trim().length < 3) {
          throw Exception('Username must be at least 3 characters');
        }
        if (_displayNameCtrl.text.trim().isEmpty) {
          throw Exception('Display name is required');
        }
        await UserService.registerWithEmail(
          email: _emailCtrl.text.trim(),
          password: _passwordCtrl.text,
          username: _usernameCtrl.text.trim(),
          displayName: _displayNameCtrl.text.trim(),
        );
      }
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = _friendlyAuthError(e);
          _loading = false;
        });
      }
    }
  }

  Future<void> _handleSendCode() async {
    final phone = _phoneCtrl.text.trim();
    if (phone.isEmpty) {
      setState(() => _error = 'Enter phone number');
      return;
    }

    setState(() {
      _error = null;
      _loading = true;
    });

    await UserService.sendPhoneVerification(
      phoneNumber: phone,
      onCodeSent: (vId) {
        if (mounted) {
          setState(() {
            _verificationId = vId;
            _codeSent = true;
            _loading = false;
          });
        }
      },
      onError: (err) {
        if (mounted) {
          setState(() {
            _error = err;
            _loading = false;
          });
        }
      },
      onAutoVerified: (credential) async {
        try {
          await UserService.verifyPhoneCode(
            verificationId: credential.verificationId ?? '',
            smsCode: credential.smsCode ?? '',
          );
          final hasProfile = await UserService.hasProfile();
          if (mounted) {
            if (!hasProfile) {
              _showProfileSetupDialog(phone);
            } else {
              Navigator.pop(context, true);
            }
          }
        } catch (e) {
          if (mounted) {
            setState(() {
              _error = _friendlyAuthError(e);
              _loading = false;
            });
          }
        }
      },
    );
  }

  Future<void> _handleVerifyCode() async {
    setState(() {
      _error = null;
      _loading = true;
    });

    try {
      await UserService.verifyPhoneCode(
        verificationId: _verificationId!,
        smsCode: _smsCodeCtrl.text.trim(),
      );
      final hasProfile = await UserService.hasProfile();
      if (mounted) {
        if (!hasProfile) {
          setState(() => _loading = false);
          _showProfileSetupDialog(_phoneCtrl.text.trim());
        } else {
          Navigator.pop(context, true);
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = _friendlyAuthError(e);
          _loading = false;
        });
      }
    }
  }

  Future<void> _showProfileSetupDialog(String emailOrPhone) async {
    final isEmail = emailOrPhone.contains('@');
    final usernameCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    String? dialogError;

    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('Set Up Profile'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: usernameCtrl,
                decoration: const InputDecoration(
                  labelText: 'Username',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(
                  labelText: 'Display Name',
                  border: OutlineInputBorder(),
                ),
              ),
              if (dialogError != null) ...[
                const SizedBox(height: 8),
                Text(
                  dialogError!,
                  style: TextStyle(
                    color: Theme.of(ctx).colorScheme.error,
                    fontSize: 12,
                  ),
                ),
              ],
            ],
          ),
          actions: [
            FilledButton(
              onPressed: () async {
                if (usernameCtrl.text.trim().length < 3) {
                  setDialogState(
                    () =>
                        dialogError = 'Username must be at least 3 characters',
                  );
                  return;
                }
                if (nameCtrl.text.trim().isEmpty) {
                  setDialogState(
                    () => dialogError = 'Display name is required',
                  );
                  return;
                }
                try {
                  await UserService.setupProfile(
                    username: usernameCtrl.text.trim(),
                    displayName: nameCtrl.text.trim(),
                    email: isEmail ? emailOrPhone : null,
                    phone: isEmail ? null : emailOrPhone,
                  );
                  if (ctx.mounted) Navigator.pop(ctx, true);
                } catch (e) {
                  setDialogState(
                    () => dialogError = e.toString().replaceAll(
                      'Exception: ',
                      '',
                    ),
                  );
                }
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );

    if (result == true && mounted) {
      Navigator.pop(context, true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        leading: fileBeamBackButton(context),
        title: const Text('Account'),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(22, 12, 22, 28),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Your people,\none tap away.',
                    style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.8,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Sign in to find friends and send files privately.',
                    style: TextStyle(
                      color: cs.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                  const SizedBox(height: 22),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(18),
                      child: Column(
                        children: [
                          TabBar(
                            controller: _tabController,
                            tabs: const [
                              Tab(text: 'Email'),
                              Tab(text: 'Phone'),
                            ],
                            onTap: (_) => setState(() => _error = null),
                          ),
                          const SizedBox(height: 22),
                          AnimatedBuilder(
                            animation: _tabController,
                            builder: (context, _) => _tabController.index == 0
                                ? _buildEmailTab()
                                : _buildPhoneTab(),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildEmailTab() {
    final cs = Theme.of(context).colorScheme;

    return Column(
      children: [
        if (!_isLogin) ...[
          TextField(
            controller: _usernameCtrl,
            decoration: const InputDecoration(
              labelText: 'Username',
              border: OutlineInputBorder(),
            ),
            textInputAction: TextInputAction.next,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _displayNameCtrl,
            decoration: const InputDecoration(
              labelText: 'Display Name',
              border: OutlineInputBorder(),
            ),
            textInputAction: TextInputAction.next,
          ),
          const SizedBox(height: 12),
        ],
        TextField(
          controller: _emailCtrl,
          decoration: const InputDecoration(
            labelText: 'Email',
            border: OutlineInputBorder(),
          ),
          keyboardType: TextInputType.emailAddress,
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _passwordCtrl,
          decoration: const InputDecoration(
            labelText: 'Password',
            border: OutlineInputBorder(),
          ),
          obscureText: true,
          onSubmitted: (_) => _handleEmailSubmit(),
        ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(_error!, style: TextStyle(color: cs.error, fontSize: 12)),
        ],
        const SizedBox(height: 16),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            onPressed: _loading ? null : _handleEmailSubmit,
            child: _loading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(_isLogin ? 'Log In' : 'Create Account'),
          ),
        ),
        const SizedBox(height: 12),
        TextButton(
          onPressed: () => setState(() {
            _isLogin = !_isLogin;
            _error = null;
          }),
          child: Text(
            _isLogin
                ? "Don't have an account? Sign up"
                : 'Already have an account? Log in',
          ),
        ),
      ],
    );
  }

  Widget _buildPhoneTab() {
    final cs = Theme.of(context).colorScheme;

    return Column(
      children: [
        TextField(
          controller: _phoneCtrl,
          decoration: const InputDecoration(
            labelText: 'Phone number (e.g. +1234567890)',
            border: OutlineInputBorder(),
          ),
          keyboardType: TextInputType.phone,
          enabled: !_codeSent,
        ),
        if (_codeSent) ...[
          const SizedBox(height: 12),
          TextField(
            controller: _smsCodeCtrl,
            decoration: const InputDecoration(
              labelText: 'SMS Code',
              border: OutlineInputBorder(),
            ),
            keyboardType: TextInputType.number,
            onSubmitted: (_) => _handleVerifyCode(),
          ),
        ],
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(_error!, style: TextStyle(color: cs.error, fontSize: 12)),
        ],
        const SizedBox(height: 16),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            onPressed: _loading
                ? null
                : (_codeSent ? _handleVerifyCode : _handleSendCode),
            child: _loading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(_codeSent ? 'Verify Code' : 'Send Code'),
          ),
        ),
        if (_codeSent)
          TextButton(
            onPressed: () => setState(() {
              _codeSent = false;
              _verificationId = null;
              _smsCodeCtrl.clear();
              _error = null;
            }),
            child: const Text('Change number'),
          ),
      ],
    );
  }
}
