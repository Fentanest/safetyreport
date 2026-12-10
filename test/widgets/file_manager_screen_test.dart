import 'dart:io';
import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/screens/file_manager_screen.dart';
import 'package:safetyreport/services/file_manager_service.dart';
import 'package:safetyreport/services/file_export_service.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/theme/sr_colors.dart';
import 'package:safetyreport/theme/sr_tokens.dart';
import 'package:shared_preferences/shared_preferences.dart';

ManagedFile file(String name, FileFolder folder, {int days = 0}) => ManagedFile(
  path: '/fixture/$name',
  folder: folder,
  size: 4096,
  modified: DateTime.now().subtract(Duration(days: days)),
);

class FakeSource extends FileManagerSource {
  FakeSource(this.entries);
  final List<ManagedFile> entries;
  int deletes = 0;
  @override
  Future<FileInventory> scan() async => FileInventory(entries);
  @override
  Future<List<ManagedFile>> query(
    FileInventory inventory, {
    FileFolder? folder,
    String? parent,
    String search = '',
    FileSort sort = FileSort.recent,
    bool ascending = false,
  }) async => queryManagedFiles(
    entries,
    folder: folder,
    parent: parent,
    search: search,
    sort: sort,
    ascending: ascending,
  );
  @override
  Future<int> deleteFiles(List<ManagedFile> files) async {
    deletes += files.length;
    return 0;
  }
}

class ControlledExporter extends FileExportService {
  final result = Completer<Map<Object?, Object?>?>();
  bool cancelled = false;
  @override
  Future<Map<Object?, Object?>?> export(
    List<ManagedFile> files,
    void Function(int, int) onProgress,
  ) {
    onProgress(1, 2);
    return result.future;
  }

  @override
  Future<void> cancel() async {
    cancelled = true;
    result.complete({
      'exported': 1,
      'failed': 0,
      'cancelled': true,
      'errors': [],
    });
  }
}

Future<void> checkTargets(WidgetTester tester) async {
  final semantics = tester.ensureSemantics();
  await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
  await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
  semantics.dispose();
}

