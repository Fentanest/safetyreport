import 'official_ios_failure.dart';
import 'official_ios_transport.dart';
import 'app_platform_capabilities.dart';
import 'safepeople_client_identity.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'file_storage.dart';

class AttachmentCancelled implements Exception {}

/// 주소에 확장자가 없을 때(예: 카카오·다음 정적 지도 `…/imageservice?…`) 받은 형식으로 확장자를 정한다.
/// Content-Type 을 먼저 보고, 모르면 파일 시그니처를 본다. 그래도 모르면 `.bin`.
String extensionForContent(String? contentType, List<int> head) {
  final type = (contentType ?? '').split(';').first.trim().toLowerCase();
  const byType = {
    'image/png': '.png',
    'image/jpeg': '.jpg',
    'image/jpg': '.jpg',
    'image/gif': '.gif',
    'image/webp': '.webp',
    'image/bmp': '.bmp',
    'video/mp4': '.mp4',
    'video/quicktime': '.mov',
    'video/x-matroska': '.mkv',
    'application/pdf': '.pdf',
  };
  final known = byType[type];
  if (known != null) return known;
  bool starts(List<int> sig) =>
      head.length >= sig.length &&
      List.generate(sig.length, (i) => head[i] == sig[i]).every((ok) => ok);
  if (starts([0x89, 0x50, 0x4E, 0x47])) return '.png';
  if (starts([0xFF, 0xD8, 0xFF])) return '.jpg';
  if (starts([0x47, 0x49, 0x46, 0x38])) return '.gif';
  if (starts([0x25, 0x50, 0x44, 0x46])) return '.pdf';
  if (head.length >= 12 &&
      starts([0x52, 0x49, 0x46, 0x46]) &&
      String.fromCharCodes(head.sublist(8, 12)) == 'WEBP') {
    return '.webp';
  }
  return '.bin';
}

