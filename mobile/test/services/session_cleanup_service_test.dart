import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/services/session_cleanup_service.dart';

void main() {
  test('clears memory before persistent offline data', () async {
    final calls = <String>[];
    final cleaner = SessionCleanupService.forTesting(
      invalidateSession: () => calls.add('invalidate'),
      clearMemory: [
        () => calls.add('accounts'),
        () => calls.add('transactions'),
        () => calls.add('chats'),
      ],
      clearOfflineData: () async => calls.add('offline'),
    );

    await cleaner.clear();

    expect(
      calls,
      ['invalidate', 'accounts', 'transactions', 'chats', 'offline'],
    );
  });

  test('attempts every cleanup after an earlier cleanup fails', () async {
    final calls = <String>[];
    final cleaner = SessionCleanupService.forTesting(
      invalidateSession: () => calls.add('invalidate'),
      clearMemory: [
        () {
          calls.add('accounts');
          throw StateError('accounts failed');
        },
        () => calls.add('transactions'),
      ],
      clearOfflineData: () async => calls.add('offline'),
    );

    await expectLater(cleaner.clear(), throwsStateError);

    expect(calls, ['invalidate', 'accounts', 'transactions', 'offline']);
  });

  test('memory-only cleanup preserves persistent offline data', () async {
    final calls = <String>[];
    final cleaner = SessionCleanupService.forTesting(
      invalidateSession: () => calls.add('invalidate'),
      clearMemory: [() => calls.add('memory')],
      clearOfflineData: () async => calls.add('offline'),
    );

    await cleaner.clearMemory();

    expect(calls, ['invalidate', 'memory']);
  });
}
