import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'file_storage.dart';
import 'official_ios_transport.dart';
import 'safepeople_api_service.dart';
import 'safepeople_client_identity.dart';
import 'server_error_message.dart';
import 'db_failure.dart';
import 'official_ios_failure.dart';

class IosVideoException implements Exception, UserFacingError {
  const IosVideoException(this.code);
  final String code;
  @override
  int? get httpStatus => null;
  @override
  String get userMessage => switch (code) {
    'too_large' => '동영상이 너무 커서 받을 수 없어요.',
    'storage_full' => '저장 공간이 부족해요. 휴대폰 공간을 비운 뒤 다시 시도해 주세요.',
    'cancelled' => '동영상 받기를 취소했어요.',
    'unsupported' => '이 동영상 형식은 재생할 수 없어요.',
    'file_write' => '동영상을 저장하지 못했어요. 다시 시도해 주세요.',
    _ => '동영상을 받지 못했어요. 다시 시도해 주세요.',
  };
  @override
  String toString() => userMessage;
}

/// One private preview lifetime. No URI/token/account is written to a filename or metadata.
/// No retry is hidden here: the existing video's explicit refresh resolves new tokens.
class IosVideoDownload {
  @visibleForTesting
  static void Function(IosVideoDownload owner)? createdForTest;
  @visibleForTesting
  static Timer Function(Duration, void Function())? deadlineTimerForTest;
  @visibleForTesting
  bool get cancellationRequestedForTest => _cancelled;
  IosVideoDownload({
    required this.root,
    required this.resolve,
    required this.headers,
    required this.isCancelled,
    required this.ensureCurrent,
    this.onProgress,
    this.onInvalidated,
    this.clientFactory,
    this.limit = maxBytes,
  }) {
    createdForTest?.call(this);
  }
  static const directoryPrefix = 'ios_video_';
  // Preview policy, not an official server limit: >2x the captured ~47 MB file,
  // while bounding one temporary copy below the existing 300 MiB cache budget.
  static const maxBytes = 100 * 1024 * 1024;
  final Directory root;
  final Future<Uri> Function() resolve;
  final Future<Map<String, String>?> Function(Uri) headers;
  final bool Function() isCancelled;
  final Future<void> Function() ensureCurrent;
  final void Function(int received, int? total)? onProgress;
  final Future<void> Function(Object error)? onInvalidated;
  final http.Client Function()? clientFactory;
  final int limit;
  http.Client? _client;
  Directory? _directory;
  PrivateFileActivity? _activity;
  Future<File>? _pending;
  Future<void>? _closing;
  Timer? _poll;
  bool _cancelled = false, _checking = false, _timedOut = false;

  void _check() {
    if (_timedOut) throw const OfficialIosTransportException('timeout');
    if (_cancelled || isCancelled()) throw const IosVideoException('cancelled');
  }

  Future<File> load() => _pending ??= _guardedDownload();

  Future<File> _guardedDownload() async {
    try {
      return await _download();
    } catch (error) {
      await _removeKeepingPrimary();
      if (error is OfficialIosTransportException && error.code == 'cancelled') {
        throw const IosVideoException('cancelled');
      }
      if (classifyDbFailure(error) == DbFailureKind.storageFull) {
        throw const IosVideoException('storage_full');
      }
      if (error is FileSystemException) {
        throw const IosVideoException('file_write');
      }
      rethrow;
    }
  }

