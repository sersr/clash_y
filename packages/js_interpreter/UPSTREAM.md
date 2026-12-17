# Upstream patch record (js_interpreter 0.0.5)

`packages/js_interpreter` is a complete copy of [pub.dev `js_interpreter` 0.0.5](https://pub.dev/packages/js_interpreter/versions/0.0.5) with a single logic change in `lib/src/parser/parser.dart`; all other files are byte-for-byte identical to upstream (including `pubspec.yaml`).

The root `pubspec.yaml` points to this copy via `dependency_overrides`, so the patched parser is what the app uses.

## Changes

When the upstream parser scans object literals for `super()` / `super.x` / `await`, it iterates properties and reads `prop.value` directly:

```dart
if (node is ObjectExpression) {
  for (final prop in node.properties) {
    if (_containsSuperCall(prop.value)) return true;  // SpreadElement has no value
  }
}
```

The property for object spread `{...c}` is a `SpreadElement` (whose field is `argument`), so any `return {...x}` throws
`NoSuchMethodError: Class 'SpreadElement' has no instance getter 'value'`.

All three places now check the type first and use `argument` for spread elements: `_containsAwait` (around line 514), `_containsSuperCall` (around line 620), `_containsSuperProperty` (around line 691).

```diff
     if (node is ObjectExpression) {
       for (final prop in node.properties) {
-        if (_containsSuperCall(prop.value)) return true;
+        // Spread elements have no value, only argument.
+        if (prop is ObjectProperty && _containsSuperCall(prop.value)) {
+          return true;
+        }
+        if (prop is SpreadElement && _containsSuperCall(prop.argument)) {
+          return true;
+        }
       }
     }
```

Overall diff of `lib/` against upstream: 1 file, 19 insertions, 4 deletions.

## Verify locally

```powershell
git diff --no-index --stat `
  "$env:LOCALAPPDATA\Pub\Cache\hosted\pub.dev\js_interpreter-0.0.5\lib" `
  "packages\js_interpreter\lib"
```

## When to remove

Once upstream fixes these three scans: upgrade the dependency version, delete `packages/js_interpreter`, and remove the corresponding `dependency_overrides` entry from the root `pubspec.yaml`.