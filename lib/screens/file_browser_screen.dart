import '../services/ios_file_transfer.dart';

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../providers/report_provider.dart';
import '../services/app_storage_paths.dart';
import '../services/excel_export_service.dart';
import '../services/db_export_location.dart';
import '../services/file_storage.dart';
import '../theme/sr_colors.dart';
import '../widgets/sr_page_padding.dart';
import '../theme/sr_tokens.dart';
import '../widgets/sr_snack_bar.dart';

/// 확장자 → MIME type 매핑 (top-level — 모든 State 에서 공유).
/// open_filex 가 자동 추론에 실패하는 경우(특히 Android에서 xlsx)가 있어 명시적으로 전달.
String? mimeForPath(String path) {
  final ext = path.split('.').last.toLowerCase();
  const map = {
    'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'xls': 'application/vnd.ms-excel',
    'csv': 'text/csv',
    'pdf': 'application/pdf',
    'docx':
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'doc': 'application/msword',
    'pptx':
        'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    'ppt': 'application/vnd.ms-powerpoint',
    'txt': 'text/plain',
    'json': 'application/json',
    'log': 'text/plain',
    'db': 'application/octet-stream',
  };
  return map[ext];
}

String formatFileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

IconData fileIconForName(String name) {
  final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
  switch (ext) {
    case 'db':
      return Icons.storage;
    case 'log':
      return Icons.article;
    case 'csv':
      return Icons.table_chart;
    case 'xlsx':
    case 'xls':
      return Icons.table_chart;
    case 'json':
      return Icons.data_object;
    case 'txt':
      return Icons.text_snippet;
    case 'ini':
      return Icons.settings;
    case 'png':
    case 'jpg':
    case 'jpeg':
      return Icons.image;
    default:
      return Icons.insert_drive_file;
  }
}

/// Standalone 파일 목록의 항목 1개. 목록을 읽을 때 한 번만 stat 한다(SQ-P11).
@immutable
class LocalFileEntry {
  final String path;
  final String name;
  final bool isDirectory;
  final int size;
  final DateTime modified;

  const LocalFileEntry({
    required this.path,
    required this.name,
    required this.isDirectory,
    required this.size,
    required this.modified,
  });
}

/// 원본 파일 사본 폴더(`mysafetyreport/raw_details`) 자체는 삭제할 수 없다.
/// 원본은 DB 에서 다시 만들 뿐 지우지 않는다(서버 파일 탐색기의 raw_details
/// 삭제 금지와 같은 규칙). 안의 파일은 기존 탐색기 규칙(보기·공유·삭제)을 따른다.
/// [path] 가 raw_details 폴더 자체면 true.
@visibleForTesting
bool isProtectedRawDetailsDir(String path, String rootPath) {
  final norm = path.replaceAll(RegExp(r'/+$'), '');
  final raw = '$rootPath/${AppStoragePaths.rawDetailsSubdir}';
  return norm == raw;
}

/// 파일 화면이 쓰는 로컬 파일 시스템 접근. 화면 build 는 이것을 부르지 않는다(목록을 읽을 때만 비동기로 쓴다).
class LocalFileSource {
  const LocalFileSource();

  /// 내보내기 루트(mysafetyreport).
  Future<Directory> root() async =>
      (await AppStoragePaths.exportDirectories()).first;

  /// 기능별 하위 폴더. 원본 쓰기([AppStoragePaths.subDir])와 같은 함수로 정한다 —
  /// Documents 아래 폴더 생성이 막혀 Download 로 대체된 기기에서도 '원본 응답 폴더'가
  /// 실제 `raw_details` 폴더를 열게 한다.
  Future<Directory> subDir(String name) async => Directory(
    '${(await AppStoragePaths.exportDirectories()).first.path}/$name',
  );

  Future<bool> exists(Directory dir) => dir.exists();

