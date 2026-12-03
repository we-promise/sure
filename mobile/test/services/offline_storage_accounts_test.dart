import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/account.dart';
import 'package:sure_mobile/services/offline_storage_service.dart';

void main() {
  group('OfflineStorageService.accountToMap', () {
    test('cached accounts keep exact balance, status and institution', () {
      final account = Account(
        id: 'a1',
        name: 'Checking',
        balance: r'$1,234.56',
        balanceCents: 123456,
        currency: 'USD',
        classification: 'asset',
        accountType: 'depository',
        status: 'active',
        institutionName: 'Credit Union',
      );

      final cached = Account.fromJson(OfflineStorageService.accountToMap(account));

      expect(cached.id, 'a1');
      expect(cached.balance, r'$1,234.56');
      expect(cached.balanceCents, 123456);
      expect(cached.status, 'active');
      expect(cached.institutionName, 'Credit Union');
      expect(cached.classification, 'asset');
      expect(cached.accountType, 'depository');
    });

    test('rows without the newer fields still load', () {
      final account = Account(
        id: 'a2',
        name: 'Savings',
        balance: r'$10.00',
        currency: 'USD',
        accountType: 'depository',
      );

      final cached = Account.fromJson(OfflineStorageService.accountToMap(account));

      expect(cached.balanceCents, isNull);
      expect(cached.status, isNull);
      expect(cached.institutionName, isNull);
    });
  });
}
