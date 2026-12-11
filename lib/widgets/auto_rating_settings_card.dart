import 'package:flutter/material.dart';

import '../models/auto_rating_config.dart';
import '../services/auto_rating_service.dart';

typedef AutoRatingBatchRunner =
    Future<AutoRatingRunSummary?> Function({required bool isStandaloneDemo});

class AutoRatingSettingsCard extends StatefulWidget {
  const AutoRatingSettingsCard({
    super.key,
    this.isStandaloneDemo = false,
    this.onRefresh,
    this.loadManagers,
    this.runBatch,
  });

  final bool isStandaloneDemo;
  final Future<void> Function()? onRefresh;
  final Future<List<String>> Function()? loadManagers;
  final AutoRatingBatchRunner? runBatch;

  @override
  State<AutoRatingSettingsCard> createState() => _AutoRatingSettingsCardState();
}

class _AutoRatingSettingsCardState extends State<AutoRatingSettingsCard> {
  AutoRatingConfig _config = const AutoRatingConfig();
  List<String> _managers = const [];
  bool _loading = true;
  String? _resultMessage;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final config = await AutoRatingConfig.load();
    if (!mounted) return;
    setState(() {
      _config = config;
      _loading = false;
    });
  }

  Future<List<String>> _loadManagers() async {
    if (_managers.isNotEmpty) return _managers;
    try {
      _managers =
          await (widget.loadManagers ??
              AutoRatingService.loadDistinctManagers)();
    } catch (_) {
      _managers = const [];
    }
    return _managers;
  }

  Future<void> _save(AutoRatingConfig next) async {
    setState(() => _config = next);
    await next.save();
  }

  Future<void> _openRuleSheet({int? index}) async {
    final editing = index != null && index >= 0 && index < _config.rules.length;
    final current = editing
        ? _config.rules[index]
        : const AutoRatingRule(
            disposition: AutoRatingDisposition.fine,
            score: 5,
          );
    final knownManagers = await _loadManagers();
    if (!mounted) return;
    final managers = <String>{
      if (!current.isAllManagers) current.managerKey,
      ...knownManagers.where((manager) => manager.trim().isNotEmpty),
    }.toList()..sort();
    final rule = await showModalBottomSheet<AutoRatingRule>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => _RuleSheet(
        title: editing ? '자동 별점 규칙 수정' : '자동 별점 규칙 추가',
        initial: current,
        managers: managers,
        isDuplicate: (manager, disposition) => _config.hasRule(
          manager,
          disposition,
          exceptIndex: editing ? index : null,
        ),
      ),
    );
    if (rule == null || !mounted) return;
    await _save(_config.upsertRule(rule, replaceIndex: editing ? index : null));
  }

  Future<void> _deleteRule(int index) async {
    await _save(_config.removeRuleAt(index));
  }

  Future<void> _submitBatch() async {
    final runner =
        widget.runBatch ??
        ({required bool isStandaloneDemo}) => AutoRatingService.runManualBatch(
          isStandaloneDemo: isStandaloneDemo,
        );
    final summary = await runner(isStandaloneDemo: widget.isStandaloneDemo);
    if (!mounted) return;
    setState(() => _resultMessage = summary?.message);
    if (summary != null && summary.didRun) {
      await widget.onRefresh?.call();
    }
  }

  String get _subtitle {
    if (!_config.enabled) {
      return '켜고 규칙을 추가하면, 직접 동기화할 때 아직 별점을 주지 않은 신고에 자동으로 별점을 보내요.';
    }
    if (_config.rules.isEmpty) {
      return '규칙을 하나 이상 추가해야 자동으로 별점을 보내요.';
    }
    return '직접 동기화할 때 아래 규칙에 맞는 신고에 자동으로 별점을 보내요. 이미 별점을 준 신고는 건드리지 않아요.';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final muted = cs.onSurfaceVariant;
    if (_loading) {
      return const Card(
        child: Padding(
          padding: EdgeInsets.all(20),
          child: Center(child: CircularProgressIndicator()),
        ),
      );
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.auto_awesome, color: cs.primary),
                const SizedBox(width: 8),
                Text(
                  '자동 별점',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: cs.primary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              key: const ValueKey('auto-rating-enabled'),
              contentPadding: EdgeInsets.zero,
              title: const Text('동기화 후 자동 별점'),
              subtitle: Text(_subtitle, style: const TextStyle(fontSize: 12)),
              value: _config.enabled,
              onChanged: (value) => _save(_config.copyWith(enabled: value)),
            ),
            if (_config.rules.isNotEmpty) ...[
              const Divider(height: 8),
              Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 4),
                child: Text(
                  "담당자를 정한 규칙이 '모두' 규칙보다 먼저 적용돼요.",
                  style: TextStyle(fontSize: 12, color: muted),
                ),
              ),
              for (var i = 0; i < _config.rules.length; i++)
                ListTile(
                  key: ValueKey('auto-rating-rule-$i'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(
                    '${_config.rules[i].managerLabel} · '
                    '${_config.rules[i].disposition.label} → '
                    '${_config.rules[i].clampedScore}점',
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        key: ValueKey('auto-rating-edit-$i'),
                        icon: const Icon(Icons.edit_outlined, size: 20),
                        tooltip: '규칙 수정',
                        onPressed: () => _openRuleSheet(index: i),
                      ),
                      IconButton(
                        key: ValueKey('auto-rating-delete-$i'),
                        icon: const Icon(Icons.delete_outline, size: 20),
                        tooltip: '규칙 삭제',
                        onPressed: () => _deleteRule(i),
                      ),
                    ],
                  ),
                ),
            ],
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                key: const ValueKey('auto-rating-add-rule'),
                icon: const Icon(Icons.add),
                label: const Text('규칙 추가'),
                onPressed: () => _openRuleSheet(),
              ),
            ),
            const SizedBox(height: 8),
            ValueListenableBuilder<bool>(
              valueListenable: AutoRatingService.isRunning,
              builder: (context, running, _) => Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.icon(
                  key: const ValueKey('auto-rating-submit'),
                  icon: const Icon(Icons.star_outline),
                  label: const Text('자동 별점 제출하기'),
                  onPressed:
                      widget.isStandaloneDemo ||
                          running ||
                          _config.rules.isEmpty
                      ? null
                      : _submitBatch,
                ),
              ),
            ),
            if (_resultMessage != null) ...[
              const SizedBox(height: 8),
              Text(
                _resultMessage!,
                key: const ValueKey('auto-rating-result'),
                style: TextStyle(fontSize: 12, color: muted),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _RuleSheet extends StatefulWidget {
  const _RuleSheet({
    required this.title,
    required this.initial,
    required this.managers,
    required this.isDuplicate,
  });

  final String title;
  final AutoRatingRule initial;
  final List<String> managers;
  final bool Function(String manager, AutoRatingDisposition disposition)
  isDuplicate;

  @override
  State<_RuleSheet> createState() => _RuleSheetState();
}

class _RuleSheetState extends State<_RuleSheet> {
  late String _manager;
  late AutoRatingDisposition _disposition;
  late int _score;
  String? _error;

  @override
  void initState() {
    super.initState();
    _manager = widget.initial.managerKey;
    _disposition = widget.initial.disposition;
    _score = widget.initial.clampedScore;
  }

  void _submit() {
    if (widget.isDuplicate(_manager, _disposition)) {
      setState(() => _error = '같은 담당자와 처분 결과 규칙이 이미 있어요.');
      return;
    }
    Navigator.pop(
      context,
      AutoRatingRule(
        manager: _manager,
        disposition: _disposition,
        score: _score,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final managerOptions = <String>['', ...widget.managers];
    final managerValue = managerOptions.contains(_manager) ? _manager : '';
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: 16,
          bottom: MediaQuery.viewInsetsOf(context).bottom + 16,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(widget.title, style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 16),
              DropdownButtonFormField<String>(
                key: const ValueKey('auto-rating-sheet-manager'),
                initialValue: managerValue,
                decoration: const InputDecoration(labelText: '담당자'),
                items: [
                  for (final manager in managerOptions)
                    DropdownMenuItem<String>(
                      value: manager,
                      child: Text(manager.isEmpty ? '모두' : manager),
                    ),
                ],
                onChanged: (value) => setState(() => _manager = value ?? ''),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<AutoRatingDisposition>(
                key: const ValueKey('auto-rating-sheet-disposition'),
                initialValue: _disposition,
                decoration: const InputDecoration(labelText: '처분 결과'),
                items: [
                  for (final disposition in AutoRatingDisposition.values)
                    DropdownMenuItem<AutoRatingDisposition>(
                      value: disposition,
                      child: Text(disposition.label),
                    ),
                ],
                onChanged: (value) => setState(
                  () => _disposition = value ?? AutoRatingDisposition.fine,
                ),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<int>(
                key: const ValueKey('auto-rating-sheet-score'),
                initialValue: _score,
                decoration: const InputDecoration(labelText: '줄 별점'),
                items: [
                  for (var score = 1; score <= 5; score++)
                    DropdownMenuItem<int>(value: score, child: Text('$score점')),
                ],
                onChanged: (value) => setState(() => _score = value ?? 5),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  key: const ValueKey('auto-rating-duplicate-error'),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
              const SizedBox(height: 16),
              FilledButton(
                key: const ValueKey('auto-rating-sheet-save'),
                onPressed: _submit,
                child: const Text('저장'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
