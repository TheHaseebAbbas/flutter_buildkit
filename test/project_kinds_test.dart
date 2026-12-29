import 'dart:io';

import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'builder_test.dart' show FakeFlutter;

/// A build that also notes the hooks and what they were told.
class _Hooks extends FakeFlutter {
  _Hooks(super.projectDir);

  final ran = <String>[];
  Map<String, String> told = {};

  @override
  Future<int> stream(List<String> command,
      {String? workingDirectory,
      Map<String, String>? environment,
      String? logFile}) async {
    if (command.first != 'hook') {
      ran.add('flutter');
      return super.stream(command,
          workingDirectory: workingDirectory,
          environment: environment,
          logFile: logFile);
    }
    ran.add(command.join(' '));
    told = environment!;
    return command.last == 'fails' ? 3 : 0;
  }
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('fbk_kinds_'));
  tearDown(() => tmp.deleteSync(recursive: true));
  File write(String path, String text) => File(p.join(tmp.path, path))
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  group('flavor dimensions', () {
    const flavors = '''
      defaultConfig { applicationId = "com.app" }
      productFlavors {
        create("free") { dimension = "tier"; applicationIdSuffix = ".free" }
        create("dev") { dimension = "env"
          applicationIdSuffix = ".dev" }
        create("prod") { dimension = "env"
          applicationId = "com.prod" }
        create("paid") { dimension = "tier" }
      }''';
    const expected = {
      'devFree': 'com.app.dev.free',
      'devPaid': 'com.app.dev',
      'prodFree': 'com.prod.free',
      'prodPaid': 'com.prod',
    };
    Map<String, String?> parse(String text) => {
          for (final f in parseGradleFlavors(text)) f.name: f.applicationId,
        };

    for (final line in [
      'flavorDimensions += listOf("env", "tier")',
      'flavorDimensions "env", "tier"',
      "flavorDimensions = ['env',\n 'tier']",
      'flavorDimensions("env", "tier")',
      'flavorDimensions += "env"\nflavorDimensions += "tier"',
      'flavorDimensions.addAll(listOf("env", "tier"))',
    ]) {
      test('combines them in the order of $line', () {
        expect(parse('$line\n$flavors'), expected);
      });
    }

    test('one dimension changes nothing', () {
      expect(
          parse('flavorDimensions += "env"\nproductFlavors { '
              'create("dev") { dimension = "env" } }'),
          {'dev': null});
    });
  });

  test('finds the apps of a monorepo, and nothing in an app', () {
    write('pubspec.yaml', 'name: root\nworkspace:\n  - apps/one\n');
    for (final app in ['apps/one', 'apps/two']) {
      write('$app/pubspec.yaml', 'name: x\n');
      write('$app/android/x', '');
    }
    write('packages/lib/pubspec.yaml', 'name: lib\n');
    write('build/old/pubspec.yaml', 'name: old\n');
    write('build/old/android/x', '');
    expect(appsInWorkspace(tmp.path),
        [p.join('apps', 'one'), p.join('apps', 'two')]);
    expect(appsInWorkspace(p.join(tmp.path, 'apps', 'one')), isEmpty);
    write('android/x', '');
    expect(appsInWorkspace(tmp.path), isEmpty);
  });

  group('settings', () {
    Matcher error(String text) => throwsA(isA<ConfigException>()
        .having((e) => e.message, 'message', contains(text)));
    AppConfig config(Map<String, Object?> y) => AppConfig.fromYaml('.', y);

    test('a typing mistake is an error with a suggestion', () {
      expect(() => config({'check': {}}), error('Did you mean "checks"?'));
      expect(
          () => config({
                'delete_policy': {'retain_onn': <String>[]}
              }),
          error('"delete_policy.retain_on"'));
      expect(
          () => config({
                'flavors': {
                  'dev': {'packagename': 'x'}
                }
              }),
          error('"flavors.dev.package_name"'));
      expect(() => config({'colour': 1}), error('Use output_dir'));
      expect(() => config({'play': 'yes'}), error('play must hold settings'));
    });

    test('every documented setting is known', () {
      final rows =
          RegExp(r'^\| `([a-z_.<>0-9]+)` \| .* \| .* \|$', multiLine: true)
              .allMatches(File('doc/configuration.md')
                  .readAsStringSync()
                  .replaceAll('\r\n', '\n')
                  .split('\n## Release checks')
                  .first)
              .map((m) => m.group(1)!)
              .toList();
      expect(rows.length, greaterThan(35));
      for (final row in rows) {
        Object? y;
        for (final key in row.split('.').reversed) {
          y = {key: y};
        }
        expect(() => config((y! as Map).cast()), returnsNormally, reason: row);
      }
    });
  });

  group('hooks', () {
    Future<(_Hooks, Ledger, Object?)> build(Map<String, Object?> hooks) async {
      write('pubspec.yaml', 'name: demo\n');
      final runner = _Hooks(tmp.path);
      final config = AppConfig.fromYaml(tmp.path, {'hooks': hooks});
      final ledger = await Ledger.open(config.ledgerPath);
      Object? error;
      try {
        await FlutterBuilder(
                project: FlutterProject(tmp.path),
                config: config,
                ledger: ledger,
                runner: runner)
            .build(const BuildRequest(
                type: ArtifactType.aab,
                mode: BuildMode.release,
                flavor: 'dev',
                versionName: '1.0.0',
                versionCode: 7));
      } on BuildException catch (e) {
        error = e.message;
      }
      return (runner, ledger, error);
    }

    test('run around the build and hear about it', () async {
      final (runner, ledger, error) = await build({
        'before_build': ['hook one', 'hook two'],
        'after_build': ['hook three'],
      });
      expect(error, isNull);
      expect(runner.ran, ['hook one', 'hook two', 'flutter', 'hook three']);
      expect(runner.told, containsPair('FBK_VERSION', '1.0.0+7'));
      expect(runner.told, containsPair('FBK_FLAVOR', 'dev'));
      expect(
          p.equals(runner.told['FBK_BUILD_DIR']!,
              ledger.resolve(ledger.records.single.outputDir)),
          isTrue);
    });

    test('a failing one before stops the build', () async {
      final (runner, ledger, error) = await build({
        'before_build': ['hook fails', 'hook two']
      });
      expect(runner.ran, ['hook fails']);
      expect(error, contains('exit code 3'));
      expect(ledger.records.single.isFailed, isTrue);
    });

    test('a failing one after keeps the build', () async {
      final (_, ledger, error) = await build({
        'after_build': ['hook fails']
      });
      expect(error, contains('Built and kept'));
      expect(ledger.records.single.isUsable, isTrue);
    });

    test('ask for trust like any other command of the config', () {
      write('pubspec.yaml', 'name: demo\n');
      write('flutter_buildkit.yaml',
          'hooks:\n  after_build: [dart run tool/x.dart]\n');
      expect(AppConfig.load(tmp.path, env: const {}).sharedCommands,
          {'hooks.after_build': 'dart run tool/x.dart'});
    });
  });
}
