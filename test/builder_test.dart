import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'phase2_test.dart' show elfWithBuildId;

/// Pretends to be flutter: writes the files a release build would produce.
class FakeFlutter extends ProcessRunner {
  FakeFlutter(this.projectDir, {this.exitCode = 0, this.aab, this.mapping});

  /// Content of the AAB, and of a mapping file that Gradle left untouched.
  final List<int>? aab;
  final String? mapping;

  final String projectDir;
  final int exitCode;
  final List<List<String>> commands = [];

  void _write(String rel, [String content = 'x']) {
    final f = File(p.join(projectDir, rel))..createSync(recursive: true);
    f.writeAsStringSync(content);
  }

  @override
  Future<int> stream(List<String> command,
      {String? workingDirectory,
      Map<String, String>? environment,
      String? logFile}) async {
    commands.add(command);
    if (command.contains('build') && exitCode == 0) {
      final symbols = command
          .firstWhere((a) => a.startsWith('--split-debug-info='))
          .split('=')
          .last;
      File(p.join(symbols, 'app.android-arm64.symbols'))
          .createSync(recursive: true);
      _write('build/app/outputs/bundle/devRelease/app-dev-release.aab', 'aab');
      if (aab case final bytes?) {
        File(p.join(projectDir,
                'build/app/outputs/bundle/devRelease/app-dev-release.aab'))
            .writeAsBytesSync(bytes);
      }
      const mappingPath = 'build/app/outputs/mapping/devRelease/mapping.txt';
      _write(mappingPath, mapping ?? 'x');
      if (mapping != null) {
        File(p.join(projectDir, mappingPath)).setLastModifiedSync(
            DateTime.now().subtract(const Duration(hours: 3)));
      }
      _write('build/app/outputs/mapping/devRelease/usage.txt');
      _write(
          'build/app/intermediates/merged_native_libs/devRelease/mergeDevReleaseNativeLibs/out/lib/arm64-v8a/libfoo.so');
    }
    return exitCode;
  }

  @override
  Future<ProcessResult> run(List<String> command,
          {String? workingDirectory, Map<String, String>? environment}) async =>
      ProcessResult(0, 0, '{"frameworkVersion":"9.9.9"}', '');
}

/// A zip with one compressed entry, enough for the reader.
List<int> zipOf(String name, String content) => zipOfAll({name: content});

/// A zip with compressed [entries], enough for the reader.
List<int> zipOfAll(Map<String, String> entries) {
  final files = <int>[];
  final directory = <int>[];
  for (final MapEntry(key: name, value: content) in entries.entries) {
    final data = ZLibEncoder(raw: true).convert(utf8.encode(content));
    final nameBytes = utf8.encode(name);
    final local = ByteData(30)
      ..setUint32(0, 0x04034b50, Endian.little)
      ..setUint16(26, nameBytes.length, Endian.little);
    final central = ByteData(46)
      ..setUint32(0, 0x02014b50, Endian.little)
      ..setUint16(10, 8, Endian.little)
      ..setUint32(20, data.length, Endian.little)
      ..setUint16(28, nameBytes.length, Endian.little)
      ..setUint32(42, files.length, Endian.little);
    directory
      ..addAll(central.buffer.asUint8List())
      ..addAll(nameBytes);
    files
      ..addAll(local.buffer.asUint8List())
      ..addAll(nameBytes)
      ..addAll(data);
  }
  final end = ByteData(22)
    ..setUint32(0, 0x06054b50, Endian.little)
    ..setUint16(10, entries.length, Endian.little)
    ..setUint32(12, directory.length, Endian.little)
    ..setUint32(16, files.length, Endian.little);
  return [...files, ...directory, ...end.buffer.asUint8List()];
}

/// Pretends to be flutter: writes one APK or AAB for each entry of [outputs],
/// a file name with the libraries inside it.
class FakeAndroidBuild extends ProcessRunner {
  FakeAndroidBuild(this.projectDir, this.outputs);

  final String projectDir;
  final Map<String, List<String>> outputs;

