import 'dart:io';
import '../services/ios_video_download.dart';
import '../services/standalone_auth_service.dart';
import '../services/server_error_message.dart';
import '../services/official_ios_transport.dart';
import '../services/app_platform_capabilities.dart';
import '../services/safepeople_client_identity.dart';
import '../services/law_values.dart';
import '../utils/report_display_text.dart';
import '../services/attachment_policy.dart';
import '../services/attachment_cache.dart';
import 'dart:async';
import '../services/official_ios_failure.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';
import '../models/report.dart';
import '../services/fine_estimate.dart' as fine_estimate;
import '../providers/notification_history_provider.dart';
import '../providers/report_provider.dart';

import '../theme/sr_colors.dart';
import 'status_badge.dart';
import '../server_palette.dart';
import '../screens/report_list_screen.dart';
import '../services/review_prompt_service.dart';
import '../services/standalone_api_service.dart';
import '../models/app_mode.dart';
import '../screens/raw_detail_view_screen.dart';
import '../services/client_media_access.dart';
import '../services/client_compatibility.dart';
import '../services/local_db_service.dart';
import '../services/safepeople_api_service.dart';
import '../services/native_video_tokens.dart';
import '../theme/sr_tokens.dart';
import '../utils/format.dart';
import 'sr_snack_bar.dart';

Future<Map<String, String>?> _clientMediaHeaders(
  BuildContext context,
  String url,
) async {
  ReportProvider? p;
  try {
    p = context.read<ReportProvider>();
  } catch (_) {
    return null;
  }
  if (p.appMode != AppMode.server) return null;
  return ClientMediaAccess.headers(url, baseUrl: p.baseUrl, apiKey: p.apiKey);
}

/// 사진·동영상 요청 헤더: Client 는 PC 서버 매체 헤더, 그 밖에는 주소에 맞는 안전신문고 쿠키
/// (앱용 주소 → 앱용 세션 쿠키·UA, 포털 주소 → 포털 쿠키, 다음·카카오 지도 등 외부 → 없음; 2026-10-24 사용자 결정).
Future<Map<String, String>?> _mediaHeaders(
  BuildContext context,
  String url,
) async {
  final parsed = Uri.tryParse(url);
  if (parsed != null) SafepeopleClientIdentity.requireSupportedUri(parsed);
  final client = await _clientMediaHeaders(context, url);
  if (client != null) return client;
  final uri = Uri.tryParse(url);
  return uri == null ? null : SafepeopleApiService.officialFileHeaders(uri);
}

const _officialSafetyReportUrl = 'https://www.safetyreport.go.kr/';

Uri buildSafetyReportAppUri(String reportId) {
  return Uri(
    scheme: 'appsafetyreport',
    host: 'view',
    queryParameters: {
      'openpage': 'true',
      'c_no': reportId,
      'ext_path': 'M_MY_01_S0002.html',
      'mem_yn': 'Y',
    },
  );
}

void showReportDetailSheet(BuildContext context, Report report) {
  if (!report.detailLoaded) {
    unawaited(_showLoadedReportDetailSheet(context, report));
    return;
  }
  _showReportDetailSheetNow(context, report);
}

/// 목록용 열만 읽은 신고(SQ-P06)는 Standalone 로컬 DB 에서 한 건을 다시 읽어 상세를 연다.
/// 다시 읽지 못하면(Client 로 바뀐 뒤 보관된 결과 등) 받은 내용 그대로 연다.
Future<void> _showLoadedReportDetailSheet(
  BuildContext context,
  Report report,
) async {
  var full = report;
  try {
    final standalone =
        context.read<ReportProvider>().appMode == AppMode.standalone;
    if (standalone && report.id.isNotEmpty) {
      full = await LocalDbService.getReport(report.id) ?? report;
    }
  } catch (_) {}
  if (!context.mounted) return;
  _showReportDetailSheetNow(context, full);
}

void _showReportDetailSheetNow(BuildContext context, Report report) {
  final reportNumber = report.reportNumber.trim();
  if (reportNumber.isNotEmpty) {
    try {
      unawaited(
        context.read<NotificationHistoryProvider>().markReportRead(
          reportNumber,
        ),
      );
    } catch (_) {}
  }
  hideSrSnackInfo(context);
  var isDemo = false;
  try {
    isDemo = context.read<ReportProvider>().isStandaloneDemo;
  } catch (_) {}
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    // 전체 높이까지 끌어올려도 상태 표시줄 아래에서 멈춘다(SQ-U07).
    useSafeArea: true,
    builder: (_) => ReportDetailSheet(report: report),
  ).then((_) {
    // 최근에 받은 좋은 결과를 다 보고 닫은 직후가 스토어 별점 요청 시점(조건은 ReviewPromptService).
    unawaited(
      ReviewPromptService.maybeRequestAfterViewing(report, isDemo: isDemo),
    );
  });
}

class ReportDetailSheet extends StatefulWidget {
  final Report report;
  const ReportDetailSheet({super.key, required this.report});

  /// 첨부 동영상 컨트롤러 생성(테스트에서 가짜로 바꿔 끼운다).
  @visibleForTesting
  static void runVideoOwnerForTest(Future<void> Function() task) =>
      _VideoLoadQueue.run(task);

  @visibleForTesting
  static VideoPlayerController Function(Uri url) videoControllerFactory =
      VideoPlayerController.networkUrl;
  @visibleForTesting
  static VideoPlayerController Function(Uri url, Map<String, String> headers)
  videoWithHeadersControllerFactory = (url, headers) =>
      VideoPlayerController.networkUrl(url, httpHeaders: headers);

  @visibleForTesting
  static VideoPlayerController Function(File file) videoFileControllerFactory =
      VideoPlayerController.file;
  @visibleForTesting
  static http.Client Function()? iosVideoClientFactoryForTest;

  @visibleForTesting
  static http.Client Function()? externalClientFactoryForTest;
  @visibleForTesting
  static Future<OpenResult> Function(String path) externalFileOpener =
      OpenFilex.open;

  /// 테스트마다 동영상 불러오기 순서(정적 대기열)를 비운다. 이전 테스트의 가짜 시간 영역에 묶인
  /// 대기열 꼬리가 다음 테스트의 불러오기를 막지 않게 한다.
  @visibleForTesting
  static void resetVideoLoadQueue() => _VideoLoadQueue.reset();

  /// "원본 응답" 동작 표시 조건(명세 4절, 시험용 노출).
  /// Standalone 은 로컬 DB라 항상, Client 는 서버가 `raw_detail_v1` 을 알릴 때만.
  /// 구서버·신호 모름 상태에서는 숨긴다.
  @visibleForTesting
  static bool showRawDetailAction({
    required AppMode mode,
    required bool rawDetailSupported,
  }) {
    if (mode == AppMode.standalone) return true;
    return rawDetailSupported;
  }

  @override
  State<ReportDetailSheet> createState() => _ReportDetailSheetState();
}

class _ReportDetailSheetState extends State<ReportDetailSheet> {
  Report get report => widget.report;
  late SafepeopleVideoSession _videos = SafepeopleVideoSession(report.id);
  bool _externalVideoFailed = false;