  Future<File> _download() async {
    _check();
    await PrivateFiles.ensureDirectory(root);
    // Protect the create→child lease gap from concurrent startup GC.
    final parent = await PrivateFiles.holdActivity(root);
    try {
      _directory = await PrivateFiles.createTemp(root, directoryPrefix);
      _activity = await PrivateFiles.holdActivity(_directory!);
    } finally {
      await parent.close();
    }
    final client = _client =
        clientFactory?.call() ?? OfficialIosClient(limit: limit);
    _poll = Timer.periodic(const Duration(milliseconds: 100), (_) async {
      if (_checking || _cancelled) return;
      _checking = true;
      try {
        _check();
      } catch (error) {
        _cancelled = true;
        // 이 Timer 콜백의 Future는 받는 곳이 없으므로 여기서 끝까지 소유한다: 안내 전달·정리 실패가
        // 처리되지 않은 오류로 사라지지 않게 따로 보고한다.
        try {
          await onInvalidated?.call(error);
        } catch (noticeError, stack) {
          _reportCleanup(noticeError, stack);
        } finally {
          try {
            await cancelAndWait();
          } catch (cleanupError, stack) {
            _reportCleanup(cleanupError, stack);
          }
        }
      } finally {
        _checking = false;
      }
    });
    var succeeded = false, failing = false;
    final deadline = (deadlineTimerForTest ?? Timer.new)(
      const Duration(minutes: 5),
      () {
        _timedOut = true;
        _cancelled = true;
        unawaited(
          closeOfficialClient(client, timeout: true).then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) =>
                _reportCleanup(error, stack),
          ),
        );
      },
    );
    try {
      await ensureCurrent();
      _check();
      final uri = await resolve();
      SafepeopleClientIdentity.requireSupportedUri(uri);
      _check();
      final selected = await headers(uri);
      final response = SafepeopleApiService.isNativeFileUri(uri)
          ? await SafepeopleApiService.openAttachment(uri, client)
          : await client
                .send(
                  http.Request('GET', uri)
                    ..followRedirects = false
                    ..headers.addAll(selected ?? {}),
                )
                .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) throw const IosVideoException('download');
      final total = response.contentLength;
      if (total != null && total > limit) {
        throw const IosVideoException('too_large');
      }
      onProgress?.call(0, total);
      final file = await PrivateFiles.withStagingFile(_directory!, (
        stage,
      ) async {
        var received = 0;
        var lastProgress = DateTime.fromMillisecondsSinceEpoch(0);
        final bytes = await stage.writeStream(
          response.stream.timeout(const Duration(seconds: 20)),
          check: _check,
          onChunk: (chunk) {
            received += chunk.length;
            if (received > limit) throw const IosVideoException('too_large');
            final now = DateTime.now();
            if (now.difference(lastProgress) >=
                const Duration(milliseconds: 100)) {
              lastProgress = now;
              onProgress?.call(received, total);
            }
          },
        );
        if (total != null && total != bytes) {
          throw const IosVideoException('download');
        }
        await ensureCurrent();
        _check();
        SafepeopleClientIdentity.requireSupportedUri(uri);
        // Local suffix helps AVPlayer identify a container. It comes from a fixed
        // allow-list, never the URL/filename/token itself.
        final ext = p.extension(uri.path).toLowerCase();
        final suffix =
            ['.mp4', '.mov', '.m4v', '.avi', '.3gp', '.mkv'].contains(ext)
            ? ext
            : '.mp4';
        final ready = File(p.join(_directory!.path, 'video$suffix'));
        await PrivateFiles.move(stage.file, ready);
        onProgress?.call(bytes, total);
        return ready;
      });
      succeeded = true;
      return file;
    } on TimeoutException {
      failing = true;
      await awaitOfficialIosCleanup(
        () => closeOfficialClient(client, timeout: true),
        primary: const OfficialIosTransportException('timeout'),
      );
      throw const OfficialIosTransportException('timeout');
    } catch (error) {
      failing = true;
      if (classifyDbFailure(error) == DbFailureKind.storageFull) {
        throw const IosVideoException('storage_full');
      }
      // Native body_limit also covers a missing header; preserve that run-level
      // kind. Only the definite Dart byte/length checks above become too_large.
      if (error is FileSystemException) {
        throw const IosVideoException('file_write');
      }
      rethrow;
    } finally {
      deadline.cancel();
      _client = null;
      try {
        await closeOfficialClient(client);
        // A failed load owns no playable file. A successful one keeps its lease
        // and account/route watcher until the player releases it.
        if (!succeeded || _cancelled) await _remove();
      } catch (cleanupError, stack) {
        // 정리 실패가 1차 오류를 덮지 않는다(1차 오류가 있으면 정리 실패는 따로 보고).
        // 1차 오류가 없는 성공 경로의 정리 실패는 성공으로 치지 않고 그대로 올린다.
        if (!failing) rethrow;
        _reportCleanup(cleanupError, stack);
      }
    }
  }

  /// 1차 오류를 유지한 채 정리 실패를 관찰 가능하게 남긴다.
  Future<void> _removeKeepingPrimary() async {
    try {
      await _remove();
    } catch (cleanupError, stack) {
      _reportCleanup(cleanupError, stack);
    }
  }

  static void _reportCleanup(Object error, StackTrace stack) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stack,
        library: 'ios_video_download',
        context: ErrorDescription('while cleaning up a video download'),
      ),
    );
  }

  Future<void> cancelAndWait() => _closing ??= () async {
    _cancelled = true;
    _poll?.cancel();
    final client = _client;
    if (client != null) await closeOfficialClient(client);
    // The load caller receives its own failure. This join waits for its file IO
    // and native task to end before deleting, without reporting the same error twice.
    await _pending?.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    await _remove();
  }();

  Future<void> _remove() async {
    _poll?.cancel();
    await _activity?.close();
    _activity = null;
    final directory = _directory;
    if (directory != null) {
      await PrivateFiles.remove(directory, recursive: true);
      _directory = null;
    }
  }
}
