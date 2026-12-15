import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image_picker/image_picker.dart';
import 'package:sure_mobile/services/receipts_service.dart';

/// Records the request and answers with [respond], which may never complete.
class _ManualClient extends http.BaseClient {
  _ManualClient(this.respond);

  final Future<http.StreamedResponse> Function() respond;
  http.BaseRequest? sent;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    sent = request;
    return respond();
  }

  @override
  void close() => closed = true;
}

void main() {
  XFile photo(String name) =>
      XFile.fromData(Uint8List.fromList([0xFF, 0xD8, 0xFF]), name: name, path: '/photos/$name', mimeType: 'image/jpeg');

  group('ReceiptsService', () {
    test('uploads account_id and every photo as files[]', () async {
      late http.Request sent;
      final service = ReceiptsService(
        client: MockClient((request) async {
          sent = request;
          return http.Response(
            jsonEncode({
              'id': 'scan_1',
              'status': 'processing',
              'account_id': 'acct_1',
              'transaction_id': 'tx_1',
              'review_reasons': [],
            }),
            202,
          );
        }),
      );

      final scan = await service.upload(
        accessToken: 'token',
        accountId: 'acct_1',
        files: [photo('a.jpg'), photo('b.jpg')],
        clientUploadId: 'upload-1',
      );

      expect(sent.method, 'POST');
      expect(sent.url.path, '/api/v1/receipts');
      expect(sent.headers['content-type'], startsWith('multipart/form-data'));
      final body = utf8.decode(sent.bodyBytes, allowMalformed: true);
      expect(body, contains('name="account_id"'));
      expect(body, contains('name="client_upload_id"\r\n\r\nupload-1'));
      expect('name="files[]"'.allMatches(body).length, 2);
      expect(body, contains('filename="a.jpg"'));
      expect(scan.id, 'scan_1');
      expect(scan.status, 'processing');
      expect(scan.transactionId, 'tx_1');
    });

    test('streams a photo from disk', () async {
      final dir = Directory.systemTemp.createTempSync('receipt_test');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/scan.jpg')..writeAsStringSync('JPEG-BYTES-ON-DISK');
      late http.Request sent;
      final service = ReceiptsService(
        client: MockClient((request) async {
          sent = request;
          return http.Response(jsonEncode({'id': 's', 'status': 'processing', 'account_id': 'a'}), 202);
        }),
      );

      await service.upload(accessToken: 'token', accountId: 'a', clientUploadId: 'upload-1', files: [XFile(file.path)]);

      final body = utf8.decode(sent.bodyBytes, allowMalformed: true);
      expect(body, contains('filename="scan.jpg"'));
      expect(body, contains('JPEG-BYTES-ON-DISK'));
    });

    test('sends picker photos without a mime type as image/jpeg', () async {
      late http.Request sent;
      final service = ReceiptsService(
        client: MockClient((request) async {
          sent = request;
          return http.Response(jsonEncode({'id': 's', 'status': 'processing', 'account_id': 'a'}), 202);
        }),
      );

      await service.upload(
        accessToken: 'token',
        accountId: 'a',
        clientUploadId: 'upload-1',
        files: [XFile.fromData(Uint8List.fromList([0xFF, 0xD8]), path: '/tmp/image_picker_123.jpg')],
      );

      expect(utf8.decode(sent.bodyBytes, allowMalformed: true), contains('content-type: image/jpeg'));
    });

    Future<String> uploadedBody(XFile file) async {
      late http.Request sent;
      final service = ReceiptsService(
        client: MockClient((request) async {
          sent = request;
          return http.Response(jsonEncode({'id': 's', 'status': 'processing', 'account_id': 'a'}), 202);
        }),
      );
      await service.upload(accessToken: 'token', accountId: 'a', clientUploadId: 'upload-1', files: [file]);
      return utf8.decode(sent.bodyBytes, allowMalformed: true);
    }

    test('labels a JPEG kept under its original extension by its bytes', () async {
      final body = await uploadedBody(
          XFile.fromData(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10]), path: '/tmp/image_picker_1.png'));

      expect(body, contains('content-type: image/jpeg'));
      expect(body, isNot(contains('content-type: image/png')));
    });

    test('keeps a genuine PNG as image/png', () async {
      final body = await uploadedBody(XFile.fromData(
          Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
          path: '/tmp/receipt.png'));

      expect(body, contains('content-type: image/png'));
    });

    test('the bytes win over a declared type that disagrees', () async {
      final body = await uploadedBody(XFile.fromData(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xDB]),
          path: '/tmp/receipt.heic', mimeType: 'image/heic'));

      expect(body, contains('content-type: image/jpeg'));
    });

    test('recognises WebP, HEIC and PDF bytes', () {
      List<int> ascii(String text) => text.codeUnits;

      expect(ReceiptsService.sniffMediaType([...ascii('RIFF'), 0, 0, 0, 0, ...ascii('WEBP')]).toString(),
          'image/webp');
      expect(ReceiptsService.sniffMediaType([0, 0, 0, 0x18, ...ascii('ftypheic')]).toString(), 'image/heic');
      expect(ReceiptsService.sniffMediaType([0, 0, 0, 0x18, ...ascii('ftypmif1')]).toString(), 'image/heif');
      expect(ReceiptsService.sniffMediaType(ascii('%PDF-1.7')).toString(), 'application/pdf');
      expect(ReceiptsService.sniffMediaType(ascii('not an image')), isNull);
      expect(ReceiptsService.sniffMediaType(const []), isNull);
    });

    test('names a photo without a file name', () async {
      late http.Request sent;
      final service = ReceiptsService(
        client: MockClient((request) async {
          sent = request;
          return http.Response(jsonEncode({'id': 's', 'status': 'processing', 'account_id': 'a'}), 202);
        }),
      );

      await service.upload(
        accessToken: 'token',
        accountId: 'a',
        clientUploadId: 'upload-1',
        files: [XFile.fromData(Uint8List.fromList([1]), mimeType: 'image/jpeg')],
      );

      expect(utf8.decode(sent.bodyBytes, allowMalformed: true), contains('filename="receipt-1.jpg"'));
    });

    test('takes 200, a repeated upload id, as success', () async {
      final service = ReceiptsService(
        client: MockClient((_) async => http.Response(
              jsonEncode({'id': 'scan_1', 'status': 'needs_review', 'account_id': 'acct_1'}),
              200,
            )),
      );

      final scan = await service.upload(
          accessToken: 'token', accountId: 'acct_1', clientUploadId: 'upload-1', files: [photo('a.jpg')]);

      expect(scan.id, 'scan_1');
      expect(scan.status, 'needs_review');
    });

    Future<ReceiptUploadException> uploadFails(MockClientHandler handler) async {
      try {
        await ReceiptsService(client: MockClient(handler)).upload(
            accessToken: 'token', accountId: 'a', clientUploadId: 'upload-1', files: [photo('a.jpg')]);
      } on ReceiptUploadException catch (error) {
        return error;
      }
      fail('the upload should have failed');
    }

    test('a broken connection may have reached the server', () async {
      final error = await uploadFails((_) async => throw http.ClientException('Connection reset by peer'));

      expect(error.interrupted, isTrue);
      expect(error.timedOut, isFalse);
    });

    test('an unreadable success answer may hide a created scan', () async {
      for (final body in ['<html>proxy</html>', '[]', jsonEncode({'status': 'processing'})]) {
        final error = await uploadFails((_) async => http.Response(body, 202));

        expect(error.interrupted, isTrue, reason: body);
      }
    });

    test('maps a 409 to a conflict with the server message', () async {
      final service = ReceiptsService(
        client: MockClient((_) async => http.Response(
              jsonEncode({
                'error': 'conflict',
                'message': 'client_upload_id belongs to an upload you can no longer see.',
              }),
              409,
            )),
      );

      expect(
        () => service.upload(
            accessToken: 'token', accountId: 'acct_1', clientUploadId: 'upload-1', files: [photo('a.jpg')]),
        throwsA(isA<ReceiptUploadException>()
            .having((e) => e.conflict, 'conflict', isTrue)
            .having((e) => e.message, 'message', 'client_upload_id belongs to an upload you can no longer see.')),
      );
    });

    test('a 409 with a body that cannot be decoded is still a conflict', () async {
      final service = ReceiptsService(
        client: MockClient((_) async => http.Response.bytes(
              [0x7B, 0xFF, 0xFE, 0x7D],
              409,
              headers: {'content-type': 'application/json; charset=utf-8'},
            )),
      );

      expect(
        () => service.upload(
            accessToken: 'token', accountId: 'acct_1', clientUploadId: 'upload-1', files: [photo('a.jpg')]),
        throwsA(isA<ReceiptUploadException>().having((e) => e.conflict, 'conflict', isTrue)),
      );
    });

    test('a 202 with review reasons that are not a list may hide a created scan', () async {
      final error = await uploadFails((_) async => http.Response(
            jsonEncode({'id': 'scan_1', 'account_id': 'acct_1', 'review_reasons': {}}),
            202,
          ));

      expect(error.interrupted, isTrue);
    });

    test('close leaves a client passed in open', () {
      final client = _ManualClient(() => Completer<http.StreamedResponse>().future);

      ReceiptsService(client: client).close();

      expect(client.closed, isFalse);
    });

    test('maps a 422 message to ReceiptUploadException', () async {
      final service = ReceiptsService(
        client: MockClient((_) async => http.Response(
              jsonEncode({'error': 'validation_failed', 'message': 'A receipt can have at most 5 files.'}),
              422,
            )),
      );

      expect(
        () => service.upload(
            accessToken: 'token', accountId: 'acct_1', clientUploadId: 'upload-1', files: [photo('a.jpg')]),
        throwsA(isA<ReceiptUploadException>()
            .having((e) => e.message, 'message', 'A receipt can have at most 5 files.')),
      );
    });

    test('aborts an upload that gets no answer in time', () async {
      final client = _ManualClient(() => Completer<http.StreamedResponse>().future);
      final service = ReceiptsService(client: client, timeout: const Duration(milliseconds: 10));

      await expectLater(
        service.upload(accessToken: 'token', accountId: 'a', clientUploadId: 'upload-1', files: [photo('a.jpg')]),
        throwsA(isA<ReceiptUploadException>().having((e) => e.timedOut, 'timedOut', isTrue)),
      );
      var aborted = false;
      await (client.sent! as http.Abortable).abortTrigger!.then((_) => aborted = true);
      expect(aborted, isTrue);
    });

    test('times out when the answer stalls after its headers', () async {
      final body = StreamController<List<int>>();
      addTearDown(body.close);
      final service = ReceiptsService(
        client: _ManualClient(() async => http.StreamedResponse(body.stream, 202)),
        timeout: const Duration(milliseconds: 10),
      );

      await expectLater(
        service.upload(accessToken: 'token', accountId: 'a', clientUploadId: 'upload-1', files: [photo('a.jpg')]),
        throwsA(isA<ReceiptUploadException>().having((e) => e.timedOut, 'timedOut', isTrue)),
      );
    });

    test('a failure status wins over a body that stalls or breaks', () async {
      Future<ReceiptUploadException> failsWith(int status, Stream<List<int>> body) async {
        final service = ReceiptsService(
          client: _ManualClient(() async => http.StreamedResponse(body, status)),
          timeout: const Duration(milliseconds: 10),
        );
        try {
          await service.upload(accessToken: 'token', accountId: 'a', clientUploadId: 'upload-1', files: [photo('a.jpg')]);
        } on ReceiptUploadException catch (error) {
          return error;
        }
        fail('the upload should have failed');
      }

      final stalled = StreamController<List<int>>();
      addTearDown(stalled.close);
      final conflict = await failsWith(409, stalled.stream);
      expect(conflict.conflict, isTrue);
      expect(conflict.timedOut, isFalse);
      expect(conflict.message, 'Failed to upload receipt');

      final broken = await failsWith(409, Stream.error(http.ClientException('Connection reset by peer')));
      expect(broken.conflict, isTrue);
      expect(broken.interrupted, isFalse);

      final unauthorized = await failsWith(401, Stream.error(http.ClientException('Connection reset by peer')));
      expect(unauthorized.unauthorized, isTrue);
    });
  });
}
