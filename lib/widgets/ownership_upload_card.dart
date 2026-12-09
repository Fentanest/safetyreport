import '../community/gate/status_read_cache.dart';
import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../community/ownership/common_status.dart';
import '../community/ownership/upload_gate.dart';
import '../community/ownership/support_summary.dart';
import '../community/ownership/support_export.dart';
import '../community/v3/persistence.dart';
import '../community/v3/metadata.dart';
import '../community/community_store.dart';
import '../community/gate/community_account_client.dart';
import '../community/update_requirement.dart';
import '../services/community_auth_service.dart';
import '../services/community_auth_config.dart';
import '../services/app_version.dart';

/// D86: identity material is attached to the public GitHub issue. Nothing is
/// sent automatically, and nobody but the repository administrator deletes it.
const ownershipPublicAttachmentGuide =
    '본인 확인이 필요하면 마스킹 요약 파일과 안전신문고 공식 페이지 화면(스크린샷)을 공개 GitHub 이슈에 직접 첨부해 주세요. '
    '이슈와 첨부는 누구나 볼 수 있어요. 스크린샷은 앱이 자동으로 보내거나 요약에 넣지 않아요. '
    '확인에 필요하지 않은 차량번호·사진·정확한 위치·비밀번호·로그인 정보는 가린 뒤 첨부해 주세요. '
    '확인이 끝나면 저장소 관리자가 이슈를 삭제하지만, 알림 메일이나 다른 곳에 남은 사본까지 지워지는 것은 아니에요.';

/// Own exclusions / pending re-reads from the applied status snapshot (D88).
/// Plain Korean only; no internal codes, no other account's data.
class OwnershipExclusionNotice extends StatelessWidget {
  const OwnershipExclusionNotice({super.key, required this.snapshot});
  final OwnershipSnapshot snapshot;
  static String label(OwnershipReportRef ref) => ref.reportNumber ?? '신고번호 없음';
  @override
  Widget build(BuildContext context) {
    if (snapshot.exclusions.isEmpty && snapshot.reuploads.isEmpty) {
      return const SizedBox.shrink();
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (snapshot.exclusions.isNotEmpty) ...[
              Text(
                '운영자 확인으로 공유에서 제외된 신고 ${snapshot.exclusions.length}건',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const Text('이 신고는 다시 공유하지 않아요. 휴대폰에 저장된 내용과 다른 신고는 그대로예요.'),
              for (final e in snapshot.exclusions) Text('· ${label(e.ref)}'),
            ],
            if (snapshot.reuploads.isNotEmpty) ...[
              Text(
                '다시 확인해 공유할 신고 ${snapshot.reuploads.length}건',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const Text('운영자가 이 계정의 신고로 확인해서 다시 확인 절차를 거쳐요.'),
              for (final r in snapshot.reuploads) Text('· ${label(r.ref)}'),
            ],
          ],
        ),
      ),
    );
  }
}

