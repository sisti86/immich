import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/utils/structured_fields.dart';
import 'package:logging/logging.dart';

class ResumableUploadLimits {
  final int? maxAppendSize;

  const ResumableUploadLimits({this.maxAppendSize});
}

class ResumableAssetData {
  final String deviceAssetId;
  final String deviceId;
  final String filename;
  final DateTime fileCreatedAt;
  final DateTime fileModifiedAt;
  final bool isFavorite;
  final String? livePhotoVideoId;

  const ResumableAssetData({
    required this.deviceAssetId,
    required this.deviceId,
    required this.filename,
    required this.fileCreatedAt,
    required this.fileModifiedAt,
    required this.isFavorite,
    this.livePhotoVideoId,
  });

  String toHeader() {
    final livePhotoVideoId = this.livePhotoVideoId;
    return serializeStructuredDictionary({
      'device-asset-id': StructuredString(deviceAssetId),
      'device-id': StructuredString(deviceId),
      'filename': StructuredString(filename),
      'file-created-at': StructuredString(fileCreatedAt.toUtc().toIso8601String()),
      'file-modified-at': StructuredString(fileModifiedAt.toUtc().toIso8601String()),
      'is-favorite': StructuredBoolean(isFavorite),
      if (livePhotoVideoId != null) 'live-photo-video-id': StructuredString(livePhotoVideoId),
    });
  }
}

sealed class ResumableUploadResult {
  const ResumableUploadResult();
}

final class ResumableUploadSuccess extends ResumableUploadResult {
  final String assetId;

  const ResumableUploadSuccess(this.assetId);
}

final class ResumableUploadFailure extends ResumableUploadResult {
  final String message;
  final int? statusCode;
  final Object? error;

  const ResumableUploadFailure(this.message, {this.statusCode, this.error});
}

final class ResumableUploadCancelled extends ResumableUploadResult {
  const ResumableUploadCancelled();
}

class ResumableUploadRepository {
  static const interopVersion = '8';
  static const _partialUploadContentType = 'application/partial-upload';
  static const _completedUploadProblem = 'https://iana.org/assignments/http-problem-types#completed-upload';
  static const _checksumMismatchStatus = 460;
  static const _maxConsecutiveFailures = 6;
  static const _maxStalledSteps = 10;
  static const _limitsCacheDuration = Duration(minutes: 15);
  static final _uuidPattern = RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');
  static final Map<String, ({DateTime fetchedAt, ResumableUploadLimits? limits})> _limitsCache = {};

  final Logger _logger = Logger('ResumableUploadRepository');
  final http.Client? _httpClient;
  final Duration Function(int failures) _retryDelay;

  ResumableUploadRepository({this._httpClient, Duration Function(int failures)? retryDelay})
    : _retryDelay = retryDelay ?? _exponentialBackoff;

  http.Client get _client => _httpClient ?? NetworkRepository.client;

  static Duration _exponentialBackoff(int failures) => Duration(seconds: min(60, pow(2, failures).toInt()));

  @visibleForTesting
  static void clearLimitsCache() => _limitsCache.clear();

  Future<ResumableUploadLimits?> getLimits(String endpoint) async {
    final cached = _limitsCache[endpoint];
    if (cached != null && DateTime.now().difference(cached.fetchedAt) < _limitsCacheDuration) {
      return cached.limits;
    }

    ResumableUploadLimits? limits;
    try {
      final response = await _client.send(http.Request('OPTIONS', Uri.parse('$endpoint/upload')));
      await response.stream.drain<void>();
      final header = response.headers['upload-limit'];
      if (response.statusCode == HttpStatus.noContent && header != null) {
        final maxAppendSize = parseStructuredIntegerDictionary(header)['max-append-size'];
        limits = ResumableUploadLimits(
          maxAppendSize: maxAppendSize != null && maxAppendSize > 0 ? maxAppendSize : null,
        );
      }
    } catch (error) {
      _logger.warning('Could not determine resumable upload support', error);
      return null;
    }

    _limitsCache[endpoint] = (fetchedAt: DateTime.now(), limits: limits);
    return limits;
  }

