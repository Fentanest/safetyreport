# Staging Kakao login

The `staging` flavor uses `StagingAuthService`, a guarded subclass of the shared
community auth service. It requires exactly `https://v3-staging.worklazy.net` and
inherits the production S256 PKCE, external browser, `prompt=login` account
switch, verified user lookup, candidate confirmation and auth-product fence.
No password form/grant is exposed by the staging entry.

`staging_main.dart` registers the protected auth product before loading auth.
After secure-storage readiness and SQLite initialization, it validates/seeds the
existing F05 synthetic fixture and enters the shared app, even without a session.
The shared app registers `CommunityAuthLinkChannel` and `CommunityAuthPrompt`,
so first/cold/warm callbacks use the same confirmation path as production.
The F05 seed code is unchanged, including its once-only legacy reject rows and
later context binding; a disconnected entry seeds those rows before handoff.

Production `main.dart` never imports staging code. Shared auth, native Manifest,
Gradle, package and signing settings are unchanged. Existing native staging
storage directories, preferences and secure-storage namespace remain isolated.
Real Kakao O/T identities are used only for authentication against local GoTrue;
report fixtures stay synthetic and official data collection stays blocked.

The Kakao developer callback is
`https://v3-staging.worklazy.net/auth/v1/callback`. GoTrue's exact app-return
allowlist is `com.fentanest.mysafetyreport://auth/callback`. Credentials are
entered by the user with the harness setup script, never Flutter defines.
See the companion harness `docs/implementation/staging-kakao.md` and coordinator
report `staging-kakao-user-steps.md` before any live setup.

Host verification (Flutter 3.47.5 on this machine):

```sh
flutter test --flavor staging test/staging test/services/community_auth_service_test.dart test/services/community_auth_pkce_link_test.dart
flutter test test/staging test/services/community_auth_service_test.dart test/services/community_auth_pkce_link_test.dart
flutter analyze lib/staging_main.dart lib/staging test/staging
python3 tool/check_staging_artifacts.py --source-only
```

The artifact checker still requires production to exclude staging origin/seed
and native classes; it now rejects the removed password marker in either AOT
artifact. Host source tests are not AOT/package/signature or real O/T evidence.
Those checks remain separate coordinator/U2 steps. Do not start a release script
or change the shared runtime as part of a host test.