class OwnershipUploadCard extends StatelessWidget {
  const OwnershipUploadCard({
    super.key,
    required this.control,
    this.onInquiry,
    this.onSummary,
    this.onRefresh,
    this.busy = false,
    this.notice,
  });
  final AccountUploadControl control;
  final VoidCallback? onInquiry, onSummary, onRefresh;
  final bool busy;
  final String? notice;
  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('공유가 보류됐어요', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          const Text(
            '같은 신고가 다른 카카오 계정에서도 확인돼서 공유를 보류했어요. 운영자에게 문의해 주세요. 휴대폰에 저장된 신고는 지워지지 않아요.',
          ),
          const SizedBox(height: 8),
          const Text(ownershipPublicAttachmentGuide),
          SelectableText('문의 ID: ${control.inquiryId}'),
          Text('보류 시각: ${control.blockedAt?.toIso8601String()}'),
          TextButton.icon(
            onPressed: () =>
                Clipboard.setData(ClipboardData(text: control.inquiryId!)),
            icon: const Icon(Icons.copy),
            label: const Text('문의 ID 복사'),
          ),
          if (notice != null) Text(notice!),
          Wrap(
            spacing: 8,
            children: [
              FilledButton(
                onPressed: busy ? null : onInquiry,
                child: const Text('문의하기'),
              ),
              OutlinedButton(
                onPressed: busy ? null : onSummary,
                child: const Text('마스킹 요약 저장·공유'),
              ),
              TextButton(
                onPressed: busy ? null : onRefresh,
                child: const Text('상태 다시 확인'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

/// One presenter for the foreground upload panel. It never changes the full
/// login/map gate or treats UploadPause resume as an unblock. D83 official
/// sync uses the same cached control through SyncOperationAdmission.
class OwnershipUploadCardHost extends StatefulWidget {
  const OwnershipUploadCardHost({
    super.key,
    this.auth,
    this.store,
    this.accountClient,
  });

  final CommunityAuthService? auth;
  final CommunityStore? store;
  final CommunityAccountClient? accountClient;

  @override
  State<OwnershipUploadCardHost> createState() =>
      _OwnershipUploadCardHostState();
}

class _OwnershipUploadCardHostState extends State<OwnershipUploadCardHost> {
  AccountUploadControl? _control;
  String? _receiptNote;
  OwnershipSnapshot? _snapshot;
  int _loadSerial = 0;
  CommunityAuthService get _auth =>
      widget.auth ?? CommunityAuthService.instance;
  bool _busy = false;
  String? _notice;
  final _export = OwnershipSupportExport();
  @override
  void initState() {
    super.initState();
    OwnershipUploadGate.changed.addListener(_changed);
    _auth.state.addListener(_authChanged);
    unawaited(_export.cleanup().catchError((_) {}));
    unawaited(_load());
  }

  @override
  void dispose() {
    OwnershipUploadGate.changed.removeListener(_changed);
    _auth.state.removeListener(_authChanged);
    super.dispose();
  }

  void _changed() => unawaited(_load());
  void _authChanged() {
    if (mounted) {
      setState(() {
        _control = null;
        _receiptNote = null;
        _loadSerial++;
      });
    }
    unawaited(_load());
  }

  Future<OwnershipUploadGate?> _gate() async {
    final store = widget.store ?? await CommunityStore.open();
    return OwnershipUploadGate.forStore(store);
  }

  CommunityAccountClient _client() {
    if (widget.accountClient != null) return widget.accountClient!;
    final config = CommunityAuthConfig.fromEnvironment;
    return CommunityAccountClient(
      statusReads: StatusReadCache.shared,
      supabaseUrl: config.supabaseUrl,
      publishableKey: config.publishableKey,
    );
  }

  Future<void> _load() async {
    final serial = ++_loadSerial;
    try {
      final store = widget.store ?? await CommunityStore.open();
      final gate = await OwnershipUploadGate.forStore(store);
      final control = await gate?.read();
      final snapshot = await gate?.readSnapshot();
      String? note;
      if (gate != null) {
        final context = await store.activeContext();
        if (context != null) {
          final state = SqlV3State.readOnly(
            store.db,
            v3StateScope(
              owner: gate.owner,
              local: await store.localDatasetId(),
              dataset: context['dataset_key'],
            ),
          );
          final saved = await state.read('ownership_receipt_note');
          if (saved != null && await gate.isCurrent()) {
            note = ownershipSavedReceiptText(saved);
          }
        }
      }
      if (gate != null && !await gate.isCurrent()) {
        if (mounted && serial == _loadSerial) {
          setState(() {
            _control = null;
            _receiptNote = null;
          });
        }
        return;
      }
      if (serial != _loadSerial) return;
      if (mounted) {
        setState(() {
          _receiptNote = note;
          _snapshot = snapshot;
        });
      }
      if (mounted) {
        setState(() => _control = control?.blocked == true ? control : null);
      }
    } catch (_) {
      if (mounted && serial == _loadSerial) {
        setState(() {
          _control = null;
          _receiptNote = null;
        });
      }
    }
  }

  Future<void> _refresh() async {
    await _action(() async {
      final gate = await _gate();
      final token = await _auth.getAccessToken();
      if (gate == null || token == null) throw StateError('not_verified');
      // One entrance: release needs the complete own snapshot (acceptStatus).
      final client = _client();
      final response = await client.status(accessToken: token);
      await UpdateRequirement.applyStatus(response.raw);
      await gate.acceptStatus(
        response.raw,
        () => client.ownershipSnapshot(accessToken: token),
      );
      await _load();
    });
  }

  Future<void> _action(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) {
        setState(
          () => _notice = '상태를 확인하지 못했어요. 문의 ID를 복사하거나 잠시 뒤 다시 시도해 주세요.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<OwnershipSupportSummary?> _summary(bool evidence) async {
    final gate = await _gate();
    final control = await gate?.read();
    final version = AppVersion.value;
    if (gate == null || control?.blocked != true || version == null) {
      return null;
    }
    if (!evidence) return OwnershipSupportSummary.minimum(control!, version);
    final token = await _auth.getAccessToken();
    if (token == null) return null;
    final result = await _client().ownershipSupportSummary(
      accessToken: token,
      inquiryId: control!.inquiryId!,
      appVersion: version,
    );
    // A support read is not an authenticated status unlock.
    await gate.accept({
      'account_upload': result.control.toJson(),
    }, OwnershipControlSource.receipts);
    if (result.summary == null) {
      final client = _client();
      final status = await client.status(accessToken: token);
      await UpdateRequirement.applyStatus(status.raw);
      await gate.acceptStatus(
        status.raw,
        () => client.ownershipSnapshot(accessToken: token),
      );
      await _load();
      return null;
    }
    final live = await gate.read();
    return live?.inquiryId == result.summary?.inquiryId ? result.summary : null;
  }

  Future<void> _inquiry() => _action(() async {
    OwnershipSupportSummary? summary;
    try {
      summary = await _summary(true);
    } catch (_) {
      summary = await _summary(false);
    }
    if (summary == null || !mounted) return;
    final selected = await previewOwnershipSummary(context, summary);
    if (selected == null || !mounted) return;
    final current = await (await _gate())?.read();
    if (current?.inquiryId != selected.inquiryId) return;
    final link = OwnershipInquiryLink.fromSummary(selected);
    final opened = await launchUrl(
      link.uri,
      mode: LaunchMode.externalApplication,
    );
    if (mounted && (!opened || link.fileFallback)) {
      setState(
        () => _notice =
            '${opened ? '' : '브라우저를 열지 못했어요. 문의 ID를 복사하고 다시 시도해 주세요. '}마스킹 요약을 저장·공유한 뒤 ${OwnershipInquiryLink.fallbackText}해 주세요.',
      );
    }
  });
  Future<void> _summaryActions() => _action(() async {
    final summary = await _summary(true);
    if (summary == null || !mounted) return;
    final selected = await previewOwnershipSummary(context, summary);
    if (selected == null || !mounted) return;
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              title: const Text('요약 파일 저장'),
              onTap: () => Navigator.pop(c, 'save'),
            ),
            ListTile(
              title: const Text('요약 파일 공유'),
              onTap: () => Navigator.pop(c, 'share'),
            ),
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text('첨부는 선택이에요. 첨부하려면 양식의 요약 파일 칸에 올려 주세요.'),
            ),
          ],
        ),
      ),
    );
    final current = await (await _gate())?.read();
    if (current?.inquiryId != selected.inquiryId) return;
    if (choice == 'save' && mounted) {
      final saved = await _export.save(selected, context: context);
      if (mounted) {
        setState(() => _notice = saved ? '요약 파일을 저장했어요.' : '요약 파일을 저장하지 않았어요.');
      }
    }
    if (choice == 'share') await _export.share(selected);
  });
  @override
  Widget build(BuildContext context) => _control == null
      ? Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_receiptNote != null)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(_receiptNote!),
              ),
            if (_snapshot != null)
              OwnershipExclusionNotice(snapshot: _snapshot!),
          ],
        )
      : OwnershipUploadCard(
          control: _control!,
          busy: _busy,
          notice: _notice,
          onInquiry: _inquiry,
          onSummary: _summaryActions,
          onRefresh: _refresh,
        );
}

