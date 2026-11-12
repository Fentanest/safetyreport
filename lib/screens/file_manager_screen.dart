import '../services/ios_file_transfer.dart';

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/report.dart';
import '../providers/report_provider.dart';
import '../services/excel_export_service.dart';
import '../services/db_export_location.dart';
import '../services/file_storage.dart';
import '../services/file_export_service.dart';
import '../services/file_manager_service.dart';
import '../services/local_db_service.dart';
import '../theme/sr_colors.dart';
import '../theme/sr_tokens.dart';
import '../widgets/report_detail_sheet.dart';
import '../widgets/sr_empty_state.dart';
import '../widgets/sr_snack_bar.dart';
import 'file_browser_screen.dart' show formatFileSize, mimeForPath;
import 'raw_detail_view_screen.dart';
import 'work_log_screen.dart';

const _rawNotice = '신고 상세를 받을 때마다 자동으로 저장돼요. 앱을 지우면 함께 지워지니, 남겨 둘 파일은 내보내 두세요.';
const _documentsNotice =
    '다른 앱이나 예전에 설치한 앱이 만든 파일은 이 화면에 보이지 않을 수 있어요. 백업 복원은 설정 > DB 복원에서 파일을 직접 골라 주세요.';

class FileManagerScreen extends StatefulWidget {
  const FileManagerScreen({
    super.key,
    this.folder,
    this.parent,
    this.allFiles = false,
    this.source = const FileManagerSource(),
    this.exporter,
    this.reportLoader,
  });
  final FileFolder? folder;
  final String? parent;
  final bool allFiles;
  final FileManagerSource source;
  final FileExportService? exporter;
  final Future<Report?> Function(String)? reportLoader;
  @override
  State<FileManagerScreen> createState() => _FileManagerScreenState();
}

