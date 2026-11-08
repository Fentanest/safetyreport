// SR patch P2b (safetyreport orphan DB reclaim, see SR_PATCHES.md).
import 'dart:io';

import 'package:path/path.dart' as p;

/// The real location of a database path, so a family quiesced under its canonical path also covers the same
/// files reached through a symlinked directory or file (Reviewer(sol) b21-c97b3db0 P2). The file need not
/// exist yet (a late open of a new file): then its directory is resolved. Unresolvable paths are normalized.
String srCanonicalPath(String path) {
  if (path == ':memory:') return path;
  final plain = path.startsWith('file:') ? Uri.parse(path).path : path;
  try {
    final file = File(plain);
    if (file.existsSync()) return file.resolveSymbolicLinksSync();
    final dir = Directory(p.dirname(plain));
    if (dir.existsSync()) {
      return p.join(dir.resolveSymbolicLinksSync(), p.basename(plain));
    }
  } catch (_) {}
  return p.normalize(p.absolute(plain));
}
