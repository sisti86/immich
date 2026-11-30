import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:immich_mobile/infrastructure/repositories/resumable_upload.repository.dart';

const _endpoint = 'https://immich.example/api';
const _assetId = '0b4c3a70-5f2d-4e29-9c3e-8f0a1b2c3d4e';
const _otherAssetId = '7e1d2c3b-4a59-4f68-8e7d-6c5b4a392817';

class _PartialUpload {
  final String id;
  final int length;
  final Uint8List checksum;
  final BytesBuilder data = BytesBuilder();
  bool isComplete = false;

  _PartialUpload(this.id, this.length, this.checksum);
}

class _FakeRufhServer {
  final Map<String, _PartialUpload> uploads = {};
  final List<String> requests = [];
  final List<int> appendSizes = [];
  String? uploadLimit = 'min-size=1, max-age=259200';
  int? dropAppendAfterBytes;
  int dropAppendCount = 0;
  bool forgetUploadOnNextAppend = false;
  String? completedAssetId;
  final List<String> _ids = [_assetId, _otherAssetId];

  late final client = MockClient.streaming(_handle);

  Future<http.StreamedResponse> _handle(http.BaseRequest request, http.ByteStream body) async {
    requests.add('${request.method} ${request.url.path}');
    final path = request.url.path;
    if (request.method == 'OPTIONS' && path == '/api/upload') {
      await body.drain<void>();
      return _response(204, headers: {'upload-limit': ?uploadLimit});
    }
    if (request.method == 'POST' && path == '/api/upload') {
      return _create(request, await body.toBytes());
    }
    final id = path.replaceFirst('/api/upload/', '');
    if (request.method == 'HEAD') {
      final upload = uploads[id];
      if (upload == null) {
        return _response(404);
      }
      return _response(
        204,
        headers: {'upload-offset': '${upload.data.length}', 'upload-complete': upload.isComplete ? '?1' : '?0'},
      );
    }
    if (request.method == 'PATCH') {
      return _append(id, request, body);
    }
    return _response(405);
  }

  http.StreamedResponse _create(http.BaseRequest request, Uint8List body) {
    expect(body, isEmpty);
    expect(request.headers['Upload-Complete'], '?0');
    expect(request.headers['Upload-Draft-Interop-Version'], '8');
    final completed = completedAssetId;
    if (completed != null) {
      return _json(400, {
        'type': 'https://iana.org/assignments/http-problem-types#completed-upload',
        'title': 'upload is already completed',
        'id': completed,
      });
    }
    final checksum = _parseDigest(request.headers['Repr-Digest']!);
    final existing = uploads.values.where((upload) => _bytesEqual(upload.checksum, checksum)).firstOrNull;
    if (existing != null) {
      return _response(500, headers: {'location': '/api/upload/${existing.id}'});
    }
    final upload = _PartialUpload(_ids.removeAt(0), int.parse(request.headers['Upload-Length']!), checksum);
    uploads[upload.id] = upload;
    return _response(201, headers: {'location': '/api/upload/${upload.id}', 'upload-complete': '?0'});
  }

