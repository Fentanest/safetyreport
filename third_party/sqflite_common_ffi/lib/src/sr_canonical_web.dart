// SR patch P2b: no file system aliases on the web.
import 'package:path/path.dart' as p;

/// See sr_canonical_io.dart.
String srCanonicalPath(String path) => p.normalize(path);