  /// [dir] 의 바로 아래 항목을 비동기로 나열하고 각 항목을 한 번씩 stat 한다(정렬 전).
  Future<List<LocalFileEntry>> list(Directory dir) async {
    final entries = <LocalFileEntry>[];
    await for (final entity in dir.list()) {
      if (Platform.isIOS &&
          (entity.path.endsWith('.file-storage-part') ||
              entity.path.endsWith('.file-storage-write') ||
              entity.path.endsWith('.file-storage-connection.lock'))) {
        continue;
      }
      final stat = await entity.stat();
      entries.add(
        LocalFileEntry(
          path: entity.path,
          name: entity.path.split('/').last,
          // 예전: entity is Directory || FileSystemEntity.isDirectorySync(path) — stat 도 링크를 따라간다.
          isDirectory:
              entity is Directory ||
              stat.type == FileSystemEntityType.directory,
          size: stat.size,
          modified: stat.modified,
        ),
      );
    }
    return entries;
  }
}

int _compareNamesDescending(String a, String b) =>
    b.toLowerCase().compareTo(a.toLowerCase());

/// 폴더 먼저, 그 안에서는 이름(대소문자 무시) 내림차순 — 예전 정렬과 같다.
@visibleForTesting
int compareLocalFileEntries(LocalFileEntry a, LocalFileEntry b) {
  if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
  return _compareNamesDescending(a.name, b.name);
}

class FileBrowserScreen extends StatefulWidget {
  const FileBrowserScreen({
    super.key,
    this.localFiles = const LocalFileSource(),
    this.initialSubdir,
  });

  /// Standalone 로컬 파일 접근. 테스트는 가짜 나열기를 넣는다.
  final LocalFileSource localFiles;

  /// 열자마자 들어갈 하위 폴더(단일 이름, 예: `raw_details`).
  /// 설정 '데이터 관리'의 "원본 응답 폴더"에서 쓴다. 없거나 없으면 루트.
  final String? initialSubdir;

  @override
  State<FileBrowserScreen> createState() => _FileBrowserScreenState();
}

class _FileBrowserScreenState extends State<FileBrowserScreen> {
  String? _error;
  List<LocalFileEntry> _localFiles = const [];
  String _localRootPath = '';
  String _currentLocalPath = '';
  ExcelExportCancelToken? _exportCancel;
  ExcelExportProgress? _exportProgress;
  bool get _exporting => _exportCancel != null;
  final Map<String, LocalFileEntry> _selectedLocalFiles = {};

  bool _loading = true;

  /// 생성자 [FileBrowserScreen.initialSubdir] — 첫 목록 읽기 때 한 번만 쓴다.
  String? _pendingInitialSubdir;

  int _lastRefreshNonce = 0;

  static final _modifiedFormat = DateFormat('yy/MM/dd HH:mm');

  int _compareNamesDesc(String a, String b) => _compareNamesDescending(a, b);

  bool get _isLocalRoot =>
      _localRootPath.isEmpty || _currentLocalPath == _localRootPath;

  String _localDisplayPath(String path) {
    if (_localRootPath.isEmpty || path.isEmpty || path == _localRootPath) {
      return 'mysafetyreport';
    }
    if (path.startsWith('$_localRootPath/')) {
      return 'mysafetyreport/${path.substring(_localRootPath.length + 1)}';
    }
    return path;
  }

  String? get _parentLocalPath {
    if (_isLocalRoot || _currentLocalPath.isEmpty) return null;
    final parent = Directory(_currentLocalPath).parent.path;
    if (!parent.startsWith(_localRootPath)) return _localRootPath;
    return parent;
  }

  bool get _selectionMode => _selectedLocalFiles.isNotEmpty;

  int get _selectedCount => _selectedLocalFiles.length;

  Future<bool> _ensureStoragePermission() =>
      ExportStorageAccess.ensure(context: context);

  void _clearSelection() {
    if (!_selectionMode) return;
    setState(() {
      _selectedLocalFiles.clear();
    });
  }

