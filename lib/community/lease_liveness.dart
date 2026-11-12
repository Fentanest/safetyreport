import 'dart:io';

import 'community_store.dart' show newUuidV4;

/// 소유자가 살아 있는가에 대한 답. 확신이 없으면 [unknown]이고, [unknown]은 살아 있는 것과 같이 다룬다
/// (잠금은 지금처럼 만료 시각까지 기다린다). 살아 있는 소유자의 잠금을 가로채지 않는 것이 이 판정의 첫째 조건이다.
enum LeaseOwnerLiveness { alive, dead, unknown }

/// 확인 잠금(`cloud_availability:<ns>:probe`) 소유자 이름과 그 소유자가 아직 있는지의 판정. **판정은 이 한 곳에서만 한다.**
///
/// 소유자 이름 형식: `p1:<pid>:<시작 표식>:<uuid>`. 시작 표식은 그 프로세스가 시작된 시점을 가리키는 값이다.
/// - Android·Linux: `/proc/<pid>/stat` 22번째 값(부팅 뒤 시작 시각, 시계 단위). **벽시계가 아니라 커널의 단조 값**이라
///   사용자가 시계를 바꿔도 달라지지 않는다.
/// - iOS: 앱은 프로세스가 하나뿐이다. 표식은 `ios`이고 pid만 본다.
/// - 그 밖: 표식 `x`(읽을 수 없음).
///
/// 판정표 (소유자 pid → 나 / 남):
///
/// | 소유자 형식 | 플랫폼 | 상황 | 판정 |
/// |---|---|---|---|
/// | `p1:` 아님(옛 형식: uuid만) | 모두 | — | unknown (아래 "옛 형식" 참고) |
/// | `p1:` | 모두 | pid가 나와 같고 표식도 같음 | alive (같은 프로세스의 다른 isolate) |
/// | `p1:` | 모두 | pid가 나와 같은데 표식이 서로 다름(둘 다 읽힘) | dead (pid가 다른 프로세스에 재사용됨) |
/// | `p1:` | 모두 | pid가 나와 같고 표식을 한쪽이라도 모름 | unknown |
/// | `p1:` | Android·Linux | pid가 다르고 `/proc/<pid>`가 **없음** | dead |
/// | `p1:` | Android·Linux | pid가 다르고 `/proc/<pid>/stat`이 읽히며 표식이 같음 | alive |
/// | `p1:` | Android·Linux | pid가 다르고 읽히는데 표식이 다름 | dead (pid 재사용) |
/// | `p1:` | Android·Linux | pid가 다르고 읽을 수 없음·해석 못 함·소유자 표식이 `x` | unknown |
/// | `p1:` | Android·Linux | `/proc/self/stat`을 내가 못 읽음(procfs 사용 불가) | unknown |
/// | `p1:` | iOS | pid가 다름 | dead (iOS 앱은 프로세스 하나) |
/// | `p1:` | 그 밖 | pid가 다름 | unknown |
///
/// 옛 형식(2.7.4 이하가 남긴 uuid만 있는 소유자)은 **판정하지 않는다(unknown)**. "잠금을 잡은 시각이 이 프로세스 시작보다
/// 앞서면 죽은 소유자"라는 규칙은 (가) 앱이 프로세스 하나뿐이고(AndroidManifest에 `android:process` 없음, WorkManager·백그라운드
/// 엔진도 같은 프로세스) (나) 잡은 시각은 만료 시각 − 45초로 알 수 있지만, (다) 잠금 줄에는 **벽시계**만 있어서 프로세스 시작과
/// 같은 시계로 비교해야 한다. 잠금을 쓴 뒤 시계가 앞으로 뛰면(자동 시각 보정 등) 살아 있는 소유자의 잠금이 "시작 전"으로 보여
/// 가로챌 수 있다. 단조 값으로 바꿀 수 없으므로 적용하지 않는다 — 옛 형식은 45초 만료를 기다린다(한 번만, 이 형식이 퍼진 뒤에는 없음).
class LeaseLiveness {
  LeaseLiveness({
    int? ownPid,
    String? ownStart,
    String? Function(int pid)? readProcStat,
    bool Function(int pid)? procDirExists,
    LeasePlatform? platform,
  }) : ownPid = ownPid ?? pid,
       platform = platform ?? LeasePlatform.current,
       _readProcStat = readProcStat ?? _defaultReadProcStat,
       _procDirExists = procDirExists ?? _defaultProcDirExists {
    this.ownStart = ownStart ?? _startMarkerOf(this.ownPid);
  }

