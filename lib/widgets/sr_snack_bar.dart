import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../theme/sr_colors.dart';

/// SnackBar 종류. [info] 는 테마 기본(inverseSurface 배경), 나머지는 의미색 채움 + 흰 글자.
// Invariants: only this module mutates the SDK snack queue. One app owner keeps
// all pending notices outside it and hands over at most one observed attempt.
// A critical notice completes on user action/close, normal visible timeout, or
// its declared foreground display exposure; an earlier external loss is replayed.
// Information may be coalesced or skipped only by its explicit relevance rule.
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
SrSnackHandle? showSrSnack(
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
  if (messenger == null) return null;
  return showSrSnackOn(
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
SrSnackHandle showSrSnackOn(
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
  return showSrSnackBarOn(
    messenger,
    srSnackBar(
      message,
      kind: kind,
      duration: duration,
      action: action,
      icon: icon,
    ),
    kind: kind,
    hideCurrent: hideCurrent,
    infoReplacementKey: infoReplacementKey,
    isInfoRelevant: isInfoRelevant,
  );
}

/// A handle belongs to one app notice, including while it is still waiting.
/// Closing a waiting native notification must not close an unrelated error.
class SrSnackHandle {
  final _finished = Completer<SnackBarClosedReason>();
  late VoidCallback _close;
  Future<SnackBarClosedReason> get closed => _finished.future;
  void close() => _close();
  void _finish(SnackBarClosedReason reason) {
    if (!_finished.isCompleted) _finished.complete(reason);
  }
}

/// Keep custom native-notification content/buttons in the same queue owner.
SrSnackHandle showSrSnackBarOn(
  ScaffoldMessengerState messenger,
  SnackBar snack, {
  SrSnackKind kind = SrSnackKind.info,
  bool hideCurrent = false,
  String? infoReplacementKey,
  bool Function()? isInfoRelevant,
}) => (_queues[messenger] ??= _SnackQueue(messenger)).add(
  snack,
  urgent: kind == SrSnackKind.error || kind == SrSnackKind.warning,
  replaceCurrent: hideCurrent,
  infoKey: infoReplacementKey,
  isInfoRelevant: isInfoRelevant,
);

/// Existing detail/download transitions hide their information only.
void hideSrSnackInfo(BuildContext context) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger != null) _queues[messenger]?.hideInfo();
}

final _queues = Expando<_SnackQueue>();

/// Keep our pending notices outside ScaffoldMessenger so urgent notices can
/// overtake information without deleting an earlier error from its FIFO queue.
class _Notice {
  _Notice(
    this.snack,
    this.urgent,
    this.infoKey,
    this.isInfoRelevant, {
    this.forceFront = false,
  });
  final SnackBar snack;
  final bool urgent;
  final bool forceFront;
  final String? infoKey;
  final bool Function()? isInfoRelevant;
  final handle = SrSnackHandle();
  Duration exposure = Duration.zero;
}

/// An app owns one queue across changes of its root ScaffoldMessenger.
class SrSnackOwner {
  _SnackQueue? _queue;
  bool _disposed = false;

  void _bind(ScaffoldMessengerState messenger) {
    if (_disposed) throw StateError('Cannot bind a disposed notice owner');
    _queue ??= _queues[messenger] ?? _SnackQueue(messenger);
    final existing = _queues[messenger];
    if (existing != null && !identical(existing, _queue)) {
      throw StateError('A ScaffoldMessenger already has another notice owner');
    }
    _queue!._persistent = true;
    _queue!._bind(messenger);
  }

  /// Frame observations do not request frames and disappear when work is done.
  @visibleForTesting
  int get debugObservationCount => _queue?.debugObservationCount ?? 0;
  @visibleForTesting
  int get debugNoticeCount => _queue?.debugNoticeCount ?? 0;

  void dispose() {
    _disposed = true;
    _queue?._dispose();
  }
}

/// Compose inside MaterialApp.builder, retaining [owner] in the app's State.
/// This binding is the identity used to move unread critical notices to a new
/// messenger. Separate apps/tests must use separate owners.
class SrSnackHost extends StatefulWidget {
  const SrSnackHost({super.key, required this.owner, required this.child});
  final SrSnackOwner owner;
  final Widget child;
  @override
  State<SrSnackHost> createState() => _SrSnackHostState();
}

