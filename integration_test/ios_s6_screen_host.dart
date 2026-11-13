// Simulator-only UI host. No auth, synchronization or HTTP startup.
import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/screens/work_log_screen.dart';
import 'package:safetyreport/services/ios_file_transfer.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/screens/permission_screen.dart';
import 'package:safetyreport/services/support_device_info.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/notification_sources_card.dart';
import 'package:safetyreport/widgets/official_account_reset_dialog.dart';

class _DemoProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  bool get isStandaloneDemo => true;
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final root = await getApplicationSupportDirectory();
  final errors = <String>[];
  FlutterError.onError = (details) {
    errors.add(details.exceptionAsString());
    FlutterError.presentError(details);
  };
  final info = await SupportDeviceInfo.read();
  final nav = GlobalKey<NavigatorState>();
  Future<void> show(
    String name,
    Widget screen, {
    bool landscape = false,
    bool dark = false,
  }) async {
    await SystemChrome.setPreferredOrientations(
      landscape
          ? [DeviceOrientation.landscapeLeft]
          : [DeviceOrientation.portraitUp],
    );
    runApp(
      ChangeNotifierProvider<ReportProvider>(
        create: (_) => _DemoProvider(),
        child: MaterialApp(
          navigatorKey: nav,
          theme: dark ? AppTheme.dark() : AppTheme.light(),
          home: screen,
        ),
      ),
    );
    await Future<void>.delayed(const Duration(seconds: 2));
    if (name == 'settings') {
      Element? guide;
      void visit(Element element) {
        if (element.widget case Text(data: '권한 설정')) guide = element;
        element.visitChildElements(visit);
      }

      WidgetsBinding.instance.rootElement!.visitChildElements(visit);
      if (guide == null) throw StateError('Settings permission guide missing');
      await Scrollable.ensureVisible(guide!, alignment: .15);
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    if (name == 'share-sheet') {
      final sample = File('${root.path}/s6-share-example.txt');
      await sample.writeAsString('Simulator share example. No account data.');
      unawaited(
        IosFileTransfer.share(
          [sample.path],
          context: nav.currentContext,
        ).then<void>((_) {}).catchError((Object error) {
          errors.add(error.toString());
        }),
      );
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    if (name == 'account-guide') {
      final context = nav.currentState!.overlay!.context;
      confirmOfficialAccountReset(context);
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    await WidgetsBinding.instance.endOfFrame;
    final release = File('${root.path}/s6-$name-captured');
    if (await release.exists()) await release.delete();
    Size? publishedSize;
    Future<void> publishFrame() async {
      final view = WidgetsBinding.instance.platformDispatcher.views.first;
      final size = view.physicalSize / view.devicePixelRatio;
      if (publishedSize == size) return;
      final temporary = File('${root.path}/s6-ready.tmp');
      await temporary.writeAsString(
        jsonEncode({
          'screen': name,
          'errors': errors,
          'width': size.width,
          'height': size.height,
        }),
        flush: true,
      );
      await temporary.rename('${root.path}/s6-ready.json');
      publishedSize = size;
    }

    await publishFrame();
    final end = DateTime.now().add(const Duration(seconds: 90));
    while (!await release.exists() && DateTime.now().isBefore(end)) {
      await publishFrame();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    if (!await release.exists()) throw StateError('Host did not capture $name');
  }

  try {
    if (const bool.fromEnvironment('SR_S6_EXTRA')) {
      await show('settings', const SettingsScreen());
      await show('work-log', const WorkLogScreen());
      await show(
        'share-sheet',
        const Scaffold(body: Center(child: Text('공유 창 확인'))),
      );
    } else {
      await show('login-portrait', const SetupScreen());
      await show('permission-portrait', const PermissionScreen());
      await show(
        'sources-portrait',
        const Scaffold(
          body: SafeArea(
            child: SingleChildScrollView(child: NotificationSourcesCard()),
          ),
        ),
      );
      await show('login-landscape', const SetupScreen(), landscape: true);
      await show(
        'sources-landscape-dark',
        const Scaffold(
          body: SafeArea(
            child: SingleChildScrollView(child: NotificationSourcesCard()),
          ),
        ),
        landscape: true,
        dark: true,
      );
      await show('account-guide', const Scaffold());
    }
  } catch (error) {
    errors.add(error.toString());
  }
  await File('${root.path}/s6-complete.json').writeAsString(
    jsonEncode({
      'errors': errors,
      'platform': info.platform,
      'os': info.osLabel,
      'model': info.model,
    }),
    flush: true,
  );
}