  @override
  Future<int> stream(List<String> command,
      {String? workingDirectory,
      Map<String, String>? environment,
      String? logFile}) async {
    for (final e in outputs.entries) {
      File(p.join(projectDir, 'build/app/outputs',
          e.key.endsWith('.aab') ? 'bundle/release' : 'flutter-apk', e.key))
        ..createSync(recursive: true)
        ..writeAsBytesSync(zipOfAll({for (final lib in e.value) lib: 'x'}));
    }
    return 0;
  }

  @override
  Future<ProcessResult> run(List<String> command,
          {String? workingDirectory, Map<String, String>? environment}) async =>
      ProcessResult(0, 0, '{}', '');
}

void main() {
  late Directory tmp;
  late FlutterProject project;
  late AppConfig config;
  late Ledger ledger;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('fbl_builder_');
    File(p.join(tmp.path, 'pubspec.yaml'))
        .writeAsStringSync('name: demo\nversion: 1.2.0+5\n');
    project = FlutterProject(tmp.path);
    config = AppConfig.fromYaml(tmp.path, const {});
    ledger = await Ledger.open(config.ledgerPath);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  const request = BuildRequest(
    type: ArtifactType.aab,
    mode: BuildMode.release,
    flavor: 'dev',
    versionName: '1.2.0',
    versionCode: 5,
    packageName: 'com.demo.dev',
    preBuild: ['flutter clean', 'flutter pub get'],
  );

  test('stores artifact, Dart, native and mapping symbols and the ledger row',
      () async {
    final builder = FlutterBuilder(
        project: project,
        config: config,
        ledger: ledger,
        runner: FakeFlutter(tmp.path));
    final record = await builder.build(request);

    final dir = ledger.resolve(record.outputDir);
    expect(p.split(record.outputDir), containsAllInOrder(['dev', 'release']));
    expect(p.split(record.outputDir), isNot(contains('demo')));
    final artifacts = Directory(p.join(dir, 'artifacts'))
        .listSync()
        .map((e) => p.basename(e.path))
        .toList();
    expect(artifacts, hasLength(1));
    expect(artifacts.single,
        matches(RegExp(r'^demo-dev-release-1\.2\.0-b5-\d{8}-\d{6}\.aab$')));
    expect(p.basename(dir), matches(RegExp(r'^1\.2\.0-b5-\d{8}-\d{6}$')));
    expect(
        File(p.join(dir, 'symbols', 'dart', 'app.android-arm64.symbols'))
            .existsSync(),
        isTrue);
    expect(File(p.join(dir, 'symbols', 'mapping', 'mapping.txt')).existsSync(),
        isTrue);
    expect(File(p.join(dir, 'symbols', 'mapping', 'usage.txt')).existsSync(),
        isTrue);
    expect(
        File(p.join(dir, 'symbols', 'native', 'arm64-v8a', 'libfoo.so'))
            .existsSync(),
        isTrue);
    expect(record.mappingFile, endsWith('symbols/mapping/mapping.txt'));
    expect(record.symbolsDir, endsWith('symbols'));
    expect(record.preBuild, ['flutter clean', 'flutter pub get']);
    expect(record.flutterVersion, '9.9.9');
    expect(record.environment['os'], isNotEmpty);
    // The fake tools print JSON, which is not a certificate.
    expect(record.signing, isNull);
    expect(record.artifacts.single.sha256, isNotEmpty);
    expect(ledger.records, hasLength(1));
  });

  group('file names say the processors', () {
    const arm64 = 'lib/arm64-v8a/libapp.so';
    const arm = 'lib/armeabi-v7a/libapp.so';
    const x64 = 'lib/x86_64/libapp.so';

    Future<(List<String>, String)> build(Map<String, List<String>> outputs,
        {bool split = false}) async {
      final record = await FlutterBuilder(
              project: project,
              config:
                  AppConfig.fromYaml(tmp.path, const {'file_name': '{app}'}),
              ledger: ledger,
              runner: FakeAndroidBuild(tmp.path, outputs))
          .build(BuildRequest(
        type: outputs.keys.first.endsWith('.aab')
            ? ArtifactType.aab
            : ArtifactType.apk,
        mode: BuildMode.release,
        versionName: '1.2.0',
        versionCode: 5,
        obfuscate: false,
        splitPerAbi: split,
      ));
      return (
        [for (final a in record.artifacts) p.basename(a.path)]..sort(),
        record.processorsShort
      );
    }

    for (final (what, libs, name, short) in [
      ('one', [arm64], 'demo-arm64-v8a.apk', 'arm64'),
      ('two', [x64, arm64], 'demo-arm64-v8a-x86_64.apk', 'arm64, x64'),
      ('all', [arm64, arm, x64], 'demo-universal.apk', 'all'),
      ('a debug build', ['lib/x86_64/libflutter.so'], 'demo-x86_64.apk', 'x64'),
      ('unknown', ['classes.dex'], 'demo.apk', '-'),
    ]) {
      test('APK: $what', () async {
        final (names, processors) = await build({'app-release.apk': libs});
        expect(names, [name]);
        expect(processors, short);
      });
    }

    test('split', () async {
      final (names, processors) = await build({
        'app-arm64-v8a-release.apk': [arm64],
        'app-armeabi-v7a-release.apk': [arm],
        'app-x86_64-release.apk': [x64],
      }, split: true);
      expect(names,
          ['demo-arm64-v8a.apk', 'demo-armeabi-v7a.apk', 'demo-x86_64.apk']);
      expect(processors, 'all, split');
    });

    test('a bundle says it only when it lacks one', () async {
      Future<List<String>> bundle(List<String> libs) async => (await build({
            'app-release.aab': [for (final l in libs) 'base/$l']
          }))
              .$1;
      expect(await bundle([arm64, arm, x64]), ['demo.aab']);
      expect(await bundle([arm64, arm]), ['demo-arm64-v8a-armeabi-v7a.aab']);
    });
  });

  test('keeps the small copy of the engine only when it is of this build',
      () async {
    final built = elfWithBuildId(List.filled(16, 1));
    for (final (id, isSmall) in [(1, true), (2, false)]) {
      final app = p.join(tmp.path, 'build', 'app');
      File(p.join(app, 'intermediates', 'merged_native_libs', 'devRelease', 'x',
          'out', 'lib', 'arm64-v8a', 'libflutter.so'))
        ..createSync(recursive: true)
        ..writeAsBytesSync([...built, ...List.filled(5000, 1)]);
      File(p.join(app, 'outputs', 'native-debug-symbols', 'devRelease',
          'native-debug-symbols.zip'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(zipOf('arm64-v8a/libflutter.so.sym',
            String.fromCharCodes(elfWithBuildId(List.filled(16, id)))));
      final record = await FlutterBuilder(
              project: project,
              config: config,
              ledger: ledger,
              runner: FakeFlutter(tmp.path))
          .build(request);
      final kept = File(p.join(ledger.resolve(record.symbolsDir!), 'native',
          'arm64-v8a', 'libflutter.so'));
      expect(kept.lengthSync(), built.length + (isSmall ? 0 : 5000));
    }
  });

  group('a mapping file older than the build', () {
    Future<(BuildRecord, String)> build(List<int> aab, String mapping) async {
      final log = StringBuffer();
      final record = await FlutterBuilder(
              project: project,
              config: config,
              ledger: ledger,
              log: log.writeln,
              runner: FakeFlutter(tmp.path, aab: aab, mapping: mapping))
          .build(request);
      return (record, '$log');
    }

    // A library's own marker comes along in the same file.
    final aab = zipOf('base/dex/classes.dex',
        'x~~R8{"pg-map-id":"11aa"}~~R8{"pg-map-id":"22bb"}x');

    test('is kept when its id is in the app', () async {
      final (record, log) = await build(aab, '# pg_map_id: 22bb\n');
      expect(record.mappingFile, isNotNull);
      expect(log, isNot(contains('mapping.txt')));
    });

    test('is refused with a warning when it belongs to another build',
        () async {
      final (record, log) = await build(aab, '# pg_map_id: 33cc\n');
      expect(record.mappingFile, isNull);
      expect(log, contains('belongs to another build'));
    });

    test('is left out without a word when the app was not shrunk', () async {
      final (record, log) =
          await build(zipOf('classes.dex', 'x'), '# pg_map_id: 22bb\n');
      expect(record.mappingFile, isNull);
      expect(log, isNot(contains('mapping.txt')));
    });

    test('is left out with a warning when there is nothing to compare',
        () async {
      final (record, log) = await build(utf8.encode('no zip'), 'no id');
      expect(record.mappingFile, isNull);
      expect(log, contains('no id to compare'));
    });
  });

  test('a failed build is recorded as failed and keeps its log', () async {
    final builder = FlutterBuilder(
        project: project,
        config: config,
        ledger: ledger,
        runner: FakeFlutter(tmp.path, exitCode: 1));
    await expectLater(
        builder.build(request),
        throwsA(isA<BuildException>()
            .having((e) => e.message, 'message', contains('build.log'))));

    final row = ledger.records.single;
    expect(row.status, BuildStatus.failed);
    expect(row.failure!.exitCode, 1);
    expect(row.artifacts, isEmpty);
    expect(row.command, contains('build appbundle'));
    final dir = ledger.resolve(row.outputDir);
    expect(File(p.join(dir, 'build.log')).readAsStringSync(),
        startsWith('\$ flutter build appbundle'));
    expect(File(p.join(dir, 'build_info.json')).existsSync(), isTrue);
    expect(row.events.single.kind, 'build_failed');

    final reopened = await Ledger.open(ledger.file.path);
    expect(reopened.records.single.toJson(), row.toJson());
  });

  test('a failed build can be deleted again', () async {
    final builder = FlutterBuilder(
        project: project,
        config: config,
        ledger: ledger,
        runner: FakeFlutter(tmp.path, exitCode: 2));
    await expectLater(builder.build(request), throwsA(isA<BuildException>()));
    final row = ledger.records.single;

    final result = await BuildManager(ledger).delete([row]);

    expect(result.deleted, hasLength(1));
    expect(ledger.records, isEmpty);
    expect(Directory(ledger.resolve(row.outputDir)).existsSync(), isFalse);
  });

  test('a successful build keeps build.log and records the command', () async {
    final builder = FlutterBuilder(
        project: project,
        config: config,
        ledger: ledger,
        runner: FakeFlutter(tmp.path));
    final record = await builder.build(request);
    expect(
        File(p.join(ledger.resolve(record.outputDir), 'build.log'))
            .existsSync(),
        isTrue);
    expect(record.command, contains('--flavor dev'));
    expect(record.status, BuildStatus.built);
  });

  test('outputs left over from an earlier build are not picked up', () async {
    final stale = File(p.join(
        tmp.path, 'build/app/outputs/bundle/devRelease/old-dev-release.aab'))
      ..createSync(recursive: true);
    stale
        .setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));
    final builder = FlutterBuilder(
        project: project,
        config: config,
        ledger: ledger,
        runner: FakeFlutter(tmp.path));
    final record = await builder.build(request);
    expect(record.artifacts, hasLength(1));
    expect(record.artifacts.single.path, isNot(contains('old')));
  });

  test('pre-build runner stops at the first failing command', () async {
    final fake = FakeFlutter(tmp.path, exitCode: 2);
    final runner =
        PreBuildRunner(project: project, config: config, runner: fake);
    await expectLater(runner.run([PreBuildStep.clean, PreBuildStep.genL10n]),
        throwsA(isA<PreBuildException>()));
    expect(fake.commands, hasLength(1));
  });

  test('pre-build runner returns the labels it ran', () async {
    final fake = FakeFlutter(tmp.path);
    final ran =
        await PreBuildRunner(project: project, config: config, runner: fake)
            .run([PreBuildStep.clean, PreBuildStep.genL10n]);
    expect(ran, ['flutter clean', 'flutter pub get', 'flutter gen-l10n']);
  });
}
