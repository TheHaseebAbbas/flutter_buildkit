// Builds a new Flutter app twice with the real tools and checks that nothing
// needed to read its crashes is missing. Needs Flutter, the Android SDK and
// unzip. Run with: dart run tool/real_build.dart
import 'dart:io';

import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:path/path.dart' as p;

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('fbk_real_');
  try {
    await _run(['flutter', 'create', '--platforms=android', 'demo'], tmp.path);
    final app = p.join(tmp.path, 'demo');
    final gradle = File(p.join(app, 'android', 'app', 'build.gradle.kts'));
    gradle.writeAsStringSync('''
${gradle.readAsStringSync()}
android {
    flavorDimensions += "env"
    productFlavors {
        create("dev") { dimension = "env"; applicationIdSuffix = ".dev" }
        create("prod") { dimension = "env" }
    }
}
''');

    // The second build changes nothing, so Gradle reuses its mapping file.
    for (var i = 0; i < 2; i++) {
      await _run([
        Platform.resolvedExecutable,
        p.absolute('bin', 'flutter_buildkit.dart'),
        ...['build', '-C', app, '--flavor', 'dev'],
        '--arg=--target-platform=android-arm64',
      ], Directory.current.path);
    }

    final ledger = await Ledger.open(p.join(app, 'app_builds', 'ledger.json'));
    _check(ledger.records.length == 2, 'two builds are recorded');
    for (final r in ledger.records) {
      final apk = File(ledger.resolve(r.artifacts.single.path));
      final mapping = r.mappingFile;
      _check(mapping != null, '${r.id} has a mapping file');
      _check(
          artifactMappingIds(apk)!
              .contains(mappingFileId(File(ledger.resolve(mapping!)))),
          '${r.id}: the mapping file belongs to the APK');

      final out = p.join(tmp.path, r.id);
      await _run(
          ['unzip', '-q', apk.path, 'lib/arm64-v8a/libapp.so', '-d', out],
          tmp.path);
      final id = readElfBuildId(File(p.join(out, 'lib/arm64-v8a/libapp.so')));
      _check(id != null && r.buildIds.values.single == id,
          '${r.id}: the Dart symbols belong to the APK');
    }
  } finally {
    tmp.deleteSync(recursive: true);
  }
}

Future<void> _run(List<String> command, String dir) async {
  final code =
      await const ProcessRunner().stream(command, workingDirectory: dir);
  _check(code == 0, describeCommand(command));
}

void _check(bool ok, String what) {
  if (!ok) throw StateError('Failed: $what');
  stdout.writeln('ok: $what');
}
