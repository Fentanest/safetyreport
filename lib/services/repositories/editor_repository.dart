import '../../models/editor_schema.dart';
import '../../providers/report_provider.dart';
import '../local_db_service.dart';

abstract class EditorRepository {
  Future<EditorSchema> getSchema();

  Future<Map<String, dynamic>?> getRecord(String category, String recordId);

  Future<bool> saveRecord(
    String category,
    String recordId,
    Map<String, dynamic> values,
  );

  /// 사용자가 고친 필드와 그 필드의 안전신문고 원본 값. 고친 필드가 없으면 빈 맵.
  Future<Map<String, String?>> getSiteValuesOfEditedFields(
    String category,
    String recordId,
  );

  factory EditorRepository.fromProvider(ReportProvider provider) =>
      _StandaloneEditorRepository();
}

class _StandaloneEditorRepository implements EditorRepository {
  @override
  Future<EditorSchema> getSchema() async => EditorSchema.fallback();

  @override
  Future<Map<String, dynamic>?> getRecord(String category, String recordId) {
    return LocalDbService.getEditableRecord(recordId);
  }

  @override
  Future<bool> saveRecord(
    String category,
    String recordId,
    Map<String, dynamic> values,
  ) {
    return LocalDbService.updateEditableRecord(recordId, values);
  }

  @override
  Future<Map<String, String?>> getSiteValuesOfEditedFields(
    String category,
    String recordId,
  ) {
    return LocalDbService.getSiteValuesOfEditedFields(recordId);
  }
}
