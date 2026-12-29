import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:test/test.dart';

void main() {
  AppConfig config(Object? profile) => AppConfig.fromYaml('.', {
        'profiles': {'x': profile}
      });

  test('a typing mistake in a profile is an error that names the choices', () {
    Matcher error(String text) => throwsA(isA<ConfigException>()
        .having((e) => e.message, 'message', contains(text)));
    expect(() => config({'flavour': 'dev'}), error('"flavour"'));
    expect(() => config({'type': 'zip'}), error('zip'));
    expect(
        () => config({
              'abis': ['arm65']
            }),
        error('arm64, arm, x64 or all'));
    expect(() => config('dev'), error('profiles.x'));
    expect(config(null).profiles['x']!.type, ArtifactType.apk);
  });

  test('all stands for every processor, in a list or alone', () {
    for (final value in <Object>[
      'all',
      ['all'],
      ['arm64', 'all'],
    ]) {
      expect(config({'abis': value}).profiles['x']!.abis,
          unorderedEquals(Abi.values));
      expect(AppConfig.fromYaml('.', {'abis': value}).abis,
          unorderedEquals(Abi.values));
    }
    expect(AppConfig.fromYaml('.', const {'abis': 'arm64'}).abis, [Abi.arm64]);
  });

  test('a layout can use the profile', () {
    final n = BuildNaming(
        appName: 'a',
        flavor: 'beta',
        mode: BuildMode.release,
        versionName: '1.0.0',
        versionCode: 1,
        time: DateTime(2026),
        type: ArtifactType.apk,
        profile: 'beta-staging');
    expect(PathTemplate.parse('{profile}/{mode}', isFolder: true).render(n),
        'beta-staging/release');
  });
}
