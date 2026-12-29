import 'dart:io';

import 'package:args/args.dart';
import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  String next(String current, String change) =>
      '${nextVersion(PubspecVersion.parse(current), change)}';
  Matcher error(String text) => throwsA(isA<VersionException>()
      .having((e) => e.message, 'message', contains(text)));

  test('raises each part and always the code', () {
    expect(next('1.2.3+7', 'patch'), '1.2.4+8');
    expect(next('1.2.3+7', 'minor'), '1.3.0+8');
    expect(next('1.2.3+7', 'major'), '2.0.0+8');
    expect(next('1.2.3+7', 'build'), '1.2.3+8');
    expect(next('1.2.3+7', '3.0.0-beta.1'), '3.0.0-beta.1+8');
    expect(next('1.2.3+7', '1.2.3+20'), '1.2.3+20');
    expect(() => next('1.2.3+7', '1.3.0+7'), error('not higher than 7'));
    expect(() => next('1.2.3+7', 'next'), error('"next"'));
  });

  test('changes only the version in pubspec.yaml', () {
    const text = 'name: demo\r\n'
        'version: 1.2.3+7 # shown in the app\r\n'
        'dependencies:\r\n  x:\r\n    version: 1.2.3+7\r\n';
    expect(withVersion(text, const PubspecVersion('1.2.4', 8)),
        text.replaceFirst('1.2.3+7', '1.2.4+8'));
    expect(() => withVersion('name: x', const PubspecVersion('1.0.0', 1)),
        error('no version'));
  });

  test('finds the section of a version', () {
    const log = '# Changelog\n\n## 1.2.0-beta - x\nold\n'
        '## [1.2.0] - 2026-10-06\n\n- One\n\n### More\n- Two\n\n'
        '## 1.2.01\nno\n## v1.1.0\nfirst\n## 1.0.0\n';
    expect(changelogSection(log, '1.2.0'), '- One\n\n### More\n- Two');
    expect(changelogSection(log, '1.1.0'), 'first');
    expect(changelogSection(log, '1.0.0'), isNull);
    expect(changelogSection(log, '2.0.0'), isNull);
  });

  group('command', () {
    late Directory tmp;
    late StringBuffer err;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('fbk_version_');
      File(p.join(tmp.path, 'pubspec.yaml'))
          .writeAsStringSync('name: demo\nversion: 1.2.0+5\n');
      err = StringBuffer();
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    String git(List<String> args) => (Process.runSync(
                'git',
                [
                  ...['-c', 'user.name=T', '-c', 'user.email=t@example.com'],
                  ...args
                ],
                workingDirectory: tmp.path)
            .stdout as String)
        .trim();

    Future<int> run(List<String> args) {
      final parser = ArgParser();
      addCommandOptions(parser);
      return Cli(
              ledger: Ledger(File(p.join(tmp.path, 'l.json'))),
              project: FlutterProject(tmp.path),
              config: AppConfig.fromYaml(tmp.path, const {}),
              out: StringBuffer(),
              err: err)
          .run('version', parser.parse(['version', ...args]));
    }

    test('--tag commits only when nothing else is changed', () async {
      git(['init', '-q']);
      git(['config', 'user.name', 'T']);
      git(['config', 'user.email', 't@example.com']);
      git(['add', '.']);
      git(['commit', '-q', '-m', 'first']);
      final other = File(p.join(tmp.path, 'a.txt'))..writeAsStringSync('x');
      expect(await run(['patch', '--tag']), 64);
      expect(FlutterProject(tmp.path).version.toString(), '1.2.0+5');

      other.deleteSync();
      expect(await run(['patch', '--tag']), 0, reason: '$err');
      expect(git(['log', '-1', '--format=%s']), 'Version 1.2.1+6');
      expect(git(['tag']), 'v1.2.1');
      expect(git(['status', '--porcelain']), '');
      expect(await run(['1.2.1+9', '--tag']), 64);
    });

    test('notes come from the changelog of each language', () {
      File(p.join(tmp.path, 'C.md')).writeAsStringSync('## 1.2.0\nNew\n');
      final config = AppConfig.fromYaml(tmp.path, {
        'changelogs': {'en-US': 'C.md'}
      });
      expect(releaseNotes(config, '1.2.0'), {'en-US': 'New'});
      expect(() => releaseNotes(config, '1.3.0'), error('1.3.0'));
    });
  });
}
