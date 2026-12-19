import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Set<String> _messageKeys(String path) =>
    (jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>)
        .keys
        .where((key) => !key.startsWith('@'))
        .toSet();

void main() {
  test('Swedish translates every English message', () {
    final english = _messageKeys('lib/l10n/app_en.arb');
    final swedish = _messageKeys('lib/l10n/app_sv.arb');

    expect(english.difference(swedish), isEmpty, reason: 'missing in app_sv.arb');
    expect(swedish.difference(english), isEmpty, reason: 'not in app_en.arb');
  });
}