  Future<http.StreamedResponse> _append(String id, http.BaseRequest request, http.ByteStream body) async {
    if (forgetUploadOnNextAppend) {
      forgetUploadOnNextAppend = false;
      uploads.remove(id);
      _ids.insert(0, id);
    }
    final upload = uploads[id];
    if (upload == null) {
      await body.drain<void>();
      return _response(404);
    }
    expect(request.headers['Content-Type'], 'application/partial-upload');
    final offset = int.parse(request.headers['Upload-Offset']!);
    if (offset != upload.data.length) {
      await body.drain<void>();
      return _response(409, headers: {'upload-offset': '${upload.data.length}'});
    }

    final dropAfter = dropAppendAfterBytes;
    if (dropAfter != null && dropAppendCount > 0) {
      dropAppendCount--;
      final bytes = await body.toBytes();
      upload.data.add(bytes.sublist(0, min(dropAfter, bytes.length)));
      throw http.ClientException('Connection reset by peer');
    }

    final bytes = await body.toBytes();
    appendSizes.add(bytes.length);
    upload.data.add(bytes);
    if (upload.data.length > upload.length) {
      return _response(400);
    }
    if (request.headers['Upload-Complete'] != '?1') {
      return _response(204, headers: {'upload-offset': '${upload.data.length}'});
    }
    if (upload.data.length != upload.length) {
      return _response(400);
    }
    if (!_bytesEqual(Uint8List.fromList(sha1.convert(upload.data.toBytes()).bytes), upload.checksum)) {
      uploads.remove(id);
      return _response(460);
    }
    upload.isComplete = true;
    return _json(200, {'id': id});
  }

  Uint8List bytesOf(String id) => uploads[id]!.data.toBytes();

  static Uint8List _parseDigest(String header) {
    final match = RegExp(r'^sha=:([A-Za-z0-9+/=]+):$').firstMatch(header)!;
    return base64.decode(match.group(1)!);
  }

  static bool _bytesEqual(Uint8List a, Uint8List b) =>
      a.length == b.length && List.generate(a.length, (i) => a[i] == b[i]).every((equal) => equal);

  static http.StreamedResponse _response(int status, {Map<String, String> headers = const {}}) {
    return http.StreamedResponse(const Stream.empty(), status, headers: headers);
  }

  static http.StreamedResponse _json(int status, Object body) {
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(body))),
      status,
      headers: {'content-type': 'application/json'},
    );
  }
}

