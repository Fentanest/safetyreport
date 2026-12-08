import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';

import '../support/pump_until.dart';

class _NoNetwork extends HttpOverrides {
  int attempted = 0;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    attempted++;
    throw StateError('iOS official media attempted network');
  }
}

void main() {
  for (final video in [false, true]) {
    testWidgets(
      'restored iOS ${video ? 'video' : 'photo'} waits without network or video creation',
      (tester) async {
        // Create the queue Future inside this test's FakeAsync zone.
        ReportDetailSheet.resetVideoLoadQueue();
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        final previous = HttpOverrides.current;
        final deny = _NoNetwork();
        HttpOverrides.global = deny;
        var videoCreated = 0;
        final oldVideo = ReportDetailSheet.videoControllerFactory;
        final oldHeaders = ReportDetailSheet.videoWithHeadersControllerFactory;
        ReportDetailSheet.videoControllerFactory = (_) {
          videoCreated++;
          throw StateError('video created');
        };
        ReportDetailSheet.videoWithHeadersControllerFactory = (_, _) {
          videoCreated++;
          throw StateError('video created');
        };
        addTearDown(() {
          HttpOverrides.global = previous;
          debugDefaultTargetPlatformOverride = null;
          ReportDetailSheet.videoControllerFactory = oldVideo;
          ReportDetailSheet.videoWithHeadersControllerFactory = oldHeaders;
          ReportDetailSheet.resetVideoLoadQueue();
        });
        tester.view.physicalSize = const Size(360, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final today = DateTime.now().toIso8601String().substring(0, 10);
        final report = Report(
          id: 'synthetic',
          reportNumber: 'synthetic',
          name: '합성 신고',
          date: today,
          responseDate: today,
          agency: '',
          manager: '',
          status: '처리완료',
          result: '',
          fineInfo: '',
          penaltyPoints: '',
          carNumber: '',
          law: '',
          location: '',
          occurrenceDate: today,
          occurrenceTime: '',
          reportContent: '',
          processContent: '',
          attachedPhotos: video
              ? ''
              : 'https://m.safetyreport.go.kr/fileDown/photo.jpg',
          attachedFiles: video
              ? 'https://m.safetyreport.go.kr/fileDown/video.mp4'
              : '',
          category: 'traffic',
        );
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.6)),
              child: child!,
            ),
            home: Scaffold(body: ReportDetailSheet(report: report)),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        final scroll = find.byType(Scrollable).first;
        final support = find.textContaining('안전신문고 연결을 아직 지원하지 않아요');
        final play = find.byIcon(Icons.play_circle_outline).hitTestable();
        for (
          var i = 0;
          i < 16 && support.evaluate().isEmpty && play.evaluate().isEmpty;
          i++
        ) {
          await tester.drag(scroll, const Offset(0, -150));
          await tester.pump(const Duration(milliseconds: 250));
        }
        if (play.evaluate().isNotEmpty) await tester.tap(play);
        // Video autoload waits for scroll idle and a queued frame. Advance both
        // until the unsupported-connection notice actually appears.
        await pumpUntil(
          tester,
          () => support.evaluate().isNotEmpty,
          reason: 'iOS official media unsupported notice shown',
        );
        expect(deny.attempted, 0);
        expect(videoCreated, 0);
        expect(support, findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      },
    );
  }
}
