import 'flutter_project.dart';

/// Thrown when a version cannot be raised or its release notes are missing.
class VersionException implements Exception {
  /// Creates an exception carrying [message].
  VersionException(this.message);

  /// What is wrong, phrased for the user.
  final String message;
  @override
  String toString() => message;
}

final _versionLine =
    RegExp(r'''^(version:[ \t]*["']?)([^\s"'#]+)''', multiLine: true);

/// The version after [current] for `major`, `minor`, `patch`, `build` or a
/// version such as `1.2.0` or `1.2.0+7`. The code always goes up, since a
/// store and a phone refuse one they have seen.
PubspecVersion nextVersion(PubspecVersion current, String change) {
  final code = current.code + 1;
  final parts = RegExp(r'^(\d+)\.(\d+)\.(\d+)').firstMatch(current.name);
  int part(int i) => parts == null
      ? throw VersionException('The version ${current.name} is not of the form '
          '1.2.3; give the new one in full.')
      : int.parse(parts.group(i)!);
  switch (change) {
    case 'build':
      return PubspecVersion(current.name, code);
    case 'patch':
      return PubspecVersion('${part(1)}.${part(2)}.${part(3) + 1}', code);
    case 'minor':
      return PubspecVersion('${part(1)}.${part(2) + 1}.0', code);
    case 'major':
      return PubspecVersion('${part(1) + 1}.0.0', code);
  }
  final given = RegExp(r'^(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)(?:\+(\d+))?$')
      .firstMatch(change);
  if (given == null) {
    throw VersionException('"$change" is not a version. Use major, minor, '
        'patch, build or a version like 1.2.0+7.');
  }
  final next = PubspecVersion(given.group(1)!,
      given.group(2) == null ? code : int.parse(given.group(2)!));
  if (next.code <= current.code) {
    throw VersionException('The version code ${next.code} is not higher than '
        '${current.code}.');
  }
  return next;
}

/// [pubspec] with its version replaced by [version] and nothing else changed.
String withVersion(String pubspec, PubspecVersion version) {
  if (!_versionLine.hasMatch(pubspec)) {
    throw VersionException('pubspec.yaml has no version line.');
  }
  return pubspec.replaceFirstMapped(
      _versionLine, (m) => '${m.group(1)}$version');
}

/// The text under the heading of [versionName] in [changelog], such as
/// `## 1.2.0 - 2026-10-06` or `## [1.2.0]`; null when there is none.
String? changelogSection(String changelog, String versionName) {
  final heading = RegExp(r'^(#{1,6})\s+\[?v?' +
      RegExp.escape(versionName) +
      r'\]?(?![\w.+-]*\w).*$');
  final lines = changelog.split(RegExp(r'\r?\n'));
  final start = lines.indexWhere(heading.hasMatch);
  if (start < 0) return null;
  final level = heading.firstMatch(lines[start])!.group(1)!.length;
  final next = RegExp('^#{1,$level}\\s');
  final text = lines
      .skip(start + 1)
      .takeWhile((l) => !next.hasMatch(l))
      .join('\n')
      .trim();
  return text.isEmpty ? null : text;
}
