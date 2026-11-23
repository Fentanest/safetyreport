# optlink-3 Android barrier evidence

This directory builds the real retained Kotlin ledger/protocol/session with JDBC SQLite.
It does not replace Android owner-lock/file tests or Dart product/source integration.
No host operation accepts expected projections.

```
JAVA_HOME=/opt/android-studio/jbr python3 test/native/android_campaign_host/build_v2.py
python3 test/native/android_campaign_host/test_barrier_lifecycle_regression.py
python3 test/native/android_campaign_host/test_owned_session_host.py
JAVA_HOME=/opt/android-studio/jbr python3 test/native/android_campaign_host/run_barrier_mutations.py
python3 test/native/android_campaign_host/generate_native_projection.py --check
```

`CAMPAIGN_HOST_OUT` and `CAMPAIGN_NATIVE_SOURCE` select an isolated output/source copy
for mutation compilation. Normal builds use the worktree sources. Compilation failure
never counts as a killed mutation. The runner executes actual cases30–35 and then
asserts their projections outside the adapter. Six native-owned mutations must fail;
existing UUID creation is Dart-owned and explicitly NOT_RUN by this runner.

The ordinary JSON-lines `{method,args}` and `native_request` interface is unchanged.
`dbResetObserved` uses the original live scope and actual v2 intent. No new RPC,
sharing verdict, recovery verdict, or expected-value seed was added. Platform-only
process/corrupt-store cases run in Android native tests, not a simulated host restart.

Android native runtime execution:

- `CampaignNativeGoldenTest`: all23 native-owned cases; case14 actual retired Workers,
  cases30–35 all native barrier state variants, case38 actual independent OS processes,
  cases42/45 production durable startup in independent JVMs.
- `CampaignBarrierProcessTest`: ordinary/internal/unknown origins; exclusive process
  owner while A is alive; TTL/detach/legacy worker bool cannot prove ProcessGone;
  actual A exit permits B epoch recovery and fences A's actual staged old request.
- `ControlFaultProcessFixture`: child-only fixture (assumption-skipped in the parent
  suite). Fresh JVM production `CampaignControl.get`, same-process sticky retry,
  close/owner cuts, uncheckpointed-WAL producer exits using `Runtime.halt` without
  closing/checkpointing SQLite. Three fresh reader JVMs preserve original main/WAL/
  authority bytes and Fault. SHM is checked separately as volatile SQLite cache.

For case42 the five authority variants are real serialized DB/auth/exchange/frozen
fixtures, not authority verdicts. Extra intact subvariants cover WAL header/no WAL
and existing WAL with uncheckpointed frames. Native never reconstructs from them.
Main/existing WAL/independent authority/manifest bytes are pinned. Only a new empty
WAL (0B) absent in the original and a new SHM (32768B) are permitted sidecars.
The additional `ControlFaultActualProcessTest` constructs an existing prepared
manifest through the original NativeStorage producer, halts that actual process at
`quarantine_prepared`, then verifies the original family/manifest byte-for-byte in
three independent startup processes. This is an interrupted-store fixture, not a
new automatic control reconstruction path.

| Case45 boundary | Runtime check in current safe-Fault branch | Optional reconstruction crash path |
| --- | --- | --- |
| close failure | actual RO close hook throws; write opens0; sticky Fault; original family preserved across actual starts | NOT_APPLICABLE |
| owner loss | actual held lock inode replaced; owner validity fails before DB write open; preserved Fault | NOT_APPLICABLE |
| rename failure | existing NativeStorage hook armed; Fault before move, hook/move0; independent restart preserves original | NOT_APPLICABLE |
| file fsync failure | existing hook armed; recovery mutation boundary0; independent restart preserves original | NOT_APPLICABLE |
| directory fsync failure | existing hook armed; recovery mutation boundary0; independent restart preserves original | NOT_APPLICABLE |
| manifest commit crash | existing hook armed; no manifest commit/recovery success; independent restart preserves original | NOT_APPLICABLE |

This follows `EXECUTORS.md`42/45: a branch without quarantine must prove rejection
before the move. It is not a fake successful recovery. Automatic control-only cold
reconstruction is awaiting a user decision and is not implemented. Native file safety
does not certify the separate Dart/FLOW unselected-file0/personal-use integration.