/// A private, scope-bound cache. A completed file is published only after the
/// entire response arrived; a matching filename is never a cache identity.
class AttachmentCache {
  static Future<File> fetch({
    required Directory root,
    required Uri uri,
    required String scope,
    Map<String, String>? headers,
    required bool Function() isCancelled,
    http.Client Function()? clientFactory,
    Duration deadline = const Duration(seconds: 30),
    void Function(int status)? onStatus,
  }) async {
    SafepeopleClientIdentity.requireSupportedUri(uri);
    final key = sha256.convert(utf8.encode('$scope\u0000$uri')).toString();
    final folder = Directory(p.join(root.path, 'attachments', key));
    await PrivateFiles.ensureDirectory(folder);
    return PrivateFiles.withActivity(folder, () async {
      final extension = p.extension(uri.path);
      final safeExtension = RegExp(r'^\.[a-zA-Z0-9]{1,8}$').hasMatch(extension)
          ? extension
          : '.bin';
      final metadata = File(p.join(folder.path, 'ready.json'));
      Map<String, dynamic>? previous;
      File? previousFile;
      try {
        if (await metadata.exists()) {
          final raw =
              jsonDecode(await metadata.readAsString()) as Map<String, dynamic>;
          if (raw['sha256'] is! String ||
              !RegExp(r'^[a-f0-9]{64}$').hasMatch(raw['sha256'] as String)) {
            throw const FormatException('캐시 식별자 오류');
          }
          final storedExtension =
              raw['ext'] is String &&
                  RegExp(r'^\.[a-zA-Z0-9]{1,8}$').hasMatch(raw['ext'] as String)
              ? raw['ext'] as String
              : safeExtension;
          final ready = File(
            p.join(folder.path, '${raw['sha256']}$storedExtension'),
          );
          final digest = (await sha256.bind(ready.openRead()).first).toString();
          if (raw['bytes'] == await ready.length() && raw['sha256'] == digest) {
            previous = raw;
            previousFile = ready;
          }
        }
      } catch (_) {
        previous = null;
      }
      final client =
          clientFactory?.call() ??
          (isIosApp &&
                  [
                    'm.safetyreport.go.kr',
                    'www.safetyreport.go.kr',
                  ].contains(uri.host)
              ? OfficialIosClient(limit: 0x7fffffffffffffff)
              : http.Client());
      var expired = false;
      final abort = Completer<void>();
      void cancel({bool timeout = false}) {
        if (!abort.isCompleted) abort.complete();
        if (client is OfficialIosClient) {
          // finally의 동일한 cached Future 대기 전에도 오류가 Zone으로 새지 않게 관찰한다.
          unawaited(
            client
                .closeAndWait(timeout: timeout)
                .then<void>((_) {}, onError: (Object _) {}),
          );
        } else {
          client.close();
        }
      }

      final timer = Timer(deadline, () {
        expired = true;
        cancel(timeout: true);
      });
      final poll = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (isCancelled()) cancel();
      });
      final elapsed = Stopwatch()..start();
      void check() {
        if (expired &&
            isIosApp &&
            [
              'm.safetyreport.go.kr',
              'www.safetyreport.go.kr',
            ].contains(uri.host)) {
          throw const OfficialIosTransportException('timeout');
        }
        if (expired || isCancelled()) throw AttachmentCancelled();
      }

      Object? primary;
      try {
        if (isCancelled()) throw AttachmentCancelled();
        final request = http.AbortableRequest(
          'GET',
          uri,
          abortTrigger: abort.future,
        );
        request.headers.addAll(headers ?? const {});
        if (previous?['etag'] is String) {
          request.headers['If-None-Match'] = previous!['etag'] as String;
        }
        if (previous?['modified'] is String) {
          request.headers['If-Modified-Since'] =
              previous!['modified'] as String;
        }
        final response = await client.send(request).timeout(deadline);
        onStatus?.call(response.statusCode);
        if (response.statusCode == 304 && previous != null) {
          await response.stream.drain<void>();
          check();
          return previousFile!;
        }
        if (response.statusCode != 200) {
          throw HttpException('첨부 다운로드 실패: ${response.statusCode}');
        }
        return await PrivateFiles.withStagingFile(folder, (stage) async {
          final head = <int>[];
          Stream<List<int>> boundedResponse() async* {
            final iterator = StreamIterator(response.stream);
            Object? streamFailure;
            try {
              while (true) {
                final remaining = deadline - elapsed.elapsed;
                if (remaining <= Duration.zero) {
                  throw TimeoutException('첨부 다운로드 시간 초과');
                }
                if (!await iterator.moveNext().timeout(remaining)) break;
                check();
                yield iterator.current;
              }
            } catch (error) {
              streamFailure = error;
              rethrow;
            } finally {
              await awaitOfficialIosCleanup(
                () => iterator.cancel(),
                primary: streamFailure,
              );
            }
          }

          final bytes = await stage.writeStream(
            boundedResponse(),
            check: check,
            onChunk: (chunk) {
              if (head.length < 16) head.addAll(chunk.take(16 - head.length));
            },
          );
          check();
          if (response.contentLength != null &&
              bytes != response.contentLength) {
            throw const FormatException('첨부 길이가 일치하지 않습니다.');
          }
          final digest = (await sha256.bind(stage.file.openRead()).first)
              .toString();
          check();
          final extension = safeExtension == '.bin'
              ? extensionForContent(response.headers['content-type'], head)
              : safeExtension;
          final ready = File(p.join(folder.path, '$digest$extension'));
          await PrivateFiles.move(stage.file, ready);
          await PrivateFiles.writeText(
            metadata,
            jsonEncode({
              'bytes': bytes,
              'sha256': digest,
              'ext': extension,
              'etag': response.headers['etag'],
              'modified': response.headers['last-modified'],
            }),
          );
          return ready;
        });
      } on TimeoutException {
        if (isIosApp &&
            [
              'm.safetyreport.go.kr',
              'www.safetyreport.go.kr',
            ].contains(uri.host)) {
          primary = const OfficialIosTransportException('timeout');
          await awaitOfficialIosCleanup(
            () => closeOfficialClient(client, timeout: true),
            primary: primary,
          );
          throw const OfficialIosTransportException('timeout');
        }
        rethrow;
      } catch (error) {
        primary = error;
        rethrow;
      } finally {
        timer.cancel();
        poll.cancel();
        await awaitOfficialIosCleanup(
          () => closeOfficialClient(client),
          primary: primary,
        );
      }
    });
  }
}
