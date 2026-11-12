import 'dart:io';
import 'public_files.dart';
import 'private_files.dart';
import 'database_storage.dart';
import 'database_files.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class ManagedFiles {
  static Future<void> remove(File file) async {
    if (Platform.isIOS) {
      final support = await getApplicationSupportDirectory();
      final roots = [
        (await PublicFileStorage.iosExportsDirectory()).path,
        '${support.path}/raw_details',
      ];
      final rawDirectory = Directory('${support.path}/raw_details');
      if (await rawDirectory.exists()) {
        roots.add(await rawDirectory.resolveSymbolicLinks());
      }
      final path = p.normalize(file.absolute.path);
      if (!roots.any((root) => p.isWithin(root, path))) {
        throw ArgumentError('앱의 내보내기 파일만 지울 수 있어요.');
      }
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return;
      if (type != FileSystemEntityType.file) {
        throw ArgumentError('일반 파일만 지울 수 있어요.');
      }
      if (RegExp(r'\.db(?:-(?:wal|shm|journal))?$').hasMatch(path)) {
        final family = path.replaceFirst(RegExp(r'-(?:wal|shm|journal)$'), '');
        await DatabaseStorage.withExchange(
          family,
          () => DatabaseFiles.remove(file),
        );
      } else {
        await PrivateFiles.remove(file);
      }
      return;
    }
    if (Platform.isAndroid) {
      await ExportStorageAccess.channel.invokeMethod<void>('removeManaged', {
        'path': file.absolute.path,
        'folder': PublicFileStorage.folder,
      });
    } else if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      if (await FileSystemEntity.type(file.path, followLinks: false) ==
          FileSystemEntityType.directory) {
        throw ArgumentError('폴더는 지우지 않아요.');
      }
      await file.delete();
    }
  }
}