  @override
  void didUpdateWidget(ReportDetailSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.report.id != report.id) {
      _videos.dispose();
      _videos = SafepeopleVideoSession(report.id);
      _externalVideoFailed = false;
    }
  }

  @override
  void dispose() {
    _videos.dispose();
    super.dispose();
  }

  Future<Uri> _videoUri(String url, {bool refresh = false}) {
    final uri = Uri.parse(url);
    SafepeopleClientIdentity.requireSupportedUri(uri);
    // Client 매체 경로는 공식 앱 API를 조회하지 않는다.
    if (context.read<ReportProvider?>()?.appMode == AppMode.server) {
      return Future.value(uri);
    }
    return _videos.resolve(uri, refresh: refresh);
  }

  String _ratingLabel() {
    final rating = report.rating;
    if (rating == null || rating <= 0) return '';
    return '★ $rating점';
  }

  /// 처리내용에서 전화번호 추출
  /// ☎/☏/📞 아이콘, 전화/Tel/TEL 키워드, 또는 한국 전화번호 형식 자체 감지
  String? _extractPhone(String text) {
    // 1순위: 전화 아이콘/키워드 뒤 번호
    final iconMatch = RegExp(
      r'(?:[☎☏📞]|전화\s*번호\s*[:：]?|[Tt][Ee][Ll]\s*[:：]?)\s*([0-9][0-9\-\s]{6,14}[0-9])',
    ).firstMatch(text);
    if (iconMatch != null) {
      return iconMatch.group(1)!.replaceAll(RegExp(r'[\s]'), '');
    }
    // 2순위: 한국 전화번호 형식 자체 (02-, 03x-, 04x-, 05x-, 07x-, 010-, 011-, 016-, 017-, 018-, 019-)
    final numMatch = RegExp(
      r'\b(0(?:2|[3-9]\d)[\-\s]\d{3,4}[\-\s]\d{4}|01[016789][\-\s]\d{3,4}[\-\s]\d{4})\b',
    ).firstMatch(text);
    if (numMatch != null) {
      return numMatch.group(1)!.replaceAll(RegExp(r'[\s]'), '');
    }
    return null;
  }

  Future<void> _openInSafetyApp(BuildContext context) async {
    if (report.id.isEmpty) {
      showSrSnack(context, '신고 ID 정보가 없습니다.');
      return;
    }
    final uri = buildSafetyReportAppUri(report.id);
    try {
      final launched = await launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
      );
      if (!launched && context.mounted) {
        showSrSnack(context, '안전신문고 앱이 설치되어 있지 않습니다.');
      }
    } catch (e) {
      if (context.mounted) {
        showSrSnack(context, '안전신문고 앱이 설치되어 있지 않습니다.');
      }
    }
  }

  Future<void> _openOfficialSource(BuildContext context) async {
    final uri = Uri.parse(_officialSafetyReportUrl);
    final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!launched && context.mounted) {
      showSrSnack(context, '공식 사이트를 열 수 없습니다.', kind: SrSnackKind.error);
    }
  }

  List<String> _splitUrls(String raw) {
    if (raw.isEmpty || raw == '6개월 초과') return [];
    return raw
        .split(RegExp(r'\n|%0A|%0a'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
  }

  bool _isVideo(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
    return path.endsWith('.mp4') ||
        path.endsWith('.mov') ||
        path.endsWith('.avi') ||
        path.endsWith('.webm') ||
        path.endsWith('.mkv');
  }

  bool _isImage(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
    return path.endsWith('.jpg') ||
        path.endsWith('.jpeg') ||
        path.endsWith('.png') ||
        path.endsWith('.gif') ||
        path.endsWith('.webp');
  }

  List<Widget> _attachmentWidgets(
    BuildContext context, {
    required List<String> imageUrls,
    required List<String> videoUrls,
    required List<String> otherFiles,
  }) => [
    // 인라인 이미지
    if (imageUrls.isNotEmpty) ...[
      const SizedBox(height: 12),
      _sectionLabel(context, '첨부 사진'),
      const SizedBox(height: 8),
      ...imageUrls.map(
        (url) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _RetryableImage(url: url),
              const SizedBox(height: 4),
              OutlinedButton.icon(
                icon: Icon(Icons.open_in_new, size: 14),
                label: const Text('다른 앱으로 열기', style: TextStyle(fontSize: 12)),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                ),
                onPressed: () => _openExternal(context, url),
              ),
            ],
          ),
        ),
      ),
    ],
    // 인라인 동영상
    if (videoUrls.isNotEmpty) ...[
      const SizedBox(height: 12),
      _sectionLabel(context, '첨부 동영상'),
      const SizedBox(height: 8),
      ...videoUrls.map(
        (url) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _VideoPlayer(
                key: ValueKey('video:${report.id}:$url'),
                url: url,
                resolveUri: ({bool refresh = false}) =>
                    _videoUri(url, refresh: refresh),
              ),
              const SizedBox(height: 4),
              OutlinedButton.icon(
                icon: Icon(Icons.open_in_new, size: 14),
                label: const Text('다른 앱으로 열기', style: TextStyle(fontSize: 12)),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                ),
                onPressed: () => _openExternal(context, url),
              ),
            ],
          ),
        ),
      ),
    ],
    // 기타 첨부파일 — 인라인 동영상 재생 시도
    if (otherFiles.isNotEmpty) ...[
      const SizedBox(height: 12),
      _sectionLabel(context, '첨부파일'),
      const SizedBox(height: 4),
      ...otherFiles.asMap().entries.map((e) {
        final url = e.value;
        final idx = e.key + 1;
        final fileName =
            Uri.tryParse(
              url,
            )?.pathSegments.where((s) => s.isNotEmpty).lastOrNull ??
            '첨부파일 $idx';
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: _VideoPlayer(
            key: ValueKey('file:${report.id}:$url'),
            url: url,
            resolveUri: ({bool refresh = false}) =>
                _videoUri(url, refresh: refresh),
            label: fileName,
          ),
        );
      }),
    ],
  ];

  @override
  Widget build(BuildContext context) {
    final labelWidth = _labelColumnWidth(context);
    // 법규 링크: 개별 저장 키 + lawExact(통계 막대와 같은 소속 판정). 법규 검색 v2 를 모르는 Client 서버에는
    // 예전처럼 저장 원문 값 하나(서버가 저장값 완전 일치로 찾는다). Provider 가 없는 단독 위젯은 개별 키.
    final lawKeys =
        context.read<ReportProvider?>()?.lawKeySearchSupported ?? true;
    final expired = attachmentsExpired(report.date);
    final photos = expired ? <String>[] : _splitUrls(report.attachedPhotos);
    final files = expired ? <String>[] : _splitUrls(report.attachedFiles);
    final mapUrls = expired ? <String>[] : _splitUrls(report.mapImage);

    // 지도 이미지 → imageUrls 맨 앞에 추가
    final imageUrls = <String>[];
    for (final u in mapUrls) {
      if (!imageUrls.contains(u)) imageUrls.add(u);
    }
    // 첨부사진: 확장자와 무관하게 모두 이미지로 취급 (사진 컬럼이므로)
    // 단, 동영상 확장자가 명확한 경우엔 videoUrls로 분류
    final videoUrls = <String>[];
    for (final u in photos) {
      if (_isVideo(u)) {
        if (!videoUrls.contains(u)) videoUrls.add(u);
      } else {
        if (!imageUrls.contains(u)) imageUrls.add(u);
      }
    }
    // 파일 중 이미지/동영상/기타 분류
    for (final u in files) {
      if (_isImage(u) && !imageUrls.contains(u)) {
        imageUrls.add(u);
      } else if (_isVideo(u) && !videoUrls.contains(u)) {
        videoUrls.add(u);
      }
    }
    final otherFiles = files
        .where((u) => !_isImage(u) && !_isVideo(u))
        .toList();

    final originalUrls = {...imageUrls, ...videoUrls, ...otherFiles};
    final supplementImages = <String>[];
    final supplementVideos = <String>[];
    final supplementOthers = <String>[];
    void addSupplement(String url, {bool photo = false}) {
      if (!originalUrls.add(url)) return;
      if (_isVideo(url)) {
        supplementVideos.add(url);
      } else if (photo || _isImage(url)) {
        supplementImages.add(url);
      } else {
        supplementOthers.add(url);
      }
    }

    if (!expired) {
      for (final url in _splitUrls(report.supplementPhotos)) {
        addSupplement(url, photo: true);
      }
      for (final url in _splitUrls(report.supplementFiles)) {
        addSupplement(url);
      }
    }

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      maxChildSize: 0.95,
      minChildSize: 0.3,
      // 손잡이는 테마(showDragHandle)가 그린다(SQ-U07).
      builder: (_, sc) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: ListView(
          controller: sc,
          children: [
            // 신고명 + 상태칩
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    reportDisplayText(report.name),
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                if (report.status.isNotEmpty) ...[
                  const SizedBox(width: 10),
                  // 대비 보정 배지(SQ-U13): 원색 글자 + 옅은 배경은 일부수용 등에서 AA 미달이었다.
                  StatusBadge.status(report.status, fontSize: 12),
                ],
              ],
            ),
            const Divider(height: 24),
            // 상세 필드
            if (report.reportNumber.isNotEmpty)
              _field(
                context,
                labelWidth,
                Icons.tag,
                '신고번호',
                report.reportNumber,
              ),
            if (report.id.isNotEmpty)
              _field(
                context,
                labelWidth,
                Icons.fingerprint,
                '내부 ID',
                report.id,
              ),
            if (report.date.isNotEmpty)
              _field(
                context,
                labelWidth,
                Icons.calendar_today,
                '신고일',
                report.date,
              ),
            if (report.responseDate.isNotEmpty)
              _field(
                context,
                labelWidth,
                Icons.check_circle_outline,
                '답변일',
                report.responseDate,
              ),
            if (report.agency.isNotEmpty)
              _field(
                context,
                labelWidth,
                Icons.business,
                '처리기관',
                report.agency,
              ),
            if (report.manager.isNotEmpty)
              _linkField(
                context,
                labelWidth,
                Icons.person_outline,
                '담당자',
                report.manager,
                ReportFilter(manager: report.manager),
              ),
            if (report.fineInfo.isNotEmpty) _fineField(context, labelWidth),
            if (report.penaltyPoints.isNotEmpty)
              _field(
                context,
                labelWidth,
                Icons.warning_amber_outlined,
                '벌점',
                report.penaltyPoints,
              ),
            if (report.carNumber.isNotEmpty)
              _linkField(
                context,
                labelWidth,
                Icons.directions_car,
                '차량번호',
                report.carNumber,
                ReportFilter(carNumber: report.carNumber),
              ),
            for (final law in lawLinkValues(report.law, keyed: lawKeys))
              _linkField(
                context,
                labelWidth,
                Icons.gavel_outlined,
                '위반법규',
                law,
                ReportFilter(law: law, lawExact: lawKeys),
              ),
            if (report.location.isNotEmpty)
              _linkField(
                context,
                labelWidth,
                Icons.location_on_outlined,
                '위반장소',
                report.location,
                ReportFilter(location: report.location),
              ),
            if (report.occurrenceDate.isNotEmpty)
              _field(
                context,
                labelWidth,
                Icons.event_outlined,
                '발생일자',
                report.occurrenceDate +
                    (report.occurrenceTime.isNotEmpty
                        ? '  ${report.occurrenceTime}'
                        : ''),
              ),
            if (_ratingLabel().isNotEmpty)
              _field(
                context,
                labelWidth,
                Icons.star_outline,
                '별점',
                _ratingLabel(),
              ),
            if (report.ratingCause.isNotEmpty)
              _field(
                context,
                labelWidth,
                Icons.comment_outlined,
                '별점사유',
                report.ratingCause,
              ),
            if (report.reportContent.isNotEmpty) ...[
              const Divider(height: 20),
              _textBlock(context, '신고내용', report.reportContent),
            ],
            if (report.supplementCount > 0 ||
                report.supplementRequester.isNotEmpty ||
                report.supplementRequestedAt.isNotEmpty ||
                report.supplementCompletedAt.isNotEmpty ||
                report.supplementRequest.isNotEmpty ||
                report.supplementOpinion.isNotEmpty) ...[
              const SizedBox(height: 12),
              _SupplementSection(report: report),
            ],
            if (report.processContent.isNotEmpty) ...[
              const SizedBox(height: 8),
              _textBlock(context, '처리내용', report.processContent),
              Builder(
                builder: (ctx) {
                  final phone = _extractPhone(report.processContent);
                  if (phone == null) return const SizedBox.shrink();
                  return Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: OutlinedButton.icon(
                      icon: Icon(Icons.phone, size: 16),
                      label: Text('전화걸기  $phone'),
                      onPressed: () async {
                        final uri = Uri.parse('tel:$phone');
                        if (await canLaunchUrl(uri)) {
                          await launchUrl(uri);
                        }
                      },
                    ),
                  );
                },
              ),
            ],
            ..._attachmentWidgets(
              context,
              imageUrls: imageUrls,
              videoUrls: videoUrls,
              otherFiles: otherFiles,
            ),
            if (supplementImages.isNotEmpty ||
                supplementVideos.isNotEmpty ||
                supplementOthers.isNotEmpty) ...[
              const Divider(height: 24),
              _sectionLabel(context, '보완 때 추가한 자료'),
              ..._attachmentWidgets(
                context,
                imageUrls: supplementImages,
                videoUrls: supplementVideos,
                otherFiles: supplementOthers,
              ),
            ],
            const SizedBox(height: 20),
            // 안전신문고 앱으로 이동
            FilledButton.icon(
              icon: Icon(Icons.open_in_new, size: 18),
              label: const Text('안전신문고 앱에서 보기'),
              onPressed: () => _openInSafetyApp(context),
            ),
            const SizedBox(height: 4),
            Text(
              '안전신문고 앱이 설치되어 있고 로그인된 상태여야 합니다.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: SrFontSize.caption,
                color: context.sr.textSecondary,
              ),
            ),
            const SizedBox(height: 12),
            _RawDetailAction(report: report),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: context.sr.surfaceAlt,
                borderRadius: BorderRadius.circular(SrRadius.lg),
                border: Border.all(color: context.sr.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '정부 정보 원문 출처',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 6),
                  const SelectableText(
                    _officialSafetyReportUrl,
                    style: TextStyle(fontSize: 12.5, height: 1.4),
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      icon: Icon(Icons.open_in_browser, size: 16),
                      label: const Text('안전신문고 공식 사이트 열기'),
                      onPressed: () => _openOfficialSource(context),
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    '이 앱은 안전신문고의 공식 앱이 아니며 행정안전부 또는 정부기관을 대표하지 않습니다.',
                    style: TextStyle(fontSize: 12.5, height: 1.45),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    '안전신문고 데이터를 사용자의 편의를 위해 조회·정리해 보여주는 비공식 도구입니다.',
                    style: TextStyle(fontSize: 12.5, height: 1.45),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    '원문 확인과 실제 민원 처리는 안전신문고 공식 서비스에서 진행해 주세요.',
                    style: TextStyle(fontSize: 12.5, height: 1.45),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 파일을 캐시에 다운로드한 뒤 Android ACTION_VIEW로 다른 앱에 전달
  Future<void> _openExternal(BuildContext context, String url) async {
    var uri = Uri.tryParse(url);
    if (uri == null) return;
    final isVideo = NativeVideoTokens.isVideo(uri);

    showSrSnack(context, '파일 불러오는 중...', duration: const Duration(seconds: 10));

    try {
      SafepeopleClientIdentity.requireSupportedUri(uri);
      final provider = context.read<ReportProvider>();
      final epoch = provider.datasetEpoch;
      final scope =
          '${provider.appMode}:${provider.baseUrl}:$epoch:${provider.dataRevision}';
      if (isVideo) {
        uri = await _videoUri(url, refresh: _externalVideoFailed);
        if (!context.mounted || provider.datasetEpoch != epoch) return;
      }
      final clientHeaders = await _clientMediaHeaders(context, url);
      final headers =
          clientHeaders ?? await SafepeopleApiService.officialFileHeaders(uri);
      final dir = await getTemporaryDirectory();
      final file = await AttachmentCache.fetch(
        root: dir,
        uri: uri,
        scope: scope,
        headers: headers,
        clientFactory: ReportDetailSheet.externalClientFactoryForTest,
        isCancelled: () => !context.mounted || provider.datasetEpoch != epoch,
        onStatus: (status) {
          if (status == 409 &&
              clientHeaders != null &&
              context.mounted &&
              provider.datasetEpoch == epoch) {
            ClientCompatibility.reject(
              provider.baseUrl,
              provider.apiKey,
              '앱을 최신 버전으로 업데이트해 주세요.',
            );
          }
        },
      );

      if (context.mounted) {
        hideSrSnackInfo(context);
      }

      _externalVideoFailed = false;
      final result = await ReportDetailSheet.externalFileOpener(file.path);
      if (result.type != ResultType.done && context.mounted) {
        showSrSnack(
          context,
          '열 수 있는 앱이 없습니다: ${result.message}',
          kind: SrSnackKind.error,
        );
      }
    } catch (error) {
      if (isVideo) _externalVideoFailed = true;
      if (context.mounted) {
        hideSrSnackInfo(context);
        // 네트워크 예외에는 일시적인 영상 자격 주소가 포함될 수 있다.
        showSrSnack(
          context,
          // 아이폰의 공식 연결 실패는 종류별로 정해진 안내를 그대로 보인다(주소·토큰이 섞일 수 있는
          // 오류 원문은 쓰지 않는다). Android와 그 밖의 오류는 기존 문구다.
          isOfficialIosFailure(error)
              ? officialFailureMessage(error, fallback: '')
              : '파일을 열지 못했습니다. 다시 시도해 주세요.',
          kind: SrSnackKind.error,
        );
      }
    }
  }

  Widget _sectionLabel(BuildContext context, String text) => Text(
    text,
    style: TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.bold,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
  );

  Widget _textBlock(BuildContext context, String label, String value) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.bold,
            color: context.sr.textSecondary,
          ),
        ),
        const SizedBox(height: 6),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: context.sr.surfaceAlt,
            borderRadius: BorderRadius.circular(SrRadius.md),
            border: Border.all(color: context.sr.border),
          ),
          child: SelectableText(
            reportDisplayText(value),
            style: TextStyle(
              fontSize: 13,
              height: 1.6,
              color: scheme.onSurface,
            ),
          ),
        ),
      ],
    );
  }

  /// 상세 필드 라벨(가장 긴 것 기준으로 라벨 열 폭을 정한다).
  static const _fieldLabels = [
    '신고번호',
    '내부 ID',
    '신고일',
    '답변일',
    '처리기관',
    '담당자',
    '과태료/범칙금',
    '벌점',
    '차량번호',
    '위반법규',
    '위반장소',
    '발생일자',
    '별점',
    '별점사유',
  ];
  static const _labelFontSize = 13.0;

  /// 라벨 열 폭: 현재 글자 배율로 가장 긴 라벨을 잰 폭(SQ-U12). 고정 82 는 "과태료/범칙금"이
  /// 값에 붙고 큰 글자에서 꺾였다. 너무 넓으면 [_DetailFieldRow] 가 라벨을 값 위로 올린다.
  double _labelColumnWidth(BuildContext context) {
    final style = DefaultTextStyle.of(
      context,
    ).style.merge(const TextStyle(fontSize: _labelFontSize));
    final scaler = MediaQuery.textScalerOf(context);
    var widest = 0.0;
    for (final label in _fieldLabels) {
      final painter = TextPainter(
        text: TextSpan(text: label, style: style),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      if (painter.width > widest) widest = painter.width;
      painter.dispose();
    }
    return widest.ceilToDouble() + 1;
  }

  Widget _field(
    BuildContext context,
    double labelWidth,
    IconData icon,
    String label,
    String value, {
    String? original,
  }) {
    return _DetailFieldRow(
      icon: icon,
      label: label,
      labelWidth: labelWidth,
      value: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            reportDisplayText(value),
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
          ),
          if (original != null)
            Text(
              '원문: ${reportDisplayText(original)}',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }

  /// "과태료/범칙금" 줄. 금액 없이 "과태료"만 있으면 법정 최저 기준 추정을 흐린 보조 표기로 더한다
  /// (row-estimate, 2026-10-12). 대상 판정·계산은 [fine_estimate.estimateForReport] 를 그대로 쓴다
  /// (통계·커뮤니티 payload 와 같은 함수). 확정 원문([Report.fineInfo])은 그대로 첫 줄에 두고 섞지 않는다.
  /// 다른 상세 줄과 같은 [_DetailFieldRow] 를 쓰므로 34dp 최소 높이·세로 가운데 배치가 유지된다.
  Widget _fineField(BuildContext context, double labelWidth) {
    final corrected = fine_estimate.correctedFineText(
      report.fineInfo,
      fine_estimate.fineRecordForReport(report),
    );
    final display = corrected ?? report.fineInfo;
    final original = corrected == null
        ? null
        : report.fineInfo.replaceFirst(RegExp(r'^과태료[:\s]*'), '');
    final est = fine_estimate.estimateForReport(report);
    if (est == null) {
      return _field(
        context,
        labelWidth,
        Icons.monetization_on_outlined,
        '과태료/범칙금',
        display,
        original: original,
      );
    }
    final sr = context.sr;
    final amountText = formatWon(est['amount'] as int);
    final basisText = '법정 최저 기준 · ${est['basis']}';
    return _DetailFieldRow(
      icon: Icons.monetization_on_outlined,
      label: '과태료/범칙금',
      labelWidth: labelWidth,
      value: Semantics(
        label: '$display, 추정 금액 $amountText, $basisText',
        excludeSemantics: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              display,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
            ),
            if (original != null)
              Text(
                '원문: $original',
                style: TextStyle(fontSize: 12, color: sr.textSecondary),
              ),
            const SizedBox(height: 2),
            Text(
              '추정 $amountText',
              style: TextStyle(
                fontSize: 13,
                fontStyle: FontStyle.italic,
                color: sr.textSecondary,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              basisText,
              style: TextStyle(
                fontSize: SrFontSize.caption,
                color: sr.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 신고 카테고리(traffic/parking/safety/living/other, 2026-10-11 5분류)에 맞는
  /// 신고리스트 탭으로 특정 필드 값을 검색 조건으로 넘겨 이동.
  Widget _linkField(
    BuildContext context,
    double labelWidth,
    IconData icon,
    String label,
    String value,
    ReportFilter filter,
  ) {
    final color = Theme.of(context).colorScheme.primary;
    // 일반 줄과 같은 촘촘한 높이이며 행 전체 너비를 누를 수 있다.
    return InkWell(
      borderRadius: BorderRadius.circular(SrRadius.md),
      onTap: () => _navigateToFiltered(context, filter, value),
      child: _DetailFieldRow(
        icon: icon,
        label: label,
        labelWidth: labelWidth,
        value: Text(
          reportDisplayText(value),
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w500,
            color: color,
            decoration: TextDecoration.underline,
            decorationColor: color.withValues(alpha: 0.5),
          ),
        ),
        trailing: Icon(
          Icons.chevron_right,
          size: 16,
          color: color.withValues(alpha: 0.6),
        ),
      ),
    );
  }

  Future<void> _navigateToFiltered(
    BuildContext context,
    ReportFilter filter,
    String value,
  ) async {
    final navigator = Navigator.of(context);
    final provider = context.read<ReportProvider>();
    final category = await provider.categoryForNavigation(report);
    if (!context.mounted) return;
    if (category == null) {
      showSrSnack(context, '신고 카테고리 정보를 찾지 못했습니다.', kind: SrSnackKind.error);
      return;
    }

    final tabIndex = provider.categoryToTabIndex(category);
    navigator.pop(); // close bottom sheet
    // SQ-U02: 공용 필터(하단 신고내역 탭)를 바꾸지 않고 이 화면만의 조건으로 연다.
    pushReportDrillDown(
      navigator,
      filter: filter,
      title: '$value · 신고',
      initialTabIndex: tabIndex,
    );
  }
}

/// 신고 상세 시트의 "원본 응답" 동작(명세 4절).
/// capability 구독은 이 위젯의 build 에서 한다 — 설정 응답 뒤에도 열린 시트가
/// 그대로 갱신된다(read 로 읽으면 응답 전 열린 시트는 다시 열 때까지 숨겨진다).
class _RawDetailAction extends StatelessWidget {
  final Report report;

  const _RawDetailAction({required this.report});

  @override
  Widget build(BuildContext context) {
    final visible = context.select<ReportProvider?, bool>(
      (p) =>
          p != null &&
          ReportDetailSheet.showRawDetailAction(
            mode: p.appMode,
            rawDetailSupported: p.rawDetailSupported,
          ),
    );
    if (!visible) return const SizedBox.shrink();
    return Column(
      children: [
        SizedBox(
          width: double.infinity,
          child: Semantics(
            button: true,
            label: '원본 응답 보기',
            child: OutlinedButton.icon(
              icon: Icon(Icons.data_object, size: 18),
              label: const Text('원본 응답'),
              onPressed: report.id.isEmpty
                  ? null
                  : () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) =>
                            RawDetailViewScreen(reportId: report.id),
                      ),
                    ),
            ),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '신고자 정보를 뺀 원본 내용을 보여 줍니다.',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: SrFontSize.caption,
            color: context.sr.textSecondary,
          ),
        ),
        const SizedBox(height: 12),
      ],
    );
  }
}

/// 아이콘 · 라벨 · 값 한 줄. 라벨 열은 [labelWidth] 로 맞추고, 그 폭이 줄 폭의 40%를 넘으면
/// (좁은 화면·큰 글자) 라벨을 값 위로 올린다(SQ-U12).
class _DetailFieldRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final double labelWidth;
  final Widget value;
  final Widget? trailing;

  const _DetailFieldRow({
    required this.icon,
    required this.label,
    required this.labelWidth,
    required this.value,
    this.trailing,
  });

  static const _gap = 12.0;

  @override
  Widget build(BuildContext context) {
    final labelText = Text(
      label,
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: _ReportDetailSheetState._labelFontSize,
        color: context.sr.textSecondary,
      ),
    );
    // 줄 사이 여백 없이 같은 높이를 쓰고, 긴 값은 같은 내부 여백으로 늘어난다.
    return Container(
      constraints: const BoxConstraints(minHeight: 34),
      alignment: Alignment.centerLeft,
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final stacked = labelWidth > constraints.maxWidth * 0.4;
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 16, color: context.sr.textSecondary),
              const SizedBox(width: 8),
              if (stacked)
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [labelText, const SizedBox(height: 2), value],
                  ),
                )
              else ...[
                SizedBox(width: labelWidth, child: labelText),
                const SizedBox(width: _gap),
                Expanded(child: value),
              ],
              ?trailing,
            ],
          );
        },
      ),
    );
  }
}

