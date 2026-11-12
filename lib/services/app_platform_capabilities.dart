import 'package:flutter/foundation.dart';

/// Product capabilities until the iOS background/protection adapters land.
/// Keep Android calls unchanged; missing plugins are not capability detection.
bool get isIosApp => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
const iosCommunityUnavailableMessage = '이 기기에서는 계정 연결과 신고내용 공유를 아직 지원하지 않아요.';