class _FileManagerScreenState extends State<FileManagerScreen> {
  FileInventory _inventory = const FileInventory([]);
  List<ManagedFile> _visible = [], _recent = [];
  final Map<FileFolder, (int, int)> _totals = {};
  final Map<String, int> _dayCounts = {};
  final Set<String> _selected = {};
  final _search = TextEditingController();
  Timer? _debounce;
  bool _loading = true, _selecting = false;
  String? _error;
  int _queryGeneration = 0;
  int _visibleCount = 0, _visibleBytes = 0;
  FileSort _sort = FileSort.recent;
  bool _ascending = false;
  FileWorkCancel? _rebuildCancel;
  ExcelExportCancelToken? _excelCancel;
  String? _work;
  int _done = 0, _total = 0;
  bool _exporting = false;
  late final FileExportService _exporter =
      widget.exporter ?? FileExportService();
  bool get _home => widget.folder == null && !widget.allFiles;
  bool get _busy => _work != null;
  List<ManagedFile> get _selection =>
      _visible.where((f) => _selected.contains(f.path)).toList();
  String get _title =>
      widget.parent?.split('/').last ??
      widget.folder?.label ??
      (_home ? '파일' : '모든 파일');

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  Future<void> _initialize() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _sort = FileSort.values.firstWhere(
        (s) => s.name == prefs.getString('fileManager.sort'),
        orElse: () => FileSort.recent,
      );
      _ascending = prefs.getBool('fileManager.ascending') ?? false;
    } catch (_) {
      /* Defaults remain usable when preferences are unavailable. */
    }
    if (mounted) await _load();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    _rebuildCancel?.cancel();
    if (_exporting) unawaited(_exporter.cancel());
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
      _selected.clear();
      _selecting = false;
    });
    try {
      final inventory = await widget.source.scan();
      final recent = await widget.source.query(inventory);
      if (!mounted) return;
      _inventory = inventory;
      _recent = recent.take(3).toList();
      _totals.clear();
      for (final folder in FileFolder.values) {
        _totals[folder] = (0, 0);
      }
      for (final file in inventory.entries) {
        final old = _totals[file.folder]!;
        _totals[file.folder] = (
          old.$1 + (file.directory ? 0 : 1),
          old.$2 + file.size,
        );
      }
      await _filter();
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '파일 목록을 읽지 못했어요.';
        });
      }
    }
  }

  Future<void> _filter() async {
    final generation = ++_queryGeneration;
    final files = await widget.source.query(
      _inventory,
      folder: widget.folder,
      parent: widget.parent,
      search: _search.text,
      sort: _sort,
      ascending: _ascending,
    );
    if (!mounted || generation != _queryGeneration) return;
    _dayCounts.clear();
    _visibleCount = 0;
    _visibleBytes = 0;
    final now = DateTime.now();
    final labels = <int, String>{};
    for (final file in files) {
      if (!file.directory) _visibleCount++;
      _visibleBytes += file.size;
      final date = file.modified;
      final label = labels.putIfAbsent(
        date.year * 10000 + date.month * 100 + date.day,
        () => fileDayLabel(date, now),
      );
      _dayCounts[label] = (_dayCounts[label] ?? 0) + 1;
    }
    setState(() {
      _visible = files;
      _loading = false;
      _selected.retainAll(files.map((f) => f.path));
    });
  }

  Future<void> _sortBy(FileSort sort, bool ascending) async {
    setState(() {
      _sort = sort;
      _ascending = ascending;
    });
    await _filter();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('fileManager.sort', sort.name);
      await prefs.setBool('fileManager.ascending', ascending);
    } catch (_) {
      if (mounted) showSrSnack(context, '정렬 설정을 저장하지 못했어요.');
    }
  }

  Future<void> _openFolder({
    FileFolder? folder,
    String? parent,
    bool all = false,
  }) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => FileManagerScreen(
          folder: folder,
          parent: parent,
          allFiles: all,
          source: widget.source,
          exporter: widget.exporter,
          reportLoader: widget.reportLoader,
        ),
      ),
    );
    if (mounted) await _load();
  }

  void _toggle(ManagedFile file) {
    if (file.directory || _busy) return;
    setState(() {
      _selecting = true;
      if (!_selected.add(file.path)) _selected.remove(file.path);
    });
  }

  void _clearSelection() => setState(() {
    _selected.clear();
    _selecting = false;
  });

  Future<void> _open(ManagedFile file) async {
    if (file.directory) {
      await _openFolder(folder: file.folder, parent: file.path);
      return;
    }
    if (file.folder == FileFolder.raw && file.name.endsWith('.json')) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => RawDetailViewScreen(
            reportId: file.reportId,
            source: StandaloneRawDetailSource(),
          ),
        ),
      );
      return;
    }
    try {
      final temp = await getTemporaryDirectory();
      final staged = await PrivateFiles.copy(
        File(file.path),
        File(
          '${temp.path}/open_${DateTime.now().microsecondsSinceEpoch}_${file.name}',
        ),
      );
      final result = await OpenFilex.open(
        staged.path,
        type: mimeForPath(staged.path),
      );
      if (!mounted) return;
      if (result.type == ResultType.noAppToOpen) {
        await SharePlus.instance.share(
          ShareParams(
            sharePositionOrigin: IosFileTransfer.anchor(context),
            files: [XFile(staged.path)],
            subject: file.name,
          ),
        );
      } else if (result.type != ResultType.done) {
        showSrSnack(
          context,
          '파일을 열지 못했어요: ${result.message}',
          kind: SrSnackKind.error,
        );
      }
    } catch (_) {
      if (mounted) {
        showSrSnack(context, '파일을 열지 못했어요.', kind: SrSnackKind.error);
      }
    }
  }

  Future<void> _openReport(ManagedFile file) async {
    try {
      final report = await (widget.reportLoader ?? LocalDbService.getReport)(
        file.reportId,
      );
      if (!mounted) return;
      if (report == null) {
        showSrSnack(context, '이 신고는 앱에 저장돼 있지 않아요');
      } else {
        showReportDetailSheet(context, report);
      }
    } catch (_) {
      if (mounted) {
        showSrSnack(context, '신고를 불러오지 못했어요.', kind: SrSnackKind.error);
      }
    }
  }

  Future<void> _share(List<ManagedFile> files) async {
    if (files.isEmpty) return;
    if (!canShareFiles(files)) {
      showSrSnack(context, '파일이 많으면 내보내기를 이용해 주세요');
      return;
    }
    try {
      await SharePlus.instance.share(
        ShareParams(
          sharePositionOrigin: IosFileTransfer.anchor(context),
          files: files.expand((f) => f.paths).map(XFile.new).toList(),
        ),
      );
    } catch (_) {
      if (mounted) {
        showSrSnack(context, '파일을 공유하지 못했어요.', kind: SrSnackKind.error);
      }
    }
  }

  Future<void> _delete(List<ManagedFile> files) async {
    if (files.isEmpty || _busy) return;
    final raw = files.any((f) => f.folder == FileFolder.raw);
    final documents = files.any((f) => f.folder != FileFolder.raw);
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('${files.length}개 파일을 삭제할까요?'),
        content: Text(
          [
            if (raw) '앱에 저장된 신고 원본은 남아 있어서 언제든 다시 만들 수 있어요.',
            if (documents) '삭제한 파일은 되돌릴 수 없어요.',
            if (files.any((f) => f.companions.isNotEmpty))
              'DB 백업과 함께 쓰는 파일(-wal/-shm)도 같이 삭제돼요.',
          ].join('\n\n'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('취소'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(c).colorScheme.error,
            ),
            child: const Text('삭제'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    if (documents &&
        !await ExportStorageAccess.ensure(
          context: context,
          explanation: '문서 폴더의 파일을 지우려면 저장 권한이 필요해요.',
        )) {
      return;
    }
    if (!mounted) return;
    setState(() => _work = '파일 삭제 중');
    try {
      final failed = await widget.source.deleteFiles(files);
      if (mounted) {
        showSrSnack(
          context,
          failed == 0
              ? '${files.length}개 삭제했어요'
              : '$failed개 파일을 삭제하지 못했어요. 권한을 확인해 주세요.',
          kind: failed == 0 ? SrSnackKind.success : SrSnackKind.error,
        );
      }
    } catch (_) {
      if (mounted) {
        showSrSnack(context, '파일을 삭제하지 못했어요.', kind: SrSnackKind.error);
      }
    } finally {
      if (mounted) {
        setState(() => _work = null);
        await _load();
      }
    }
  }

  void _progress(int done, int total) {
    if (mounted) {
      setState(() {
        _done = done;
        _total = total;
      });
    }
  }

  Future<void> _export(List<ManagedFile> files) async {
    if (files.isEmpty || _busy) return;
    setState(() {
      _work = '기기 저장소로 내보내는 중';
      _exporting = true;
      _done = 0;
      _total = files.expand((f) => f.paths).length;
    });
    try {
      final result = await _exporter.export(files, _progress);
      if (mounted && result != null) {
        final n = result['exported'] ?? 0, failed = result['failed'] ?? 0;
        final errors = (result['errors'] as List?)?.join(', ') ?? '';
        if (n is int && n > 0 && failed == 0 && result['cancelled'] != true) {
          _clearSelection();
        }
        showSrSnack(
          context,
          '$n개 내보냈어요${result['cancelled'] == true ? ' · 취소됨' : ''}${failed != 0 ? '\n$failed개는 내보내지 못했어요: $errors' : ''}',
          kind: failed == 0 ? SrSnackKind.success : SrSnackKind.error,
        );
      }
    } catch (_) {
      if (mounted) {
        showSrSnack(
          context,
          '내보내지 못했어요. 저장 위치와 파일 권한을 확인해 주세요.',
          kind: SrSnackKind.error,
        );
      }
    } finally {
      _exporting = false;
      if (mounted) setState(() => _work = null);
    }
  }

  Future<void> _rebuild() async {
    if (_busy) return;
    final cancel = FileWorkCancel();
    setState(() {
      _rebuildCancel = cancel;
      _work = '저장된 원본으로 파일 만드는 중';
      _done = 0;
      _total = 0;
    });
    try {
      final result = await widget.source.rebuild(cancel, _progress);
      if (mounted) {
        showSrSnack(
          context,
          '${result.created}개 만들었어요${result.cancelled ? ' · 취소됨' : ''}${result.failed > 0 ? '\n${result.failed}개는 만들지 못했어요. 원본이나 저장 공간을 확인해 주세요.' : ''}',
          kind: result.failed == 0 ? SrSnackKind.success : SrSnackKind.error,
        );
      }
    } catch (_) {
      if (mounted) {
        showSrSnack(context, '원본 파일을 만들지 못했어요.', kind: SrSnackKind.error);
      }
    } finally {
      _rebuildCancel = null;
      if (mounted) {
        setState(() => _work = null);
        await _load();
      }
    }
  }

  Future<void> _excel() async {
    if (_busy) return;
    final provider = context.read<ReportProvider>();
    final cancel = ExcelExportCancelToken();
    setState(() {
      _excelCancel = cancel;
      _work = '엑셀 내보내는 중';
      _done = 0;
      _total = 0;
    });
    Directory? staging;
    try {
      if (!await ExportStorageAccess.ensure(context: context) || !mounted) {
        return;
      }
      final directory = Platform.isAndroid
          ? staging = await PrivateFiles.createTemp(
              await getTemporaryDirectory(),
              'excel-',
            )
          : await widget.source.exportsDirectory();
      final saved = await ExcelExportService.exportToDirectory(
        directory,
        excludeWithdraw: provider.excludeWithdraw,
        cancel: cancel,
        onProgress: (p) {
          if (!mounted) return;
          setState(() {
            _done = p.done;
            _total = p.total;
            _work = switch (p.phase) {
              ExcelExportPhase.building => '엑셀 만드는 중',
              ExcelExportPhase.saving => '저장하는 중',
              _ => '엑셀 내보내는 중',
            };
          });
        },
      );
      final published = Platform.isAndroid
          ? await PublicFileStorage.publish(
              saved,
              context: mounted ? context : null,
            )
          : null;
      if (mounted) {
        if (!Platform.isAndroid || published != null) {
          showSrSnack(
            context,
            '저장됨: ${published?.filename ?? saved.path.split('/').last}',
            action: published == null
                ? null
                : DbExportLocation.openAction(context, published),
          );
        } else {
          showSrSnack(context, '파일을 저장하지 않았어요.');
        }
        await _load();
      }
    } on ExcelExportCancelled {
      if (mounted) showSrSnack(context, '내보내기를 취소했어요.');
    } catch (e) {
      if (mounted) {
        showSrSnack(context, '내보내지 못했어요: $e', kind: SrSnackKind.error);
      }
    } finally {
      try {
        if (staging != null) {
          await PrivateFiles.remove(staging, recursive: true);
        }
      } catch (_) {
        debugPrint('FILE_STORAGE excel_cache_cleanup_failed');
      }
      _excelCancel = null;
      if (mounted) setState(() => _work = null);
    }
  }

  Future<void> _menu(ManagedFile file) async {
    final raw = file.folder == FileFolder.raw && file.name.endsWith('.json');
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (c) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: _icon(file.folder),
                title: Text(file.title),
                subtitle: Text(
                  '${formatFileSize(file.size)} · ${DateFormat('yyyy-MM-dd HH:mm').format(file.modified)} · ${file.location}${file.companions.isEmpty ? '' : '\n짝 파일 ${file.companions.length}개 포함'}',
                ),
              ),
              const Divider(),
              for (final item in <(String, String, IconData)>[
                ('open', raw ? '내용 보기' : '열기', Icons.visibility_outlined),
                if (raw) ('report', '이 신고 열기', Icons.article_outlined),
                ('share', '공유', Icons.share_outlined),
                ('export', '기기 저장소로 내보내기', Icons.drive_folder_upload_outlined),
                ('delete', '삭제', Icons.delete_outline),
              ])
                ListTile(
                  minTileHeight: 56,
                  leading: Icon(
                    item.$3,
                    color: item.$1 == 'delete'
                        ? Theme.of(c).colorScheme.error
                        : null,
                  ),
                  title: Text(
                    item.$2,
                    style: item.$1 == 'delete'
                        ? TextStyle(color: Theme.of(c).colorScheme.error)
                        : null,
                  ),
                  onTap: () => Navigator.pop(c, item.$1),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
    if (!mounted) return;
    switch (action) {
      case 'open':
        await _open(file);
      case 'report':
        await _openReport(file);
      case 'share':
        await _share([file]);
      case 'export':
        await _export([file]);
      case 'delete':
        await _delete([file]);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_selecting && !_busy,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && _selecting && !_busy) _clearSelection();
    },
    child: Scaffold(
      appBar: AppBar(
        toolbarHeight:
            (_home || _selecting ? 56 : 72) *
            MediaQuery.textScalerOf(context).scale(1).clamp(1, 2),
        leading: _selecting
            ? IconButton(
                tooltip: '선택 해제',
                onPressed: _busy ? null : _clearSelection,
                icon: const Icon(Icons.close),
              )
            : null,
        title: _selecting
            ? Text(
                '${_selected.length}개 선택',
                maxLines: 3,
                style: Theme.of(context).textTheme.titleMedium,
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_title, maxLines: 2),
                  if (!_home)
                    Text(
                      '$_visibleCount개 · ${formatFileSize(_visibleBytes)}',
                      style: SrTextStyles.caption.copyWith(
                        color: context.sr.textSecondary,
                      ),
                    ),
                ],
              ),
        actions: _selecting
            ? [
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(
                          () => _selected.addAll(
                            _visible
                                .where((f) => !f.directory)
                                .map((f) => f.path),
                          ),
                        ),
                  child: const Text('전체 선택'),
                ),
              ]
            : [
                if (_home)
                  IconButton(
                    tooltip: '모든 파일 검색',
                    onPressed: _busy ? null : () => _openFolder(all: true),
                    icon: const Icon(Icons.search),
                  )
                else
                  IconButton(
                    tooltip: '파일 선택',
                    onPressed: _busy
                        ? null
                        : () => setState(() => _selecting = true),
                    icon: const Icon(Icons.checklist),
                  ),
                PopupMenuButton<String>(
                  tooltip: '폴더 메뉴',
                  enabled: !_busy,
                  onSelected: (v) => v == 'refresh' ? _load() : _rebuild(),
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'refresh', child: Text('새로고침')),
                    if (widget.folder == FileFolder.raw)
                      const PopupMenuItem(
                        value: 'rebuild',
                        child: Text('저장된 원본으로 파일 만들기'),
                      ),
                  ],
                ),
              ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? SrEmptyState.error(message: _error, onRetry: _load)
          : _home
          ? _buildHome()
          : _buildFolder(),
      bottomNavigationBar: _busy
          ? _buildProgress()
          : _selecting
          ? _buildActions()
          : null,
    ),
  );

  Widget _card(Widget child, {EdgeInsets padding = EdgeInsets.zero}) =>
      Container(
        padding: padding,
        decoration: BoxDecoration(
          color: context.sr.surface,
          borderRadius: BorderRadius.circular(SrRadius.xl),
          border: Border.all(color: context.sr.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(color: context.sr.surface, child: child),
      );
  SrTone _tone(FileFolder f) => switch (f) {
    FileFolder.raw => SrTone.primary,
    FileFolder.backup => SrTone.warning,
    FileFolder.excel => SrTone.success,
    FileFolder.sunwi => SrTone.info,
    FileFolder.other => SrTone.neutral,
  };
  IconData _glyph(FileFolder f) => switch (f) {
    FileFolder.raw => Icons.data_object,
    FileFolder.backup => Icons.settings_backup_restore,
    FileFolder.excel => Icons.table_chart,
    FileFolder.sunwi => Icons.leaderboard,
    FileFolder.other => Icons.folder_outlined,
  };
  Widget _icon(FileFolder f) => Container(
    width: 40,
    height: 40,
    decoration: BoxDecoration(
      color: context.tone(_tone(f)).background,
      borderRadius: BorderRadius.circular(SrRadius.lg),
    ),
    child: Icon(_glyph(f), color: context.tone(_tone(f)).foreground, size: 22),
  );
  Widget _label(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 20, 4, 8),
    child: Text(text, style: Theme.of(context).textTheme.titleSmall),
  );
  Widget _notice(String text) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Text(
      text,
      style: SrTextStyles.caption.copyWith(color: context.sr.textSecondary),
    ),
  );
  Widget _buildHome() {
    final folders = FileFolder.values
        .where(
          (f) =>
              f != FileFolder.other ||
              _inventory.entries.any((e) => e.folder == f),
        )
        .toList();
    final size = _totals.values.fold<int>(0, (n, t) => n + t.$2);
    final count = _totals.values.fold<int>(0, (n, t) => n + t.$1);
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
        children: [
          _card(
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('보관 중인 파일'),
                const SizedBox(height: 8),
                OverflowBar(
                  alignment: MainAxisAlignment.spaceBetween,
                  overflowAlignment: OverflowBarAlignment.end,
                  spacing: 12,
                  overflowSpacing: 4,
                  children: [
                    Text(
                      formatFileSize(size),
                      style: Theme.of(context).textTheme.headlineLarge
                          ?.copyWith(fontWeight: FontWeight.w800),
                    ),
                    Text(
                      '${NumberFormat.decimalPattern().format(count)}개',
                      key: const ValueKey('file-summary-count'),
                      textAlign: TextAlign.right,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                if (size > 0)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(SrRadius.sm),
                    child: SizedBox(
                      height: 8,
                      child: Row(
                        children: [
                          for (final f in folders)
                            if (_totals[f]!.$2 > 0)
                              Expanded(
                                flex: _totals[f]!.$2,
                                child: ColoredBox(
                                  color: context.tone(_tone(f)).base,
                                  child: const SizedBox.expand(),
                                ),
                              ),
                        ],
                      ),
                    ),
                  ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    for (final f in folders)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.circle,
                            size: 8,
                            color: context.tone(_tone(f)).base,
                          ),
                          const SizedBox(width: 4),
                          Text(f.label, style: SrTextStyles.caption),
                        ],
                      ),
                  ],
                ),
              ],
            ),
            padding: const EdgeInsets.all(20),
          ),
          const SizedBox(height: 12),
          _card(
            ListTile(
              minTileHeight: 72,
              leading: _icon(FileFolder.excel),
              title: const Text('엑셀로 내보내기'),
              subtitle: const Text(
                '저장된 신고 전체를 xlsx 파일로 만들어요',
                style: SrTextStyles.caption,
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _busy ? null : _excel,
            ),
          ),
          _label('폴더'),
          _card(
            Column(
              children: [
                for (final f in folders)
                  ListTile(
                    minTileHeight: 80,
                    leading: _icon(f),
                    title: Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          f.label,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: context.sr.surfaceAlt,
                            borderRadius: BorderRadius.circular(SrRadius.pill),
                          ),
                          child: Text(
                            f == FileFolder.raw
                                ? '앱 내부'
                                : Platform.isIOS
                                ? '앱 안의 파일 목록'
                                : f == FileFolder.backup
                                ? '문서·다운로드 폴더'
                                : '문서 폴더',
                            style: SrTextStyles.caption,
                          ),
                        ),
                      ],
                    ),
                    subtitle: Text(
                      '${f.description} · ${_totals[f]!.$1}개 · ${formatFileSize(_totals[f]!.$2)}',
                      style: SrTextStyles.caption,
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: _busy ? null : () => _openFolder(folder: f),
                  ),
              ],
            ),
          ),
          _notice(_documentsNotice),
          _card(
            ListTile(
              leading: const Icon(Icons.receipt_long_outlined),
              title: const Text('작업 로그'),
              subtitle: const Text('현재 계정 · 최근 14개 날짜'),
              trailing: const Icon(Icons.chevron_right),
              onTap: _busy
                  ? null
                  : () => Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const WorkLogScreen()),
                    ),
            ),
          ),
          if (_inventory.errors.isNotEmpty)
            _notice('일부 파일을 읽지 못했어요: ${_inventory.errors.join('\n')}'),
          Row(
            children: [
              Expanded(child: _label('최근 파일')),
              TextButton(
                onPressed: _busy ? null : () => _openFolder(all: true),
                child: const Text('모두 보기'),
              ),
            ],
          ),
          if (_recent.isEmpty)
            const SrEmptyState(
              icon: Icons.folder_open,
              title: '보관 중인 파일이 없어요',
              scrollable: false,
            )
          else
            _card(Column(children: _recent.map(_fileRow).toList())),
        ],
      ),
    );
  }

  Widget _buildFolder() => CustomScrollView(
    slivers: [
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        sliver: SliverList.list(
          children: [
            if (widget.folder == FileFolder.raw && !_selecting)
              Container(
                margin: const EdgeInsets.only(top: 12),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: context.tone(SrTone.info).background,
                  borderRadius: BorderRadius.circular(SrRadius.lg),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.info_outline_rounded,
                      size: 18,
                      color: context.tone(SrTone.info).foreground,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _rawNotice,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: context.tone(SrTone.info).foreground,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (widget.folder != FileFolder.raw && !_selecting)
              _notice(_documentsNotice),
            if (_inventory.errors.isNotEmpty)
              _notice('일부 파일을 읽지 못했어요: ${_inventory.errors.join('\n')}'),
            const SizedBox(height: 12),
            _searchAndSort(),
            if (_sort != FileSort.recent) const SizedBox(height: 16),
          ],
        ),
      ),
      if (_visible.isEmpty)
        SliverFillRemaining(
          hasScrollBody: false,
          child: SrEmptyState(
            icon: Icons.folder_open,
            title: _search.text.isEmpty ? '파일이 없어요' : '찾는 파일이 없어요',
            scrollable: false,
            action: widget.folder == FileFolder.raw && _search.text.isEmpty
                ? TextButton(
                    onPressed: _busy ? null : _rebuild,
                    child: const Text('저장된 원본으로 파일 만들기'),
                  )
                : null,
          ),
        )
      else
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
          sliver: SliverList.builder(
            itemCount: _visible.length,
            itemBuilder: (_, index) {
              final file = _visible[index], now = DateTime.now();
              final day = fileDayLabel(file.modified, now);
              final first =
                  index == 0 ||
                  (_sort == FileSort.recent &&
                      day != fileDayLabel(_visible[index - 1].modified, now));
              final last =
                  index == _visible.length - 1 ||
                  (_sort == FileSort.recent &&
                      day != fileDayLabel(_visible[index + 1].modified, now));
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_sort == FileSort.recent && first)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 20, 4, 8),
                      child: Row(
                        children: [
                          Expanded(child: Text(day)),
                          Text(
                            '${_dayCounts[day]}개',
                            style: SrTextStyles.caption,
                          ),
                        ],
                      ),
                    ),
                  _groupRow(file, first: first, last: last),
                ],
              );
            },
          ),
        ),
    ],
  );
  Widget _searchAndSort() => LayoutBuilder(
    builder: (context, constraints) {
      final scaler = MediaQuery.textScalerOf(context);
      final compact = scaler.scale(1) > 1.2 || constraints.maxWidth < 320;
      final height = (scaler.scale(15) * 1.5 + 16).clamp(48.0, double.infinity);
      final border = OutlineInputBorder(
        borderRadius: BorderRadius.circular(SrRadius.lg),
        borderSide: BorderSide.none,
      );
      return Row(
        children: [
          Expanded(
            child: SizedBox(
              height: height,
              child: TextField(
                controller: _search,
                style: Theme.of(
                  context,
                ).textTheme.bodyMedium?.copyWith(fontSize: 15),
                textAlignVertical: TextAlignVertical.center,
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: context.sr.surfaceAlt,
                  border: border,
                  enabledBorder: border,
                  focusedBorder: border,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 12,
                  ),
                  prefixIcon: compact
                      ? null
                      : Icon(
                          Icons.search,
                          size: 20,
                          color: context.sr.textSecondary,
                        ),
                  hintStyle: TextStyle(
                    color: context.sr.textSecondary,
                    fontSize: 15,
                  ),
                  hintText: widget.folder == FileFolder.raw
                      ? '신고번호로 찾기'
                      : '파일 이름으로 찾기',
                ),
                onChanged: (_) {
                  _debounce?.cancel();
                  _debounce = Timer(const Duration(milliseconds: 180), _filter);
                },
              ),
            ),
          ),
          const SizedBox(width: 8),
          PopupMenuButton<(FileSort, bool)>(
            tooltip:
                '파일 정렬: ${_sortName(_sort)} · ${_ascending ? '오름차순' : '내림차순'}',
            onSelected: (value) => _sortBy(value.$1, value.$2),
            itemBuilder: (_) => [
              for (final sort in FileSort.values)
                for (final ascending in [false, true])
                  PopupMenuItem(
                    value: (sort, ascending),
                    child: Text(
                      '${_sortName(sort)} · ${ascending ? '오름차순' : '내림차순'}',
                    ),
                  ),
            ],
            child: Container(
              height: height,
              constraints: const BoxConstraints(minWidth: 48),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: context.sr.surfaceAlt,
                borderRadius: BorderRadius.circular(SrRadius.lg),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _ascending ? Icons.arrow_upward : Icons.arrow_downward,
                    size: 18,
                    color: context.sr.textSecondary,
                  ),
                  if (!compact) ...[
                    const SizedBox(width: 4),
                    Text(
                      _sortName(_sort),
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      );
    },
  );

  // Each sliver child paints its part of a single group card. No eager Column
  // over all files, including when a date group contains tens of thousands.
  Widget _groupRow(
    ManagedFile file, {
    required bool first,
    required bool last,
  }) {
    final side = BorderSide(color: context.sr.border);
    final radius = BorderRadius.vertical(
      top: first ? const Radius.circular(SrRadius.xl) : Radius.zero,
      bottom: last ? const Radius.circular(SrRadius.xl) : Radius.zero,
    );
    return ClipRRect(
      borderRadius: radius,
      child: Container(
        key: ValueKey('file-group-row:${file.path}'),
        foregroundDecoration: BoxDecoration(
          borderRadius: radius,
          border: Border(
            left: side,
            right: side,
            top: first ? side : BorderSide.none,
            bottom: last ? side : BorderSide.none,
          ),
        ),
        child: Column(
          children: [
            _fileRow(file),
            if (!last)
              ColoredBox(
                color: _selected.contains(file.path)
                    ? context.sr.brandSoft
                    : context.sr.surface,
                child: Divider(
                  height: 1,
                  thickness: 1,
                  indent: 68,
                  color: context.sr.border,
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _sortName(FileSort sort) => switch (sort) {
    FileSort.recent => '최근순',
    FileSort.name => '이름순',
    FileSort.size => '크기순',
  };
  Widget _fileRow(ManagedFile file) => Material(
    color: _selected.contains(file.path)
        ? context.sr.brandSoft
        : context.sr.surface,
    child: ListTile(
      minTileHeight: 76,
      contentPadding: const EdgeInsets.only(left: 12, right: 4),
      leading: _selecting && !file.directory
          ? Icon(
              _selected.contains(file.path)
                  ? Icons.check_circle
                  : Icons.radio_button_unchecked,
              color: Theme.of(context).colorScheme.primary,
            )
          : file.directory
          ? const Icon(Icons.folder_outlined)
          : _icon(file.folder),
      title: Text(
        file.title,
        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
          fontWeight: FontWeight.w600,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
      subtitle: Text(
        '${file.title != file.name ? '${file.name}\n' : ''}${formatFileSize(file.size)} · ${DateFormat('HH:mm').format(file.modified)}${file.companions.isEmpty ? '' : ' · 짝 파일 ${file.companions.length}개'}',
        style: SrTextStyles.caption,
      ),
      trailing: _selecting
          ? null
          : file.directory
          ? const Icon(Icons.chevron_right)
          : IconButton(
              tooltip: '${file.name} 메뉴',
              icon: Icon(Icons.more_vert, color: context.sr.textSecondary),
              onPressed: _busy ? null : () => _menu(file),
            ),
      onTap: _busy ? null : () => _selecting ? _toggle(file) : _open(file),
      onLongPress: _busy || file.directory ? null : () => _toggle(file),
    ),
  );
  Widget _buildActions() => SafeArea(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: _card(
        Row(
          children: [
            for (final action in <(String, IconData, VoidCallback)>[
              ('공유', Icons.share_outlined, () => _share(_selection)),
              (
                '내보내기',
                Icons.drive_folder_upload_outlined,
                () => _export(_selection),
              ),
              ('삭제', Icons.delete_outline, () => _delete(_selection)),
            ])
              Expanded(
                child: InkWell(
                  onTap: _selected.isEmpty ? null : action.$3,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          action.$2,
                          color: action.$1 == '삭제'
                              ? Theme.of(context).colorScheme.error
                              : Theme.of(context).colorScheme.primary,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          action.$1,
                          style: SrTextStyles.caption.copyWith(
                            color: action.$1 == '삭제'
                                ? Theme.of(context).colorScheme.error
                                : Theme.of(context).colorScheme.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
  );
  Widget _buildProgress() => SafeArea(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          LinearProgressIndicator(
            value: _total > 0 ? (_done / _total).clamp(0, 1) : null,
          ),
          const SizedBox(height: 8),
          Text('$_work${_total > 0 ? ' · $_done/$_total' : ''}'),
          if (_rebuildCancel != null || _excelCancel != null || _exporting)
            TextButton(
              onPressed: () {
                _rebuildCancel?.cancel();
                _excelCancel?.cancel();
                if (_exporting) unawaited(_exporter.cancel());
              },
              child: const Text('취소'),
            ),
        ],
      ),
    ),
  );
}
