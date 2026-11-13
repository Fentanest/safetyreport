import '../services/ios_file_transfer.dart';

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../services/community_auth_service.dart';
import '../services/work_log.dart';
import '../services/permission_service.dart';

class WorkLogScreen extends StatefulWidget {
  const WorkLogScreen({super.key, this.owner});
  final Future<String?> Function()? owner;
  @override
  State<WorkLogScreen> createState() => _WorkLogScreenState();
}

class _WorkLogScreenState extends State<WorkLogScreen>
    with WidgetsBindingObserver {
  String? _owner, _date, _category, _error;
  List<String> _dates = [];
  List<Map<String, dynamic>> _rows = [];
  bool _busy = false, _more = false;
  int _generation = 0;
  Map<String, String> _labels = {};
  Future<String?> _currentOwner() =>
      widget.owner?.call() ?? CommunityAuthService.instance.sessionUserId();
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    CommunityAuthService.instance.state.addListener(_reload);
    _reload();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    CommunityAuthService.instance.state.removeListener(_reload);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _reload();
  }

  Future<void> _reload() async {
    if (PermissionService.isIOS) return;
    final generation = ++_generation;
    final previousDate = _date;
    setState(() {
      _busy = true;
      _rows = [];
      _dates = [];
      _date = null;
      _owner = null;
      _error = null;
    });
    try {
      final owner = await _currentOwner();
      if (owner == null) return;
      final json = await rootBundle.loadString(
        'contracts/diagnostics-v1/codes.json',
      );
      final codes = jsonDecode(json) as Map;
      final labels = <String, String>{
        for (final group in ['categories', 'stages', 'result_codes'])
          for (final entry in (codes[group] as Map).entries)
            '$group:${entry.key}': entry.value as String,
      };
      final dates =
          (await WorkLog.channel.invokeListMethod<String>('workLogDates', {
            'owner_user_id': owner,
          })) ??
          [];
      if (!mounted || generation != _generation) return;
      setState(() {
        _owner = owner;
        _labels = labels;
        _dates = dates;
        _date = dates.contains(previousDate) ? previousDate : dates.firstOrNull;
      });
      await _loadRows(reset: true, generation: generation);
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => _error = '작업 로그를 읽지 못했어요.');
      }
    } finally {
      if (mounted && generation == _generation) setState(() => _busy = false);
    }
  }

  Future<void> _loadRows({required bool reset, int? generation}) async {
    final stamp = generation ?? ++_generation;
    try {
      if (_owner == null || _date == null) {
        if (mounted) {
          setState(() {
            _rows = [];
            _more = false;
          });
        }
        return;
      }
      final owner = _owner!, date = _date!;
      if (reset && mounted) setState(() => _rows = []);
      final values =
          await WorkLog.channel.invokeListMethod<String>('workLogRead', {
            'owner_user_id': owner,
            'date': date,
            'category': _category,
            'offset': reset ? 0 : _rows.length,
          }) ??
          [];
      if (!mounted || stamp != _generation || await _currentOwner() != owner) {
        return;
      }
      setState(() {
        _rows = [
          if (!reset) ..._rows,
          ...values.map(
            (line) => (jsonDecode(line) as Map).cast<String, dynamic>(),
          ),
        ];
        _more = values.length == 200;
        _error = null;
      });
    } catch (_) {
      if (mounted && stamp == _generation) {
        setState(() => _error = '이 날짜의 작업 로그를 읽지 못했어요.');
      }
    }
  }

  String _time(Object? value) {
    final time = DateTime.tryParse('$value')?.toLocal();
    if (time == null) return '시각을 알 수 없음';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
  }

  String _counts(Object? value) {
    if (value is! Map) return '';
    const names = {
      'attempted': '시도',
      'succeeded': '성공',
      'waiting': '대기',
      'failed': '실패',
    };
    return [
      for (final key in names.keys)
        if (value[key] is num) '${names[key]} ${value[key]}',
    ].join(' · ');
  }

  Future<void> _export() async {
    final owner = _owner, date = _date;
    if (owner == null || date == null) return;
    try {
      final path = await WorkLog.channel.invokeMethod<String>('workLogExport', {
        'owner_user_id': owner,
        'date': date,
        'category': _category,
      });
      if (path == null || !mounted || await _currentOwner() != owner) {
        return;
      }
      await SharePlus.instance.share(
        ShareParams(
          sharePositionOrigin: IosFileTransfer.anchor(),
          files: [XFile(path, mimeType: 'application/x-ndjson')],
          subject: '작업 로그 $date',
        ),
      );
    } catch (_) {
      if (mounted) setState(() => _error = '선택한 작업 로그를 내보내지 못했어요.');
    }
  }

  @override
  Widget build(BuildContext context) => PermissionService.isIOS
      ? Scaffold(
          appBar: AppBar(title: const Text('작업 로그')),
          body: const Center(
            child: Padding(
              padding: EdgeInsets.all(20),
              child: Text('이 기기에서는 작동 기록을 아직 지원하지 않아요.'),
            ),
          ),
        )
      : Scaffold(
          appBar: AppBar(
            title: const Text('작업 로그'),
            actions: [
              IconButton(
                onPressed: _busy || _date == null ? null : _export,
                icon: const Icon(Icons.ios_share),
                tooltip: '선택 날짜·종류 내보내기',
              ),
            ],
          ),
          body: Column(
            children: [
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text(
                  '휴대폰에 최근 14일 치, 최대 20MB까지 보관해요. 현재 계정에서 고른 날짜·종류만 파일로 내보내요.',
                ),
              ),
              if (_owner == null && !_busy)
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('커뮤니티에 로그인하면 이 계정의 작업 로그가 보여요.'),
                ),
              if (_dates.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      DropdownButton<String>(
                        isExpanded: true,
                        value: _date,
                        items: _dates
                            .map(
                              (d) => DropdownMenuItem(value: d, child: Text(d)),
                            )
                            .toList(),
                        onChanged: (v) {
                          setState(() => _date = v);
                          _loadRows(reset: true);
                        },
                      ),
                      DropdownButton<String>(
                        isExpanded: true,
                        value: _category ?? 'all',
                        items: [
                          const DropdownMenuItem(
                            value: 'all',
                            child: Text('모든 종류'),
                          ),
                          for (final c in WorkCategory.values)
                            DropdownMenuItem(
                              value: c.name,
                              child: Text(
                                _labels['categories:${c.name}'] ?? c.name,
                              ),
                            ),
                        ],
                        onChanged: (v) {
                          setState(() => _category = v == 'all' ? null : v);
                          _loadRows(reset: true);
                        },
                      ),
                    ],
                  ),
                ),
              if (_busy) const LinearProgressIndicator(),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              if (_owner != null && !_busy && _dates.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('아직 작업 로그가 없어요.'),
                ),
              Expanded(
                child: ListView.builder(
                  itemCount: _rows.length + (_more ? 1 : 0),
                  itemBuilder: (context, index) {
                    if (index == _rows.length) {
                      return TextButton(
                        onPressed: () => _loadRows(reset: false),
                        child: const Text('더 보기'),
                      );
                    }
                    final row = _rows[index];
                    final code = row['result_code'] as String;
                    final failed = [
                      'request_failed',
                      'bootstrap_failed',
                      'invalid_payload',
                      'ack_conflict',
                      'stream_conflict',
                      'interrupted',
                    ].contains(code);
                    return ListTile(
                      leading: Icon(
                        failed
                            ? Icons.error_outline
                            : Icons.description_outlined,
                        color: failed
                            ? Theme.of(context).colorScheme.error
                            : null,
                      ),
                      title: Text(
                        '${_labels['categories:${row['category']}'] ?? row['category']} · ${_labels['result_codes:$code'] ?? code}',
                      ),
                      subtitle: Text(
                        '${_time(row['occurred_at_client'])} · ${_labels['stages:${row['stage']}'] ?? row['stage']}\n${_counts(row['counts'])}',
                      ),
                      isThreeLine: true,
                    );
                  },
                ),
              ),
            ],
          ),
        );
}
