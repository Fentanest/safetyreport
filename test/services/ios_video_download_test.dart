import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/services/cache_hygiene.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/ios_video_download.dart';
import 'package:safetyreport/services/official_ios_transport.dart';

class _Client extends http.BaseClient {
  _Client(this.reply, [this.abort]);
  final Future<http.StreamedResponse> Function(http.BaseRequest) reply;
  final void Function()? abort;
  bool closed = false;
  int sends = 0;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    sends++;
    return reply(request);
  }

  @override
  void close() {
    if (!closed) {
      closed = true;
      abort?.call();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() {
    root = Directory(
      Directory.systemTemp.resolveSymbolicLinksSync(),
    ).createTempSync('ios-video-unit-');
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    root.deleteSync(recursive: true);
  });
  const selected = {
    'Accept': '*/*',
    'Cookie': 'WMONID=fixture',
    'User-Agent': 'MobileClient/fixture',
    'Accept-Encoding': 'gzip, deflate, br',
    'Accept-Language': 'ko-KR,ko;q=0.9',
  };
  IosVideoDownload download(
    _Client client, {
    int limit = IosVideoDownload.maxBytes,
    Future<void> Function()? ensureCurrent,
    Future<void> Function(Object)? invalidated,
    void Function(int, int?)? progress,
    bool Function()? cancelled,
  }) => IosVideoDownload(
    root: root,
    resolve: () async =>
        Uri.parse('https://fixture.invalid/video.mp4?token=uri-canary'),
    headers: (_) async => selected,
    isCancelled: cancelled ?? () => false,
    ensureCurrent: ensureCurrent ?? () async {},
    clientFactory: () => client,
    limit: limit,
    onInvalidated: invalidated,
    onProgress: progress,
  );
  for (final native in [false, true]) {
    test(
      '${native ? 'native' : 'Dart'} timeout has the same typed failure and no retry',
      () async {
        final client = _Client((_) async {
          if (native) throw const OfficialIosTransportException('timeout');
          throw TimeoutException('synthetic timer');
        });
        final owner = download(client);
        await expectLater(
          owner.load(),
          throwsA(
            isA<OfficialIosTransportException>().having(
              (e) => e.code,
              'code',
              'timeout',
            ),
          ),
        );
        expect(client.sends, 1);
        expect(client.closed, isTrue);
        expect(await root.list().isEmpty, isTrue);
      },
    );
  }
  test(
    'disk full stops before request and removes the private staging folder',
    () async {
      final client = _Client(
        (_) async => http.StreamedResponse(const Stream.empty(), 200),
      );
      final owner = download(
        client,
        ensureCurrent: () async {
          throw const FileSystemException(
            'synthetic storage failure',
            '',
            OSError('ENOSPC', 28),
          );
        },
      );
      await expectLater(
        owner.load(),
        throwsA(
          isA<IosVideoException>()
              .having((e) => e.code, 'code', 'storage_full')
              .having(
                (e) => e.userMessage,
                'guidance',
                contains('저장 공간이 부족해요'),
              ),
        ),
      );
      expect(client.sends, 0);
      expect(client.closed, isTrue);
      expect(await root.list().isEmpty, isTrue);
    },
  );
  test(
    'one whole GET, private local file, progress, GC lease and explicit release',
    () async {
      final progress = <int>[];
      final client = _Client((request) async {
        expect(request.method, 'GET');
        expect(request.followRedirects, isFalse);
        expect(request.headers, selected);
        expect(request.headers.containsKey('Range'), isFalse);
        expect(request.headers.containsKey('Content-Type'), isFalse);
        return http.StreamedResponse(
          Stream.value([1, 2, 3]),
          200,
          contentLength: 3,
        );
      });
      final owner = download(client, progress: (n, _) => progress.add(n));
      final file = await owner.load();
      expect(await file.readAsBytes(), [1, 2, 3]);
      expect(client.sends, 1);
      expect(client.closed, isTrue);
      expect(file.path, isNot(contains('uri-canary')));
      expect(file.path, isNot(contains('fixture.invalid')));
      expect(progress.last, 3);
      await CacheHygiene.run(roots: [root]);
      expect(await file.exists(), isTrue);
      await owner.cancelAndWait();
      expect(await file.exists(), isFalse);
      expect(await root.list().isEmpty, isTrue);
    },
  );
  for (final known in [true, false]) {
    test(
      'decoded limit rejects ${known ? 'known length' : 'chunked body'} and deletes partial file',
      () async {
        final client = _Client(
          (_) async => http.StreamedResponse(
            Stream.value(List.filled(33, 0)),
            200,
            contentLength: known ? 33 : null,
          ),
        );
        final owner = download(client, limit: 32);
        await expectLater(
          owner.load(),
          throwsA(
            isA<IosVideoException>().having((e) => e.code, 'code', 'too_large'),
          ),
        );
        await owner.cancelAndWait();
        expect(await root.list().isEmpty, isTrue);
      },
    );
  }
  test(
    'a short whole file is rejected without publishing a playable file',
    () async {
      final client = _Client(
        (_) async =>
            http.StreamedResponse(Stream.value([1]), 200, contentLength: 3),
      );
      final owner = download(client);
      await expectLater(
        owner.load(),
        throwsA(
          isA<IosVideoException>().having((e) => e.code, 'code', 'download'),
        ),
      );
      await owner.cancelAndWait();
      expect(await root.list().isEmpty, isTrue);
    },
  );
  for (final status in [302, 403, 429]) {
    test(
      'status $status never follows redirect or silently re-resolves token',
      () async {
        final client = _Client(
          (_) async => http.StreamedResponse(const Stream.empty(), status),
        );
        final owner = download(client);
        await expectLater(owner.load(), throwsA(isA<IosVideoException>()));
        expect(client.sends, 1);
        await owner.cancelAndWait();
        expect(await root.list().isEmpty, isTrue);
      },
    );
  }
  test('user cancellation drains body before deleting staged file', () async {
    final stream = StreamController<List<int>>();
    final ready = Completer<void>();
    final client = _Client(
      (_) async {
        ready.complete();
        return http.StreamedResponse(stream.stream, 200);
      },
      () {
        stream.addError(const OfficialIosTransportException('cancelled'));
        unawaited(stream.close());
      },
    );
    final received = Completer<void>();
    final owner = download(
      client,
      progress: (bytes, _) {
        if (bytes > 0 && !received.isCompleted) received.complete();
      },
    );
    final pending = owner.load();
    final failure = expectLater(
      pending,
      throwsA(
        isA<IosVideoException>().having((e) => e.code, 'code', 'cancelled'),
      ),
    );
    await ready.future;
    stream.add([1, 2, 3]);
    await received.future;
    await owner.cancelAndWait();
    await failure;
    expect(client.closed, isTrue);
    expect(await root.list().isEmpty, isTrue);
  });
  test(
    'account change after download ends player lifetime and removes the file',
    () async {
      var valid = true;
      var invalidated = false;
      final client = _Client(
        (_) async => http.StreamedResponse(
          Stream.value([1, 2, 3]),
          200,
          contentLength: 3,
        ),
      );
      final owner = download(
        client,
        ensureCurrent: () async {
          if (!valid) throw const IosVideoException('cancelled');
        },
        cancelled: () => !valid,
        invalidated: (_) async {
          invalidated = true;
        },
      );
      final file = await owner.load();
      valid = false;
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(invalidated, isTrue);
      expect(await file.exists(), isFalse);
      await owner.cancelAndWait();
    },
  );
  test(
    'startup removes even fresh abandoned previews and preserves unrelated files',
    () async {
      final orphan = await PrivateFiles.ensureDirectory(
        Directory('${root.path}/${IosVideoDownload.directoryPrefix}orphan'),
      );
      await PrivateFiles.writeBytes(File('${orphan.path}/video.mp4'), [1]);
      final other = await PrivateFiles.ensureDirectory(
        Directory('${root.path}/other'),
      );
      await CacheHygiene.run(roots: [root]);
      expect(await orphan.exists(), isFalse);
      expect(await other.exists(), isTrue);
    },
  );
}
