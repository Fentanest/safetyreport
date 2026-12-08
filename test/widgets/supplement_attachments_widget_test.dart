import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/report_detail_sheet.dart';
import 'package:video_player/video_player.dart';
import '../support/pump_until.dart';
import '../support/ui_harness.dart';

class _Headers implements HttpHeaders {
  final values = <String, String>{};
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) =>
      values[name] = '$value';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Response extends StreamView<List<int>> implements HttpClientResponse {
  _Response(this.statusCode)
    : super(Stream.value(statusCode == 200 ? _png : <int>[]));
  static final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==',
  );
  @override
  final int statusCode;
  @override
  int get contentLength => statusCode == 200 ? _png.length : 0;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request implements HttpClientRequest {
  _Request(this.respond);
  final int Function(Map<String, String>) respond;
  @override
  final _Headers headers = _Headers();
  @override
  Future<HttpClientResponse> close() async =>
      _Response(respond(headers.values));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Client implements HttpClient {
  _Client(this.respond);
  final int Function(Map<String, String>) respond;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _Request(respond);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Video extends VideoPlayerController {
  _Video(super.url) : super.networkUrl();
  @override
  Future<void> initialize() async {}
}

Report report({
  bool expired = false,
  bool attachments = true,
}) => Report.fromJson({
  'ID': 'synthetic',
  '신고명': '보완 자료 표시',
  '처리상태': '보완요청',
  '신고일': expired ? '2020-01-01' : DateTime.now().toIso8601String(),
  '첨부파일': 'https://example.invalid/original.mp4',
  if (attachments) ...{
    '보완_첨부사진': 'https://example.invalid/photo.jpg',
    '보완_첨부파일':
        'https://example.invalid/movie.mp4\nhttps://example.invalid/document.pdf',
  },
});
void main() {
  setUp(() {
    debugNetworkImageHttpClientProvider = () => _Client((_) => 200);
    ReportDetailSheet.videoControllerFactory = (uri) => _Video(uri);
  });
  tearDown(() {
    debugNetworkImageHttpClientProvider = null;
    ReportDetailSheet.videoControllerFactory = VideoPlayerController.networkUrl;
  });
  Future<void> show(
    WidgetTester tester,
    Report r, {
    Brightness brightness = Brightness.light,
    double width = 412,
    double scale = 1,
  }) async {
    expect(await loadGoldenFonts(), isNull);
    // 대기열은 위젯 시험의 가상 시간 영역 안에서 시작한다.
    ReportDetailSheet.resetVideoLoadQueue();
    tester.view.physicalSize = Size(width, 2200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('supplement-render'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: AppTheme.build(brightness),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(body: ReportDetailSheet(report: r)),
        ),
      ),
    );
    await tester.pump();
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    position.jumpTo(0);
    // 보완 사진 디코딩까지 끝날 때를 기다린다(프레임 수가 아니라 이미지 로드 상태).
    await pumpUntil(
      tester,
      () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
      reason: 'supplement images loaded',
    );
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
  }

  for (final brightness in Brightness.values) {
    testWidgets('보완 사진·동영상·기타가 원본 아래에 표시된다: $brightness', (tester) async {
      final output = Platform.environment['SR_SUPPLEMENT_RENDER_DIR'];
      await show(tester, report(), brightness: brightness);
      final scrollable = find.byType(Scrollable).first;
      final position = tester.state<ScrollableState>(scrollable).position;
      final original = find.byKey(
        const ValueKey('video:synthetic:https://example.invalid/original.mp4'),
      );
      await tester.scrollUntilVisible(original, 120, scrollable: scrollable);
      final originalOffset = tester.getTopLeft(original).dy + position.pixels;
      final section = find.text('보완 때 추가한 자료');
      await tester.scrollUntilVisible(section, 120, scrollable: scrollable);
      expect(section, findsOneWidget);
      expect(
        tester.getTopLeft(section).dy + position.pixels,
        greaterThan(originalOffset),
      );
      for (final key in const [
        ValueKey('https://example.invalid/photo.jpg_0'),
        ValueKey('video:synthetic:https://example.invalid/movie.mp4'),
        ValueKey('file:synthetic:https://example.invalid/document.pdf'),
      ]) {
        await tester.scrollUntilVisible(
          find.byKey(key),
          120,
          scrollable: scrollable,
        );
        expect(find.byKey(key), findsOneWidget);
      }
      position.jumpTo(0);
      await tester.pump();
      await tester.scrollUntilVisible(section, 120, scrollable: scrollable);
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);
      if (output != null) {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('supplement-render')),
        );
        await tester.runAsync(() async {
          final image = await boundary.toImage();
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(
            '$output/${brightness.name}.png',
          ).writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
      debugNetworkImageHttpClientProvider = null;
    });
  }
  for (final expired in [false, true]) {
    testWidgets('보완 자료 구역 숨김: expired=$expired', (tester) async {
      await show(tester, report(expired: expired, attachments: expired));
      expect(find.text('보완 때 추가한 자료'), findsNothing);
      expect(
        find.byKey(
          const ValueKey('video:synthetic:https://example.invalid/movie.mp4'),
        ),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
      debugNetworkImageHttpClientProvider = null;
    });
  }
  testWidgets('좁은 화면·큰 글꼴에서도 보완 구역이 넘치지 않는다', (tester) async {
    await show(tester, report(), width: 320, scale: 2);
    await tester.scrollUntilVisible(
      find.text('보완 때 추가한 자료'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('보완 때 추가한 자료'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    debugNetworkImageHttpClientProvider = null;
  });
}
