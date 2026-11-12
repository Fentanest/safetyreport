import 'package:flutter/material.dart';

import '../theme/sr_colors.dart';

/// SnackBar 종류. [info] 는 테마 기본(inverseSurface 배경), 나머지는 의미색 채움 + 흰 글자.
enum SrSnackKind { info, success, warning, error }

/// 앱 공통 SnackBar(SQ-U23). 오류 SnackBar 가 `srSnackError` 와 `colorScheme.error` 로 갈리고,
/// 다크에서 채움 배경 위에 어두운 기본 글자(onInverseSurface)가 올라가던 문제를 한 곳에서 맞춘다.
/// 채움 배경(성공 5.0:1 · 경고 5.0:1 · 오류 6.5:1)은 두 테마 같은 값이고 글자는 늘 흰색이다.
SnackBar srSnackBar(
  String message, {
  SrSnackKind kind = SrSnackKind.info,
  Duration? duration,
  SnackBarAction? action,
  IconData? icon,
}) {
  final background = switch (kind) {
    SrSnackKind.info => null,
    SrSnackKind.success => srSnackSuccess,
    SrSnackKind.warning => srSnackWarning,
    SrSnackKind.error => srSnackError,
  };
  final foreground = background == null ? null : Colors.white;
  final text = Text(message, style: TextStyle(color: foreground));
  return SnackBar(
    content: icon == null
        ? text
        : _IconRow(icon: icon, color: foreground, child: text),
    backgroundColor: background,
    duration: duration ?? const Duration(milliseconds: 4000),
    // Flutter 3.38+ keeps action snacks open unless persist is explicit.
    persist: false,
    action: action == null || foreground == null
        ? action
        : SnackBarAction(
            label: action.label,
            onPressed: action.onPressed,
            textColor: foreground,
          ),
  );
}

/// [context] 의 ScaffoldMessenger 에 [srSnackBar] 를 띄운다. messenger 가 없으면 아무것도 하지 않는다.
/// 오류·경고는 정보 안내보다 먼저 표시한다. 오류·경고끼리는 도착 순서를 지킨다.
/// [hideCurrent] 가 참이면 현재 안내(오류 포함)를 명시적으로 교체한다.
/// 대기 중인 안내는 지우지 않고 새 안내 뒤에 이어 표시한다.
/// [infoReplacementKey] 는 반복 정보 안내의 최신 한 건만 유지하되 오류·경고를
/// 덮지 않는다. [isInfoRelevant] 가 표시 직전에 false이면 그 대기 정보는 생략한다.
void showSrSnack(
  BuildContext context,
  String message, {
  SrSnackKind kind = SrSnackKind.info,
  Duration? duration,
  SnackBarAction? action,
  IconData? icon,
  bool hideCurrent = false,
  String? infoReplacementKey,
  bool Function()? isInfoRelevant,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  showSrSnackOn(
    messenger,
    message,
    kind: kind,
    duration: duration,
    action: action,
    icon: icon,
    hideCurrent: hideCurrent,
    infoReplacementKey: infoReplacementKey,
    isInfoRelevant: isInfoRelevant,
  );
}

/// await 전에 잡아 둔 [messenger] 로 띄울 때.
void showSrSnackOn(
  ScaffoldMessengerState messenger,
  String message, {
  SrSnackKind kind = SrSnackKind.info,
  Duration? duration,
  SnackBarAction? action,
  IconData? icon,
  bool hideCurrent = false,
  String? infoReplacementKey,
  bool Function()? isInfoRelevant,
}) {
  (_queues[messenger] ??= _SnackQueue(messenger)).add(
    srSnackBar(
      message,
      kind: kind,
      duration: duration,
      action: action,
      icon: icon,
    ),
    urgent: kind == SrSnackKind.error || kind == SrSnackKind.warning,
    replaceCurrent: hideCurrent,
    infoKey: infoReplacementKey,
    isInfoRelevant: isInfoRelevant,
  );
}

final _queues = Expando<_SnackQueue>();

/// Keep our pending notices outside ScaffoldMessenger so urgent notices can
/// overtake information without deleting an earlier error from its FIFO queue.
typedef _Notice = ({
  SnackBar snack,
  bool urgent,
  String? infoKey,
  bool Function()? isInfoRelevant,
});

class _SnackQueue {
  _SnackQueue(this.messenger);
  final ScaffoldMessengerState messenger;
  final _pending = <_Notice>[];
  _Notice? _current;

  void add(
    SnackBar snack, {
    required bool urgent,
    required bool replaceCurrent,
    String? infoKey,
    bool Function()? isInfoRelevant,
  }) {
    assert(infoKey == null || !urgent);
    assert(isInfoRelevant == null || infoKey != null);
    final notice = (
      snack: snack,
      urgent: urgent,
      infoKey: infoKey,
      isInfoRelevant: isInfoRelevant,
    );
    final previous = infoKey == null
        ? -1
        : _pending.indexWhere((n) => n.infoKey == infoKey);
    final replacingInfo =
        infoKey != null && _current != null && !_current!.urgent;
    if (replaceCurrent) {
      _pending.insert(0, notice);
    } else if (previous >= 0 && !replacingInfo) {
      // Keep the stream's position relative to every other pending notice.
      _pending[previous] = notice;
    } else if (urgent || replacingInfo) {
      if (previous >= 0) _pending.removeAt(previous);
      final firstInfo = _pending.indexWhere((n) => !n.urgent);
      _pending.insert(firstInfo < 0 ? _pending.length : firstInfo, notice);
    } else {
      _pending.add(notice);
    }
    if (_current != null &&
        (replaceCurrent ||
            (!_current!.urgent && (urgent || infoKey != null)))) {
      // Close without an exit animation: a refusal must be visible now.
      messenger.removeCurrentSnackBar();
    }
    _showNext();
  }

  void _showNext() {
    if (_current != null || _pending.isEmpty || !messenger.mounted) return;
    while (_pending.isNotEmpty) {
      final notice = _pending.removeAt(0);
      if (!notice.urgent && notice.isInfoRelevant?.call() == false) continue;
      _current = notice;
      messenger.showSnackBar(notice.snack).closed.then((_) {
        _current = null;
        _showNext();
      });
      return;
    }
  }
}

class _IconRow extends StatelessWidget {
  final IconData icon;
  final Color? color;
  final Widget child;

  const _IconRow({
    required this.icon,
    required this.color,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    // 기본(info) SnackBar 는 inverseSurface 배경이라 아이콘도 onInverseSurface 로 맞춘다.
    final fg = color ?? Theme.of(context).colorScheme.onInverseSurface;
    return Row(
      children: [
        Icon(icon, size: 16, color: fg),
        const SizedBox(width: 8),
        Flexible(child: child),
      ],
    );
  }
}
