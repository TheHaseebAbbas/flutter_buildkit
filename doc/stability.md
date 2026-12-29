# What you can rely on

From 1.0.0 the version number says what an update may change.

| | Patch (1.0.x) | Minor (1.x.0) | Major (x.0.0) |
|---|---|---|---|
| **Settings** in `flutter_buildkit.yaml` | no change | new ones, off by default | may be renamed or removed |
| **Ledger** (`ledger.json`) | no change | new optional fields; old ledgers always open | a new format is converted when you open it |
| **Commands and options** | no change | new ones | may be renamed or removed |
| **`--json` output, exported columns** | no change | new fields; new columns at the end | may be renamed or removed |
| **Exit codes** | no change | a new code for a new command | may change |
| **Update file** | no change | new fields | a higher `schema` |
| **Dart API**: what `package:flutter_buildkit/flutter_buildkit.dart` exports | no change | additions, also to enums and constructors | may be renamed or removed |

Not covered: the text of messages and logs, the look of the menu, and anything
under `lib/src`.

A bug fix can make a wrong result right in any version, for example refusing a
build that should have been refused before. The [changelog](../CHANGELOG.md)
says so.
