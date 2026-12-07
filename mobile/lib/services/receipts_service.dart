import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';

import '../models/receipt_scan.dart';
import 'api_config.dart';
import 'transactions_service.dart';

class ReceiptUploadException implements Exception {
  final String message;
  final bool unauthorized;

  /// No answer came in time. The server may still have the photos and create
  /// the scan.
  final bool timedOut;

  /// The upload id belongs to an earlier upload on an account the user can no
  /// longer see. The server created nothing; a new id is needed.
  final bool conflict;

  const ReceiptUploadException(
    this.message, {
    this.unauthorized = false,
    this.timedOut = false,
    this.conflict = false,
  });

  @override
  String toString() => message;
}

/// Uploads receipt photos; the server creates a transaction and reads the
/// receipt in the background.
class ReceiptsService {
  /// Five photos at the server's 10 MB limit are 50 MB, which takes about
  /// 135 s on a weak 3 Mbit/s mobile uplink. The rest leaves room for the
  /// server to store the photos before it answers.
  static const defaultTimeout = Duration(minutes: 3);

  final http.Client _client;
  final Duration _timeout;

  ReceiptsService({http.Client? client, Duration timeout = defaultTimeout})
      : _client = client ?? http.Client(),
        _timeout = timeout;

  /// [clientUploadId] names one receipt across attempts. The server answers a
  /// repeated id with the scan it already created (200) instead of creating a
  /// second one (202), so a retry after a lost response is safe.
  Future<ReceiptScan> upload({
    required String accessToken,
    required String accountId,
    required List<XFile> files,
    required String clientUploadId,
  }) async {
    final abort = Completer<void>();
    final request = http.AbortableMultipartRequest(
      'POST',
      Uri.parse('${ApiConfig.baseUrl}/api/v1/receipts'),
      abortTrigger: abort.future,
    )
      ..headers.addAll(ApiConfig.getAuthHeaders(accessToken))
      ..fields['account_id'] = accountId
      ..fields['client_upload_id'] = clientUploadId;

    // Streamed from disk, so the photos aren't all held in memory at once.
    for (final (index, file) in files.indexed) {
      request.files.add(http.MultipartFile(
        'files[]',
        file.openRead(),
        await file.length(),
        filename: file.name.isNotEmpty ? file.name : 'receipt-${index + 1}.jpg',
        contentType: _mediaType(file),
      ));
    }

    // One deadline covers sending the photos and reading the answer. A future
    // that times out doesn't stop the request, so it is aborted as well.
    final http.Response response;
    try {
      response = await _send(request).timeout(_timeout);
    } on TimeoutException {
      abort.complete();
      throw const ReceiptUploadException('timed out', timedOut: true);
    }

    if (response.statusCode == 202 || response.statusCode == 200) {
      return ReceiptScan.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
    }
    if (response.statusCode == 401) {
      throw const ReceiptUploadException('unauthorized', unauthorized: true);
    }
    throw ReceiptUploadException(
      TransactionsService.errorMessageFromResponseBody(
        response.body,
        fallback: 'Failed to upload receipt',
      ),
      conflict: response.statusCode == 409,
    );
  }

  Future<http.Response> _send(http.BaseRequest request) async =>
      http.Response.fromStream(await _client.send(request));

  // image_picker hands back files without a MIME type on iOS and Android, and
  // re-encodes photos to JPEG; infer from the extension, defaulting to JPEG.
  static http.MediaType _mediaType(XFile file) {
    final mime = file.mimeType;
    if (mime != null && mime.contains('/')) {
      final parts = mime.split('/');
      return http.MediaType(parts[0], parts[1]);
    }
    final name = (file.name.isNotEmpty ? file.name : file.path).toLowerCase();
    if (name.endsWith('.png')) return http.MediaType('image', 'png');
    if (name.endsWith('.webp')) return http.MediaType('image', 'webp');
    if (name.endsWith('.heic')) return http.MediaType('image', 'heic');
    if (name.endsWith('.pdf')) return http.MediaType('application', 'pdf');
    return http.MediaType('image', 'jpeg');
  }
}
