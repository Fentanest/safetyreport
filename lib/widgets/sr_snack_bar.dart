import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/rendering.dart';

import '../theme/sr_colors.dart';

/// SnackBar 종류. [info] 는 테마 기본(inverseSurface 배경), 나머지는 의미색 채움 + 흰 글자.
// Invariants: only this module mutates the SDK snack queue. One app owner keeps
// all pending notices outside it and hands over at most one observed attempt.
// A critical notice completes on user action/close, normal visible timeout, or
// its declared foreground display exposure; an earlier external loss is replayed.
// Information may coalesce or expire. One pushed aside by an error waits behind
// the errors and returns for its remaining time (not if fully shown, replaced
// by the same key, closed, or its screen is gone); stale keyed information
// is skipped only by its explicit relevance rule. SDK user-close reasons must
// belong to the notice being acknowledged, not the next SDK current item.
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
  SrSnackHandle._();
  final _finished = Completer<SnackBarClosedReason>();
  late VoidCallback _close;
  Future<SnackBarClosedReason> get closed => _finished.future;
  bool get isFinished => _finished.isCompleted;
  void close() => _close();
  void _finish(SnackBarClosedReason reason) {
    if (!_finished.isCompleted) {
      _close = () {};
      _finished.complete(reason);
    }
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

/// Exposure is measured on the process' monotonic [Stopwatch], which keeps
/// running while the display idles and ignores wall-clock corrections. Frame
/// timestamps stop when no frame is made (this module makes none for a still
/// notice), so they cannot time one. Tests replace the source with their fake
/// time through [debugSrSnackElapsed]; they never wait for real time.
final Stopwatch _monotonic = Stopwatch()..start();

@visibleForTesting
Duration Function()? debugSrSnackElapsed;

Duration _elapsed() => (debugSrSnackElapsed ?? () => _monotonic.elapsed)();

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
  bool wasPresented = false;
  bool actionInvoked = false;
  final String? infoKey;
  final bool Function()? isInfoRelevant;
  final handle = SrSnackHandle._();
  Duration exposure = Duration.zero;
  List<Object>? failedSurface;
  int? failedInput;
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
  SnackBarClosedReason? cancelReason;
  bool unverifiedHandoff = false;

  /// Set only when an error/warning pushed this information aside. The
  /// information then waits behind the errors instead of being cancelled.
  bool replayInfo = false;
  final probes = <_NoticePaint>{};
  Duration? lastPaintFrame;

  /// The SnackBar's own expand/collapse animation. Scaffold hands it to the
  /// SnackBar it shows; during a page transition the SnackBar's Hero rebuilds
  /// [_Presence] in the Overlay flight, where no SnackBar ancestor exists.
  /// The animation is one controller per shown SnackBar, so the flight reads
  /// the same animation the Scaffold-hosted copy reported.
  Animation<double>? animation;
}

class _Presence extends StatelessWidget {
  const _Presence({required this.attempt, required this.child});
  final _Attempt attempt;
  final Widget child;
  Object get token => attempt.token;
  @override
  Widget build(BuildContext context) {
    final inherited = context
        .findAncestorWidgetOfExactType<SnackBar>()
        ?.animation;
    if (inherited != null) attempt.animation = inherited;
    return _PaintMarker(
      attempt: attempt,
      animation: inherited ?? attempt.animation,
      child: child,
    );
  }
}

class _PaintMarker extends SingleChildRenderObjectWidget {
  const _PaintMarker({
    required this.attempt,
    required this.animation,
    required super.child,
  });
  final _Attempt attempt;
  final Animation<double>? animation;
  @override
  RenderObject createRenderObject(BuildContext context) =>
      _NoticePaint(attempt, animation);
  @override
  void updateRenderObject(BuildContext context, _NoticePaint renderObject) =>
      renderObject.update(attempt, animation);
}