Future<OwnershipSupportSummary?> previewOwnershipSummary(
  BuildContext context,
  OwnershipSupportSummary summary,
) => showDialog<OwnershipSupportSummary>(
  context: context,
  builder: (context) {
    final excluded = <int>{};
    final omitted = <int, Set<String>>{};
    return StatefulBuilder(
      builder: (context, setState) {
        final selected = summary.selected(omitted, excluded: excluded);
        return AlertDialog(
          title: const Text('공개 마스킹 요약 미리보기'),
          content: SizedBox(
            width: 440,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'GitHub 문의와 첨부는 누구나 볼 수 있어요. 첨부 없이 문의 ID만으로도 문의할 수 있어요.',
                  ),
                  const Text(ownershipPublicAttachmentGuide),
                  for (var i = 0; i < summary.evidence.length; i++)
                    Column(
                      children: [
                        CheckboxListTile(
                          title: Text('마스킹 근거 ${i + 1}'),
                          value: !excluded.contains(i),
                          onChanged: (v) => setState(() {
                            if (v == true) {
                              excluded.remove(i);
                            } else {
                              excluded.add(i);
                            }
                          }),
                        ),
                        if (!excluded.contains(i))
                          for (final field in summary.evidence[i].toJson().keys)
                            CheckboxListTile(
                              title: Text(switch (field) {
                                'report_day' => '신고 날짜',
                                'district' => '시/도·시/군/구',
                                'report_number_hint' => '신고번호 끝 2자리',
                                _ => '문의 범위 내용 지문',
                              }),
                              value: !(omitted[i]?.contains(field) ?? false),
                              onChanged: (v) => setState(() {
                                final fields = omitted.putIfAbsent(i, () => {});
                                if (v == true) {
                                  fields.remove(field);
                                } else {
                                  fields.add(field);
                                }
                              }),
                            ),
                      ],
                    ),
                  SelectableText(
                    const JsonEncoder.withIndent(
                      '  ',
                    ).convert(selected.toJson()),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('취소'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, selected),
              child: const Text('이 요약 사용'),
            ),
          ],
        );
      },
    );
  },
);
