import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'builder_test.dart' show FakeFlutter, zipOf;

/// Flutter plus a git, aapt2 and apksigner that say what the test wants.
class _Tools extends FakeFlutter {
  _Tools(super.projectDir, {super.aab});

  String git = '';
  String signer = 'aa' * 32;

  @override
  Future<ProcessResult> run(List<String> command,
      {String? workingDirectory, Map<String, String>? environment}) async {
    final out = command.contains('--porcelain')
        ? git
        : command.contains('-printcert')
            ? 'Owner: CN=Demo\nSHA256: $signer'
            : '{"frameworkVersion":"9.9.9"}';
    return ProcessResult(0, 0, out, '');
  }
}

/// An attribute as aapt2 writes it into the manifest of a bundle.
String _attribute(String name, String value) =>
    '$name\x1a${String.fromCharCode(value.length)}$value';

void main() {
  late Directory tmp;
  late Ledger ledger;
  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('fbk_checks_');
    File(p.join(tmp.path, 'pubspec.yaml'))
        .writeAsStringSync('name: demo\nversion: 1.2.0+5\n');
    ledger = await Ledger.open(p.join(tmp.path, 'app_builds', 'ledger.json'));
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  String manifest({String code = '5', String debuggable = 'false'}) => [
        _attribute('package', 'com.demo'),
        _attribute('versionCode', code),
        _attribute('versionName', '1.2.0'),
        _attribute('debuggable', debuggable),
      ].join();

  Future<BuildRecord> build(Map<String, Object?> yaml,
      {String? manifestText, void Function(_Tools)? tools}) {
    final fake = _Tools(tmp.path,
        aab: zipOf(
            'base/manifest/AndroidManifest.xml', manifestText ?? manifest()));
    tools?.call(fake);
    return FlutterBuilder(
      project: FlutterProject(tmp.path),
      config: AppConfig.fromYaml(tmp.path, yaml),
      ledger: ledger,
      runner: fake,
    ).build(const BuildRequest(
        type: ArtifactType.aab,
        mode: BuildMode.release,
        versionName: '1.2.0',
        versionCode: 5,
        packageName: 'com.demo'));
  }

  Matcher refused(String text) => throwsA(isA<BuildException>()
      .having((e) => e.message, 'message', contains(text)));

  test('uncommitted files stop a build before anything is written', () async {
    await expectLater(
        build({
          'checks': {'clean_git': 'error'}
        }, tools: (t) => t.git = '?? new.dart\n'),
        refused('new.dart'));
    expect(ledger.records, isEmpty);
    expect(Directory(p.join(tmp.path, 'app_builds')).existsSync(), isFalse);
  });

  test('a rejected build is kept but cannot be published', () async {
    await expectLater(
        build({
          'checks': {'signer': 'error', 'version': 'error'},
          'expected_signer': 'bb' * 32,
        }, manifestText: manifest(code: '4')),
        refused('version code is 4, not 5'));

    final reopened = await Ledger.open(ledger.file.path);
    final r = reopened.records.single;
    expect(r.status, BuildStatus.rejected);
    expect(r.rejections, hasLength(2));
    expect(
        File(reopened.resolve(r.artifacts.single.path)).existsSync(), isTrue);
    await expectLater(
        PlayPublisher(
                config: AppConfig.fromYaml(tmp.path, const {}), ledger: ledger)
            .publish(r),
        throwsA(isA<PlayException>()));
  });

  test('right values pass, a warning lets the build through', () async {
    final r = await build({
      'checks': {
        'clean_git': 'error',
        'version_code': 'error',
        'signer': 'error',
        'version': 'error',
        'not_debuggable': 'error',
        'hidden_names': 'warn',
      },
      'expected_signer': ('AA:' * 32).substring(0, 95),
    });
    expect(r.status, BuildStatus.built);
  });

  test('a debuggable release and a check that cannot run are refused',
      () async {
    await expectLater(
        build({
          'checks': {'not_debuggable': 'error'}
        }, manifestText: manifest(debuggable: 'true')),
        refused('it is debuggable'));
    await expectLater(
        build({
          'checks': {'version': 'error'}
        }, manifestText: 'nothing'),
        refused('manifest could not be read'));
    await expectLater(
        build({
          'checks': {'symbols': 'error'}
        }),
        refused('no Dart code'));
  });

  test('a released version code cannot be used again', () async {
    final first = await build(const {});
    await BuildManager(ledger).markPublished(first);
    await expectLater(
        build({
          'checks': {'version_code': 'error'}
        }),
        refused('not higher than the released 5'));
  });

  test('a profile changes single checks; mistakes are errors', () {
    final c = AppConfig.fromYaml('.', {
      'checks': {'signer': 'error', 'version': 'warn'},
      'profiles': {
        'x': {
          'checks': {'signer': 'off'}
        }
      },
    });
    expect(c.checksFor('x'), {
      ReleaseCheck.signer: CheckMode.off,
      ReleaseCheck.version: CheckMode.warn
    });
    for (final bad in [
      {
        'checks': {'signr': 'error'}
      },
      {
        'checks': {'signer': 'yes'}
      },
      {'expected_signer': 'abc'},
    ]) {
      expect(
          () => AppConfig.fromYaml('.', bad), throwsA(isA<ConfigException>()));
    }
  });

  test('reads what aapt2 says about an APK', () {
    final m = ManifestInspector.parseBadging(
        "package: name='com.demo' versionCode='2005' versionName='1.2.0' x\n"
        "sdkVersion:'24'\napplication-debuggable\n")!;
    expect((m.packageName, m.versionCode, m.versionName, m.minSdk),
        ('com.demo', 2005, '1.2.0', 24));
    expect(m.debuggable, isTrue);
    expect(ManifestInspector.parseBadging('error'), isNull);
    expect(ManifestInspector.parseBundle(Uint8List.fromList(utf8.encode('x'))),
        isNull);
  });
}