/// Direct evidence, not a prediction from widget/semantic presence. A small
/// retained layer keeps composition callbacks working even without repaint.
class _NoticePaint extends RenderProxyBox {
  _NoticePaint(this.attempt, this.animation) {
    attempt.probes.add(this);
  }
  _Attempt attempt;
  Animation<double>? animation;
  bool _painted = false;
  Duration? _composedAt;
  Layer? _observedLayer;
  VoidCallback? _cancelComposition;
  @override
  bool get isRepaintBoundary => true;

  void update(_Attempt next, Animation<double>? nextAnimation) {
    if (!identical(attempt, next)) {
      attempt.probes.remove(this);
      attempt = next;
      attempt.probes.add(this);
      _painted = false;
      _composedAt = null;
      markNeedsPaint();
    }
    animation = nextAnimation;
  }

  bool evidenceAt(Duration frame) =>
      attached &&
      _painted &&
      _composedAt == frame &&
      animation?.isCompleted == true;

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    _painted = true;
    attempt.lastPaintFrame =
        WidgetsBinding.instance.currentSystemFrameTimeStamp;
    if (!identical(_observedLayer, layer)) {
      _cancelComposition?.call();
      _observedLayer = layer;
      _cancelComposition = layer?.addCompositionCallback((composed) {
        var visible = _painted && composed.attached && hasSize && !size.isEmpty;
        for (
          Layer? ancestor = composed;
          visible && ancestor != null;
          ancestor = ancestor.parent
        ) {
          if (ancestor is OpacityLayer && ancestor.alpha == 0) visible = false;
          final clip = ancestor.describeClipBounds();
          if (clip != null && clip.isEmpty) visible = false;
        }
        _composedAt = visible
            ? WidgetsBinding.instance.currentSystemFrameTimeStamp
            : null;
        if (visible &&
            (WidgetsBinding.instance.lifecycleState == null ||
                WidgetsBinding.instance.lifecycleState ==
                    AppLifecycleState.resumed)) {
          attempt.notice.wasPresented = true;
        }
      });
    }
  }

  @override
  void dispose() {
    _cancelComposition?.call();
    _cancelComposition = null;
    attempt.probes.remove(this);
    super.dispose();
  }
}

bool _sameSurface(List<Object> previous, List<Object> current) {
  if (previous.length != current.length) return false;
  for (var i = 0; i < previous.length; i++) {
    final before = previous[i];
    final after = current[i];
    if (before is Size && after is Size) {
      if (before != after) return false;
    } else if (!identical(before, after)) {
      return false;
    }
  }
  return true;
}

class _Surface {
  bool hasScaffold = false;
  final bars = <Object?>[];
  final revision = <Object>[];

  bool hasBarExcept(Set<Object> ignored) =>
      bars.any((token) => !ignored.contains(token));
}