  Future<ResumableUploadResult> upload({
    required String endpoint,
    required File file,
    required ResumableAssetData assetData,
    required Uint8List checksum,
    required ResumableUploadLimits limits,
    required String logContext,
    Future<void>? abortTrigger,
    void Function(int bytes, int totalBytes)? onProgress,
  }) async {
    final length = await file.length();
    if (length == 0) {
      return const ResumableUploadFailure('Cannot upload an empty file');
    }

    var isAborted = false;
    unawaited(abortTrigger?.then((_) => isAborted = true));

    final upload = _UploadState(endpoint: endpoint, length: length);
    var consecutiveFailures = 0;
    var stalledSteps = 0;
    var confirmedOffset = -1;

    while (true) {
      if (isAborted) {
        return const ResumableUploadCancelled();
      }

      try {
        final result = await _step(upload, file, assetData, checksum, limits, abortTrigger, onProgress);
        if (result != null) {
          return result;
        }
        final offset = upload.offset;
        if (offset != null && offset > confirmedOffset) {
          confirmedOffset = offset;
          consecutiveFailures = 0;
          stalledSteps = 0;
        } else if (++stalledSteps > _maxStalledSteps) {
          return const ResumableUploadFailure('The upload is not making progress');
        }
      } on http.RequestAbortedException {
        _logger.info('Upload $logContext was cancelled');
        return const ResumableUploadCancelled();
      } on _RetryableException catch (error) {
        consecutiveFailures++;
        _logger.warning('Upload $logContext failed (attempt $consecutiveFailures): ${error.message}');
        if (consecutiveFailures >= _maxConsecutiveFailures) {
          return ResumableUploadFailure(error.message, statusCode: error.statusCode, error: error);
        }
        upload.offset = null;
        if (!await _delay(_retryDelay(consecutiveFailures), abortTrigger)) {
          return const ResumableUploadCancelled();
        }
      }
    }
  }

  Future<ResumableUploadResult?> _step(
    _UploadState upload,
    File file,
    ResumableAssetData assetData,
    Uint8List checksum,
    ResumableUploadLimits limits,
    Future<void>? abortTrigger,
    void Function(int bytes, int totalBytes)? onProgress,
  ) async {
    final assetId = upload.assetId;
    if (assetId == null) {
      return _create(upload, assetData, checksum, abortTrigger);
    }

    final offset = upload.offset;
    if (offset == null) {
      return _retrieveOffset(upload, assetId, abortTrigger);
    }

    final remaining = upload.length - offset;
    final chunkLength = min(limits.maxAppendSize ?? remaining, remaining);
    final isLast = chunkLength == remaining;
    final request =
        _FileRangeRequest(
            'PATCH',
            upload.resourceUri(assetId),
            file: file,
            start: offset,
            end: offset + chunkLength,
            abortTrigger: abortTrigger,
            onProgress: onProgress == null ? null : (sent) => onProgress(offset + sent, upload.length),
          )
          ..headers.addAll({
            'Upload-Draft-Interop-Version': interopVersion,
            'Upload-Offset': offset.toString(),
            'Upload-Complete': isLast ? '?1' : '?0',
            'Content-Type': _partialUploadContentType,
          });

    final response = await _send(request);
    switch (response.statusCode) {
      case HttpStatus.ok:
        return ResumableUploadSuccess(_parseAssetId(response) ?? assetId);
      case HttpStatus.noContent:
        upload.offset = _parseOffset(response) ?? offset + chunkLength;
        return null;
      case HttpStatus.conflict:
        upload.offset = _parseOffset(response);
        return null;
      case HttpStatus.notFound:
        return upload.restart();
      case _checksumMismatchStatus:
        return ResumableUploadFailure('The file changed while it was being uploaded', statusCode: response.statusCode);
      case HttpStatus.badRequest when _isCompletedProblem(response):
        return ResumableUploadSuccess(assetId);
      default:
        return _failure(response);
    }
  }

  Future<ResumableUploadResult?> _create(
    _UploadState upload,
    ResumableAssetData assetData,
    Uint8List checksum,
    Future<void>? abortTrigger,
  ) async {
    final request = http.AbortableRequest('POST', Uri.parse('${upload.endpoint}/upload'), abortTrigger: abortTrigger)
      ..headers.addAll({
        'Upload-Draft-Interop-Version': interopVersion,
        'Upload-Complete': '?0',
        'Upload-Length': upload.length.toString(),
        'Repr-Digest': serializeStructuredDictionary({'sha': StructuredBytes(checksum)}),
        'X-Immich-Asset-Data': assetData.toHeader(),
      });

    final response = await _send(request);
    final location = _parseLocation(response);
    switch (response.statusCode) {
      case HttpStatus.created when location != null:
        upload.assetId = location;
        upload.offset = 0;
        return null;
      case HttpStatus.internalServerError when location != null:
        upload.assetId = location;
        upload.offset = null;
        return null;
      case HttpStatus.badRequest when _isCompletedProblem(response):
        final existingId = _parseAssetId(response);
        return existingId == null
            ? const ResumableUploadFailure('The server did not return the existing asset')
            : ResumableUploadSuccess(existingId);
      default:
        return _failure(response);
    }
  }

