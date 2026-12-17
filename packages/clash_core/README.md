# clash_core

Builds the Go core in [core](core) through build hooks.

- Android: builds `libclash.so` as a `c-shared` library; requires the `go`
  command and the Android NDK C toolchain provided by Flutter.
- Desktop (Windows, macOS, Linux): the Flutter app uses `packages/clash_service`
  instead, which builds the pure-Go service binary with `CGO_ENABLED=0`. Only
  the `go` command is needed — no gcc, MSYS2, or UCRT environment.

`hook/build.dart` runs automatically during Flutter builds. Run
`flutter config --enable-dart-data-assets` once before using data assets.