/// 동영상 조작 버튼의 터치 영역(SQ-U20). 아이콘은 22 그대로, 누르는 칸은 48dp.
const _kVideoButtonConstraints = BoxConstraints(
  minWidth: kMinInteractiveDimension,
  minHeight: kMinInteractiveDimension,
);

// ──────────────────────────────────────────────────────────────
class _FullscreenVideoPage extends StatefulWidget {
  final VideoPlayerController controller;
  const _FullscreenVideoPage({required this.controller});

  @override
  State<_FullscreenVideoPage> createState() => _FullscreenVideoPageState();
}

class _FullscreenVideoPageState extends State<_FullscreenVideoPage> {
  bool _seeking = false;
  bool _wasPlaying = false;
  Duration _seekPosition = Duration.zero;
  bool _showControls = true;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    // Android 15+ 에서는 immersive 계열이 display cutout deprecated 경고를
    // 유발할 수 있어 edge-to-edge 유지 상태에서 전체화면을 구성한다.
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _scheduleHide();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    // 빈 목록 = 시스템 기본(자동 회전 설정을 따른다). portraitUp 으로 묶으면 앱을 다시 켤 때까지
    // 가로 회전이 되지 않았다(SQ-U14).
    SystemChrome.setPreferredOrientations(const []);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && widget.controller.value.isPlaying) {
        setState(() => _showControls = false);
      }
    });
  }

  void _onVideoTap() {
    if (!_showControls) {
      setState(() => _showControls = true);
      if (widget.controller.value.isPlaying) _scheduleHide();
    } else {
      if (widget.controller.value.isPlaying) {
        widget.controller.pause();
        _hideTimer?.cancel();
        setState(() => _showControls = true);
      } else {
        widget.controller.play();
        _scheduleHide();
        setState(() {});
      }
    }
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    // 동영상 전체 화면은 테마와 무관하게 검은 바탕 + 흰 조작부로 고정한다(의미색 토큰 대상 아님, SQ-U23).
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // 영상 — GestureDetector는 탭으로 컨트롤 토글/재생
          Positioned.fill(
            // 화면 전체가 누르는 영역이므로 스크린리더 이름을 준다(SQ-U20).
            child: Semantics(
              label: '동영상 화면',
              hint: '조작 막대 표시, 재생 또는 일시정지',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _onVideoTap,
                child: Center(
                  child: AspectRatio(
                    aspectRatio: widget.controller.value.aspectRatio,
                    child: VideoPlayer(widget.controller),
                  ),
                ),
              ),
            ),
          ),
          // 하단 컨트롤 바 — 재생 중 자동 숨김
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: AnimatedOpacity(
              opacity: _showControls ? 1.0 : 0.0,
              duration: const Duration(milliseconds: 200),
              child: IgnorePointer(
                ignoring: !_showControls,
                child: ValueListenableBuilder<VideoPlayerValue>(
                  valueListenable: widget.controller,
                  builder: (_, value, _) {
                    final pos = _seeking ? _seekPosition : value.position;
                    final dur = value.duration;
                    final maxMs = dur.inMilliseconds > 0
                        ? dur.inMilliseconds.toDouble()
                        : 1.0;
                    final posMs = pos.inMilliseconds.toDouble().clamp(
                      0.0,
                      maxMs,
                    );
                    return Container(
                      color: Colors.black54,
                      // 가로 전체화면에서 노치·3버튼 내비 아래로 조작 막대가 들어가지 않게 한다(SQ-U14).
                      child: SafeArea(
                        top: false,
                        minimum: const EdgeInsets.only(
                          left: 4,
                          right: 4,
                          bottom: 2,
                        ),
                        child: Row(
                          children: [
                            // 재생/일시정지
                            IconButton(
                              tooltip: value.isPlaying ? '일시정지' : '재생',
                              padding: EdgeInsets.zero,
                              constraints: _kVideoButtonConstraints,
                              icon: Icon(
                                value.isPlaying
                                    ? Icons.pause
                                    : Icons.play_arrow,
                                color: Colors.white,
                                size: 22,
                              ),
                              onPressed: () {
                                if (value.isPlaying) {
                                  widget.controller.pause();
                                  _hideTimer?.cancel();
                                  setState(() => _showControls = true);
                                } else {
                                  widget.controller.play();
                                  _scheduleHide();
                                  setState(() {});
                                }
                              },
                            ),
                            Text(
                              _fmt(pos),
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: SrFontSize.caption,
                              ),
                            ),
                            Expanded(
                              child: SliderTheme(
                                data: SliderTheme.of(context).copyWith(
                                  thumbShape: const RoundSliderThumbShape(
                                    enabledThumbRadius: 6,
                                  ),
                                  overlayShape: const RoundSliderOverlayShape(
                                    overlayRadius: 12,
                                  ),
                                  trackHeight: 2,
                                  activeTrackColor: Colors.white,
                                  inactiveTrackColor: Colors.white30,
                                  thumbColor: Colors.white,
                                  overlayColor: Colors.white24,
                                ),
                                child: Slider(
                                  value: posMs,
                                  min: 0,
                                  max: maxMs,
                                  onChangeStart: (_) {
                                    _wasPlaying = value.isPlaying;
                                    if (_wasPlaying) widget.controller.pause();
                                    setState(() {
                                      _seeking = true;
                                      _seekPosition = pos;
                                    });
                                  },
                                  onChanged: (v) => setState(
                                    () => _seekPosition = Duration(
                                      milliseconds: v.toInt(),
                                    ),
                                  ),
                                  onChangeEnd: (v) {
                                    widget.controller.seekTo(
                                      Duration(milliseconds: v.toInt()),
                                    );
                                    if (_wasPlaying) widget.controller.play();
                                    setState(() => _seeking = false);
                                  },
                                ),
                              ),
                            ),
                            Text(
                              _fmt(dur),
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: SrFontSize.caption,
                              ),
                            ),
                            // 축소 버튼 (우측)
                            IconButton(
                              tooltip: '전체화면 닫기',
                              padding: EdgeInsets.zero,
                              constraints: _kVideoButtonConstraints,
                              icon: Icon(
                                Icons.fullscreen_exit,
                                color: Colors.white,
                                size: 22,
                              ),
                              onPressed: () => Navigator.pop(context),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ──────────────────────────────────────────────────────────────
/// 로드 실패 시 2초 후 자동 1회 재시도하는 이미지 위젯
/// 첨부 사진 디코딩 크기(물리 픽셀): (폭, 최대 높이). ResizeImagePolicy.fit 으로 비율을 유지해 이 상자 안에 맞춘다(확대 없음).
/// 폭은 화면 폭 × 픽셀 비율(최대 4096), 높이는 화면 높이 × 픽셀 비율 × 4(최대 8192).
@visibleForTesting
(int, int) photoDecodeSize({
  required double logicalWidth,
  required double screenHeight,
  required double devicePixelRatio,
}) {
  final dpr = devicePixelRatio > 0 ? devicePixelRatio : 1.0;
  final width = (logicalWidth * dpr).round().clamp(1, 4096);
  final height = (screenHeight * dpr * 4).round().clamp(1, 8192);
  return (width, height);
}

class _RetryableImage extends StatefulWidget {
  final String url;
  const _RetryableImage({required this.url});

  @override
  State<_RetryableImage> createState() => _RetryableImageState();
}

class _RetryableImageState extends State<_RetryableImage> {
  static const _maxAutoRetry = 5;
  static const _retryDelay = Duration(seconds: 1);

  int _attempt = 0;
  bool _failed = false; // 최종 실패 (수동 버튼 표시)
  bool _retrying = false; // 재시도 대기 중 (스피너 표시)
  Timer? _retryTimer;
  Map<String, String>? _headers;
  bool _headersReady = false;
  String? _supportWait;
  bool _authRetried = false;
  Uint8List? _officialBytes;
  OfficialIosClient? _iosImageClient;

  @override
  void initState() {
    super.initState();
    _prepareHeaders();
  }

  Future<void> _prepareHeaders() async {
    _supportWait = null;
    final generation = StandaloneAuthService.operationGeneration;
    final connectionGeneration =
        SafepeopleClientIdentity.iosConnectionGeneration;
    try {
      _headers = await _mediaHeaders(context, widget.url);
      final uri = Uri.parse(widget.url);
      if (isIosApp &&
          [
            'm.safetyreport.go.kr',
            'www.safetyreport.go.kr',
          ].contains(uri.host)) {
        if (!mounted) return;
        final scope = await StandaloneAuthService.nativeCredentials();
        if (!mounted) return;
        if (generation != StandaloneAuthService.operationGeneration ||
            connectionGeneration !=
                SafepeopleClientIdentity.iosConnectionGeneration) {
          throw const OfficialIosTransportException('cancelled');
        }
        if (scope != null) await StandaloneAuthService.checkNativeScope(scope);
        if (!mounted) return;
        final client = OfficialIosClient(limit: 0x7fffffffffffffff);
        _iosImageClient = client;
        Object? primary;
        try {
          final response = SafepeopleApiService.isNativeFileUri(uri)
              ? await SafepeopleApiService.openAttachment(uri, client)
              : await client
                    .send(
                      http.Request('GET', uri)
                        ..followRedirects = false
                        ..headers.addAll(_headers ?? {}),
                    )
                    .timeout(const Duration(seconds: 20));
          if (response.statusCode != 200) {
            throw NetworkImageLoadException(
              statusCode: response.statusCode,
              uri: uri,
            );
          }
          final bytes = await response.stream.toBytes().timeout(
            const Duration(seconds: 20),
          );
          if (scope != null) {
            await StandaloneAuthService.checkNativeScope(scope);
          }
          SafepeopleClientIdentity.requireSupportedUri(uri);
          if (!mounted) return;
          _officialBytes = bytes;
        } on TimeoutException {
          primary = const OfficialIosTransportException('timeout');
          await awaitOfficialIosCleanup(
            () => client.closeAndWait(timeout: true),
            primary: primary,
          );
          throw const OfficialIosTransportException('timeout');
        } catch (error) {
          primary = error;
          rethrow;
        } finally {
          try {
            await awaitOfficialIosCleanup(
              () => client.closeAndWait(),
              primary: primary,
            );
          } finally {
            _iosImageClient = null;
          }
        }
      }
      _authRetried = false; // 첫 요청은 저장 쿠키로, 401/403 이면 세션을 새로 받아 한 번 더 읽는다.
      if (mounted) setState(() => _headersReady = true);
    } catch (error) {
      _setFailure(error);
    }
  }

  /// 사진을 끝내 못 불러온 상태로 바꾼다. 준비·인증 재조회 두 경로가 같은 곳을 지나
  /// 아이폰의 정해진 안내(`_supportWait`)가 어느 경로에서도 사라지지 않는다.
  void _setFailure(Object error) {
    if (!mounted) return;
    setState(() {
      if (error is OfficialIosIdentityPending) _supportWait = error.message;
      if (isIosApp && error is UserFacingError) {
        _supportWait = error.userMessage;
      }
      _failed = true;
      _retrying = false;
      _headersReady = true;
    });
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _iosImageClient?.close();
    super.dispose();
  }

  Future<void> _onError(Object error) async {
    if (!mounted || _retrying || _failed) return;
    final host = Uri.tryParse(widget.url)?.host ?? '';
    if (error is NetworkImageLoadException &&
        (error.statusCode == 401 || error.statusCode == 403) &&
        (host == 'safetyreport.go.kr' ||
            host.endsWith('.safetyreport.go.kr')) &&
        !_authRetried) {
      _authRetried = true;
      setState(() => _retrying = true);
      try {
        final response = await StandaloneApiService.fetchOfficialAttachment(
          Uri.parse(widget.url),
        );
        if (!mounted) return;
        if (response.statusCode == 200) {
          setState(() {
            _officialBytes = response.bodyBytes;
            _attempt++;
            _retrying = false;
          });
          return;
        }
      } catch (error) {
        // 아이폰의 공식 연결 실패는 원래의 401/403으로 덮지 않고 그 안내를 보이며 멈춘다(재시도 없음).
        if (isOfficialIosFailure(error)) {
          _setFailure(error);
          return;
        }
      }
      if (!mounted) return;
      _retrying = false;
    }
    if (error is NetworkImageLoadException &&
        (error.statusCode == 409 ||
            error.statusCode == 401 ||
            error.statusCode == 403)) {
      if (error.statusCode == 409 &&
          _headers?.containsKey('X-SafetyReport-Protocol') == true) {
        final p = context.read<ReportProvider>();
        ClientCompatibility.block(p.baseUrl, p.apiKey, '앱을 최신 버전으로 업데이트해 주세요.');
      }
      setState(() {
        _failed = true;
        _retrying = false;
      });
      return;
    }
    if (_attempt < _maxAutoRetry) {
      setState(() => _retrying = true);
      _retryTimer = Timer(_retryDelay, () {
        if (!mounted) return;
        setState(() {
          _attempt++;
          _retrying = false;
        });
      });
    } else {
      setState(() {
        _failed = true;
        _retrying = false;
      });
    }
  }

  void _manualRetry() {
    if (!mounted) return;
    setState(() {
      _attempt++;
      _failed = false;
      _retrying = false;
      _headersReady = false;
      _officialBytes = null;
    });
    _prepareHeaders();
  }

  @override
  Widget build(BuildContext context) {
    if (!_headersReady) {
      return const SizedBox(
        height: 160,
        child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }
    if (_failed) {
      return Container(
        height: _supportWait == null ? 80 : null,
        constraints: _supportWait == null
            ? null
            : const BoxConstraints(minHeight: 120),
        decoration: BoxDecoration(
          color: context.sr.surfaceAlt,
          borderRadius: BorderRadius.circular(SrRadius.md),
        ),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.broken_image_outlined,
                color: context.sr.textSecondary,
              ),
              if (_supportWait != null) Text(_supportWait!),
              TextButton(
                onPressed: _manualRetry,
                child: const Text('다시 시도', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
      );
    }

    // 원본 해상도(카메라 사진 4000×3000 ≈ 48MB)로 디코딩하지 않는다: 표시 폭 × 기기 픽셀 비율로 줄여 디코딩하고,
    // 세로로 아주 긴 이미지는 화면 높이의 4배를 넘지 않게 비율을 유지해 줄인다. 원본은 '다른 앱으로 열기'로 본다.
    final media = MediaQuery.of(context);
    final (decodeWidth, decodeMaxHeight) = photoDecodeSize(
      logicalWidth: media.size.width,
      screenHeight: media.size.height,
      devicePixelRatio: media.devicePixelRatio,
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(SrRadius.md),
      child: Image(
        image: ResizeImage(
          _officialBytes != null
              ? MemoryImage(_officialBytes!)
              : NetworkImage(widget.url, headers: _headers),
          width: decodeWidth,
          height: decodeMaxHeight,
          policy: ResizeImagePolicy.fit,
        ),
        key: ValueKey('${widget.url}_$_attempt'),
        fit: BoxFit.cover,
        loadingBuilder: (_, child, progress) {
          if (progress == null) return child; // 로드 완료
          if (_retrying) {
            return Container(
              height: 160,
              color: context.sr.surfaceAlt,
              child: const Center(
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            );
          }
          return Container(
            height: 160,
            color: context.sr.surfaceAlt,
            child: Center(
              child: CircularProgressIndicator(
                value: progress.expectedTotalBytes != null
                    ? progress.cumulativeBytesLoaded /
                          progress.expectedTotalBytes!
                    : null,
              ),
            ),
          );
        },
        errorBuilder: (_, error, _) {
          // errorBuilder는 동기적으로 호출되므로 addPostFrameCallback으로 상태 변경
          WidgetsBinding.instance.addPostFrameCallback((_) => _onError(error));
          return Container(
            height: _supportWait == null ? 80 : 120,
            color: context.sr.surfaceAlt,
            child: const Center(
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        },
      ),
    );
  }
}

// ──────────────────────────────────────────────────────────────
class _VideoPlayer extends StatefulWidget {
  final String url;
  final String? label; // 파일명 표시용 (otherFiles에서 사용)
  final Future<Uri> Function({bool refresh}) resolveUri;
  const _VideoPlayer({
    super.key,
    required this.url,
    this.label,
    required this.resolveUri,
  });

  @override
  State<_VideoPlayer> createState() => _VideoPlayerState();
}

class _VideoPlayerState extends State<_VideoPlayer>
    with AutomaticKeepAliveClientMixin {
  // 상세 시트는 ListView 라서 화면 밖으로 나간 자식 Element 가 파기된다.
  // keep-alive 를 걸지 않으면 스크롤을 올렸다 내릴 때마다 컨트롤러가 dispose 되고
  // 다시 처음부터 버퍼링(재다운로드)한다. 시트가 닫힐 때는 정상적으로 dispose 된다.
  // 불러오기 전(자리표시)에는 붙잡아 둘 것이 없으므로 keep-alive 하지 않는다.
  @override
  bool get wantKeepAlive => _requested;

  late VideoPlayerController _ctrl;
  bool _ctrlCreated = false;
  IosVideoDownload? _iosDownload;
  int _iosReceived = 0;
  int? _iosTotal;
  bool _iosFinishing = false;
  Route<void>? _iosFullscreen;
  Future<void>? _iosControllerClose;

  /// 아이폰 영상 정리(컨트롤러 닫기 → 받기 취소 기다리기). 호출하는 곳의 Future를 받는 곳이 없어도
  /// 정리 실패가 처리되지 않은 오류로 사라지지 않고, 1차 오류의 안내를 덮지도 않는다.
  Future<void> _iosCleanup({bool download = true}) async {
    for (final step in [
      _closeIosController,
      if (download) () async => _iosDownload?.cancelAndWait(),
    ]) {
      try {
        await step();
      } catch (cleanupError, stack) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: cleanupError,
            stack: stack,
            library: 'report_detail_sheet',
            context: ErrorDescription('while cleaning up an iPhone video'),
          ),
        );
      }
    }
  }

  Future<void> _closeIosController() async {
    if (_iosControllerClose != null) return _iosControllerClose;
    final fullscreen = _iosFullscreen;
    if (fullscreen?.isActive == true) {
      fullscreen!.navigator?.removeRoute(fullscreen);
    }
    _iosFullscreen = null;
    if (_ctrlCreated) {
      _ctrlCreated = false;
      _ctrl.removeListener(_iosPlaybackChanged);
      _iosControllerClose = _ctrl.dispose();
      await _iosControllerClose;
    }
  }

  void _iosPlaybackChanged() {
    if (_iosFinishing || !_ctrlCreated) return;
    if (_ctrl.value.hasError) {
      _iosFinishing = true;
      scheduleMicrotask(() async {
        await _iosCleanup();
        if (!mounted) return;
        setState(() {
          _error = true;
          _supportWait = '이 동영상 형식은 재생할 수 없어요.';
          _initialized = false;
        });
      });
      return;
    }
    if (_ctrl.value.isCompleted) {
      _iosFinishing = true;
      scheduleMicrotask(() async {
        await _iosCleanup();
        if (!mounted) return;
        setState(() {
          _requested = false;
          _initialized = false;
          _readyToAttach = false;
          _textureAttached = false;
          _iosFinishing = false;
        });
        updateKeepAlive();
      });
    }
  }

  Future<void> _loadIosVideo({required bool refresh}) async {
    SafepeopleClientIdentity.requireSupported();
    final provider = context.read<ReportProvider?>();
    final epoch = provider?.datasetEpoch;
    final generation = StandaloneAuthService.operationGeneration;
    final connectionGeneration =
        SafepeopleClientIdentity.iosConnectionGeneration;
    final scope = await StandaloneAuthService.nativeCredentials();
    await _iosDownload?.cancelAndWait();
    _iosControllerClose = null;
    _iosReceived = 0;
    _iosTotal = null;
    final download = _iosDownload = IosVideoDownload(
      root: await getTemporaryDirectory(),
      resolve: () => widget.resolveUri(refresh: refresh),
      headers: (uri) => _mediaHeaders(context, uri.toString()),
      isCancelled: () =>
          !mounted ||
          (provider != null && provider.datasetEpoch != epoch) ||
          StandaloneAuthService.operationGeneration != generation ||
          SafepeopleClientIdentity.iosConnectionGeneration !=
              connectionGeneration,
      ensureCurrent: () async {
        SafepeopleClientIdentity.requireSupported();
        if (scope != null) await StandaloneAuthService.checkNativeScope(scope);
      },
      clientFactory: ReportDetailSheet.iosVideoClientFactoryForTest,
      onProgress: (received, total) {
        if (mounted) {
          setState(() {
            _iosReceived = received;
            _iosTotal = total;
          });
        }
      },
      onInvalidated: (error) async {
        await _iosCleanup(download: false);
        if (mounted) {
          setState(() {
            _error = true;
            _initialized = false;
            _supportWait = userErrorMessage(
              error,
              fallback: '계정이나 화면이 바뀌어 동영상 받기를 멈췄어요.',
            );
          });
        }
      },
    );
    final file = await download.load();
    if (!mounted) {
      await download.cancelAndWait();
      return;
    }
    _ctrl = ReportDetailSheet.videoFileControllerFactory(file);
  }

  Future<void> _cancelIosVideo() async {
    await _iosCleanup();
    if (mounted) {
      setState(() {
        _error = true;
        _supportWait = '동영상 받기를 취소했어요.';
      });
    }
  }

  // 자동으로 불러오되, 멈춤을 일으키던 세 가지를 피한다(2026-09-24 제보: 로딩이 끝나면 스크롤이 멈춤).
  //  1) 스크롤 중에는 시작하지 않는다 — 화면에 보이고 스크롤이 멈췄을 때 시작.
  //  2) 한 번에 하나만 불러온다(_VideoLoadQueue) — 여러 플레이어 동시 버퍼링 방지.
  //  3) 자리표시·로딩·재생 모두 같은 16:9 칸 — 로딩이 끝나도 높이가 바뀌지 않는다.
  // 자리표시를 누르면 바로 불러온다.
  bool _requested = false;
  bool _initialized = false;
  bool _readyToAttach = false;
  bool _textureAttached = false;
  bool _manualLoad = false;
  Timer? _idleTimer;
  Completer<bool>? _idleWaiter;
  ValueListenable<bool>? _scrolling;
  bool _error = false;
  String? _supportWait;
  bool _seeking = false;
  bool _wasPlaying = false;
  Duration _seekPosition = Duration.zero;
  bool _showControls = true;
  Timer? _hideTimer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scrolling = Scrollable.maybeOf(context)?.position.isScrollingNotifier;
    if (!identical(scrolling, _scrolling)) {
      _scrolling?.removeListener(_onScrollChanged);
      _scrolling = scrolling?..addListener(_onScrollChanged);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _onScrollChanged());
  }

  /// 짧은 idle 신호 사이로 자동 작업이 연달아 시작되지 않게 한다.
  /// 이미 시작한 initialize는 그대로 끝내고 텍스처 연결만 기다린다.
  void _onScrollChanged() {
    _idleTimer?.cancel();
    if (!mounted || (_scrolling?.value ?? false)) return;
    _idleTimer = Timer(const Duration(milliseconds: 120), () {
      if (!mounted || (_scrolling?.value ?? false)) return;
      _idleWaiter?.complete(true);
      _idleWaiter = null;
      if (_readyToAttach && !_textureAttached) {
        setState(() => _initialized = true);
      }
      _maybeAutoLoad();
    });
  }

  Future<bool> _waitForIdle() {
    if (!mounted) return Future.value(false);
    if (!(_scrolling?.value ?? false) && !(_idleTimer?.isActive ?? false)) {
      return Future.value(true);
    }
    return (_idleWaiter ??= Completer<bool>()).future;
  }

  /// 화면에 보이고 스크롤이 멈춰 있으면 불러오기를 건다.
  void _maybeAutoLoad() {
    if (!mounted || _requested || (_scrolling?.value ?? false)) return;
    final box = context.findRenderObject() as RenderBox?;
    final viewport =
        Scrollable.maybeOf(context)?.context.findRenderObject() as RenderBox?;
    if (box == null ||
        !box.attached ||
        viewport == null ||
        !viewport.attached) {
      return;
    }
    final top = box.localToGlobal(Offset.zero).dy;
    final vpTop = viewport.localToGlobal(Offset.zero).dy;
    final visible =
        top + box.size.height > vpTop && top < vpTop + viewport.size.height;
    if (visible) _requestLoad(manual: false);
  }

  void _requestLoad({bool manual = true}) {
    if (_requested) return;
    _manualLoad = manual;
    setState(() => _requested = true);
    updateKeepAlive();
    _initController();
  }

  void _initController({bool refresh = false}) {
    _VideoLoadQueue.run(() async {
      if (!mounted) return; // 차례가 오기 전에 시트가 닫혔다
      try {
        // 요청 당시 멈춰 있었더라도 대기열/헤더 조회 사이에 다시 스크롤할 수 있다.
        if (!_manualLoad && !await _waitForIdle()) return;
        if (!mounted) return;
        if (isIosApp) {
          await _loadIosVideo(refresh: refresh);
          if (!mounted) return;
        } else {
          final uri = await widget.resolveUri(refresh: refresh);
          if (!mounted) return;
          final headers = await _mediaHeaders(context, uri.toString());
          if (!_manualLoad && !await _waitForIdle()) return;
          if (!mounted) return;
          _ctrl = headers == null
              ? ReportDetailSheet.videoControllerFactory(uri)
              : ReportDetailSheet.videoWithHeadersControllerFactory(
                  uri,
                  headers,
                );
        }
        _ctrlCreated = true;
        await _ctrl.initialize();
        if (isIosApp) {
          if (_ctrl.value.size.isEmpty) {
            throw const IosVideoException('unsupported');
          }
          _ctrl.addListener(_iosPlaybackChanged);
        }
        if (!mounted) return;
        _readyToAttach = true;
        if (await _waitForIdle() && mounted && !_initialized) {
          setState(() => _initialized = true);
        }
      } catch (error) {
        // 안내를 먼저 보인다: 정리(컨트롤러 닫기·받기 취소 기다리기)가 실패해도 1차 오류의 안내를 잃지 않는다.
        if (mounted) {
          setState(() {
            if (isIosApp) {
              _supportWait = userErrorMessage(
                error,
                fallback: '이 동영상 형식은 재생할 수 없어요.',
              );
            }
            if (error is OfficialIosIdentityPending) {
              _supportWait = error.message;
            }
            _error = true;
          });
        }
        if (isIosApp) {
          await _iosCleanup();
        }
      }
    });
  }

  // 재생 시작 시 3초 후 컨트롤 자동 숨김
  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _ctrl.value.isPlaying) {
        setState(() => _showControls = false);
      }
    });
  }

  // 컨트롤 표시 + 타이머 재시작
  void _showControlsTemporarily() {
    setState(() => _showControls = true);
    if (_ctrl.value.isPlaying) _scheduleHide();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _idleTimer?.cancel();
    _idleWaiter?.complete(false);
    _idleWaiter = null;
    _scrolling?.removeListener(_onScrollChanged);
    if (isIosApp) {
      // 화면이 닫혀도 정리 실패는 _iosCleanup 이 따로 보고한다(오류를 버리는 근거가 아니다).
      unawaited(_iosCleanup());
    } else {
      if (_ctrlCreated) _ctrl.dispose();
    }
    super.dispose();
  }

  /// 자리표시·로딩·오류·재생이 모두 같은 크기를 쓴다(로딩 완료로 높이가 바뀌지 않게).
  Widget _frame(Widget child) => ClipRRect(
    borderRadius: BorderRadius.circular(SrRadius.md),
    child: AspectRatio(
      aspectRatio: 16 / 9,
      // 사진·영상 뷰어 바탕은 테마와 무관하게 검정 고정(SQ-U23).
      child: ColoredBox(
        color: Colors.black,
        child: _supportWait != null && _error
            ? SingleChildScrollView(child: child)
            : child,
      ),
    ),
  );

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // AutomaticKeepAliveClientMixin 필수 호출
    if (_error) {
      return _frame(
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.videocam_off_outlined,
                color: Colors.white70,
                size: 32,
              ),
              const SizedBox(height: 6),
              Text(
                _supportWait ?? '${widget.label ?? '동영상'}을 불러오지 못했습니다',
                style: const TextStyle(color: Colors.white, fontSize: 13),
                maxLines: _supportWait == null ? 1 : 2,
                overflow: TextOverflow.ellipsis,
              ),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: Colors.white),
                onPressed: () {
                  if (_ctrlCreated) {
                    _ctrl.dispose();
                    _ctrlCreated = false;
                  }
                  setState(() {
                    if (isIosApp) {
                      _supportWait = null;
                      _iosFinishing = false;
                    }
                    _error = false;
                    _initialized = false;
                    _readyToAttach = false;
                    _textureAttached = false;
                    _manualLoad = true;
                    _seeking = false;
                    _seekPosition = Duration.zero;
                  });
                  _initController(refresh: true);
                },
                child: const Text('재시도'),
              ),
            ],
          ),
        ),
      );
    }
    if (!_requested) {
      return Semantics(
        button: true,
        label: '${widget.label ?? '동영상'} 불러오기',
        onTap: _requestLoad,
        excludeSemantics: true,
        child: GestureDetector(
          onTap: _requestLoad,
          child: _frame(
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(
                  Icons.play_circle_outline,
                  color: Colors.white,
                  size: 44,
                ),
                if (widget.label != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    widget.label!,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    }
    // idle 콜백 뒤 실제 프레임을 그리기 전에 드래그가 재개된 경우도 막는다.
    // 한 번 연결해 재생 중인 텍스처는 그대로 유지한다.
    if (!_initialized || (!_textureAttached && (_scrolling?.value ?? false))) {
      if (isIosApp) {
        final total = _iosTotal;
        return _frame(
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircularProgressIndicator(
                  color: Colors.white,
                  value: total != null && total > 0
                      ? (_iosReceived / total).clamp(0.0, 1.0)
                      : null,
                ),
                const SizedBox(height: 8),
                Text(
                  total != null && total > 0
                      ? '동영상 받는 중… ${(_iosReceived * 100 / total).floor()}%'
                      : '동영상 받는 중…',
                  style: const TextStyle(color: Colors.white),
                ),
                TextButton(
                  onPressed: _cancelIosVideo,
                  child: const Text(
                    '취소',
                    style: TextStyle(color: Colors.white),
                  ),
                ),
              ],
            ),
          ),
        );
      }
      return _frame(
        const Center(child: CircularProgressIndicator(color: Colors.white)),
      );
    }
    _textureAttached = true;
    return _frame(
      Stack(
        alignment: Alignment.bottomCenter,
        children: [
          Center(
            child: AspectRatio(
              aspectRatio: _ctrl.value.aspectRatio,
              child: GestureDetector(
                onTap: () {
                  if (!_showControls) {
                    _showControlsTemporarily();
                  } else if (_ctrl.value.isPlaying) {
                    _ctrl.pause();
                    _hideTimer?.cancel();
                    setState(() => _showControls = true);
                  } else {
                    _ctrl.play();
                    _scheduleHide();
                    setState(() {});
                  }
                },
                child: VideoPlayer(_ctrl),
              ),
            ),
          ),
          // 프레임의 tight 높이를 컨트롤 바에 전달하지 않는다.
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: ValueListenableBuilder<VideoPlayerValue>(
              valueListenable: _ctrl,
              builder: (_, value, _) {
                final pos = _seeking ? _seekPosition : value.position;
                final dur = value.duration;
                final maxMs = dur.inMilliseconds > 0
                    ? dur.inMilliseconds.toDouble()
                    : 1.0;
                final posMs = pos.inMilliseconds.toDouble().clamp(0.0, maxMs);
                return AnimatedOpacity(
                  opacity: _showControls ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 200),
                  child: IgnorePointer(
                    ignoring: !_showControls,
                    child: Container(
                      color: Colors.black54,
                      padding: const EdgeInsets.only(
                        left: 4,
                        right: 8,
                        bottom: 2,
                      ),
                      child: Row(
                        children: [
                          // 재생/일시정지 버튼
                          IconButton(
                            tooltip: value.isPlaying ? '일시정지' : '재생',
                            padding: EdgeInsets.zero,
                            constraints: _kVideoButtonConstraints,
                            icon: Icon(
                              value.isPlaying ? Icons.pause : Icons.play_arrow,
                              color: Colors.white,
                              size: 22,
                            ),
                            onPressed: () {
                              if (value.isPlaying) {
                                _ctrl.pause();
                                _hideTimer?.cancel();
                                setState(() => _showControls = true);
                              } else {
                                _ctrl.play();
                                _scheduleHide();
                                setState(() {});
                              }
                            },
                          ),
                          // 현재 위치
                          Text(
                            _fmt(pos),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: SrFontSize.caption,
                            ),
                          ),
                          // 시크 바
                          Expanded(
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                thumbShape: const RoundSliderThumbShape(
                                  enabledThumbRadius: 6,
                                ),
                                overlayShape: const RoundSliderOverlayShape(
                                  overlayRadius: 12,
                                ),
                                trackHeight: 2,
                                activeTrackColor: Colors.white,
                                inactiveTrackColor: Colors.white30,
                                thumbColor: Colors.white,
                                overlayColor: Colors.white24,
                              ),
                              child: Slider(
                                value: posMs,
                                min: 0,
                                max: maxMs,
                                onChangeStart: (_) {
                                  _wasPlaying = value.isPlaying;
                                  if (_wasPlaying) _ctrl.pause();
                                  setState(() {
                                    _seeking = true;
                                    _seekPosition = pos;
                                  });
                                },
                                onChanged: (v) => setState(
                                  () => _seekPosition = Duration(
                                    milliseconds: v.toInt(),
                                  ),
                                ),
                                onChangeEnd: (v) {
                                  _ctrl.seekTo(
                                    Duration(milliseconds: v.toInt()),
                                  );
                                  if (_wasPlaying) _ctrl.play();
                                  setState(() => _seeking = false);
                                },
                              ),
                            ),
                          ),
                          // 전체 길이
                          Text(
                            _fmt(dur),
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: SrFontSize.caption,
                            ),
                          ),
                          // 전체화면
                          IconButton(
                            tooltip: '전체화면',
                            padding: EdgeInsets.zero,
                            constraints: _kVideoButtonConstraints,
                            icon: Icon(
                              Icons.fullscreen,
                              color: Colors.white,
                              size: 22,
                            ),
                            onPressed: _openFullscreen,
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  void _openFullscreen() {
    if (isIosApp) {
      final route = MaterialPageRoute<void>(
        builder: (_) => _FullscreenVideoPage(controller: _ctrl),
      );
      _iosFullscreen = route;
      unawaited(
        Navigator.push(context, route).then((_) {
          if (identical(_iosFullscreen, route)) _iosFullscreen = null;
        }),
      );
      return;
    }

    Navigator.push(
      context,
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => _FullscreenVideoPage(controller: _ctrl),
      ),
    );
  }
}

/// 보완요청 마지막 round 카드. 다회차 이력 전체는 별도 API 없이 신고 row 컬럼만 사용.
class _SupplementSection extends StatelessWidget {
  final Report report;
  const _SupplementSection({required this.report});

  @override
  Widget build(BuildContext context) {
    final count = report.supplementCount;
    final open = report.supplementOpen;
    final requester = report.supplementRequester.trim();
    final requestedAt = report.supplementRequestedAt.trim();
    final completedAt = report.supplementCompletedAt.trim();
    final request = reportDisplayText(report.supplementRequest.trim());
    final opinion = reportDisplayText(report.supplementOpinion.trim());
    final tone = StatusTone.of(
      serverSupplementColor,
      brightness: Theme.of(context).brightness,
      surface: Theme.of(context).colorScheme.surface,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(
              Icons.history_edu,
              size: 16,
              color: open ? tone.foreground : context.sr.textSecondary,
            ),
            const SizedBox(width: 6),
            Text(
              '보완 요청',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: open ? tone.foreground : context.sr.textSecondary,
              ),
            ),
            if (count > 0) ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: open ? tone.foreground : context.sr.textSecondary,
                  borderRadius: BorderRadius.circular(SrRadius.sm),
                ),
                child: Text(
                  '$count회',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.surface,
                    fontSize: SrFontSize.caption,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: open
                    ? Theme.of(context).colorScheme.error
                    : context.sr.textSecondary,
                borderRadius: BorderRadius.circular(SrRadius.sm),
              ),
              child: Text(
                open ? '미응답' : '응답 완료',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onError,
                  fontSize: SrFontSize.caption,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: open ? tone.background : context.sr.surfaceAlt,
            borderRadius: BorderRadius.circular(SrRadius.md),
            border: Border.all(color: open ? tone.border : context.sr.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (requester.isNotEmpty ||
                  requestedAt.isNotEmpty ||
                  completedAt.isNotEmpty) ...[
                if (requester.isNotEmpty)
                  _SupplementMetaRow(label: '보완 요청자', value: requester),
                if (requestedAt.isNotEmpty)
                  _SupplementMetaRow(label: '요청 일시', value: requestedAt),
                _SupplementMetaRow(
                  label: '완료 일시',
                  value: completedAt.isNotEmpty ? completedAt : '(미응답)',
                ),
                const SizedBox(height: 8),
              ],
              Text(
                request.isNotEmpty ? request : '(요청 내용 없음)',
                style: const TextStyle(fontSize: 12.5, height: 1.5),
              ),
              if (opinion.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  '신고자 의견',
                  style: TextStyle(
                    fontSize: SrFontSize.caption,
                    color: context.sr.textSecondary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  opinion,
                  style: const TextStyle(fontSize: 12.5, height: 1.5),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _SupplementMetaRow extends StatelessWidget {
  final String label;
  final String value;

  const _SupplementMetaRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: RichText(
        text: TextSpan(
          style: const TextStyle(fontSize: 12, height: 1.45),
          children: [
            TextSpan(
              text: '$label ',
              style: TextStyle(
                color: context.sr.textSecondary,
                fontWeight: FontWeight.w600,
              ),
            ),
            TextSpan(
              text: reportDisplayText(value),
              style: TextStyle(color: context.sr.textPrimary),
            ),
          ],
        ),
      ),
    );
  }
}

/// 첨부 동영상을 한 번에 하나씩 불러온다. 여러 플레이어가 동시에 버퍼링하면 스크롤이 멈췄다.
class _VideoLoadQueue {
  static Future<void> _tail = Future.value();

  static void reset() => _tail = Future.value();

  static void run(Future<void> Function() task) {
    if (isIosApp) {
      // The request owner must finish cancellation/close ACK before the next
      // iPhone task starts. Transfer deadlines belong to that owner.
      _tail = _tail.then((_) => task()).catchError((
        Object error,
        StackTrace stack,
      ) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stack,
            library: 'report_detail_sheet',
            context: ErrorDescription('while finishing an iPhone video task'),
          ),
        );
      });
      return;
    }
    _tail = _tail
        .then((_) => task())
        // 응답 없는 동영상 하나가 뒤 순서를 영영 막지 않게 한다(불러오기 자체는 계속된다).
        .timeout(const Duration(seconds: 30), onTimeout: () {})
        .catchError((_) {});
  }
}
