// M1d reconcile constants (설계 v4 + addendum v2 구현 계획 §constants).
// 수치는 제안 상수이며 구현 시 조정 가능(Q-AD3, Q17).
library;

/// Anomaly가 이 횟수에 이르면 그 scope의 자동 조회를 멈춘다(QuarantineProtocol).
const reconcileAnomalyLimit = 3;

/// device 면제에 필요한 `done:account` 이후의 서로 다른 request_id Absent 수.
const reconcileAbsentExemptCount = 3;

/// 합집합 변화·EmptyTail 연속 재시작 한도(그 뒤에는 Wait).
const reconcileRestartLimit = 3;

/// 페이지당 missing 최대 개수(서버 계약).
const reconcileMissingPageSize = 500;

/// 비완료 순회 뒤 재조회 간격 = 60초 · 2^k, 상한 1시간(Q-AD3).
const reconcilePollBase = Duration(seconds: 60);
const reconcilePollMax = Duration(hours: 1);

/// EmptyTail/합집합 변화 restarts >= 3 의 backoff 기본·상한.
const reconcileChurnBackoffBase = Duration(minutes: 5);
const reconcileChurnBackoffMax = Duration(hours: 1);

/// 전송 실패(WaitTransport) 뒤 다음 시도까지.
const reconcileTransportWait = Duration(minutes: 5);

/// certificate issued_at 허용 미래 오차.
const reconcileFutureSkew = Duration(minutes: 5);

/// 증거 한 건 상한(바이트).
const reconcileEvidenceMaxBytes = 16 * 1024;
const reconcileLateMaxBytes = 2 * 1024;

// D32 격리 총량 경보·GC (단말 용량 의존 — 사용자 조정 대상, Q4).
const quarantineSoftBytes = 32 * 1024 * 1024;
const quarantineSoftCount = 200;
const quarantineHardBytes = 128 * 1024 * 1024;
const quarantineHardCount = 800;
const quarantineAppHardBytes = 256 * 1024 * 1024;
const gcMinAge = Duration(days: 14);
const gcBudgetEvents = 20;
const gcBudgetTime = Duration(milliseconds: 100);
const gcIdleInterval = Duration(hours: 24);
const gcExhaustedRetry = Duration(seconds: 1);
const quarantineHysteresis = 0.2;
