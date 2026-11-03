// Lazy resolution under an already Running driver; no installation, SQL,
// identity minting or nested driver admission is performed by this builder.
library;

import '../../community_store.dart';
import '../../auth/authorized_sql.dart';

class SliceAuthServices {
  const SliceAuthServices({
    required this.store,
    required this.dbUuid,
    required this.authority,
    required this.sessionReader,
  });
  final CommunityStore store;
  final String dbUuid;
  final AuthFencePort authority;
  final AuthSessionReader sessionReader;
  factory SliceAuthServices.resolve({
    required CommunityStore store,
    required String dbUuid,
    AuthFenceFactory? factory,
    AuthSessionReader? reader,
  }) => SliceAuthServices(
    store: store,
    dbUuid: dbUuid,
    authority: factory == null
        ? const UnavailableAuthFence()
        : factory(store, dbUuid),
    sessionReader: reader ?? const UnavailableAuthSessionReader(),
  );
}