void main() {
  late Directory tempDir;
  late File file;
  late Uint8List content;
  late Uint8List checksum;
  late _FakeRufhServer server;
  late ResumableUploadRepository sut;

  final epoch = DateTime.utc(2026);
  final assetData = ResumableAssetData(
    deviceAssetId: '1000',
    deviceId: 'device',
    filename: 'video.mp4',
    fileCreatedAt: epoch,
    fileModifiedAt: epoch,
    isFavorite: false,
  );

  setUp(() async {
    ResumableUploadRepository.clearLimitsCache();
    tempDir = await Directory.systemTemp.createTemp('rufh_test');
    content = Uint8List.fromList(List.generate(10_000, (i) => i % 251));
    checksum = Uint8List.fromList(sha1.convert(content).bytes);
    file = File('${tempDir.path}/video.mp4')..writeAsBytesSync(content);
    server = _FakeRufhServer();
    sut = ResumableUploadRepository(httpClient: server.client, retryDelay: (_) => Duration.zero);
  });

  tearDown(() => tempDir.delete(recursive: true));

  Future<ResumableUploadResult> upload({ResumableUploadLimits? limits, Future<void>? abortTrigger}) {
    return sut.upload(
      endpoint: _endpoint,
      file: file,
      assetData: assetData,
      checksum: checksum,
      limits: limits ?? const ResumableUploadLimits(maxAppendSize: 4096),
      logContext: 'test',
      abortTrigger: abortTrigger,
    );
  }

  group('getLimits', () {
    test('returns the advertised max-append-size', () async {
      server.uploadLimit = 'min-size=1, max-age=259200, max-append-size=52428800';

      final limits = await sut.getLimits(_endpoint);

      expect(limits?.maxAppendSize, 52428800);
    });

    test('returns limits without a chunk size when none is advertised', () async {
      final limits = await sut.getLimits(_endpoint);

      expect(limits, isNotNull);
      expect(limits!.maxAppendSize, isNull);
    });

    test('returns null when the server does not support resumable uploads', () async {
      server.uploadLimit = null;

      expect(await sut.getLimits(_endpoint), isNull);
    });

    test('caches the result per endpoint', () async {
      await sut.getLimits(_endpoint);
      await sut.getLimits(_endpoint);

      expect(server.requests.where((request) => request.startsWith('OPTIONS')), hasLength(1));
    });
  });

  group('upload', () {
    test('uploads the file in chunks no larger than max-append-size', () async {
      final result = await upload();

      expect(result, isA<ResumableUploadSuccess>().having((r) => r.assetId, 'assetId', _assetId));
      expect(server.appendSizes, [4096, 4096, 1808]);
      expect(server.bytesOf(_assetId), content);
    });

    test('uploads the remainder in a single request when no chunk size is advertised', () async {
      final result = await upload(limits: const ResumableUploadLimits());

      expect(result, isA<ResumableUploadSuccess>());
      expect(server.appendSizes, [content.length]);
    });

    test('resumes from the server offset after a dropped connection', () async {
      server.dropAppendAfterBytes = 1000;
      server.dropAppendCount = 2;

      final result = await upload();

      expect(result, isA<ResumableUploadSuccess>());
      expect(server.bytesOf(_assetId), content);
      expect(server.requests.where((request) => request.startsWith('HEAD')), hasLength(2));
    });

    test('resumes an incomplete upload that already exists on the server', () async {
      final existing = _PartialUpload(_otherAssetId, content.length, checksum)..data.add(content.sublist(0, 3000));
      server.uploads[existing.id] = existing;

      final result = await upload();

      expect(result, isA<ResumableUploadSuccess>().having((r) => r.assetId, 'assetId', _otherAssetId));
      expect(server.bytesOf(_otherAssetId), content);
      expect(server.appendSizes.first, 4096);
    });

    test('reports success with the existing asset id when the file is already uploaded', () async {
      server.completedAssetId = _otherAssetId;

      final result = await upload();

      expect(result, isA<ResumableUploadSuccess>().having((r) => r.assetId, 'assetId', _otherAssetId));
      expect(server.appendSizes, isEmpty);
    });

    test('starts over once when the upload was removed from the server', () async {
      server.forgetUploadOnNextAppend = true;

      final result = await upload();

      expect(result, isA<ResumableUploadSuccess>());
      expect(server.requests.where((request) => request == 'POST /api/upload'), hasLength(2));
      expect(server.bytesOf(_assetId), content);
    });

    test('fails without retrying when the server reports a checksum mismatch', () async {
      checksum = Uint8List(20);

      final result = await upload();

      expect(result, isA<ResumableUploadFailure>().having((r) => r.statusCode, 'statusCode', 460));
    });

    test('gives up after repeated network failures without progress', () async {
      server.dropAppendAfterBytes = 0;
      server.dropAppendCount = 100;

      final result = await upload();

      expect(result, isA<ResumableUploadFailure>());
      expect(server.requests.where((request) => request.startsWith('PATCH')).length, lessThan(10));
    });

    test('returns cancelled when the upload is aborted', () async {
      final result = await upload(abortTrigger: Future.value());

      expect(result, isA<ResumableUploadCancelled>());
    });
  });

  group('ResumableAssetData', () {
    test('serializes the asset data as a structured dictionary', () {
      expect(
        assetData.toHeader(),
        'device-asset-id="1000", device-id="device", filename="video.mp4", '
        'file-created-at="2026-01-01T00:00:00.000Z", file-modified-at="2026-01-01T00:00:00.000Z", is-favorite=?0',
      );
    });

    test('encodes non-ASCII filenames as display strings and escapes quotes', () {
      final header = ResumableAssetData(
        deviceAssetId: 'a"b\\c',
        deviceId: 'device',
        filename: 'città 100%.jpg',
        fileCreatedAt: epoch,
        fileModifiedAt: epoch,
        isFavorite: true,
      ).toHeader();

      expect(header, contains(r'device-asset-id="a\"b\\c"'));
      expect(header, contains('filename=%"citt%c3%a0 100%25.jpg"'));
      expect(header, contains('is-favorite=?1'));
    });
  });
}
