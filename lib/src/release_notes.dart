import 'dart:io';

import 'package:path/path.dart' as p;

import 'config.dart';
import 'versioning.dart';

/// The release notes of [versionName] by language, from the files of
/// `changelogs`; empty when the config names none. Throws a
/// [VersionException] when a file or its section is missing, so a release
/// cannot go out with a language left behind.
Map<String, String> releaseNotes(AppConfig config, String versionName) => {
      for (final e in config.changelogs.entries)
        e.key: _section(p.join(config.projectDir, e.value), versionName),
    };

String _section(String path, String versionName) {
  final file = File(path);
  if (!file.existsSync()) throw VersionException('$path does not exist.');
  return changelogSection(file.readAsStringSync(), versionName) ??
      (throw VersionException('$path has nothing under a heading for '
          '$versionName.'));
}
