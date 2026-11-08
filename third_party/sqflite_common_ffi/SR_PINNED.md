# sqflite_common_ffi 2.4.3 — pinned copy (safetyreport)

- Upstream: pub.dev `sqflite_common_ffi` **2.4.3** (https://github.com/tekartik/sqflite/tree/master/sqflite_common_ffi),
  pub archive sha256 `4ec920a01788641fa1c9922e757c108427e7f8634cce3ce8a1073d573060f4a3` (same value as the previous
  `pubspec.lock` entry). License: BSD-2-Clause, `LICENSE` kept unmodified.
- Copied: `lib/`, `LICENSE`, `pubspec.yaml`, `CHANGELOG.md`, `README.md`. Upstream sha256 of every copied `lib/` file,
  `LICENSE` and `pubspec.yaml`: `UPSTREAM-FILES.sha256` (the first commit of this directory is the unmodified copy).
- Used through `dependency_overrides` in the app `pubspec.yaml`. **No version upgrade** — dependency constraints are the
  upstream ones; resolved versions of `sqlite3`, `sqflite_common`, `synchronized` are unchanged.
- Why: B단계 orphan DB reclaim (Astra `astra-orphandb.md` "구현 방식 결정" (가)). The helper isolate must clean up
  cursors, refuse late requests and keep close receipts itself. The patch list is in `SR_PATCHES.md`.
