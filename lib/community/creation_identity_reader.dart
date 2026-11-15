import 'auth/bootstrap_first_bind.dart';

/// OWNER implementation of [CreationIdentityReader]: strict read of the
/// CURRENT no-backup creation record + SQL receipt v2 (optlink-4.9).
/// Never allocates, repairs, quarantines or defaults.
final class FileCreationIdentityReader implements CreationIdentityReader {
  const FileCreationIdentityReader({required this.logicalStore});

  /// The community DB path this reader inspects.
  final String logicalStore;

  @override
  Future<CreationIdentityRead> readCurrent() {
    throw UnimplementedError('creation_identity_reader not implemented');
  }
}