final boundary = GlobalKey();
Future<void> pump(
  WidgetTester tester,
  FakeSource source, {
  FileFolder? folder,
  bool dark = false,
  double scale = 1,
  bool all = false,
}) async {
  tester.view.physicalSize = const Size(360, 800);
  tester.view.devicePixelRatio = 1;
  final theme = dark ? AppTheme.dark() : AppTheme.light();
  await tester.pumpWidget(
    MaterialApp(
      theme: theme.copyWith(
        appBarTheme: theme.appBarTheme.copyWith(
          titleTextStyle: theme.appBarTheme.titleTextStyle?.copyWith(
            fontFamily: 'Roboto',
          ),
        ),
      ),
      builder: (c, child) => MediaQuery(
        data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)),
        child: RepaintBoundary(key: boundary, child: child!),
      ),
      home: FileManagerScreen(
        source: source,
        folder: folder,
        allFiles: all,
        reportLoader: (_) async => null,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> shot(WidgetTester tester, String name) async {
  if (Platform.environment['FILE_MANAGER_SHOTS'] != '1') return;
  await tester.runAsync(() async {
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await render.toImage();
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    await Directory(
      'docs/implementation/file-manager/evidence/second-pass',
    ).create(recursive: true);
    await File(
      'docs/implementation/file-manager/evidence/second-pass/$name.png',
    ).writeAsBytes(data!.buffer.asUint8List());
    image.dispose();
  });
}

void main() {
  setUpAll(() async {
    if (!File(
      '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc',
    ).existsSync()) {
      return;
    }
    final font = FontLoader('Roboto')
      ..addFont(
        Future.value(
          ByteData.sublistView(
            File(
              '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc',
            ).readAsBytesSync(),
          ),
        ),
      );
    await font.load();
    if (Platform.environment['FLUTTER_ROOT'] == null) return;
    final icons = FontLoader('MaterialIcons')
      ..addFont(
        Future.value(
          ByteData.sublistView(
            File(
              '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
            ).readAsBytesSync(),
          ),
        ),
      );
    await icons.load();
  });
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() {
    TestWidgetsFlutterBinding.instance.platformDispatcher.clearAllTestValues();
  });
  testWidgets(
    'home categories, location badges and conditional other with real renders',
    (tester) async {
      addTearDown(tester.view.reset);
      final source = FakeSource([
        file('123.json', FileFolder.raw),
        file('backup.db', FileFolder.backup),
        file('sample.xlsx', FileFolder.excel),
      ]);
      for (final dark in [false, true]) {
        for (final scale in [1.0, 1.3, 2.0]) {
          await pump(tester, source, dark: dark, scale: scale);
          expect(find.text('보관 중인 파일'), findsOneWidget);
          final count = tester.widget<Text>(
            find.byKey(const ValueKey('file-summary-count')),
          );
          final context = tester.element(find.byType(FileManagerScreen));
          expect(count.style?.color, Theme.of(context).colorScheme.primary);
          expect(count.style?.fontWeight, FontWeight.w700);
          expect(count.textAlign, TextAlign.right);
          expect(
            tester
                .getRect(find.byKey(const ValueKey('file-summary-count')))
                .right,
            closeTo(324, 1),
          );
          expect(find.text('앱 내부'), findsOneWidget);
          expect(find.text('문서 폴더'), findsNWidgets(2));
          expect(find.text('문서·다운로드 폴더'), findsOneWidget);
          expect(find.text('기타'), findsNothing);
          expect(tester.takeException(), isNull);
          await checkTargets(tester);
          await shot(tester, 'home_${dark ? 'dark' : 'light'}_$scale');
          await tester.pumpWidget(const SizedBox());
        }
      }
      await pump(tester, FakeSource([file('other.txt', FileFolder.other)]));
      expect(find.text('기타'), findsWidgets);
    },
  );
  testWidgets(
    'folder search sort date headers selection all back and three actions',
    (tester) async {
      addTearDown(tester.view.reset);
      final source = FakeSource([
        file('A.json', FileFolder.raw),
        file('B.json', FileFolder.raw, days: 1),
      ]);
      await pump(tester, source, folder: FileFolder.raw);
      expect(find.text('오늘'), findsOneWidget);
      expect(find.text('어제'), findsOneWidget);
      await tester.tap(find.byTooltip(RegExp('^파일 정렬:')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('이름순 · 오름차순'));
      await tester.pumpAndSettle();
      expect(find.text('오늘'), findsNothing);
      expect(
        (await SharedPreferences.getInstance()).getString('fileManager.sort'),
        'name',
      );
      await tester.enterText(find.byType(TextField), 'a.json');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      expect(find.text('B.json'), findsNothing);
      await tester.longPress(find.text('A.json'));
      await tester.pumpAndSettle();
      expect(find.text('공유'), findsOneWidget);
      expect(find.text('내보내기'), findsOneWidget);
      expect(find.text('삭제'), findsOneWidget);
      expect(find.text('복사'), findsNothing);
      expect(find.text('이동'), findsNothing);
      await tester.tap(find.text('전체 선택'));
      await tester.pumpAndSettle();
      expect(find.text('1개 선택'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('1개 선택'), findsNothing);
    },
  );
  testWidgets(
    'raw menu missing report, delete explanation, fake SAF arguments',
    (tester) async {
      addTearDown(tester.view.reset);
      final source = FakeSource([file('123.json', FileFolder.raw)]);
      Map? args;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        FileExportService.channel,
        (call) async {
          if (call.method == 'export') {
            args = call.arguments as Map;
            return {'exported': 1, 'failed': 0, 'errors': []};
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          FileExportService.channel,
          null,
        ),
      );
      await pump(tester, source, folder: FileFolder.raw);
      Future<void> menu() async {
        await tester.tap(find.byTooltip('123.json 메뉴'));
        await tester.pumpAndSettle();
      }

      await menu();
      expect(find.text('내용 보기'), findsOneWidget);
      expect(find.text('이 신고 열기'), findsOneWidget);
      await tester.tap(find.text('이 신고 열기'));
      await tester.pumpAndSettle();
      expect(find.text('이 신고는 앱에 저장돼 있지 않아요'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await menu();
      await tester.tap(find.text('기기 저장소로 내보내기'));
      await tester.pumpAndSettle();
      expect(args?['paths'], ['/fixture/123.json']);
      expect(find.text('1개 내보냈어요'), findsOneWidget);
      await menu();
      await tester.tap(find.text('삭제'));
      await tester.pumpAndSettle();
      expect(
        find.text('앱에 저장된 신고 원본은 남아 있어서 언제든 다시 만들 수 있어요.'),
        findsOneWidget,
      );
      await tester.tap(find.widgetWithText(TextButton, '취소'));
      await tester.pumpAndSettle();
      expect(source.deletes, 0);
    },
  );
  testWidgets(
    'folder selection sheet light dark scales no overflow and accessibility',
    (tester) async {
      addTearDown(tester.view.reset);
      final source = FakeSource([
        file('123456789012345678901234567890.json', FileFolder.raw),
        file('68123455.json', FileFolder.raw),
        file('68120931.json', FileFolder.raw),
        file('68097220.json', FileFolder.raw, days: 1),
      ]);
      for (final dark in [false, true]) {
        for (final scale in [1.0, 1.3, 2.0]) {
          await pump(
            tester,
            source,
            folder: FileFolder.raw,
            dark: dark,
            scale: scale,
          );
          expect(tester.takeException(), isNull);
          await checkTargets(tester);
          final search = tester.getRect(find.byType(TextField));
          final sort = tester.getRect(find.byTooltip(RegExp('^파일 정렬:')));
          expect(search.top, sort.top);
          expect(search.height, sort.height);
          expect(search.right, lessThan(sort.left));
          expect(find.byIcon(Icons.info_outline_rounded), findsOneWidget);
          final field = tester.widget<TextField>(find.byType(TextField));
          final context = tester.element(find.byType(FileManagerScreen));
          expect(field.decoration?.fillColor, context.sr.surfaceAlt);
          expect(field.decoration?.enabledBorder?.borderSide, BorderSide.none);
          final hint = tester.renderObject<RenderParagraph>(
            find.text('신고번호로 찾기'),
          );
          expect(hint.didExceedMaxLines, isFalse);
          await shot(tester, 'folder_${dark ? 'dark' : 'light'}_$scale');
          await tester.ensureVisible(find.text(source.entries.first.name));
          await tester.longPress(find.text(source.entries.first.name));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          await checkTargets(tester);
          await shot(tester, 'selection_${dark ? 'dark' : 'light'}_$scale');
          await tester.tap(find.byTooltip('선택 해제'));
          await tester.pumpAndSettle();
          await tester.ensureVisible(
            find.byTooltip('${source.entries.first.name} 메뉴'),
          );
          await tester.tap(find.byTooltip('${source.entries.first.name} 메뉴'));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          await shot(tester, 'sheet_${dark ? 'dark' : 'light'}_$scale');
          final semantics = tester.ensureSemantics();
          await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
          semantics.dispose();
          await tester.pumpWidget(const SizedBox());
        }
      }
    },
  );
  testWidgets(
    'document menu and irreversible delete; empty raw rebuild entry',
    (tester) async {
      addTearDown(tester.view.reset);
      await pump(
        tester,
        FakeSource([file('x.xlsx', FileFolder.excel)]),
        folder: FileFolder.excel,
      );
      await tester.tap(find.byTooltip('x.xlsx 메뉴'));
      await tester.pumpAndSettle();
      expect(find.text('열기'), findsOneWidget);
      expect(find.text('이 신고 열기'), findsNothing);
      await tester.tap(find.text('삭제'));
      await tester.pumpAndSettle();
      expect(find.text('삭제한 파일은 되돌릴 수 없어요.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await pump(tester, FakeSource([]), folder: FileFolder.raw);
      expect(find.text('저장된 원본으로 파일 만들기'), findsOneWidget);
    },
  );
  testWidgets(
    'large result stays lazy and blocks sharing above 100 physical files',
    (tester) async {
      addTearDown(tester.view.reset);
      final source = FakeSource(
        List.generate(50000, (n) => file('$n.json', FileFolder.raw)),
      );
      final watch = Stopwatch()..start();
      await pump(tester, source, folder: FileFolder.raw, scale: 2);
      expect(find.byType(ListTile).evaluate().length, lessThan(20));
      // Host-only timing: not a device frame-rate claim.
      debugPrint(
        '50k fixture load and first widget render: ${watch.elapsedMilliseconds} ms',
      );
      await tester.tap(find.byTooltip(RegExp('^파일 정렬:')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('이름순 · 오름차순'));
      await tester.pumpAndSettle();
      expect(find.byType(ListTile).evaluate().length, lessThan(20));
      await tester.tap(find.byTooltip('파일 선택'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('전체 선택'));
      await tester.pumpAndSettle();
      expect(find.text('50000개 선택'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('공유'));
      await tester.pumpAndSettle();
      expect(find.text('파일이 많으면 내보내기를 이용해 주세요'), findsOneWidget);
    },
  );
  testWidgets(
    'document search and compact sort remain readable at large scales',
    (tester) async {
      addTearDown(tester.view.reset);
      for (final scale in [1.0, 1.3, 2.0]) {
        await pump(
          tester,
          FakeSource([file('backup.db', FileFolder.backup)]),
          folder: FileFolder.backup,
          scale: scale,
        );
        final hint = tester.renderObject<RenderParagraph>(
          find.text('파일 이름으로 찾기'),
        );
        expect(hint.didExceedMaxLines, isFalse);
        expect(
          tester.getRect(find.byType(TextField)).height,
          tester.getRect(find.byTooltip(RegExp('^파일 정렬:'))).height,
        );
        await tester.tap(find.byTooltip('파일 정렬: 최근순 · 내림차순'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('크기순 · 오름차순'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('파일 정렬: 크기순 · 오름차순'), findsOneWidget);
        expect(find.byIcon(Icons.arrow_upward), findsOneWidget);
        expect(tester.takeException(), isNull);
        await checkTargets(tester);
        await tester.pumpWidget(const SizedBox());
        SharedPreferences.setMockInitialValues({});
      }
    },
  );

  testWidgets('group cards join rows with inset dividers and clip selection', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    final source = FakeSource([
      file('A.json', FileFolder.raw),
      file('B.json', FileFolder.raw),
      file('C.json', FileFolder.raw, days: 1),
    ]);
    await pump(tester, source, folder: FileFolder.raw);
    BoxDecoration decoration(String name) =>
        tester
                .widget<Container>(
                  find.byKey(ValueKey('file-group-row:/fixture/$name.json')),
                )
                .foregroundDecoration!
            as BoxDecoration;
    // Newer B comes before A; today joins two rows, yesterday is a single card.
    expect(
      decoration('B').borderRadius,
      const BorderRadius.vertical(top: Radius.circular(SrRadius.xl)),
    );
    expect(
      decoration('A').borderRadius,
      const BorderRadius.vertical(bottom: Radius.circular(SrRadius.xl)),
    );
    expect(decoration('C').borderRadius, BorderRadius.circular(SrRadius.xl));
    expect((decoration('B').border! as Border).bottom, BorderSide.none);
    expect((decoration('A').border! as Border).top, BorderSide.none);
    final divider = tester.widget<Divider>(find.byType(Divider));
    expect(divider.height, 1);
    expect(divider.thickness, 1);
    expect(divider.indent, 68);
    final menu = find.descendant(
      of: find.byTooltip('A.json 메뉴'),
      matching: find.byIcon(Icons.more_vert),
    );
    expect(
      tester.widget<Icon>(menu).color,
      tester.element(menu).sr.textSecondary,
    );
    await tester.longPress(find.text('B.json'));
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('file-group-row:/fixture/B.json'));
    final material = find
        .descendant(of: row, matching: find.byType(Material))
        .first;
    expect(
      tester.widget<Material>(material).color,
      tester.element(row).sr.brandSoft,
    );
    expect(
      find.ancestor(of: row, matching: find.byType(ClipRRect)),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip(RegExp('^파일 정렬:')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('이름순 · 오름차순'));
    await tester.pumpAndSettle();
    expect(
      decoration('A').borderRadius,
      const BorderRadius.vertical(top: Radius.circular(SrRadius.xl)),
    );
    expect(decoration('B').borderRadius, BorderRadius.zero);
    expect(
      decoration('C').borderRadius,
      const BorderRadius.vertical(bottom: Radius.circular(SrRadius.xl)),
    );
    expect(find.byType(Divider), findsNWidgets(2));
  });

  for (final (label, result, clears)
      in <(String, Map<Object?, Object?>?, bool)>[
        ('success', {'exported': 2, 'failed': 0}, true),
        ('picker dismissed', null, false),
        ('zero exported', {'exported': 0, 'failed': 0}, false),
        (
          'partial failure',
          {
            'exported': 1,
            'failed': 1,
            'errors': ['fixture failure'],
          },
          false,
        ),
        ('all failed', {'exported': 0, 'failed': 2}, false),
        (
          'cancelled after one',
          {'exported': 1, 'failed': 0, 'cancelled': true},
          false,
        ),
        ('exception', null, false),
      ]) {
    testWidgets('export selection state: $label', (tester) async {
      addTearDown(tester.view.reset);
      final exporter = ControlledExporter();
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: FileManagerScreen(
            folder: FileFolder.raw,
            source: FakeSource([
              file('A.json', FileFolder.raw),
              file('B.json', FileFolder.raw),
            ]),
            exporter: exporter,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text('A.json'));
      await tester.tap(find.text('전체 선택'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('내보내기'));
      await tester.pump();
      if (label == 'exception') {
        exporter.result.completeError(StateError('fixture failure'));
      } else {
        exporter.result.complete(result);
      }
      await tester.pumpAndSettle();
      expect(find.text('2개 선택'), clears ? findsNothing : findsOneWidget);
      expect(find.byTooltip('선택 해제'), clears ? findsNothing : findsOneWidget);
      expect(find.text('내보내기'), clears ? findsNothing : findsOneWidget);
      if (clears) {
        await tester.tap(find.byTooltip('파일 선택'));
        await tester.pumpAndSettle();
        expect(find.text('0개 선택'), findsOneWidget);
      }
    });
  }

  testWidgets('export progress and cancellation retain sources', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    final exporter = ControlledExporter();
    final source = FakeSource([file('123.json', FileFolder.raw)]);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: FileManagerScreen(
          folder: FileFolder.raw,
          source: source,
          exporter: exporter,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('123.json 메뉴'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('기기 저장소로 내보내기'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('기기 저장소로 내보내는 중 · 1/2'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '취소'));
    await tester.pumpAndSettle();
    expect(exporter.cancelled, isTrue);
    expect(find.text('1개 내보냈어요 · 취소됨'), findsOneWidget);
    expect(source.deletes, 0);
  });

  testWidgets('documents notice omits removed settings DB restore copy', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: FileManagerScreen(
          folder: FileFolder.excel,
          source: FakeSource([file('report.xlsx', FileFolder.excel)]),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('다른 앱이나 예전에 설치한 앱이 만든 파일은 이 화면에 보이지 않을 수 있어요.'),
      findsOneWidget,
    );
    expect(find.textContaining('설정 > DB 복원'), findsNothing);
  });
}
