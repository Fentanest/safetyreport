// Local-only visual fixture. Run with SR_OFFICIAL_IOS_TEST=true on the dedicated simulator.
import 'dart:io';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/services/ios_video_download.dart';
import 'support/ios_ident_fixture_bootstrap.dart';

// Scope the iOS 44pt guideline to the new cancellation control. Existing detail
// actions have their own visual QA; this does not claim a whole-screen audit.
class _VideoCancelGuideline extends MinimumTapTargetGuideline {
  const _VideoCancelGuideline()
    : super(size: const Size(44, 44), link: 'iOS minimum tap target');
  @override
  bool shouldSkipNode(SemanticsNode node) =>
      !node.label.contains('취소') || super.shouldSkipNode(node);
}

class _LocalFixtureClient extends OfficialIosClient {
  _LocalFixtureClient() : super(limit: 100 * 1024 * 1024) {
    all.add(this);
  }
  static final all = <_LocalFixtureClient>[];
  bool closing = false, closed = false;
  @override
  Future<void> closeAndWait({bool timeout = false}) async {
    closing = true;
    await super.closeAndWait(timeout: timeout);
    closed = true;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.url.host != '127.0.0.1' || request.url.port != 18443) {
      throw StateError('fixture_host_only');
    }
    request.headers.addAll(
      SafepeopleClientIdentity.fileHeaders('WMONID=synthetic-video'),
    );
    return super.send(request);
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  Map<String, Object?>? completedBody;
  final diagnostics = <String, Object?>{};
  IosVideoDownload? downloadOwner;
  IosVideoDownload.createdForTest = (owner) => downloadOwner = owner;
  setUpAll(waitForIosIdentFixtureView);
  tearDownAll(() async {
    final support = await getApplicationSupportDirectory();
    await File('${support.path}/ios-ident-video-complete.json').writeAsString(
      jsonEncode({
        ...?completedBody,
        'passed':
            completedBody != null &&
            binding.results.length == 1 &&
            binding.failureMethodsDetails.isEmpty &&
            binding.results.values.single == 'success',
        'framework_complete': true,
        'diagnostics': diagnostics,

        'failures': [
          for (final failure in binding.failureMethodsDetails) failure.toJson(),
        ],
      }),
    );
  });
  testWidgets(
    'real iOS whole-file download progress cancel local playback and cleanup',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('동영상 시험 준비 중'))),
      );
      await tester.pump(const Duration(seconds: 1));
      await SafepeopleClientIdentity.prepareIosFixture();
      ReportDetailSheet.iosVideoClientFactoryForTest = _LocalFixtureClient.new;
      var networkPlayers = 0;
      ReportDetailSheet.videoControllerFactory = (_) {
        networkPlayers++;
        throw StateError('iOS network player forbidden');
      };
      ReportDetailSheet.videoWithHeadersControllerFactory = (_, _) {
        networkPlayers++;
        throw StateError('iOS network player forbidden');
      };
      VideoPlayerController? player;
      File? local;
      ReportDetailSheet.videoFileControllerFactory = (file) {
        local = file;
        return player = VideoPlayerController.file(file);
      };
      final support = await getApplicationSupportDirectory();
      Future<void> checkpoint(String name) async {
        await File(
          '${support.path}/ios-ident-$name-ready',
        ).writeAsString('synthetic visual ready');
        final ack = File('${support.path}/ios-ident-$name-captured');
        final until = DateTime.now().add(const Duration(seconds: 30));
        while (!await ack.exists() && DateTime.now().isBefore(until)) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(
          await ack.exists(),
          isTrue,
          reason: 'host framebuffer acknowledgement',
        );
      }

      final report = Report(
        id: 'fixture',
        reportNumber: '합성 신고',
        name: '합성 동영상 검증',
        date: '2026-11-12',
        responseDate: '',
        agency: '',
        manager: '',
        status: '처리완료',
        result: '',
        fineInfo: '',
        penaltyPoints: '',
        carNumber: '',
        law: '',
        location: '',
        occurrenceDate: '',
        occurrenceTime: '',
        reportContent: '',
        processContent: '',
        attachedFiles:
            'https://127.0.0.1:18443/preview/video.mp4?token=synthetic-ui',
        category: 'traffic',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(body: ReportDetailSheet(report: report)),
        ),
      );
      final scroll = find.byType(Scrollable).first;
      for (
        var i = 0;
        i < 20 && find.textContaining('동영상 받는 중').evaluate().isEmpty;
        i++
      ) {
        await tester.drag(scroll, const Offset(0, -150));
        await tester.pump(const Duration(milliseconds: 200));
        final play = find.byIcon(Icons.play_circle_outline).hitTestable();
        if (play.evaluate().isNotEmpty) {
          await tester.tap(play.first);
          await tester.pump(const Duration(milliseconds: 200));
        }
      }
      expect(find.textContaining('동영상 받는 중'), findsOneWidget);
      final cancel = tester.getSemantics(find.text('취소'));
      expect(cancel.getSemanticsData().flagsCollection.isButton, isTrue);
      expect(cancel.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      await expectLater(tester, meetsGuideline(const _VideoCancelGuideline()));
      await checkpoint('video-progress');
      final cancelTime = Stopwatch()..start();
      await tester.tap(find.text('취소').hitTestable());
      await tester.pump();
      expect(
        downloadOwner!.cancellationRequestedForTest,
        isTrue,
        reason: 'the actual button must initiate cancellation',
      );
      await downloadOwner!.cancelAndWait();
      await tester.pump();
      diagnostics['cancel_join_ms'] = cancelTime.elapsedMilliseconds;
      expect(find.text('동영상 받기를 취소했어요.'), findsOneWidget);
      await checkpoint('video-cancelled');
      await tester.tap(find.text('재시도').hitTestable());
      for (var i = 0; i < 150 && player?.value.isInitialized != true; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(player?.value.isInitialized, isTrue);
      expect(local, isNotNull);
      expect(await local!.exists(), isTrue);
      expect(networkPlayers, 0);
      expect(find.byType(VideoPlayer), findsOneWidget);
      await checkpoint('video-local-ready');
      await player!.play();
      for (var i = 0; i < 100 && await local!.exists(); i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(
        await local!.exists(),
        isFalse,
        reason: 'playback completion deletes the private copy',
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 200));
      // Real Dart/EventChannel/native multiplexing, after local playback ended.
      // Each response must keep its own headers/body/completion across four tasks.
      final concurrent = OfficialIosClient();
      try {
        final responses = await Future.wait([
          for (final encoding in ['plain', 'gzip', 'deflate', 'br'])
            concurrent.get(
              Uri.parse('https://127.0.0.1:18443/compression/$encoding'),
              headers: SafepeopleClientIdentity.fileHeaders(
                'WMONID=synthetic-concurrent',
              ),
            ),
        ]);
        for (final response in responses) {
          expect(response.statusCode, 200);
          expect(
            utf8.decode(response.bodyBytes),
            List.filled(100, '합성 첨부\n').join(),
          );
        }
      } finally {
        await concurrent.closeAndWait();
      }
      completedBody = {
        'network_players': networkPlayers,
        'local_playback': true,
        'deleted_after_completion': true,
        'cancel_label_and_44pt_target': true,
        'real_event_channel_concurrent_tasks': 4,
      };
    },
  );
}
