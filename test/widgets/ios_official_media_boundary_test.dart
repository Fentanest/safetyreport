import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';

class _NoNetwork extends HttpOverrides {
  int attempted = 0;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    attempted++;
    throw StateError('iOS official media attempted network');
  }
}

void main() {
  testWidgets(
    'restored iOS photos and videos wait without image HTTP or video creation',
    (tester) async {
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
        attachedPhotos: 'https://m.safetyreport.go.kr/fileDown/photo.jpg',
        attachedFiles: 'https://m.safetyreport.go.kr/fileDown/video.mp4',
        category: 'traffic',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ReportDetailSheet(report: report)),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      final scroll = find.byType(Scrollable).first;
      for (var i = 0; i < 8; i++) {
        await tester.drag(scroll, const Offset(0, -450));
        await tester.pump(const Duration(milliseconds: 250));
      }
      await tester.pump(const Duration(seconds: 1));
      expect(deny.attempted, 0);
      expect(videoCreated, 0);
      expect(find.textContaining('안전신문고 연결을 아직 지원하지 않아요'), findsWidgets);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