/// Read only this messenger's notice subtree. Render ancestry determines whether
/// a surface is painted, including Overlay's retained opaque-route children.
/// Overlay's public semantic child visitor is used only at Overlay render roots
/// (not through arbitrary ExcludeSemantics widgets).
_Surface _surface(ScaffoldMessengerState messenger) {
  final result = _Surface();
  if (!messenger.mounted) return result;
  final overlayChildren = <RenderObject, Set<RenderObject>>{};
  void registerOverlay(Element element) {
    if (element.widget is! Overlay) return;
    final render = element.findRenderObject();
    if (render == null) return;
    final onstage = <RenderObject>{};
    render.visitChildrenForSemantics(onstage.add);
    overlayChildren[render] = onstage;
  }

  // A nested messenger may itself live inside an Overlay entry. Inspect only
  // its render ancestry; never collect another messenger's notices.
  messenger.context.visitAncestorElements((element) {
    registerOverlay(element);
    return true;
  });
  bool painted(Element element) {
    final render = element.findRenderObject();
    if (render == null || !render.attached) return false;
    if (render is RenderBox && (!render.hasSize || render.size.isEmpty)) {
      return false;
    }
    var child = render;
    while (child.parent != null) {
      final parent = child.parent!;
      if (!parent.paintsChild(child)) return false;
      final onstage = overlayChildren[parent];
      if (onstage != null && !onstage.contains(child)) return false;
      final clip = parent.describeApproximatePaintClip(child);
      if (clip != null && clip.isEmpty) return false;
      child = parent;
    }
    return true;
  }

  void visit(Element element) {
    final widget = element.widget;
    if (widget is ScaffoldMessenger ||
        (widget is Offstage && widget.offstage)) {
      return;
    }
    registerOverlay(element);
    if (widget is Scaffold) {
      if (!painted(element)) return;
      result.hasScaffold = true;
      result.revision.add(element);
      final geometry = element.findRenderObject();
      if (geometry is RenderBox && geometry.hasSize) {
        result.revision.add(geometry.size);
      }
      element.visitAncestorElements((ancestor) {
        if (identical(ancestor, messenger.context)) return false;
        if (ancestor.widget is RenderObjectWidget) {
          result.revision.add(ancestor.widget);
        }
        return true;
      });
    }
    if (widget is SnackBar) {
      Object? token;
      void identify(Element child) {
        if (child.widget case _Presence(token: final found)) {
          token = found;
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

SnackBar _observed(
  SnackBar source,
  _Attempt attempt,
  void Function(VoidCallback) onAction, {
  Duration shown = Duration.zero,
}) => SnackBar(
  key: source.key,
  content: _Presence(attempt: attempt, child: source.content),
  backgroundColor: source.backgroundColor,
  elevation: source.elevation,
  margin: source.margin,
  padding: source.padding,
  width: source.width,
  shape: source.shape,
  hitTestBehavior: source.hitTestBehavior,
  behavior: source.behavior,
  action: source.action == null
      ? null
      : SnackBarAction(
          key: source.action!.key,
          label: source.action!.label,
          textColor: source.action!.textColor,
          disabledTextColor: source.action!.disabledTextColor,
          backgroundColor: source.action!.backgroundColor,
          disabledBackgroundColor: source.action!.disabledBackgroundColor,
          onPressed: () => onAction(source.action!.onPressed),
        ),
  actionOverflowThreshold: source.actionOverflowThreshold,
  showCloseIcon: source.showCloseIcon,
  closeIconColor: source.closeIconColor,
  // A replay shows only what is left of the declared time.
  duration: shown >= source.duration ? Duration.zero : source.duration - shown,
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
  _Notice? _suspendedInfo;
  final _retiredTokens = <Object>{};
  int? _frameCallback;
  bool _postFramePending = false;
  int _inputEpoch = 0;
  int _actionDepth = 0;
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
    _inputEpoch++;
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
    _inputEpoch++;
    // The SDK has no current bar while backgrounded, but an explicit
    // replacement can still end the information that was showing.
    final suspendedInfo = _suspendedInfo;
    final replacesSuspendedInfo =
        suspendedInfo != null && (replaceCurrent || infoKey != null);
    if (replacesSuspendedInfo) {
      _pending.remove(suspendedInfo);
      suspendedInfo.handle._finish(SnackBarClosedReason.remove);
    }
    if (replacesSuspendedInfo || urgent) _suspendedInfo = null;
    final previous = infoKey == null
        ? -1
        : _pending.indexWhere((n) => !n.urgent && n.infoKey == infoKey);
    final replacingInfo =
        infoKey != null &&
        (replacesSuspendedInfo || _current?.notice.urgent == false);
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
      if (urgent && !replaceCurrent && !_current!.cancelled) {
        _current!.replayInfo = true;
      }
      _interrupt(_current!, SnackBarClosedReason.remove);
    }
    _drain();
    _syncObservation();
    return notice.handle;
  }

  void hideInfo() {
    final notice = _current?.notice ?? _suspendedInfo;
    if (notice != null && !notice.urgent) _close(notice);
  }

  void _close(_Notice notice) {
    if (_pending.remove(notice)) {
      if (identical(_suspendedInfo, notice)) _suspendedInfo = null;
      notice.handle._finish(SnackBarClosedReason.hide);
    } else if (identical(_current?.notice, notice)) {
      _current!.replayInfo = false; // The user/owner ended it: never replay.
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
    if (_actionDepth > 0 ||
        (phase != SchedulerPhase.idle &&
            phase != SchedulerPhase.postFrameCallbacks)) {
      // Screen.dispose/read callbacks can cancel a handle while Flutter is
      // finalizing its tree. Record that decision now; inspect/mutate only at
      // the already-observed frame boundary.
      _exposure(attempt, visible: false);
      if (!redisplay) {
        attempt.cancelled = true;
        attempt.cancelReason = reason;
        if (!_replaysInfo(attempt)) attempt.notice.handle._finish(reason);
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
        attempt.cancelReason = reason;
        if (!_replaysInfo(attempt)) attempt.notice.handle._finish(reason);
      }
      return;
    }
    _exposure(attempt, visible: false);
    _retiredTokens.add(attempt.token);
    _current = null;
    if (redisplay) {
      _putBack(attempt.notice);
    } else if (_replaysInfo(attempt)) {
      _putBackBehindErrors(attempt.notice);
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

  /// An information pushed aside by an error is shown again after the errors,
  /// unless it was already shown for its whole time. A newer information with
  /// the same key replaces it in [add]; one that was closed or whose screen
  /// is gone ([isInfoRelevant]) is dropped in [_drain].
  bool _replaysInfo(_Attempt attempt) =>
      attempt.replayInfo &&
      !attempt.notice.urgent &&
      !attempt.notice.handle.isFinished &&
      !attempt.notice.actionInvoked &&
      !_sdkEnded(attempt) &&
      attempt.notice.exposure < attempt.notice.snack.duration;

  /// Only an attempt still alive on screen was pushed aside by an error. One
  /// the SDK already ended (its visible duration elapsed, the user
  /// swiped it) or is closing is final: the SDK's own signals say so, either
  /// the closed result already delivered or the SnackBar animation having left
  /// forward/completed. Re-queueing it here would skip that terminal result,
  /// because [_observe] has not processed it yet.
  bool _sdkEnded(_Attempt attempt) {
    if (attempt.sdkClosedReason != null) return true;
    final status = attempt.animation?.status;
    return status == AnimationStatus.reverse ||
        status == AnimationStatus.dismissed;
  }

  void _putBackBehindErrors(_Notice notice) {
    if (_pending.contains(notice)) return;
    final firstInfo = _pending.indexWhere((n) => !n.urgent);
    _pending.insert(firstInfo < 0 ? _pending.length : firstInfo, notice);
  }

  void _putBack(_Notice notice) {
    if (!_pending.contains(notice)) _pending.insert(0, notice);
  }

  void _drain({bool afterFrame = false, Set<Object> ignored = const {}}) {
    if (_disposed ||
        _actionDepth > 0 ||
        _current != null ||
        _pending.isEmpty ||
        !_foreground) {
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
      final notice = _pending.first;
      if (!notice.urgent && notice.isInfoRelevant?.call() == false) {
        if (identical(_suspendedInfo, notice)) _suspendedInfo = null;
        _pending.removeAt(0);
        notice.handle._finish(SnackBarClosedReason.remove);
        continue;
      }
      final failed = notice.failedSurface;
      if (notice.failedInput == _inputEpoch &&
          failed != null &&
          _sameSurface(failed, surface.revision)) {
        return; // No blind repaint loop on an unproven, unchanged surface.
      }
      if (identical(_suspendedInfo, notice)) _suspendedInfo = null;
      _pending.removeAt(0);
      notice.failedSurface = null;
      notice.failedInput = null;
      final attempt = _Attempt(notice)
        ..unverifiedHandoff = WidgetsBinding.instance.hasScheduledFrame;
      _current = attempt;
      messenger
          .showSnackBar(
            _observed(
              notice.snack,
              attempt,
              (callback) => _runAction(attempt, callback),
              shown: notice.exposure,
            ),
          )
          .closed
          .then((reason) {
            if (_disposed || !identical(_current, attempt)) return;
            attempt.sdkClosedReason = reason;
            _syncObservation();
          });
      return;
    }
  }

  void _runAction(_Attempt attempt, VoidCallback callback) {
    attempt.notice.actionInvoked = true;
    _actionDepth++;
    try {
      callback();
    } finally {
      // SDK SnackBarAction calls hideCurrentSnackBar AFTER this callback.
      // Do not hand it a different current item before that stack unwinds.
      scheduleMicrotask(() {
        _actionDepth--;
        if (_disposed) return;
        final current = _current;
        if (_actionDepth == 0 && current?.cancelled == true) {
          _interrupt(
            current!,
            current.cancelReason ?? SnackBarClosedReason.hide,
          );
        }
        _drain();
        _syncObservation();
      });
    }
  }

  void _exposure(_Attempt attempt, {required bool visible}) {
    final now = _elapsed();
    final since = attempt.visibleSince;
    if (since != null && now >= since) attempt.notice.exposure += now - since;
    attempt.visibleSince = visible && _foreground ? now : null;
  }

  bool _hasDisplayEvidence(_Attempt attempt) =>
      _foreground &&
      attempt.probes.any(
        (probe) => probe.evidenceAt(
          WidgetsBinding.instance.currentSystemFrameTimeStamp,
        ),
      );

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
      final painted = _hasDisplayEvidence(attempt);
      final expanded = attempt.probes.any(
        (probe) => probe.animation?.isCompleted == true,
      );
      _exposure(attempt, visible: painted);
      if (!attempt.cancelled &&
          present &&
          expanded &&
          !painted &&
          _foreground) {
        // Preflight is not evidence. Preserve an unpainted attempt, but do not
        // keep handing it to the same unproven surface and waking the display.
        attempt.notice.failedSurface = List.of(surface.revision);
        attempt.notice.failedInput = _inputEpoch;
        _interrupt(attempt, SnackBarClosedReason.remove, redisplay: true);
      } else if (attempt.cancelled && present) {
        _interrupt(attempt, attempt.cancelReason ?? SnackBarClosedReason.hide);
      } else if (attempt.sdkClosedReason != null ||
          (!present && surface.bars.isEmpty)) {
        // A missing marker AND no SDK bar is concrete evidence that this
        // attempt is no longer current or queued; closed need not resolve.
        final reason = attempt.sdkClosedReason ?? SnackBarClosedReason.remove;
        _current = null;
        if (attempt.sdkClosedReason == null) messenger.removeCurrentSnackBar();
        final userReason =
            reason == SnackBarClosedReason.action ||
            reason == SnackBarClosedReason.dismiss ||
            reason == SnackBarClosedReason.swipe;
        final userClosed = reason == SnackBarClosedReason.action
            ? attempt.notice.actionInvoked
            : userReason && attempt.notice.wasPresented;
        final needsRedisplay =
            (attempt.notice.urgent ||
                !surface.hasScaffold ||
                (userReason && !userClosed)) &&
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
        attempt.replayInfo = true;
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
    if (state == AppLifecycleState.resumed) {
      _inputEpoch++;
      _drain();
    } else if (_current case final attempt?) {
      // Keep the SDK's terminal result when information is already closing.
      if (!attempt.notice.urgent &&
          (attempt.cancelled ||
              attempt.notice.actionInvoked ||
              _sdkEnded(attempt))) {
        _exposure(attempt, visible: false);
      } else {
        // Removal cancels the SDK timer. The next attempt uses the duration
        // left after the exposure recorded in the foreground.
        _interrupt(attempt, SnackBarClosedReason.remove, redisplay: true);
        if (!attempt.notice.urgent && _pending.contains(attempt.notice)) {
          _suspendedInfo = attempt.notice;
        }
      }
    }
    _syncObservation();
  }

  void _dispose() {
    if (_disposed) return;
    _disposed = true;
    _current?.notice.handle._finish(SnackBarClosedReason.remove);
    _current = null;
    _suspendedInfo = null;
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
