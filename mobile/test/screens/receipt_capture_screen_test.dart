import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sure_mobile/l10n/app_localizations.dart';
import 'package:sure_mobile/models/account.dart';
import 'package:sure_mobile/providers/accounts_provider.dart';
import 'package:sure_mobile/providers/privacy_provider.dart';
import 'package:sure_mobile/providers/transactions_provider.dart';
import 'package:sure_mobile/screens/receipt_capture_screen.dart';
import 'package:sure_mobile/services/preferences_service.dart';
import 'package:sure_mobile/services/receipts_service.dart';
import 'package:sure_mobile/theme/sure_theme.dart';

class _FakeImagePicker implements ImagePicker {
  _FakeImagePicker({this.single});

  final XFile? single;
  final List<String> calls = [];

  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) async {
    calls.add('single');
    return single;
  }

  @override
  Future<List<XFile>> pickMultiImage({
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    int? limit,
    bool requestFullMetadata = true,
  }) async {
    calls.add('multi:$limit');
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakePreferences implements PreferencesService {
  _FakePreferences({Future<String?>? lastAccountId, this.failWrites = false})
      : lastAccountId = lastAccountId ?? Future.value(null);

  final Future<String?> lastAccountId;
  final bool failWrites;

  @override
  Future<String?> getLastReceiptAccountId() => lastAccountId;

  @override
  Future<void> setLastReceiptAccountId(String id) async {
    if (failWrites) throw Exception('disk full');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ClosingReceiptsService extends ReceiptsService {
  _ClosingReceiptsService({super.client});

  int closes = 0;

  @override
  void close() {
    closes++;
    super.close();
  }
}

class _RecordingTransactionsProvider extends TransactionsProvider {
  final List<String> staleAccounts = [];

  @override
  void markAccountStale(String accountId) => staleAccounts.add(accountId);
}

class _FakeAccountsProvider extends AccountsProvider {
  List<Account> _loaded = [];
  bool _loading = true;

  void finishLoading(List<Account> accounts) {
    _loaded = accounts;
    _loading = false;
    notifyListeners();
  }

  @override
  List<Account> get accounts => _loaded;

  @override
  bool get isLoading => _loading;

  @override
  bool get isInitializing => _loading;
}

void main() {
  final accounts = [
    Account(
        id: 'acct_1',
        name: 'Checking',
        balance: 'PLN 1',
        currency: 'PLN',
        accountType: 'depository'),
    Account(
        id: 'acct_2',
        name: 'Revolut',
        balance: '€250.40',
        currency: 'EUR',
        accountType: 'depository'),
  ];
  final photo = XFile.fromData(Uint8List.fromList([0xFF, 0xD8]),
      path: '/photos/r.jpg', mimeType: 'image/jpeg');

  late _RecordingTransactionsProvider transactions;

  setUp(() {
    PreferencesService.resetForTest();
    transactions = _RecordingTransactionsProvider();
  });

  Future<void> pump(
    WidgetTester tester, {
    List<String>? uploadedTo,
    String? initialAccountId,
    Future<List<XFile>?> Function(int maxPages)? scanDocument,
    Future<List<XFile>> Function(int limit)? pickFromGallery,
    bool hideAmounts = false,
    Future<http.Response> Function(int attempt)? respond,
    Duration timeout = ReceiptsService.defaultTimeout,
    PreferencesService? preferences,
    AccountsProvider? accountsProvider,
  }) async {
    var attempts = 0;
    await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<PrivacyProvider>(
              create: (_) => PrivacyProvider(initialHidden: hideAmounts)),
          ChangeNotifierProvider<TransactionsProvider>.value(
              value: transactions),
          if (accountsProvider != null)
            ChangeNotifierProvider<AccountsProvider>.value(
                value: accountsProvider),
        ],
        child: MaterialApp(
          theme: SureTheme.light,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: ReceiptCaptureScreen(
            accounts: accountsProvider == null ? accounts : null,
            initialAccountId: initialAccountId,
            preferences: preferences,
            accessTokenLoader: () async => 'token',
            scanDocument: scanDocument ?? (_) async => [photo],
            pickFromGallery: pickFromGallery ?? (_) async => [photo],
            service: ReceiptsService(client: MockClient((request) async {
              uploadedTo
                  ?.add(utf8.decode(request.bodyBytes, allowMalformed: true));
              attempts++;
              if (respond != null) return respond(attempts);
              return http.Response(
                  jsonEncode({
                    'id': 's',
                    'status': 'processing',
                    'account_id': 'acct_2'
                  }),
                  202);
            }), timeout: timeout),
          ),
        )));
    // An indeterminate progress bar never settles.
    if (accountsProvider?.isLoading ?? false) {
      await tester.pump();
    } else {
      await tester.pumpAndSettle();
    }
  }

  String uploadId(String body) => RegExp(
          r'name="client_upload_id"\r\n\r\n([^\r]+)')
      .firstMatch(body)!
      .group(1)!;

  FilledButton uploadButton(WidgetTester tester) => tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Upload receipt'));

  testWidgets('upload is disabled until a photo is picked', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await pump(tester);

    expect(uploadButton(tester).onPressed, isNull);

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();

    expect(uploadButton(tester).onPressed, isNotNull);
  });

  testWidgets('preselects the last account used', (tester) async {
    SharedPreferences.setMockInitialValues(
        {'receipt_last_account_id': 'acct_2'});
    await pump(tester);

    expect(find.text('Revolut'), findsOneWidget);
    expect(find.text('Checking'), findsNothing);
  });

  testWidgets('uploads to the selected account and remembers it',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'receipt_last_account_id': 'acct_2'});
    final bodies = <String>[];
    await pump(tester, uploadedTo: bodies);

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pumpAndSettle();

    expect(bodies.single, contains('acct_2'));
    expect(transactions.staleAccounts, ['acct_2']);
    expect(
        await PreferencesService.instance.getLastReceiptAccountId(), 'acct_2');
  });

  testWidgets('an initial account wins over the last one used', (tester) async {
    SharedPreferences.setMockInitialValues(
        {'receipt_last_account_id': 'acct_2'});
    await pump(tester, initialAccountId: 'acct_1');

    expect(find.text('Checking'), findsOneWidget);
    expect(find.text('Revolut'), findsNothing);
  });

  testWidgets('camera opens the document scanner for the remaining photo slots',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final limits = <int>[];
    await pump(tester, scanDocument: (maxPages) async {
      limits.add(maxPages);
      return [photo, photo];
    });

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();

    expect(limits, [5, 3]);
  });

  testWidgets('gallery opens for the remaining photo slots', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final limits = <int>[];
    await pump(tester, pickFromGallery: (limit) async {
      limits.add(limit);
      return [photo, photo];
    });

    await tester.tap(find.text('Choose from gallery'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose from gallery'));
    await tester.pumpAndSettle();

    expect(limits, [5, 3]);
  });

  group('pickGalleryPhotos', () {
    test('passes the limit to the multi-photo picker', () async {
      final picker = _FakeImagePicker();

      await pickGalleryPhotos(picker, 3);

      expect(picker.calls, ['multi:3']);
    });

    test('uses the single-photo picker for one free slot', () async {
      final picker = _FakeImagePicker(single: photo);

      expect(await pickGalleryPhotos(picker, 1), [photo]);
      expect(picker.calls, ['single']);
      expect(await pickGalleryPhotos(_FakeImagePicker(), 1), isEmpty);
    });
  });

  testWidgets('a cancelled scan adds nothing', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await pump(tester, scanDocument: (_) async => null);

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();

    expect(uploadButton(tester).onPressed, isNull);
  });

  testWidgets('a scanner failure is reported', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await pump(tester, scanDocument: (_) async => throw Exception('no camera'));

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();

    expect(find.textContaining("Couldn't open the scanner"), findsOneWidget);
    expect(uploadButton(tester).onPressed, isNull);
  });

  testWidgets('a gallery failure is reported', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await pump(tester, pickFromGallery: (_) async => throw Exception('no access'));

    await tester.tap(find.text('Choose from gallery'));
    await tester.pumpAndSettle();

    expect(find.textContaining("Couldn't open your photos"), findsOneWidget);
    expect(uploadButton(tester).onPressed, isNull);
  });

  testWidgets('the account picker shows each balance and currency',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'receipt_last_account_id': 'acct_2'});
    await pump(tester);

    expect(find.text('€250.40'), findsOneWidget);
    expect(find.text('EUR'), findsOneWidget);
  });

  testWidgets('the account picker masks balances in privacy mode',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'receipt_last_account_id': 'acct_2'});
    await pump(tester, hideAmounts: true);

    expect(find.text('€250.40'), findsNothing);
    expect(find.text('€••••'), findsOneWidget);
    expect(find.text('EUR'), findsOneWidget);
  });

  testWidgets('a retry sends the same upload id; changed photos get a new one',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final bodies = <String>[];
    await pump(tester,
        uploadedTo: bodies,
        respond: (_) async => http.Response(
            jsonEncode({'error': 'unavailable', 'message': 'Try later'}),
            503));

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pumpAndSettle();

    final ids = bodies.map(uploadId).toList();
    expect(ids, hasLength(3));
    expect(ids[0], matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-')));
    expect(ids[1], ids[0]);
    expect(ids[2], isNot(ids[0]));
    expect(transactions.staleAccounts, isEmpty);
  });

  testWidgets('a timed-out upload says a retry from this screen is safe',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await pump(tester,
        respond: (_) => Completer<http.Response>().future,
        timeout: const Duration(seconds: 1));

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();

    expect(
        find.textContaining(
            'Trying again now with the same photos and account is safe'),
        findsOneWidget);
    expect(find.textContaining('If you leave this screen'), findsOneWidget);
    expect(find.textContaining('TimeoutException'), findsNothing);
    expect(uploadButton(tester).onPressed, isNotNull);
  });

  testWidgets('a broken connection says a retry from this screen is safe',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await pump(tester,
        respond: (_) async => throw http.ClientException(
            'SocketException: Connection reset by peer'));

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pumpAndSettle();

    expect(find.textContaining('The upload was interrupted'), findsOneWidget);
    expect(find.textContaining('SocketException'), findsNothing);
  });

  testWidgets('the remembered account read late does not change an upload',
      (tester) async {
    final lastAccountId = Completer<String?>();
    final response = Completer<http.Response>();
    await pump(tester,
        preferences: _FakePreferences(lastAccountId: lastAccountId.future),
        respond: (_) => response.future);

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pump();
    lastAccountId.complete('acct_2');
    await tester.pump();

    expect(find.text('Checking'), findsOneWidget);
    expect(find.text('Revolut'), findsNothing);

    response.complete(http.Response(
        jsonEncode({'id': 's', 'status': 'processing', 'account_id': 'acct_1'}),
        202));
    await tester.pumpAndSettle();
  });

  testWidgets('failing to remember the account still reports the upload',
      (tester) async {
    final bodies = <String>[];
    await pump(tester,
        uploadedTo: bodies,
        preferences: _FakePreferences(failWrites: true));

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Receipt uploaded'), findsOneWidget);
    expect(find.textContaining("Couldn't upload"), findsNothing);
    expect(bodies, hasLength(1));
  });

  testWidgets('accounts that load after the screen opens can be picked',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final accountsProvider = _FakeAccountsProvider();
    await pump(tester, accountsProvider: accountsProvider);

    await tester.tap(find.text('Take photo'));
    await tester.pump();
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(uploadButton(tester).onPressed, isNull);

    accountsProvider.finishLoading(accounts);
    await tester.pumpAndSettle();

    expect(find.text('Checking'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(uploadButton(tester).onPressed, isNotNull);
  });

  testWidgets('says so when there are no accounts once loading ends',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final accountsProvider = _FakeAccountsProvider()..finishLoading([]);
    await pump(tester, accountsProvider: accountsProvider);

    expect(find.text('There are no accounts to add this receipt to yet.'),
        findsOneWidget);
  });

  testWidgets('moving the receipt to another account starts a new upload id',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final bodies = <String>[];
    await pump(tester,
        uploadedTo: bodies,
        respond: (_) async => http.Response(
            jsonEncode({'error': 'unavailable', 'message': 'Try later'}),
            503));

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Checking'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Revolut').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pumpAndSettle();

    expect(bodies[0], contains('acct_1'));
    expect(bodies[1], contains('acct_2'));
    final ids = bodies.map(uploadId).toList();
    expect(ids[1], isNot(ids[0]));
    expect(ids[2], ids[1]);
  });

  testWidgets('a 409 shows the server message and the next try uses a new id',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final bodies = <String>[];
    await pump(tester,
        uploadedTo: bodies,
        respond: (attempt) async => attempt == 1
            ? http.Response(
                jsonEncode({
                  'error': 'conflict',
                  'message':
                      'client_upload_id belongs to an upload you can no longer see.'
                }),
                409)
            : http.Response(
                jsonEncode(
                    {'id': 's', 'status': 'processing', 'account_id': 'acct_1'}),
                202));

    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pumpAndSettle();

    expect(find.textContaining('belongs to an upload you can no longer see'),
        findsOneWidget);

    await tester.tap(find.text('Upload receipt'));
    await tester.pumpAndSettle();

    final ids = bodies.map(uploadId).toList();
    expect(ids, hasLength(2));
    expect(ids[1], isNot(ids[0]));
    expect(transactions.staleAccounts, ['acct_1']);
  });

  testWidgets('reports an upload the server accepts after the screen closed',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final answer = Completer<http.Response>();
    final uploaded = <String>[];
    final service =
        _ClosingReceiptsService(client: MockClient((_) => answer.future));
    await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<PrivacyProvider>(
              create: (_) => PrivacyProvider(initialHidden: false)),
          ChangeNotifierProvider<TransactionsProvider>.value(
              value: transactions),
        ],
        child: MaterialApp(
          theme: SureTheme.light,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => ReceiptCaptureScreen(
                    accounts: accounts,
                    initialAccountId: 'acct_1',
                    accessTokenLoader: () async => 'token',
                    scanDocument: (_) async => [photo],
                    onUploaded: (scan) => uploaded.add(scan.accountId),
                    service: service,
                  ),
                )),
                child: const Text('open'),
              ),
            ),
          ),
        )));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pump();

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(ReceiptCaptureScreen), findsNothing);
    expect(uploaded, isEmpty);
    // Closing now would abort the upload.
    expect(service.closes, 0);

    answer.complete(http.Response(
        jsonEncode({'id': 's', 'status': 'processing', 'account_id': 'acct_1'}),
        202));
    await tester.pumpAndSettle();

    expect(uploaded, ['acct_1']);
    expect(transactions.staleAccounts, ['acct_1']);
    expect(find.text('open'), findsOneWidget);
    expect(service.closes, 1);
  });

  Future<NavigatorState> pumpOpenedFromAList(
      WidgetTester tester, ReceiptsService service) async {
    await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<PrivacyProvider>(
              create: (_) => PrivacyProvider(initialHidden: false)),
          ChangeNotifierProvider<TransactionsProvider>.value(
              value: transactions),
        ],
        child: MaterialApp(
          theme: SureTheme.light,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: const Text('list'),
        )));
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(MaterialPageRoute<void>(
      builder: (_) => ReceiptCaptureScreen(
        accounts: accounts,
        preferences: _FakePreferences(),
        accessTokenLoader: () async => 'token',
        scanDocument: (_) async => [photo],
        service: service,
      ),
    ));
    await tester.pumpAndSettle();
    return navigator;
  }

  testWidgets('a finished upload leaves a route opened over the screen alone',
      (tester) async {
    final answer = Completer<http.Response>();
    final navigator = await pumpOpenedFromAList(
        tester, ReceiptsService(client: MockClient((_) => answer.future)));
    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Upload receipt'));
    await tester.pump();

    navigator.push(MaterialPageRoute<void>(builder: (_) => const Text('over')));
    await tester.pumpAndSettle();
    answer.complete(http.Response(
        jsonEncode({'id': 's', 'status': 'processing', 'account_id': 'acct_1'}),
        202));
    await tester.pumpAndSettle();

    expect(find.text('over'), findsOneWidget);
  });

  testWidgets('closing the screen without an upload closes its service',
      (tester) async {
    final service = _ClosingReceiptsService(
        client: MockClient((_) async => http.Response('', 500)));
    final navigator = await pumpOpenedFromAList(tester, service);

    navigator.pop();
    await tester.pumpAndSettle();

    expect(find.text('list'), findsOneWidget);
    expect(service.closes, 1);
  });

  testWidgets('a remembered account that cannot be read keeps the first one',
      (tester) async {
    final lastAccountId = Completer<String?>();
    await pump(tester,
        preferences: _FakePreferences(lastAccountId: lastAccountId.future));

    lastAccountId.completeError(Exception('storage locked'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Checking'), findsOneWidget);
  });
}
