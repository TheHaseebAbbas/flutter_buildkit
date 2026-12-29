import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  final lines = AppConfig.template.split('\n');
  final unused = RegExp(r'^#(?=\s*[\w-]+:(\s|$))(?! \S)');
  final setting = RegExp(r'^\s*[\w-]+:(\s|$)');

  // Every "#key: value" line switched on.
  final all = lines.map((l) => l.replaceFirst(unused, '')).join('\n');
  final everything = loadYaml(all) as Map;

  /// The settings the reader knows below [path], as its error lists them.
  List<String> known(List<String> path) {
    Object y = {'no_such_setting_at_all': 1};
    for (final key in path.reversed) {
      y = {key: y};
    }
    try {
      AppConfig.fromYaml('/p', y as Map<Object?, Object?>);
    } on ConfigException catch (e) {
      final list = RegExp(r'Use (.*)\.$').firstMatch(e.message)!.group(1)!;
      return list.split(', ');
    }
    fail('$path takes anything');
  }

  test('lists every setting', () {
    for (final path in [
      <String>[],
      for (final key in [
        'pre_build',
        'hooks',
        'trace',
        'github',
        'play',
        'crashlytics',
        'sentry',
        'android',
        'retention',
        'delete_policy',
      ])
        [key],
      ['flavors', 'example'],
      ['profiles', 'example-staging'],
    ]) {
      var here = everything;
      for (final key in path) {
        here = here[key] as Map;
      }
      expect(here.keys, unorderedEquals(known(path)), reason: '$path');
    }
    expect((everything['checks'] as Map).keys,
        unorderedEquals(ReleaseCheck.values.map((c) => c.key)));
    for (final token in PathTemplate.tokens) {
      expect(AppConfig.template, contains('{$token}'));
    }
    for (final type in ArtifactType.values) {
      expect(AppConfig.template, contains(type.name));
    }
  });

  test('loads with every setting switched on', () {
    final c = AppConfig.fromYaml('/p', everything.cast());
    expect(c.abis, unorderedEquals(Abi.values));
    expect(c.profiles.keys, ['example-staging']);
    expect(c.github.updateFile, 'update.json');
  });

  test('explains every line', () {
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].replaceFirst(unused, '');
      if (!setting.hasMatch(line)) continue;
      expect(line.contains(' # ') || lines[i - 1].startsWith('# '), isTrue,
          reason: lines[i]);
    }
  });

  test('changes nothing by itself', () {
    final bare = AppConfig.fromYaml('/p', const {}, env: const {});
    final c = AppConfig.fromYaml('/p', loadYaml(AppConfig.template) as Map,
        env: const {});
    expect(c.describe(), bare.describe());
    expect(c.sharedCommands, isEmpty);
  });

  test('using a setting takes the place of its comment', () {
    final e = ConfigEditor.template().set(['abis'], ['arm64']).set(
        ['play', 'service_account_json'],
        'key.json').set(['sentry', 'org'], 'acme');
    expect(e.text, isNot(contains('#abis:')));
    expect(e.text, contains('\nabis: [arm64]\n'));
    expect(e.text,
        contains('\n  service_account_json: key.json    # path of the key.'));
    expect(e.text, contains('\n  org: acme'));
    final c = e.build('/p');
    expect(c.abis, [Abi.arm64]);
    expect(c.sentry.org, 'acme');
  });
}
