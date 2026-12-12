import '../../models/report.dart';
import '../../providers/report_provider.dart';
import '../local_db_service.dart';

/// Client/Standalone 양쪽 모두에서 동일한 인터페이스로 감시 목록을 읽는다.
/// `WatchlistPanel` 같은 재사용 패널이 모드 분기를 직접 하지 않게 하는 게 목적.
abstract class WatchlistRepository {
  Future<List<Report>> getReports();

  factory WatchlistRepository.fromProvider(ReportProvider provider) =>
      _StandaloneWatchlistRepository(
        excludeWithdraw: provider.excludeWithdraw,
        useRepresentativeRecords: provider.useRepresentativeRecords,
      );
}

class _StandaloneWatchlistRepository implements WatchlistRepository {
  final bool excludeWithdraw;
  final bool useRepresentativeRecords;

  _StandaloneWatchlistRepository({
    required this.excludeWithdraw,
    required this.useRepresentativeRecords,
  });

  @override
  Future<List<Report>> getReports() => LocalDbService.getWatchlistReports(
    excludeWithdraw: excludeWithdraw,
    useRepresentativeRecords: useRepresentativeRecords,
  );
}
