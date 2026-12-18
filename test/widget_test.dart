import 'package:flutter_test/flutter_test.dart';

import 'package:p2p_file_transfer/crypto.dart';

void main() {
  test('generateSid returns a non-empty URL-safe string', () {
    final sid = generateSid();
    expect(sid.isNotEmpty, true);
    expect(RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(sid), true);
  });

  test('generateSecret returns a non-empty URL-safe string', () {
    final secret = generateSecret();
    expect(secret.isNotEmpty, true);
    expect(RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(secret), true);
  });
}
