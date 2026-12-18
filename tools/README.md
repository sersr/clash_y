# scripts

- clean
- package

## package

```sh
dart run tools/bin/package.dart <platform> [options]
```

Builds a release package and copies it to `dist/`. Platforms: `windows`, `macos`,
`linux`, `android` (APK), `aab` (App Bundle), `all` (Android plus the host's
desktop platform).

Options:

- `--variant lite|full`: `clashy_service` binary variant; defaults to the value
  under `hooks.user_defines.clash_service.variant` in the root `pubspec.yaml`.
  The pubspec is restored after the build.
- `--split`: Android only; build per-ABI APKs (`flutter build apk --split-per-abi`)
- `--no-obfuscate`: skip `--obfuscate --split-debug-info=build/symbols/<platform>`
- `--no-package`: only run `flutter build`, without archiving into `dist/`

Artifacts are named `clashy-<version>-<variant>-<platform>[-<abi>].<ext>`.
Android mirrors are not cleaned automatically: run `clean.dart cache` before
packaging an APK after changing the Go core.

## clean

```sh
dart run tools/bin/clean.dart [cache] [dry]
```

Removes build leftovers:

- `packages/*/build`, `packages/*/.build`
- Native copies produced for Android packaging: `build/app/intermediates/flutter/<variant>/native_assets`,
  `build/app/generated/jniLibs`, `merged_native_libs`, `merged_jni_libs`, `stripped_native_libs`
- Old builds under `.dart_tool/hooks_runner/shared/*/build`, keeping only the most recent one

Arguments:

- No arguments: remove the directories above, then run `flutter clean`
- `cache`: skip `flutter clean` and only clean the directories above. Use this before rebuilding an APK after changing the Go core,
  otherwise Gradle may reuse the old `libclash.so` and the app keeps running the previous core
- `dry`: only print the directories and sizes that would be deleted, without deleting anything