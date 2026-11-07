import 'dart:io';
import 'public_files.dart';

class ManagedFiles {
  static Future<void> remove(File file) async {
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