  void _toggleLocalSelection(LocalFileEntry entity) {
    if (entity.isDirectory) return;
    final path = entity.path;
    setState(() {
      if (_selectedLocalFiles.containsKey(path)) {
        _selectedLocalFiles.remove(path);
      } else {
        _selectedLocalFiles[path] = entity;
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _pendingInitialSubdir = widget.initialSubdir;
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadLocalFiles());
  }

  /// 탭 전환 시 ReportProvider.bumpFilesRefresh() 로 nonce 변경되면 재로드.
  /// Provider 의 다른 알림으로는 다시 그리지 않도록 이 값만 구독한다(SQ-P11).
  void _watchRefreshNonce(BuildContext context) {
    final nonce = context.select<ReportProvider, int>(
      (p) => p.filesRefreshNonce,
    );
    if (nonce != _lastRefreshNonce) {
      _lastRefreshNonce = nonce;
      if (nonce != 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _loadLocalFiles(_currentLocalPath);
        });
      }
    }
  }

  // ── 스탠드어론 ─────────────────────────────────────────────────────────────

  Future<Directory> _exportsDir() => widget.localFiles.root();

  Future<void> _loadLocalFiles([String? path]) async {
    setState(() {
      _loading = true;
      _error = null;
      _selectedLocalFiles.clear();
    });
    try {
      final rootDir = await _exportsDir();
      var targetPath = path;
      if (targetPath == null || targetPath.isEmpty) {
        targetPath = _currentLocalPath.isEmpty
            ? rootDir.path
            : _currentLocalPath;
      }
      // 설정 "원본 응답 폴더" 진입 — 첫 읽기 때만 하위 폴더로 들어간다.
      // 원본 쓰기와 같은 함수(subDir)로 폴더를 정한다(Documents 대체 경로 대응).
      final pending = _pendingInitialSubdir;
      _pendingInitialSubdir = null;
      if (pending != null &&
          pending.isNotEmpty &&
          (targetPath == rootDir.path)) {
        final sub = await widget.localFiles.subDir(pending);
        if (await widget.localFiles.exists(sub)) {
          targetPath = sub.path;
        }
      }
      var dir = Directory(targetPath);
      if (!await widget.localFiles.exists(dir)) {
        dir = rootDir;
      }
      final entries = (await widget.localFiles.list(dir))
        ..sort(compareLocalFileEntries);
      if (mounted) {
        setState(() {
          _localRootPath = rootDir.path;
          _currentLocalPath = dir.path;
          _localFiles = entries;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _exportExcel() async {
    if (_exporting) return;
    final p = context.read<ReportProvider>();

    // 화면을 떠나도 예전처럼 내보내기는 끝까지 진행해 파일을 저장한다(결과 안내만 생략).
    final cancel = ExcelExportCancelToken();
    setState(() {
      _exportCancel = cancel;
      _exportProgress = null;
    });

    Directory? staging;
    try {
      if (!await _ensureStoragePermission() || !mounted) return;
      final dir = Platform.isAndroid
          ? staging = await PrivateFiles.createTemp(
              await getTemporaryDirectory(),
              'excel-',
            )
          : await _exportsDir();
      final saved = await ExcelExportService.exportToDirectory(
        dir,
        excludeWithdraw: p.excludeWithdraw,
        cancel: cancel,
        onProgress: (progress) {
          if (mounted) setState(() => _exportProgress = progress);
        },
      );

      final published = Platform.isAndroid
          ? await PublicFileStorage.publish(
              saved,
              context: mounted ? context : null,
            )
          : null;
      if (mounted) {
        showSrSnack(
          context,
          published == null && Platform.isAndroid
              ? '파일을 저장하지 않았어요.'
              : '저장됨: ${published?.filename ?? saved.path.split('/').last}',
          action: published == null
              ? null
              : DbExportLocation.openAction(context, published),
        );
        await _loadLocalFiles(_currentLocalPath);
      }
    } on ExcelExportCancelled {
      if (mounted) {
        showSrSnack(context, '내보내기를 취소했어요.');
      }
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
      _exportCancel = null;
      _exportProgress = null;
      if (mounted) setState(() {});
    }
  }

  void _cancelExport() {
    final cancel = _exportCancel;
    if (cancel == null || cancel.isCancelled) return;
    setState(cancel.cancel);
  }

  String _exportLabel() {
    final cancel = _exportCancel;
    if (cancel == null) return 'Excel 내보내기';
    if (cancel.isCancelled) return '취소하는 중...';
    final progress = _exportProgress;
    final fraction = progress?.fraction;
    final status = switch (progress?.phase) {
      ExcelExportPhase.building => '엑셀 만드는 중',
      ExcelExportPhase.saving => '저장하는 중',
      _ when fraction != null => '내보내는 중 ${(fraction * 100).floor()}%',
      _ => '내보내는 중...',
    };
    return '$status · 취소';
  }

  Future<File> _stageTempCopy(File source) async {
    final dir = await getTemporaryDirectory();
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final name = source.path.split('/').last;
    final staged = File('${dir.path}/open_${stamp}_$name');
    if (staged.existsSync()) {
      await PrivateFiles.remove(staged);
    }
    return PrivateFiles.copy(source, staged);
  }

  Future<void> _openSavedFile(File file) async {
    final mime = mimeForPath(file.path);
    final result = await OpenFilex.open(file.path, type: mime);
    if (result.type == ResultType.noAppToOpen && mounted) {
      await SharePlus.instance.share(
        ShareParams(
          sharePositionOrigin: IosFileTransfer.anchor(context),
          files: [XFile(file.path)],
          subject: file.path.split('/').last,
        ),
      );
    } else if (result.type != ResultType.done && mounted) {
      showSrSnack(
        context,
        '파일을 열지 못했어요: ${result.message}',
        kind: SrSnackKind.error,
      );
    }
  }

  void _openLocalFile(LocalFileEntry f) async {
    // 일부 기기에서는 외부 저장소 원본을 바로 열 때 MANAGE_EXTERNAL_STORAGE를 요구하므로
    // 앱 임시 디렉토리로 복사한 뒤 연다.
    try {
      final staged = await _stageTempCopy(File(f.path));
      await _openSavedFile(staged);
    } catch (e) {
      if (!mounted) return;
      showSrSnack(context, '파일을 준비하지 못했어요: $e', kind: SrSnackKind.error);
    }
  }

  /// 사용자가 명시적으로 '다른 앱으로 열기' 원할 때 (long-press) 또는
  /// OpenFilex 실패 시 fallback 으로 호출. share_plus 가 FileProvider 자동 설정.
  Future<void> _shareLocalFile(LocalFileEntry f) async {
    final name = f.name;
    try {
      await SharePlus.instance.share(
        ShareParams(
          sharePositionOrigin: IosFileTransfer.anchor(context),
          files: [XFile(f.path)],
          subject: name,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      showSrSnack(context, '공유하지 못했어요: $e', kind: SrSnackKind.error);
    }
  }

  Future<void> _shareSelectedLocalFiles() async {
    final files = _selectedLocalFiles.values.toList()
      ..sort((a, b) => _compareNamesDesc(a.name, b.name));
    if (files.isEmpty) return;
    try {
      await SharePlus.instance.share(
        ShareParams(
          sharePositionOrigin: IosFileTransfer.anchor(context),
          files: files.map((file) => XFile(file.path)).toList(),
          subject: files.length == 1 ? files.first.name : '${files.length}개 파일',
        ),
      );
      if (mounted) _clearSelection();
    } catch (e) {
      if (!mounted) return;
      showSrSnack(context, '공유하지 못했어요: $e', kind: SrSnackKind.error);
    }
  }

  void _deleteLocalFile(LocalFileEntry f) async {
    // 원본 폴더 자체는 삭제할 수 없다(원본은 DB 에서 다시 만들 뿐 지우지 않는다).
    if (f.isDirectory && isProtectedRawDetailsDir(f.path, _localRootPath)) {
      if (mounted) {
        showSrSnack(context, '원본 응답 폴더는 삭제할 수 없어요.');
      }
      return;
    }
    final name = f.name;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('파일 삭제'),
        content: Text('$name 파일을 삭제할까요?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            child: const Text('삭제'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) {
      if (!await ExportStorageAccess.ensure(
            context: context,
            explanation: '문서 폴더의 파일을 지우려면 저장 권한이 필요해요.',
          ) ||
          !mounted) {
        return;
      }
      try {
        await ManagedFiles.remove(File(f.path));
        if (mounted) await _loadLocalFiles(_currentLocalPath);
      } catch (_) {
        if (mounted) {
          showSrSnack(
            context,
            '파일을 지우지 못했어요. 권한을 확인해 주세요.',
            kind: SrSnackKind.error,
          );
        }
      }
    }
  }

  Future<void> _deleteSelectedLocalFiles() async {
    // 원본 폴더 자체는 선택 삭제에서도 제외한다(폴더는 선택 불가라 도달하지 않지만
    // 규칙을 코드로 고정한다).
    final files = _selectedLocalFiles.values
        .where((f) => !isProtectedRawDetailsDir(f.path, _localRootPath))
        .toList();
    if (files.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('파일 삭제'),
        content: Text('${files.length}개 파일을 삭제할까요?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            child: const Text('삭제'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (!await ExportStorageAccess.ensure(
          context: context,
          explanation: '문서 폴더의 파일을 지우려면 저장 권한이 필요해요.',
        ) ||
        !mounted) {
      return;
    }

    var deletedCount = 0;
    final errors = <String>[];
    for (final file in files) {
      try {
        await ManagedFiles.remove(File(file.path));
        deletedCount++;
      } catch (e) {
        errors.add('${file.name}: $e');
      }
    }
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    _clearSelection();
    await _loadLocalFiles(_currentLocalPath);
    final baseMessage = errors.isEmpty
        ? '$deletedCount개 파일을 삭제했어요.'
        : '$deletedCount개 삭제했고, ${errors.length}개는 삭제하지 못했어요';
    showSrSnackOn(messenger, baseMessage);
  }

  Widget _buildStandaloneBody() {
    final hasParent = _parentLocalPath != null;
    final displayPath = _localDisplayPath(
      _currentLocalPath.isEmpty ? _localRootPath : _currentLocalPath,
    );

    if (_localFiles.isEmpty) {
      final emptyMessage = _isLocalRoot
          ? '내보낸 파일이 없어요.\n아래 버튼으로 Excel 파일을 만들어 보세요.'
          : '이 폴더에는 파일이나 하위 폴더가 없어요.';
      return LayoutBuilder(
        builder: (_, c) => SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: c.maxHeight),
            child: Column(
              children: [
                _buildLocalPathCard(displayPath, hasParent: hasParent),
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Center(
                    child: Text(
                      emptyMessage,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: context.sr.textSecondary,
                        fontSize: 14,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final entries = _localFiles;
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: srPagePadding(context), // SQ-U26
      itemCount: entries.length + 1,
      itemBuilder: (context, index) => index == 0
          ? _buildLocalPathCard(displayPath, hasParent: hasParent)
          : _buildLocalEntry(entries[index - 1]),
    );
  }

  Widget _buildLocalPathCard(String displayPath, {required bool hasParent}) {
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 12, 12, 8),
      child: Column(
        children: [
          ListTile(
            leading: Icon(Icons.folder_open),
            title: const Text(
              '현재 위치',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            subtitle: Text(displayPath),
          ),
          if (hasParent) const Divider(height: 1),
          if (hasParent)
            ListTile(
              leading: Icon(Icons.arrow_upward_rounded),
              title: const Text('상위 폴더로 이동'),
              subtitle: Text(_localDisplayPath(_parentLocalPath!)),
              onTap: _selectionMode
                  ? null
                  : () => _loadLocalFiles(_parentLocalPath),
            ),
        ],
      ),
    );
  }

  Widget _buildLocalEntry(LocalFileEntry entity) {
    final name = entity.name;
    final modified = _modifiedFormat.format(entity.modified.toLocal());
    final isDirectory = entity.isDirectory;
    final isSelected = _selectedLocalFiles.containsKey(entity.path);

    if (isDirectory) {
      return ListTile(
        leading: Icon(
          Icons.folder_rounded,
          color: context.tone(SrTone.warning).foreground,
        ),
        title: Text(name, style: TextStyle(fontSize: 13)),
        subtitle: Text(
          '폴더  ·  $modified',
          style: TextStyle(
            fontSize: SrFontSize.caption,
            color: context.sr.textSecondary,
          ),
        ),
        trailing: Icon(Icons.chevron_right),
        onTap: _selectionMode ? null : () => _loadLocalFiles(entity.path),
      );
    }

    final sizeStr = formatFileSize(entity.size);
    return ListTile(
      selected: isSelected,
      selectedTileColor: Theme.of(context).colorScheme.primaryContainer,
      leading: Icon(
        _selectionMode && isSelected
            ? Icons.check_circle
            : fileIconForName(name),
        color: _selectionMode && isSelected
            ? Theme.of(context).colorScheme.primary
            : context.tone(SrTone.success).foreground,
      ),
      title: Text(name, style: TextStyle(fontSize: 13)),
      subtitle: Text(
        '$sizeStr  ·  $modified  ·  길게 눌러 선택',
        style: TextStyle(
          fontSize: SrFontSize.caption,
          color: context.sr.textSecondary,
        ),
      ),
      trailing: _selectionMode
          ? Icon(
              isSelected ? Icons.check_circle : Icons.radio_button_unchecked,
              color: isSelected
                  ? Theme.of(context).colorScheme.primary
                  : context.sr.textDisabled,
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: Icon(Icons.share_outlined, size: 22),
                  tooltip: '다른 앱으로 열기 / 공유',
                  onPressed: () => _shareLocalFile(entity),
                ),
                IconButton(
                  icon: Icon(
                    Icons.delete_outline,
                    color: Theme.of(context).colorScheme.error,
                  ),
                  // 파괴적 동작: 스크린리더 이름을 분명히(SQ-U20).
                  tooltip: '파일 삭제',
                  onPressed: () => _deleteLocalFile(entity),
                ),
              ],
            ),
      onTap: _selectionMode
          ? () => _toggleLocalSelection(entity)
          : () => _openLocalFile(entity),
      onLongPress: () => _toggleLocalSelection(entity),
    );
  }

  PreferredSizeWidget _buildStandaloneAppBar() {
    if (_selectionMode) {
      return AppBar(
        leading: IconButton(
          onPressed: _clearSelection,
          icon: Icon(Icons.close),
          tooltip: '선택 해제',
        ),
        title: Text('$_selectedCount개 선택됨'),
        actions: [
          IconButton(
            onPressed: _shareSelectedLocalFiles,
            tooltip: '공유',
            icon: Icon(Icons.share_outlined),
          ),
          IconButton(
            onPressed: _deleteSelectedLocalFiles,
            tooltip: '삭제',
            icon: Icon(Icons.delete_outline),
          ),
        ],
      );
    }
    return AppBar(title: const Text('파일 브라우저'));
  }

  Widget _buildStandalone() {
    return Scaffold(
      appBar: _buildStandaloneAppBar(),
      floatingActionButton: _selectionMode
          ? null
          : FloatingActionButton.extended(
              onPressed: !_exporting
                  ? _exportExcel
                  : _exportCancel!.isCancelled
                  ? null
                  : _cancelExport,
              tooltip: _exporting ? '내보내기 취소' : null,
              icon: _exporting
                  ? SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        value: _exportProgress?.fraction,
                        color: Theme.of(context).colorScheme.onPrimary,
                      ),
                    )
                  : Icon(Icons.file_download),
              label: Text(_exportLabel()),
            ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? _errorView(() => _loadLocalFiles(_currentLocalPath))
          : RefreshIndicator(
              onRefresh: () => _loadLocalFiles(_currentLocalPath),
              child: _buildStandaloneBody(),
            ),
    );
  }

  Widget _errorView(VoidCallback onRetry) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.error_outline,
            size: 48,
            color: Theme.of(context).colorScheme.error,
          ),
          const SizedBox(height: 12),
          Text(
            _error!,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            icon: Icon(Icons.refresh),
            label: const Text('다시 시도'),
            onPressed: onRetry,
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    _watchRefreshNonce(context);
    return _buildStandalone();
  }
}
