# scripts

- clean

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