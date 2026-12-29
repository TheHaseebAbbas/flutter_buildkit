import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'builder_test.dart' show zipOf;

/// Pretends to be `gh` and `aapt2`, and keeps what was uploaded.
class _Tools extends ProcessRunner {
  final commands = <List<String>>[];
  final uploaded = <String, String>{};
  bool exists = false;
  bool fails = false;

  @override
  Future<ProcessResult> run(List<String> command,
      {String? workingDirectory, Map<String, String>? environment}) async {
    if (command.contains('badging')) {
      return ProcessResult(
          0,
          0,
          "package: name='com.demo' versionCode='2005' versionName='1.2.0'\n"
              "sdkVersion:'24'\n",
          '');
    }
    commands.add(command);
    if (command.contains('view')) {
      return ProcessResult(
          0, command.contains('release') && !exists ? 1 : 0, '{}', '');
    }
    if (fails) return ProcessResult(0, 1, '', 'no network');
    for (final a in command.skip(4).takeWhile((a) => a != '--repo')) {
      uploaded[p.basename(a)] = latin1.decode(File(a).readAsBytesSync());
    }
    return ProcessResult(0, 0, 'https://github.com/me/app/releases/x\n', '');
  }
}

void main() {
  late Directory tmp;
  late Ledger ledger;
  late _Tools tools;
  late File apk;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('fbk_gh_');
    ledger = await Ledger.open(p.join(tmp.path, 'ledger.json'));
    tools = _Tools();
    apk = File(p.join(tmp.path, 'a', 'artifacts', 'demo-1.2.0-arm64-v8a.apk'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(zipOf('lib/arm64-v8a/libapp.so', 'code'));
    for (final secret in ['names.json', 'mapping/mapping.txt', 'dart/x']) {
      File(p.join(tmp.path, 'a', 'symbols', secret))
        ..createSync(recursive: true)
        ..writeAsStringSync('SECRET');
    }
    await ledger.add(BuildRecord(
      id: 'a',
      appName: 'demo',
      packageName: 'com.demo',
      mode: BuildMode.release,
      type: ArtifactType.apk,
      versionName: '1.2.0',
      versionCode: 5,
      createdAt: DateTime.now(),
      outputDir: 'a',
      symbolsDir: 'a/symbols',
      mappingFile: 'a/symbols/mapping/mapping.txt',
      artifacts: [
        BuildArtifact(
            path: ledger.relativize(apk.path),
            sizeBytes: apk.lengthSync(),
            sha256: '${sha256.convert(apk.readAsBytesSync())}')
      ],
    ));
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  GitHubPublisher publisher() => GitHubPublisher(
      config: AppConfig.fromYaml(tmp.path, {
        'github': {'repo': 'me/app', 'update_file': true}
      }),
      ledger: ledger,
      runner: tools);
  Matcher refused(String text) => throwsA(isA<GitHubException>()
      .having((e) => e.message, 'message', contains(text)));

  test('uploads the APK, checksums and update file, and nothing secret',
      () async {
    final r = await publisher()
        .publish(ledger.records.single, notes: {'en': 'New', 'ur': 'نیا'});

    expect(tools.uploaded.keys,
        {'demo-1.2.0-arm64-v8a.apk', 'SHA256SUMS', 'update.json'});
    expect(tools.uploaded.values.join(), isNot(contains('SECRET')));
    expect(tools.commands.last, contains('--draft'));
    expect(tools.commands.last, containsAllInOrder(['create', 'v1.2.0']));

    final update =
        jsonDecode(utf8.decode(latin1.encode(tools.uploaded['update.json']!)))
            as Map<String, Object?>;
    expect(update['notes'], {'en': 'New', 'ur': 'نیا'});
    final file = (update['files']! as List).single as Map;
    expect(file['abis'], ['arm64-v8a']);
    expect((file['versionCode'], file['minSdk']), (2005, 24));
    expect(
        file['url'],
        'https://github.com/me/app/releases/download/v1.2.0/'
        'demo-1.2.0-arm64-v8a.apk');
    expect(file['sha256'], '${sha256.convert(apk.readAsBytesSync())}');

    // A draft is not published, but its symbols are kept.
    expect(r.isPublished, isFalse);
    expect(r.isRetainedBy(BuildManager.defaultRetainOn), isTrue);
    final again = (await Ledger.open(ledger.file.path)).records.single;
    expect(again.githubUrl, 'https://github.com/me/app/releases/x');
  });

  test('a real release is marked published', () async {
    final r = await publisher().publish(ledger.records.single, draft: false);
    expect(tools.commands.last, isNot(contains('--draft')));
    expect(r.status, BuildStatus.published);
  });

  test('refuses an existing release and a changed file; records no failure',
      () async {
    tools.exists = true;
    await expectLater(
        publisher().publish(ledger.records.single), refused('already'));
    tools
      ..exists = false
      ..fails = true;
    await expectLater(
        publisher().publish(ledger.records.single), refused('no network'));
    apk.writeAsStringSync('other');
    await expectLater(publisher().publish(ledger.records.single),
        refused('changed after the build'));
    expect(ledger.records.single.githubUrl, isNull);
    expect(tools.uploaded, isEmpty);
  });

  test('mistakes in the settings are errors', () {
    for (final bad in [
      {'repo': 'app'},
      {'tag': 'v{version}'},
      {'tag': '-x'},
      {'update_file': '../update.json'},
    ]) {
      expect(() => AppConfig.fromYaml('.', {'github': bad}),
          throwsA(isA<ConfigException>()));
    }
  });
}
