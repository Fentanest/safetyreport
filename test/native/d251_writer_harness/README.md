# D251 writer replay

Run from the repository with Python 3.12+, JDK 21, Android SDK 36 and a
Flutter SDK whose Dart version satisfies the pinned lockfiles. The runner
expects the pinned Flutter and Gradle dependencies in the local caches.

```sh
python3 test/native/d251_writer_harness/run.py \
  --flutter-sdk "$FLUTTER_ROOT" --output /path/to/baseline.json
```

Use `--only v2.7.12-rating-cleanup` for a single scenario. To replay against
a candidate commit, use `--target-repo /path/to/candidate --target-ref HEAD`.
The default target is `afac3a16c1be17323a81c808e38f98e18582b5c6`.

The runner compiles pinned source archives one at a time. Dart drives the
checked-out rating, scheduling, sync and sharing code. The host replaces the
rating HTTP response, supplies a clock to the native log writer and routes
the target's Dart method calls to the Android plugins. Only synthetic inputs
are used.

Each trial starts with a byte-verified copy of the writer output at the
same private data path. The initial diagnostic runs on its own copy. The
observe-first trial exits before the subsequent get. The product trials
call the auth bootstrap adapter and the legacy gateway through the real
control channel. A healthy get with an absent family and a false fresh-genesis
diagnostic identifies the baseline D370 fallback by its observable result.

JSON includes the original file hashes, source reads, recovery records,
native call results, first binding and cold reopen. A failed build or trial
returns a nonzero status. The runner removes its source archives and JVM
directories when it exits normally.
