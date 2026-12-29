import 'dart:io';

import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:flutter_buildkit/src/app.dart';
import 'package:flutter_buildkit/src/ui/console.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  const question = 'This project is not set up yet';
  late Directory tmp;
  late File file;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('fbk_first_');
    File(p.join(tmp.path, 'pubspec.yaml'))
        .writeAsStringSync('name: demo\nversion: 1.0.0+1\n');
    file = File(p.join(tmp.path, 'flutter_buildkit.yaml'));
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// Starts the menu, answers with [input] and returns what was shown.
  Future<String> menu(List<String> input) async {
    final out = StringBuffer();
    final config = AppConfig.load(tmp.path, env: const {});
    await App(
            project: FlutterProject(tmp.path),
            config: config,
            ledger: await Ledger.open(config.ledgerPath),
            console: Console(
                mode: UiMode.plain,
                readLine: () => input.isEmpty ? null : input.removeAt(0),
                write: out.write))
        .run();
    return '$out';
  }

  test('yes runs the wizard and goes on to the menu', () async {
    final out = await menu(['', '', 'y', 'n', 'n']);
    expect(out, contains(question));
    expect(out.indexOf('Main menu'), greaterThan(out.indexOf('Step 4 of 4')));
    expect(out, isNot(contains('Using the defaults')));
    expect(file.existsSync(), isTrue);
    expect(await menu([]),
        allOf(contains('Main menu'), isNot(contains(question))));
  });

  test('no goes to the menu, and it asks again next time', () async {
    for (var i = 0; i < 2; i++) {
      final out = await menu(['n']);
      expect(out, allOf(contains(question), contains('Using the defaults')));
      expect(out, contains('Main menu'));
      expect(out, isNot(contains('Step 1')));
    }
    expect(file.existsSync(), isFalse);
  });

  test('a cancelled wizard still leads to the menu', () async {
    final out = await menu(['y', '', 'n']);
    expect(out, allOf(contains('Nothing was written'), contains('Main menu')));
    expect(file.existsSync(), isFalse);
  });

  test('other commands do not ask, and a broken config is not replaced',
      () async {
    Future<ProcessResult> run(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        ['bin/flutter_buildkit.dart', '-C', tmp.path, ...args]);
    final list = await run(['list']);
    expect(list.exitCode, 0);
    expect('${list.stdout}${list.stderr}', isNot(contains(question)));

    file.writeAsStringSync('output_dirr: x\n');
    final broken = await run(['--ui', 'plain']);
    expect(broken.exitCode, 78);
    expect('${broken.stdout}', isNot(contains(question)));
    expect(file.readAsStringSync(), 'output_dirr: x\n');
  });
}
