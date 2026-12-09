import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:file_picker/file_picker.dart';
// ignore: depend_on_referenced_packages
import 'package:file_picker_platform_interface/file_picker_platform_interface.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Provider extends ReportProvider {
  _Provider(this.mode);
  final AppMode mode;
  @override
  AppMode get appMode => mode;
  @override
  void reevaluateDbOptimize() {}
}

class _Picker extends FilePickerPlatform {
  int singleCalls = 0;
  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    singleCalls++;
    return _File();
  }
}

final class _File extends PlatformFile {
  @override
  String get name => 'backup.db';
  @override
  Uri get uri => Uri.file('/synthetic/backup.db');
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected file IO before confirmation');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          (_) async => null,
        );
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'test',
      packageName: 'test',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          null,
        ),
  );
  for (final mode in [AppMode.server, AppMode.standalone]) {
    testWidgets('D178 $mode restore uses only the single-file local contract', (
      tester,
    ) async {
      final oldPicker = FilePickerPlatform.instance;
      final picker = _Picker();
      FilePickerPlatform.instance = picker;
      addTearDown(() => FilePickerPlatform.instance = oldPicker);
      final provider = _Provider(mode);
      addTearDown(provider.dispose);
      await tester.binding.setSurfaceSize(const Size(900, 5000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ChangeNotifierProvider<ReportProvider>.value(
          value: provider,
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      await tester.pumpAndSettle();
      // #156 3-a: 파일 백업 버튼은 없어지고, 예전 .db 복원만 안내와 함께 남는다.
      expect(find.text('DB 백업 (다운로드)'), findsNothing);
      expect(
        find.text('예전에 저장해 둔 백업 파일(.db)이 있으면 아래에서 복원할 수 있어요.'),
        findsOneWidget,
      );
      await tester.ensureVisible(find.text('DB 복원 (업로드)'));
      await tester.tap(find.text('DB 복원 (업로드)'));
      await tester.pumpAndSettle();
      if (mode == AppMode.server) {
        expect(picker.singleCalls, 0);
        expect(
          find.text('이 휴대폰에서 직접 사용하는 방식으로 바꾼 뒤 다시 시도해 주세요.'),
          findsOneWidget,
        );
        expect(find.byType(AlertDialog), findsNothing);
      } else {
        expect(picker.singleCalls, 1);
        expect(
          find.text('이 앱에서 만든 백업 파일 하나로 신고 자료를 되살려요.\n계속할까요?'),
          findsOneWidget,
        );
        expect(find.textContaining('-wal'), findsNothing);
        await tester.tap(find.text('취소'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
      }
    });
  }
}
