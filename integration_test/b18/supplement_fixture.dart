import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/standalone_parser.dart';

const _id = 'B18-0001';
const _photo = 'https://b18.invalid/synthetic.jpg';
const _video = 'https://b18.invalid/synthetic.mp4';

Future<Report> saveSupplementFixture({required bool completed}) async {
  final parsed = parseJsonToReport(
    const {},
    {
      'C_NO': _id,
      'C_NOW': '0',
      'STTEMNT_IMAGE_URL_ORG': '',
      'SPLMNT_DMND_NO': 1,
      'SPLMNT_DMND_CONTENTS': '합성 보완 요청',
      if (completed) 'SPLMNT_CMPTN_DT': '202612031200',
    },
    nativeSupplementCompletion: completed ? 'Y' : 'N',
    supplementFiles: const [
      {'FILE_URL': _photo, 'ORGINL_FILE_NM': 'synthetic.jpg'},
      {'FILE_URL': _video, 'ORGINL_FILE_NM': 'synthetic.mp4'},
    ],
  );
  await LocalDbService.upsertReport(parsed, 'traffic', '');
  final saved = await readSupplementFixture();
  if (saved.status != (completed ? '처리중' : '보완요청') ||
      saved.supplementOpen == completed ||
      saved.supplementPhotos != _photo ||
      saved.supplementFiles != _video) {
    throw StateError('B18 supplement status or attachment reference changed');
  }
  return saved;
}

Future<Report> readSupplementFixture() async =>
    (await LocalDbService.getReport(_id))!;