class _SrSnackHostState extends State<SrSnackHost> {
  ScaffoldMessengerState? _messenger;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _messenger = ScaffoldMessenger.maybeOf(context);
    if (_messenger != null) widget.owner._bind(_messenger!);
  }

  @override
  void didUpdateWidget(SrSnackHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.owner != widget.owner && _messenger != null) {
      oldWidget.owner._queue?._unbind(_messenger!);
      widget.owner._bind(_messenger!);
    }
  }

  @override
  void dispose() {
    if (_messenger != null) widget.owner._queue?._unbind(_messenger!);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _Attempt {
  _Attempt(this.notice);
  final _Notice notice;
  final token = Object();
  Duration? visibleSince;
  SnackBarClosedReason? sdkClosedReason;
  bool cancelled = false;
  bool unverifiedHandoff = false;
}

class _Presence extends StatelessWidget {
  const _Presence({required this.token, required this.child});
  final Object token;
  final Widget child;
  @override
  Widget build(BuildContext context) => child;
}

class _Surface {
  bool hasScaffold = false;
  final bars = <Object?>[];
  final fullyVisible = <Object>{};
  bool hasBarExcept(Set<Object> ignored) =>
      bars.any((token) => !ignored.contains(token));
}

/// Observe only this messenger's active subtree. No SDK private queue/state is
/// read. Offstage routes and nested messengers are different display surfaces.
_Surface _surface(ScaffoldMessengerState messenger) {
  final result = _Surface();
  if (!messenger.mounted) return result;
  void visit(Element element) {
    final widget = element.widget;
    if (widget is ScaffoldMessenger ||
        (widget is Offstage && widget.offstage)) {
      return;
    }
    if (widget is Scaffold) {
      final route = ModalRoute.of(element);
      if (route != null && !route.isCurrent) return;
      result.hasScaffold = true;
    }
    if (widget is SnackBar) {
      Object? token;
      void identify(Element child) {
        if (child.widget case _Presence(token: final found)) {
          token = found;
          if (widget.animation?.isCompleted == true) {
            result.fullyVisible.add(found);
          }
        }
        child.visitChildElements(identify);
      }

      element.visitChildElements(identify);
      result.bars.add(token);
      return;
    }
    element.visitChildElements(visit);
  }

  (messenger.context as Element).visitChildElements(visit);
  return result;
}

SnackBar _observed(SnackBar source, Object token) => SnackBar(
  key: source.key,
  content: _Presence(token: token, child: source.content),
  backgroundColor: source.backgroundColor,
  elevation: source.elevation,
  margin: source.margin,
  padding: source.padding,
  width: source.width,
  shape: source.shape,
  hitTestBehavior: source.hitTestBehavior,
  behavior: source.behavior,
  action: source.action,
  actionOverflowThreshold: source.actionOverflowThreshold,
  showCloseIcon: source.showCloseIcon,
  closeIconColor: source.closeIconColor,
  duration: source.duration,
  persist: source.persist,
  animation: source.animation,
  onVisible: source.onVisible,
  dismissDirection: source.dismissDirection,
  clipBehavior: source.clipBehavior,
);

class _SnackQueue with WidgetsBindingObserver {
  _SnackQueue(this._messenger);
  ScaffoldMessengerState? _messenger;
  bool _persistent = false;
  bool _disposed = false;
  bool _watchingLifecycle = false;
  final _pending = <_Notice>[];
  _Attempt? _current;
  final _retiredTokens = <Object>{};
  int? _frameCallback;
  bool _postFramePending = false;
  bool get _foreground =>
      WidgetsBinding.instance.lifecycleState == null ||
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  int get debugObservationCount =>
      (_frameCallback == null ? 0 : 1) + (_postFramePending ? 1 : 0);
  int get debugNoticeCount => _pending.length + (_current == null ? 0 : 1);
  bool get _hasWork => _pending.isNotEmpty || _current != null;

  void _bind(ScaffoldMessengerState messenger) {
    if (_disposed) return;
    if (!identical(_messenger, messenger)) {
      _detachAttempt();
      _messenger = messenger;
    }
    _queues[messenger] = this;
    _syncObservation();
  }

  void _unbind(ScaffoldMessengerState messenger) {
    if (!identical(messenger, _messenger)) return;
    _detachAttempt();
    _messenger = null;
    _syncObservation();
  }

  void _detachAttempt() {
    final attempt = _current;
    if (attempt == null) return;
    _exposure(attempt, visible: false);
    _retiredTokens.add(attempt.token);
    _current = null; // Late SDK futures from this messenger are now obsolete.
    if (!attempt.cancelled &&
        attempt.notice.exposure < attempt.notice.snack.duration) {
      _putBack(attempt.notice);
    } else {
      attempt.notice.handle._finish(SnackBarClosedReason.remove);
    }
  }

  SrSnackHandle add(
    SnackBar snack, {
    required bool urgent,
    required bool replaceCurrent,
    String? infoKey,
    bool Function()? isInfoRelevant,
  }) {
    assert(infoKey == null || !urgent);
    assert(isInfoRelevant == null || infoKey != null);
    final notice = _Notice(
      snack,
      urgent,
      infoKey,
      isInfoRelevant,
      forceFront: replaceCurrent,
    );
    notice.handle._close = () => _close(notice);
    if (_disposed || (!_persistent && _messenger?.mounted == false)) {
      _dispose();
      notice.handle._finish(SnackBarClosedReason.remove);
      return notice.handle;
    }
    final previous = infoKey == null
        ? -1
        : _pending.indexWhere((n) => !n.urgent && n.infoKey == infoKey);
    final replacingInfo =
        infoKey != null && _current != null && !_current!.notice.urgent;
    if (replaceCurrent) {
      _pending.insert(0, notice);
    } else if (previous >= 0 && !replacingInfo) {
      _pending[previous].handle._finish(SnackBarClosedReason.remove);
      _pending[previous] = notice;
    } else if (urgent || replacingInfo) {
      if (previous >= 0) {
        _pending.removeAt(previous).handle._finish(SnackBarClosedReason.remove);
      }
      final firstInfo = _pending.indexWhere((n) => !n.urgent);
      _pending.insert(firstInfo < 0 ? _pending.length : firstInfo, notice);
    } else {
      _pending.add(notice);
    }
    if (_current != null &&
        (replaceCurrent ||
            (!_current!.notice.urgent && (urgent || infoKey != null)))) {
      _interrupt(_current!, SnackBarClosedReason.remove);
    }
    _drain();
    _syncObservation();
    return notice.handle;
  }

  void hideInfo() {
    if (_current != null && !_current!.notice.urgent) _close(_current!.notice);
  }

  void _close(_Notice notice) {
    if (_pending.remove(notice)) {
      notice.handle._finish(SnackBarClosedReason.hide);
    } else if (identical(_current?.notice, notice)) {
      _interrupt(_current!, SnackBarClosedReason.hide);
    }
    _syncObservation();
  }

  void _interrupt(
    _Attempt attempt,
    SnackBarClosedReason reason, {
    bool redisplay = false,
  }) {
    final messenger = _messenger;
    if (messenger == null || !messenger.mounted) {
      _detachAttempt();
      return;
    }
    final phase = WidgetsBinding.instance.schedulerPhase;
    if (phase != SchedulerPhase.idle &&
        phase != SchedulerPhase.postFrameCallbacks) {
      // Screen.dispose/read callbacks can cancel a handle while Flutter is
      // finalizing its tree. Record that decision now; inspect/mutate only at
      // the already-observed frame boundary.
      _exposure(attempt, visible: false);
      if (!redisplay) {
        attempt.cancelled = true;
        attempt.notice.handle._finish(reason);
      }
      return;
    }
    final surface = _surface(messenger);
    if (surface.hasBarExcept({attempt.token, ..._retiredTokens}) ||
        (attempt.unverifiedHandoff && !surface.bars.contains(attempt.token))) {
      // A foreign SDK bar is ahead of this attempt. Never close that controller
      // as though it belonged to us. Finish cancellation when ours is observed.
      _exposure(attempt, visible: false);
      if (!redisplay) {
        attempt.cancelled = true;
        attempt.notice.handle._finish(reason);
      }
      return;
    }
    _exposure(attempt, visible: false);
    _retiredTokens.add(attempt.token);
    _current = null;
    if (redisplay) {
      _putBack(attempt.notice);
    } else {
      attempt.notice.handle._finish(reason);
    }
    if (attempt.sdkClosedReason == null) {
      messenger.removeCurrentSnackBar(reason: reason);
    }
    // The old rendered element survives until this scheduled frame. The SDK
    // removal above is authoritative; ignore only this exact obsolete token.
    if (!redisplay) _drain(afterFrame: true, ignored: {attempt.token});
  }

  void _putBack(_Notice notice) {
    if (!_pending.contains(notice)) _pending.insert(0, notice);
  }

  void _drain({bool afterFrame = false, Set<Object> ignored = const {}}) {
    if (_disposed || _current != null || _pending.isEmpty || !_foreground) {
      return;
    }
    final messenger = _messenger;
    if (messenger == null || !messenger.mounted) return;
    final scheduler = WidgetsBinding.instance;
    if (!afterFrame &&
        scheduler.schedulerPhase != SchedulerPhase.idle &&
        scheduler.schedulerPhase != SchedulerPhase.postFrameCallbacks) {
      return;
    }
    final surface = _surface(messenger);
    if (!surface.hasScaffold ||
        surface.hasBarExcept({...ignored, ..._retiredTokens})) {
      return;
    }
    while (_pending.isNotEmpty) {
      final notice = _pending.removeAt(0);
      if (!notice.urgent && notice.isInfoRelevant?.call() == false) {
        notice.handle._finish(SnackBarClosedReason.remove);
        continue;
      }
      final attempt = _Attempt(notice)
        ..unverifiedHandoff = WidgetsBinding.instance.hasScheduledFrame;
      _current = attempt;
      messenger
          .showSnackBar(_observed(notice.snack, attempt.token))
          .closed
          .then((reason) {
            if (_disposed || !identical(_current, attempt)) return;
            attempt.sdkClosedReason = reason;
            _syncObservation();
          });
      return;
    }
  }

  void _exposure(_Attempt attempt, {required bool visible}) {
    final now = WidgetsBinding.instance.currentSystemFrameTimeStamp;
    final since = attempt.visibleSince;
    if (since != null && now >= since) attempt.notice.exposure += now - since;
    attempt.visibleSince = visible && _foreground ? now : null;
  }

  void _observe() {
    if (_disposed) return;
    final messenger = _messenger;
    if (messenger == null) return;
    if (!messenger.mounted) {
      if (_persistent) {
        _detachAttempt();
        _messenger = null;
      } else {
        _dispose();
      }
      return;
    }
    final surface = _surface(messenger);
    _retiredTokens.removeWhere((token) => !surface.bars.contains(token));
    final attempt = _current;
    if (attempt != null) {
      final present = surface.bars.contains(attempt.token);
      if (present) attempt.unverifiedHandoff = false;
      _exposure(attempt, visible: surface.fullyVisible.contains(attempt.token));
      if (attempt.cancelled && present) {
        _interrupt(attempt, SnackBarClosedReason.hide);
      } else if (attempt.sdkClosedReason != null ||
          (!present && surface.bars.isEmpty)) {
        // A missing marker AND no SDK bar is concrete evidence that this
        // attempt is no longer current or queued; closed need not resolve.
        final reason = attempt.sdkClosedReason ?? SnackBarClosedReason.remove;
        _current = null;
        if (attempt.sdkClosedReason == null) messenger.removeCurrentSnackBar();
        final userClosed =
            reason == SnackBarClosedReason.action ||
            reason == SnackBarClosedReason.dismiss ||
            reason == SnackBarClosedReason.swipe;
        final needsRedisplay =
            (attempt.notice.urgent || !surface.hasScaffold) &&
            !attempt.cancelled &&
            !userClosed &&
            attempt.notice.exposure < attempt.notice.snack.duration;
        if (needsRedisplay) {
          _putBack(attempt.notice);
        } else {
          attempt.notice.handle._finish(reason);
        }
      } else if (present &&
          !attempt.notice.urgent &&
          !attempt.notice.forceFront &&
          _pending.isNotEmpty &&
          _pending.first.urgent) {
        _interrupt(attempt, SnackBarClosedReason.remove);
      }
    }
    _drain(afterFrame: true);
  }

  void _syncObservation() {
    final active = !_disposed && _hasWork && _messenger != null;
    if (active && !_watchingLifecycle) {
      WidgetsBinding.instance.addObserver(this);
      _watchingLifecycle = true;
    } else if (!active && _watchingLifecycle) {
      WidgetsBinding.instance.removeObserver(this);
      _watchingLifecycle = false;
    }
    if (!active || !_foreground) {
      if (_frameCallback != null) {
        WidgetsBinding.instance.cancelFrameCallbackWithId(_frameCallback!);
      }
      _frameCallback = null;
      return;
    }
    if (_frameCallback != null || _postFramePending) return;
    void postFrame() {
      _postFramePending = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _postFramePending = false;
        _observe();
        _syncObservation();
      }, debugLabel: 'sr notice presence');
    }

    if (WidgetsBinding.instance.schedulerPhase ==
            SchedulerPhase.persistentCallbacks ||
        WidgetsBinding.instance.schedulerPhase ==
            SchedulerPhase.midFrameMicrotasks) {
      postFrame();
    } else {
      _frameCallback = WidgetsBinding.instance.scheduleFrameCallback((_) {
        _frameCallback = null;
        postFrame();
      }, scheduleNewFrame: false);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && _current?.notice.urgent == true) {
      _interrupt(_current!, SnackBarClosedReason.remove, redisplay: true);
    }
    if (state == AppLifecycleState.resumed) _drain();
    _syncObservation();
  }

  void _dispose() {
    if (_disposed) return;
    _disposed = true;
    _current?.notice.handle._finish(SnackBarClosedReason.remove);
    _current = null;
    for (final notice in _pending) {
      notice.handle._finish(SnackBarClosedReason.remove);
    }
    _pending.clear();
    _retiredTokens.clear();
    _syncObservation();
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
