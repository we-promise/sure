import 'dart:async';
import 'dart:convert';
import 'dart:math';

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

  /// The connection broke, or the server's success answer couldn't be read
  /// (a proxy's page, say). The scan may exist; a retry with the same upload
  /// id is answered with it.
  final bool interrupted;

  /// The upload id belongs to an earlier upload on an account the user can no
  /// longer see. The server created nothing; a new id is needed.
  final bool conflict;

  const ReceiptUploadException(
    this.message, {
    this.unauthorized = false,
    this.timedOut = false,
    this.interrupted = false,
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
  final bool _ownsClient;
  final Duration _timeout;

  ReceiptsService({http.Client? client, Duration timeout = defaultTimeout})
      : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _timeout = timeout;

  /// Releases the connections of the client this service created. A client
  /// passed in belongs to the caller and stays open. Call it only once no
  /// upload runs: closing aborts one in flight.
  void close() {
    if (_ownsClient) _client.close();
  }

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
        contentType: await _mediaType(file),
      ));
    }

    // One deadline covers sending the photos and reading the answer. A future
    // that times out doesn't stop the request, so it is aborted as well. A
    // failure status that arrived before the body stalled or broke still
    // decides the outcome: only a success answer may hide a created scan.
    int? status;
    final http.Response response;
    try {
      response = await _send(request, (received) => status = received)
          .timeout(_timeout);
    } on TimeoutException {
      abort.complete();
      throw _failureWithoutBody(status) ??
          const ReceiptUploadException('timed out', timedOut: true);
    } on http.ClientException {
      throw _failureWithoutBody(status) ??
          const ReceiptUploadException('connection lost', interrupted: true);
    }

    if (_succeeded(response.statusCode)) {
      try {
        final body = jsonDecode(response.body);
        if (body is! Map<String, dynamic>) throw const FormatException('not an object');
        return ReceiptScan.fromJson(body);
      } on FormatException {
        throw const ReceiptUploadException('unreadable answer', interrupted: true);
      }
    }
    throw _failure(response.statusCode, _readableBody(response));
  }

  // A body that can't be decoded (malformed UTF-8, say) still leaves the
  // status to decide the outcome.
  static String? _readableBody(http.Response response) {
    try {
      return response.body;
    } on FormatException {
      return null;
    }
  }

  Future<http.Response> _send(
      http.BaseRequest request, void Function(int status) onStatus) async {
    final streamed = await _client.send(request);
    onStatus(streamed.statusCode);
    return http.Response.fromStream(streamed);
  }

  static bool _succeeded(int status) => status == 202 || status == 200;

  static ReceiptUploadException _failure(int status, String? body) {
    if (status == 401) {
      return const ReceiptUploadException('unauthorized', unauthorized: true);
    }
    const fallback = 'Failed to upload receipt';
    return ReceiptUploadException(
      body == null
          ? fallback
          : TransactionsService.errorMessageFromResponseBody(body, fallback: fallback),
      conflict: status == 409,
    );
  }

  static ReceiptUploadException? _failureWithoutBody(int? status) =>
      status == null || _succeeded(status) ? null : _failure(status, null);

  // image_picker hands back files without a MIME type on iOS and Android, and
  // can re-encode a photo to JPEG under its original extension, so the bytes
  // decide first. The declared type and then the extension are fallbacks for
  // bytes this doesn't recognise; the server checks the bytes either way.
  static Future<http.MediaType> _mediaType(XFile file) async {
    final sniffed = sniffMediaType(await _head(file));
    if (sniffed != null) return sniffed;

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

  static Future<List<int>> _head(XFile file) async {
    final head = <int>[];
    try {
      // An in-memory file can't be read past its end.
      final end = min(12, await file.length());
      await for (final chunk in file.openRead(0, end)) {
        head.addAll(chunk);
      }
    } catch (_) {
      // Unreadable here means the upload itself reports it; fall back to the name.
    }
    return head;
  }

  /// The type the file's first bytes announce, for the types the server takes;
  /// null for anything else.
  static http.MediaType? sniffMediaType(List<int> head) {
    bool startsWith(List<int> magic, [int offset = 0]) {
      if (head.length < offset + magic.length) return false;
      for (var i = 0; i < magic.length; i++) {
        if (head[offset + i] != magic[i]) return false;
      }
      return true;
    }

    if (startsWith(const [0xFF, 0xD8, 0xFF])) return http.MediaType('image', 'jpeg');
    if (startsWith(const [0x89, 0x50, 0x4E, 0x47])) return http.MediaType('image', 'png');
    if (startsWith('%PDF'.codeUnits)) return http.MediaType('application', 'pdf');
    if (startsWith('RIFF'.codeUnits) && startsWith('WEBP'.codeUnits, 8)) {
      return http.MediaType('image', 'webp');
    }
    if (startsWith('ftyp'.codeUnits, 4) && head.length >= 12) {
      final brand = String.fromCharCodes(head.sublist(8, 12));
      if (const ['heic', 'heix', 'heim', 'heis', 'hevc', 'hevx'].contains(brand)) {
        return http.MediaType('image', 'heic');
      }
      if (const ['mif1', 'msf1', 'heif'].contains(brand)) return http.MediaType('image', 'heif');
    }
    return null;
  }
}
