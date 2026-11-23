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

class _CleanupFailClient extends _Client {
  _CleanupFailClient(super.reply);
  @override
  void close() {
    closed = true;
    throw StateError('synthetic cleanup failure');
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

  // ── 정리(cleanup) 실패: 1차 오류를 덮지 않고, 관찰되며, 성공으로 치지 않는다 ──
  Future<List<FlutterErrorDetails>> reported(
    Future<void> Function() body,
  ) async {
    final seen = <FlutterErrorDetails>[];
    final previous = FlutterError.onError;
    FlutterError.onError = seen.add;
    try {
      await body();
    } finally {
      FlutterError.onError = previous;
    }
    return seen;
  }

  for (final stage in ['before headers', 'mid body']) {
    test(
      'cleanup failure $stage keeps the primary failure and is reported',
      () async {
        final client = _CleanupFailClient((_) async {
          if (stage == 'before headers') {
            throw const OfficialIosTransportException('tls');
          }
          Stream<List<int>> body() async* {
            yield [1, 2];
            throw const OfficialIosTransportException('interrupted');
          }

          return http.StreamedResponse(body(), 200);
        });
        final owner = download(client);
        final seen = await reported(() async {
          await expectLater(
            owner.load(),
            throwsA(
              isA<OfficialIosTransportException>().having(
                (e) => e.code,
                'primary stays',
                stage == 'before headers' ? 'tls' : 'interrupted',
              ),
            ),
          );
        });
        expect(seen.map((d) => d.exception), everyElement(isA<StateError>()));
        expect(seen, isNotEmpty, reason: 'the cleanup failure is observable');
        expect(client.sends, 1, reason: 'no hidden retry');
      },
    );
  }
  test(
    'cleanup failure after a complete download is not treated as success',
    () async {
      final client = _CleanupFailClient(
        (_) async => http.StreamedResponse(
          Stream.value([1, 2, 3]),
          200,
          contentLength: 3,
        ),
      );
      final owner = download(client);
      await expectLater(owner.load(), throwsA(isA<StateError>()));
    },
  );
  test(
    'invalidation callback failure inside the poll timer is reported, not uncaught',
    () async {
      final stream = StreamController<List<int>>();
      final client = _Client(
        (_) async => http.StreamedResponse(stream.stream, 200),
      );
      var invalid = false;
      final owner = IosVideoDownload(
        root: root,
        resolve: () async => Uri.parse('https://fixture.invalid/video.mp4'),
        headers: (_) async => selected,
        isCancelled: () => invalid,
        ensureCurrent: () async {},
        clientFactory: () => client,
        onInvalidated: (_) async =>
            throw StateError('synthetic notice failure'),
      );
      final zoneErrors = <Object>[];
      late List<FlutterErrorDetails> seen;
      await runZonedGuarded(() async {
        seen = await reported(() async {
          final load = owner.load();
          unawaited(load.then<void>((_) {}, onError: (Object _) {}));
          await Future<void>.delayed(const Duration(milliseconds: 50));
          invalid = true;
          await Future<void>.delayed(const Duration(milliseconds: 400));
          await stream.close().catchError((_) {});
        });
      }, (e, _) => zoneErrors.add(e));
      expect(zoneErrors, isEmpty);
      expect(seen.map((d) => d.exception), contains(isA<StateError>()));
    },
  );
  test('review: header timeout plus failing close retains timeout', () async {
    final client = _CleanupFailClient(
      (_) async => throw TimeoutException('synthetic timer'),
    );
    await reported(() async {
      await expectLater(
        download(client).load(),
        throwsA(
          isA<OfficialIosTransportException>().having(
            (e) => e.code,
            'primary',
            'timeout',
          ),
        ),
      );
    });
  });
  test(
    'review: invalidation notice failure must still cancel the active download',
    () async {
      final subscribed = Completer<void>();
      final stream = StreamController<List<int>>(
        onListen: () => subscribed.complete(),
      );
      final started = Completer<void>();
      final client = _Client((_) async {
        started.complete();
        return http.StreamedResponse(stream.stream, 200);
      });
      var invalid = false;
      final owner = IosVideoDownload(
        root: root,
        resolve: () async => Uri.parse('https://fixture.invalid/video.mp4'),
        headers: (_) async => selected,
        isCancelled: () => invalid,
        ensureCurrent: () async {},
        clientFactory: () => client,
        onInvalidated: (_) async =>
            throw StateError('synthetic notice failure'),
      );
      await reported(() async {
        final pending = owner.load();
        unawaited(pending.then<void>((_) {}, onError: (Object _) {}));
        await started.future;
        await subscribed.future;
        invalid = true;
        try {
          await Future<void>.delayed(const Duration(milliseconds: 350));
          expect(
            client.closed,
            isTrue,
            reason: 'notice failure must not skip cancelAndWait',
          );
        } finally {
          await stream.close();
          await pending.then<void>((_) {}, onError: (Object _) {});
          await owner.cancelAndWait();
        }
      });
    },
  );
  test(
    'five-minute deadline retains timeout and observes a failing close',
    () async {
      void Function()? expire;
      Duration? configured;
      IosVideoDownload.deadlineTimerForTest = (duration, callback) {
        configured = duration;
        expire = callback;
        return Timer(duration, callback);
      };
      addTearDown(() => IosVideoDownload.deadlineTimerForTest = null);
      final subscribed = Completer<void>();
      final body = StreamController<List<int>>(onListen: subscribed.complete);
      final client = _CleanupFailClient(
        (_) async => http.StreamedResponse(body.stream, 200),
      );
      final owner = download(client);
      final zones = <Object>[];
      final finished = Completer<void>();
      unawaited(
        runZonedGuarded(() async {
          try {
            final seen = await reported(() async {
              final pending = owner.load();
              final failed = expectLater(
                pending,
                throwsA(
                  isA<OfficialIosTransportException>().having(
                    (e) => e.code,
                    'primary',
                    'timeout',
                  ),
                ),
              );
              await subscribed.future;
              expect(configured, const Duration(minutes: 5));
              expire!();
              body.add([1]);
              await failed;
              await body.close();
            });
            expect(client.closed, isTrue);
            expect(client.sends, 1);
            expect(owner.cancellationRequestedForTest, isTrue);
            expect(seen.map((d) => d.exception), contains(isA<StateError>()));
            expect(await root.list().isEmpty, isTrue);
            finished.complete();
          } catch (e, st) {
            finished.completeError(e, st);
          }
        }, (e, _) => zones.add(e)),
      );
      await finished.future;
      expect(zones, isEmpty);
    },
  );
  test(
    'native body_limit retains its kind instead of claiming a known video size',
    () async {
      const failure = OfficialIosTransportException('body_limit');
      final client = _Client((_) async => throw failure);
      final owner = download(client);
      await expectLater(owner.load(), throwsA(same(failure)));
      expect(client.sends, 1);
      expect(client.closed, isTrue);
      expect(await root.list().isEmpty, isTrue);
    },
  );
}
