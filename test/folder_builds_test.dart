import 'dart:io';

import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:flutter_buildkit/src/services/zip_folder.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Builds a web app: a folder, and the line Flutter ends with.
class _Web extends ProcessRunner {
  _Web(this.dir, {this.says = r'√ Built build/web'});

  final String dir;
  final String says;

  @override
  Future<int> stream(List<String> command,
      {String? workingDirectory,
      Map<String, String>? environment,
      String? logFile}) async {
    for (final (name, text) in [('index.html', 'hi'), ('a/ü.js', 'x' * 999)]) {
      File(p.join(dir, 'build', 'web', name))
        ..createSync(recursive: true)
        ..writeAsStringSync(text);
    }
    File(logFile!).writeAsStringSync('Compiling...  63.3s\n$says\n');
    return 0;
  }

  @override
  Future<ProcessResult> run(List<String> command,
          {String? workingDirectory, Map<String, String>? environment}) async =>
      ProcessResult(0, 0, '{}', '');
}

void main() {
  late Directory tmp;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('fbk_web_');
    File(p.join(tmp.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// What another program finds in [zip].
  Map<String, String> unzip(File zip) {
    final out = Directory(p.join(tmp.path, 'out'))..createSync();
    final r = Platform.isLinux
        ? Process.runSync('unzip', ['-q', zip.path, '-d', out.path])
        : Process.runSync('tar', ['-xf', zip.path, '-C', out.path]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    return {
      for (final f in out.listSync(recursive: true).whereType<File>())
        p.relative(f.path, from: out.path).replaceAll(r'\', '/'):
            f.readAsStringSync(),
    };
  }

  test('other programs can open the zip, and a program can still run',
      () async {
    final folder = Directory(p.join(tmp.path, 'in'))..createSync();
    final run = File(p.join(folder.path, 'run'))..writeAsStringSync('#!');
    File(p.join(folder.path, 'data', 'empty')).createSync(recursive: true);
    if (!Platform.isWindows) Process.runSync('chmod', ['755', run.path]);
    final zip = File(p.join(tmp.path, 'x.zip'));
    await zipFolder(folder, zip);
    expect(unzip(zip), {'run': '#!', 'data/empty': ''});
    if (!Platform.isWindows) {
      final mode = File(p.join(tmp.path, 'out', 'run')).statSync().mode;
      expect(mode & 0x40, isNot(0));
    }
  });

  Future<BuildRecord> build({String? flavor, String? says}) async =>
      FlutterBuilder(
        project: FlutterProject(tmp.path),
        config: AppConfig.fromYaml(tmp.path, const {}),
        ledger: await Ledger.open(p.join(tmp.path, 'app_builds', 'l.json')),
        runner: says == null ? _Web(tmp.path) : _Web(tmp.path, says: says),
      ).build(BuildRequest(
          type: ArtifactType.web,
          mode: BuildMode.release,
          flavor: flavor,
          versionName: '1.0.0',
          versionCode: 1));

  test('a web build is stored as one zip and is not obfuscated', () async {
    final r = await build();
    final zip = File(p.join(tmp.path, 'app_builds', r.artifacts.single.path));
    expect(zip.path, endsWith('-web.zip'));
    expect(unzip(zip).keys, {'index.html', 'a/ü.js'});
    expect(r.obfuscated, isFalse);
    expect(r.command, isNot(contains('--obfuscate')));
    expect(
        File(p.join(tmp.path, 'app_builds', r.outputDir, 'output.zip'))
            .existsSync(),
        isFalse);
  });

  test('says what is not possible', () async {
    Matcher refused(String text) => throwsA(isA<BuildException>()
        .having((e) => e.message, 'message', contains(text)));
    await expectLater(build(flavor: 'dev'), refused('no flavors'));
    await expectLater(build(says: 'Done'), refused('did not say where'));
    expect(ArtifactType.windows.refusalOn('linux'), contains('need windows'));
    expect(ArtifactType.ipa.refusalOn('macos'), isNull);
    expect(ArtifactType.web.isAndroid, isFalse);
  });
}
