import 'package:flutter/material.dart';

import '../screens/permission_screen.dart';
import '../services/notification_sources.dart';
import '../services/permission_service.dart';
import 'sr_snack_bar.dart';

class NotificationSourcesCard extends StatefulWidget {
  const NotificationSourcesCard({super.key});

  @override
  State<NotificationSourcesCard> createState() =>
      _NotificationSourcesCardState();
}

class _NotificationSourcesCardState extends State<NotificationSourcesCard>
    with WidgetsBindingObserver {
  NotificationSources? _sources;
  bool? _access;
  DateTime? _lastSmsAt;
  NotificationSources? _confirmedSources;
  Future<void> _saveTail = Future<void>.value();
  int _changeRevision = 0;
  bool _loadFailed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !PermissionService.isIOS) {
      _checkAccess();
    }
  }

  Future<void> _checkAccess() async {
    final access = await PermissionService.isNotificationListenerEnabled();
    final lastSmsAt = await NotificationSources.lastRecognizedSmsAt();
    if (mounted) {
      setState(() {
        _access = access;
        _lastSmsAt = lastSmsAt;
      });
    }
  }

  Future<void> _load() async {
    if (!PermissionService.isIOS) _checkAccess();
    try {
      final sources = await NotificationSources.load(
        isIOS: PermissionService.isIOS,
      );
      if (mounted) {
        setState(() {
          _sources = sources;
          _confirmedSources = sources;
          _loadFailed = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loadFailed = true);
    }
  }

  void _change(NotificationSource source, bool enabled) {
    final isIOS = PermissionService.isIOS;
    if (_sources == null || (isIOS && source != NotificationSource.sms)) return;
    final next = _sources!.changed(source, enabled);
    final revision = ++_changeRevision;
    setState(() => _sources = next);
    // Keep both Android switches tappable while writes finish in tap order.
    _saveTail = _saveTail.then((_) async {
      try {
        await next.save(isIOS: isIOS);
        _confirmedSources = next;
      } catch (_) {
        if (!mounted) return;
        if (revision == _changeRevision) {
          setState(() => _sources = _confirmedSources);
        }
        showSrSnack(context, '알림 인식 설정을 저장하지 못했어요. 다시 시도해 주세요.');
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final isIOS = PermissionService.isIOS;
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.notifications_active_outlined, color: cs.primary),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '알림 인식',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: cs.primary,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text('선택한 곳의 알림에서 신고번호를 찾아 해당 신고를 동기화합니다.'),
            if (isIOS) ...[
              const SizedBox(height: 8),
              const Text('아이폰에서는 공식 앱과 카카오톡 알림을 읽을 수 없어요.'),
            ],
            if (!isIOS && _access == false) ...[
              const SizedBox(height: 8),
              const Text('알림 접근 권한이 꺼져 있어요. 선택은 저장되며, 권한을 허용하면 알림을 읽을 수 있어요.'),
              TextButton(
                onPressed: () async {
                  await Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => const PermissionScreen(),
                    ),
                  );
                  if (mounted) await _checkAccess();
                },
                child: const Text('알림 접근 권한 설정'),
              ),
            ],
            if (_loadFailed) ...[
              const Text('알림 인식 설정을 불러오지 못했어요.'),
              TextButton(onPressed: _load, child: const Text('다시 불러오기')),
            ] else if (_sources == null)
              const Padding(
                padding: EdgeInsets.all(12),
                child: LinearProgressIndicator(),
              )
            else ...[
              for (final entry in const [
                (NotificationSource.official, '공식 앱', '안전신문고 공식 앱의 알림을 읽습니다.'),
                (NotificationSource.kakao, '카카오톡', '카카오톡으로 오는 안전신문고 알림을 읽습니다.'),
                (
                  NotificationSource.sms,
                  '문자 메시지',
                  '기본 문자 앱에 뜨는 안전신문고 알림을 읽습니다.',
                ),
              ])
                SwitchListTile(
                  key: ValueKey('notification-source-${entry.$1.name}'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(entry.$2, style: const TextStyle(fontSize: 14)),
                  subtitle: Text(
                    isIOS && entry.$1 == NotificationSource.sms
                        ? '문자로 받은 안전신문고 알림을 반영하도록 설정합니다.'
                        : entry.$3,
                    style: const TextStyle(fontSize: 12),
                  ),
                  value: _sources!.enabled(entry.$1),
                  onChanged: isIOS && entry.$1 != NotificationSource.sms
                      ? null
                      : (value) => _change(entry.$1, value),
                ),
              if (isIOS)
                const Text(
                  '개별 신고 알람 즉시 반영을 위해 카카오톡에서 안전신문고 알림톡을 차단해 주세요',
                  style: TextStyle(fontSize: 12),
                )
              else
                const Text(
                  '카카오톡과 문자 메시지는 둘 중 하나만 켤 수 있어요.',
                  style: TextStyle(fontSize: 12),
                ),
              if (!isIOS && _sources!.enabled(NotificationSource.sms)) ...[
                const SizedBox(height: 8),
                const Text(
                  '카카오톡에서 안전신문고 채널을 차단하면 문자로 옵니다. 문자 앱의 알림에 발신자와 내용이 보이도록 설정해 주세요.',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 4),
                Text(
                  _lastSmsAt == null
                      ? '아직 신고번호가 있는 문자 알림을 인식한 기록이 없어요.'
                      : '마지막 문자 인식: ${_lastSmsAt!.toLocal().toString().substring(0, 16)}',
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