  /// 앱 전체가 쓰는 기본값(이 isolate의 프로세스).
  static final LeaseLiveness system = LeaseLiveness();

  final int ownPid;
  late final String ownStart;
  final LeasePlatform platform;
  final String? Function(int pid) _readProcStat;
  final bool Function(int pid) _procDirExists;

  /// 새 잠금 소유자 이름.
  String mint() => 'p1:$ownPid:$ownStart:${newUuidV4()}';

  LeaseOwnerLiveness judge(String owner) {
    final parts = owner.split(':');
    if (parts.length != 4 || parts[0] != 'p1') return LeaseOwnerLiveness.unknown;
    final ownerPid = int.tryParse(parts[1]);
    final ownerStart = parts[2];
    if (ownerPid == null || ownerPid <= 0 || ownerStart.isEmpty) {
      return LeaseOwnerLiveness.unknown;
    }
    if (ownerPid == ownPid) {
      if (_unreadable(ownerStart) || _unreadable(ownStart)) {
        return LeaseOwnerLiveness.unknown;
      }
      return ownerStart == ownStart
          ? LeaseOwnerLiveness.alive
          : LeaseOwnerLiveness.dead;
    }
    switch (platform) {
      case LeasePlatform.ios:
        return LeaseOwnerLiveness.dead;
      case LeasePlatform.proc:
        // 내 시작 표식을 못 읽으면 procfs를 믿을 수 없다.
        if (_unreadable(ownStart)) return LeaseOwnerLiveness.unknown;
        final stat = _readProcStat(ownerPid);
        if (stat == null) {
          return _procDirExists(ownerPid)
              ? LeaseOwnerLiveness.unknown
              : LeaseOwnerLiveness.dead;
        }
        final seen = _parseStart(stat);
        if (seen == null || _unreadable(ownerStart)) {
          return LeaseOwnerLiveness.unknown;
        }
        return seen == ownerStart
            ? LeaseOwnerLiveness.alive
            : LeaseOwnerLiveness.dead;
      case LeasePlatform.other:
        return LeaseOwnerLiveness.unknown;
    }
  }

  bool _unreadable(String marker) => marker == 'x';

  String _startMarkerOf(int forPid) {
    if (platform == LeasePlatform.ios) return 'ios';
    if (platform != LeasePlatform.proc) return 'x';
    final stat = _readProcStat(forPid);
    return (stat == null ? null : _parseStart(stat)) ?? 'x';
  }

  /// `/proc/<pid>/stat`의 22번째 값(starttime). 2번째 값(실행 파일 이름)에 공백·괄호가 있을 수 있어
  /// 마지막 `)` 뒤부터 센다(`man 5 proc`).
  static String? _parseStart(String stat) {
    final close = stat.lastIndexOf(')');
    if (close < 0) return null;
    final rest = stat.substring(close + 1).trim().split(RegExp(r'\s+'));
    // `)` 뒤 첫 값이 3번째 필드(state)이므로 22번째 필드는 인덱스 19.
    if (rest.length < 20) return null;
    final value = rest[19];
    return RegExp(r'^\d+$').hasMatch(value) ? value : null;
  }

  static String? _defaultReadProcStat(int pid) {
    try {
      return File('/proc/$pid/stat').readAsStringSync();
    } catch (_) {
      return null;
    }
  }

  static bool _defaultProcDirExists(int pid) {
    try {
      return Directory('/proc/$pid').existsSync();
    } catch (_) {
      return true; // 확인 못 하면 "있다"고 본다 → unknown.
    }
  }
}

enum LeasePlatform {
  proc,
  ios,
  other;

  static LeasePlatform get current {
    if (Platform.isIOS) return LeasePlatform.ios;
    if (Platform.isAndroid || Platform.isLinux) return LeasePlatform.proc;
    return LeasePlatform.other;
  }
}
