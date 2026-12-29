import 'dart:convert';
import 'dart:io';

import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Pretends to be `flutter symbolize`: says which symbols it was given.
class _Symbolize extends ProcessRunner {
  final inputs = <String>[];

  @override
  Future<ProcessResult> run(List<String> command,
      {String? workingDirectory, Map<String, String>? environment}) async {
    final text = File(command[command.indexOf('-i') + 1]).readAsStringSync();
    inputs.add(text);
    return ProcessResult(0, 0, '$text\nread with ${command.last}', '');
  }
}

void main() {
  const log = '''
My App 1.0
xy: it broke
Build aaaaaaaa, arm64
#0 0x12
#1 0x34
----
Instance of 'zz' and type 'int'
Build BBBBBBBB, x64
#0 0x56
----
third
Build cccccccc, x64
#0 0x78
the end''';
  final pattern = RegExp('^Build ([0-9a-fA-F]{8})');

  test('each crash keeps the message before its stack; nothing is lost', () {
    final crashes = splitCrashes(log, buildIdPattern: pattern);
    expect(crashes.map((c) => c.buildId), ['aaaaaaaa', 'bbbbbbbb', 'cccccccc']);
    expect(crashes[1].text, contains("Instance of 'zz'"));
    expect(crashes.map((c) => c.text).join('\n'), log);
    expect(splitCrashes('no id\n#0 main'), hasLength(1));
  });

  test('reads each crash with its own build and leaves an unknown one',
      () async {
    final tmp = Directory.systemTemp.createTempSync('fbk_log_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final ledger = await Ledger.open(p.join(tmp.path, 'ledger.json'));
    for (final (id, build) in [('one', 'aaaaaaaa'), ('two', 'bbbbbbbb')]) {
      Directory(p.join(tmp.path, id, 'symbols', 'dart'))
          .createSync(recursive: true);
      File(p.join(tmp.path, id, 'symbols', namesFileName)).writeAsStringSync(
          jsonEncode(['StateError', 'xy', 'Cart', 'zz', 'int', 'int']));
      await ledger.add(BuildRecord(
        id: id,
        appName: 'demo',
        mode: BuildMode.release,
        type: ArtifactType.apk,
        versionName: '1.0.0',
        versionCode: 1,
        createdAt: DateTime.now(),
        outputDir: id,
        artifacts: const [],
        symbolsDir: '$id/symbols',
        obfuscated: true,
        // Two processors: the id decides, not the first file.
        buildIds: {
          'app.android-arm.symbols': '00$build',
          'app.$id.symbols': build
        },
      ));
    }
    final runner = _Symbolize();
    final result = await readCrashLog(
        ledger,
        Symbolicator(
            config: AppConfig.fromYaml(tmp.path, const {}),
            ledger: ledger,
            runner: runner),
        log,
        buildIdPattern: pattern);

    expect(result.builds.map((b) => b.id), ['one', 'two']);
    expect(result.text, contains('app.one.symbols'));
    expect(result.text, contains('app.two.symbols'));
    expect(result.text, contains('StateError (a guess, from xy): it broke'));
    // Two processors share one map of names, so no name is sure.
    expect(result.text,
        contains("Instance of 'Cart' (a guess, from zz) and type 'int'"));
    expect(showNames("type 'zz'", {'zz': 'Cart'}), "type 'Cart'");
    expect(result.problems.single, contains('cccccccc'));
    expect(result.text, contains('#0 0x78\nthe end\n(no symbols'));
    expect(runner.inputs.first,
        contains('virt 0000000000000012 _kDartSnapshotText+0x0'));
  });

  test('the map of names is asked for together with the user\'s own options',
      () {
    BuildRequest request(List<String> extra) => BuildRequest(
        type: ArtifactType.apk,
        mode: BuildMode.release,
        versionName: '1.0.0',
        versionCode: 1,
        extraArgs: extra);
    final args = flutterBuildArgs(
        request(['--extra-gen-snapshot-options=--foo', '--bar']),
        symbolsDir: p.join('out', 'symbols', 'dart'));
    final own = args.where((a) => a.startsWith('--extra-gen')).single;
    expect(own, contains('=--foo,--save-obfuscation-map='));
    expect(own, endsWith(p.join('out', 'symbols', namesFileName)));
    expect(args, contains('--bar'));
    expect(
        flutterBuildArgs(request([]), symbolsDir: p.join('a,b', 'dart'))
            .where((a) => a.startsWith('--extra-gen')),
        isEmpty);
  });

  test('the build id pattern needs one group', () {
    AppConfig config(String v) => AppConfig.fromYaml('.', {
          'trace': {'build_id_pattern': v}
        });
    expect(config('Build ([0-9a-f]+)').buildIdPattern, isNotNull);
    for (final bad in ['Build', '(a)(b)', '(']) {
      expect(() => config(bad), throwsA(isA<ConfigException>()));
    }
  });
}