  Future<ResumableUploadResult?> _retrieveOffset(
    _UploadState upload,
    String assetId,
    Future<void>? abortTrigger,
  ) async {
    final request = http.AbortableRequest('HEAD', upload.resourceUri(assetId), abortTrigger: abortTrigger)
      ..headers['Upload-Draft-Interop-Version'] = interopVersion;

    final response = await _send(request);
    switch (response.statusCode) {
      case HttpStatus.noContent when response.headers['upload-complete'] == '?1':
        return ResumableUploadSuccess(assetId);
      case HttpStatus.noContent:
        final offset = _parseOffset(response);
        if (offset == null || offset > upload.length) {
          return ResumableUploadFailure('Invalid upload offset: $offset', statusCode: response.statusCode);
        }
        upload.offset = offset;
        return null;
      case HttpStatus.notFound:
        return upload.restart();
      default:
        return _failure(response);
    }
  }

  Future<http.Response> _send(http.BaseRequest request) async {
    try {
      return await http.Response.fromStream(await _client.send(request));
    } on http.RequestAbortedException {
      rethrow;
    } on http.ClientException catch (error) {
      throw _RetryableException(error.message);
    } on IOException catch (error) {
      throw _RetryableException(error.toString());
    } on TimeoutException catch (error) {
      throw _RetryableException(error.toString());
    }
  }

  ResumableUploadFailure _failure(http.Response response) {
    if (response.statusCode >= 500) {
      throw _RetryableException('Server error ${response.statusCode}', statusCode: response.statusCode);
    }
    return ResumableUploadFailure(_errorMessage(response), statusCode: response.statusCode);
  }

  String _errorMessage(http.Response response) {
    if (response.statusCode == HttpStatus.requestEntityTooLarge) {
      return 'Error(413) Upload chunk is too large for the server or proxy';
    }
    try {
      final body = jsonDecode(response.body);
      if (body is Map<String, dynamic>) {
        final message = body['message'] ?? body['title'] ?? body['error'];
        if (message is String) {
          return message;
        }
        if (message is List && message.isNotEmpty) {
          return message.join(', ');
        }
      }
    } on FormatException {
      if (response.body.isNotEmpty) {
        return response.body;
      }
    }
    return 'Upload failed with status ${response.statusCode}';
  }

  bool _isCompletedProblem(http.Response response) {
    try {
      final body = jsonDecode(response.body);
      return body is Map<String, dynamic> && body['type'] == _completedUploadProblem;
    } on FormatException {
      return false;
    }
  }

  String? _parseAssetId(http.Response response) {
    try {
      final body = jsonDecode(response.body);
      final id = body is Map<String, dynamic> ? body['id'] : null;
      return id is String && _uuidPattern.hasMatch(id) ? id : null;
    } on FormatException {
      return null;
    }
  }

  String? _parseLocation(http.Response response) {
    final location = response.headers['location'];
    if (location == null) {
      return null;
    }
    final id = Uri.tryParse(location)?.pathSegments.lastOrNull;
    return id != null && _uuidPattern.hasMatch(id) ? id : null;
  }

  int? _parseOffset(http.Response response) {
    final value = int.tryParse(response.headers['upload-offset'] ?? '');
    return value != null && value >= 0 ? value : null;
  }

  Future<bool> _delay(Duration duration, Future<void>? abortTrigger) async {
    if (abortTrigger == null) {
      await Future<void>.delayed(duration);
      return true;
    }
    return Future.any([Future<bool>.delayed(duration, () => true), abortTrigger.then((_) => false)]);
  }
}

class _UploadState {
  final String endpoint;
  final int length;
  String? assetId;
  int? offset;
  bool _restarted = false;

  _UploadState({required this.endpoint, required this.length});

  Uri resourceUri(String id) => Uri.parse('$endpoint/upload/$id');

  ResumableUploadResult? restart() {
    if (_restarted) {
      return const ResumableUploadFailure('The upload was removed from the server');
    }
    _restarted = true;
    assetId = null;
    offset = null;
    return null;
  }
}

class _RetryableException implements Exception {
  final String message;
  final int? statusCode;

  const _RetryableException(this.message, {this.statusCode});

  @override
  String toString() => message;
}

class _FileRangeRequest extends http.BaseRequest with http.Abortable {
  final File file;
  final int start;
  final int end;
  final void Function(int sent)? onProgress;

  @override
  final Future<void>? abortTrigger;

  _FileRangeRequest(
    super.method,
    super.url, {
    required this.file,
    required this.start,
    required this.end,
    this.abortTrigger,
    this.onProgress,
  }) {
    contentLength = end - start;
  }

  @override
  http.ByteStream finalize() {
    super.finalize();
    if (start == end) {
      return http.ByteStream.fromBytes(const []);
    }
    final stream = file.openRead(start, end);
    final onProgress = this.onProgress;
    if (onProgress == null) {
      return http.ByteStream(stream);
    }
    var sent = 0;
    return http.ByteStream(
      stream.map((chunk) {
        sent += chunk.length;
        onProgress(sent);
        return chunk;
      }),
    );
  }
}
