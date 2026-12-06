import 'package:flutter/material.dart';
import '../community/attestation/attestation_issue.dart';
import '../services/community_auth_service.dart';

class AttestationIssueNotice extends StatefulWidget {
  const AttestationIssueNotice({super.key, this.owner});
  final Future<String?> Function()? owner;
  @override
  State<AttestationIssueNotice> createState() => _AttestationIssueNoticeState();
}

class _AttestationIssueNoticeState extends State<AttestationIssueNotice>
    with WidgetsBindingObserver {
  AttestationIssue? _issue;
  int _generation = 0;
  Future<void> _load() async {
    final generation = ++_generation;
    if (mounted && _issue != null) setState(() => _issue = null);
    AttestationIssue? issue;
    try {
      issue = await AttestationIssueStore.load(
        await (widget.owner?.call() ??
            CommunityAuthService.instance.sessionUserId()),
      );
    } catch (_) {}
    if (mounted && generation == _generation) setState(() => _issue = issue);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AttestationIssueStore.changed.addListener(_load);
    CommunityAuthService.instance.state.addListener(_load);
    _load();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    AttestationIssueStore.changed.removeListener(_load);
    CommunityAuthService.instance.state.removeListener(_load);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _issue == null
      ? const SizedBox.shrink()
      : Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${_issue!.retryable ? '기기 확인 대기' : '기기 확인 실패'} (${_issue!.displayCode})',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 6),
                Text(_issue!.message),
                if (_issue!.nextStep case final nextStep?) ...[
                  const SizedBox(height: 4),
                  Text(nextStep),
                ],
              ],
            ),
          ),
        );
}
