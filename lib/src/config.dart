import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'build_paths.dart';
import 'model/build_options.dart';
import 'services/process_runner.dart';

/// Per-flavor settings. Every field is optional.
class FlavorConfig {
  /// Creates a flavor configuration; all fields are optional.
  const FlavorConfig({
    this.target,
    this.dartDefineFile,
    this.packageName,
    this.firebaseAppId,
    this.sentryProject,
    this.extraArgs = const [],
    this.entryPoints = const {},
  });

  /// Entry point, e.g. `lib/main_dev.dart`.
  final String? target;

  /// File passed to `--dart-define-from-file`.
  final String? dartDefineFile;

  /// Android application id, used for Google Play uploads.
  final String? packageName;

  /// Firebase app id for Crashlytics (`1:123:android:abc`).
  final String? firebaseAppId;

  /// Overrides `sentry.project` for this flavor.
  final String? sentryProject;

  /// Extra arguments appended to the Flutter build command for this flavor.
  final List<String> extraArgs;

  /// Named entry points for this flavor (`name: path`). When set they
  /// replace [target] and the top-level `entry_points`.
  final Map<String, String> entryPoints;

  /// Reads a flavor from its YAML map, using the keys `target`,
  /// `dart_define_file`, `package_name`, `firebase_app_id`, `sentry_project`,
  /// `extra_args` and `entry_points`.
  factory FlavorConfig.fromYaml(Map<Object?, Object?> y) => FlavorConfig(
        entryPoints: AppConfig.parseEntryPoints(
            y['entry_points'], 'flavors.*.entry_points'),
        target: y['target'] as String?,
        dartDefineFile: y['dart_define_file'] as String?,
        packageName: y['package_name'] as String?,
        firebaseAppId: y['firebase_app_id'] as String?,
        sentryProject: y['sentry_project'] as String?,
        extraArgs: _stringList(y['extra_args']),
      );
}

/// A named build (`profiles`): a flavor with everything else decided.
class ProfileConfig {
  /// Creates a profile; everything left out comes from the flavor.
  const ProfileConfig({
    this.flavor,
    this.type = ArtifactType.apk,
    this.mode = BuildMode.release,
    this.abis,
    this.obfuscate,
    this.splitPerAbi,
    this.target,
    this.dartDefineFile,
    this.packageName,
    this.extraArgs = const [],
    this.checks = const {},
  });

  /// Flavor to build, or null for none.
  final String? flavor;

  /// What to build.
  final ArtifactType type;

  /// Build mode.
  final BuildMode mode;

  /// Processors to build for; null leaves the choice to the config.
  final List<Abi>? abis;

  /// Overrides `obfuscate`.
  final bool? obfuscate;

  /// Overrides `split_per_abi`.
  final bool? splitPerAbi;

  /// Overrides the flavor's entry point.
  final String? target;

  /// Overrides the flavor's define file.
  final String? dartDefineFile;

  /// Overrides the flavor's application id.
  final String? packageName;

  /// Arguments added after those of the config and the flavor.
  final List<String> extraArgs;

  /// Release checks that differ from those of the config.
  final Map<ReleaseCheck, CheckMode> checks;

  static const _keys = {
    'flavor',
    'type',
    'mode',
    'abis',
    'obfuscate',
    'split_per_abi',
    'target',
    'dart_define_file',
    'package_name',
    'extra_args',
    'checks',
  };

  /// Reads the profile [name] from its YAML map.
  factory ProfileConfig.fromYaml(String name, Object? yaml) {
    final where = 'profiles.$name';
    if (yaml != null && yaml is! Map) {
      throw ConfigException('$where must hold settings such as flavor: dev.');
    }
    final y = (yaml as Map?) ?? const {};
    for (final k in y.keys) {
      if (!_keys.contains(k)) {
        throw ConfigException(
            '$where: unknown setting "$k". Use ${_keys.join(', ')}.');
      }
    }
    try {
      return ProfileConfig(
        flavor: y['flavor'] as String?,
        type: ArtifactType.parse(y['type'] as String? ?? 'apk'),
        mode: BuildMode.parse(y['mode'] as String? ?? 'release'),
        abis: y['abis'] == null ? null : Abi.parseAll(y['abis']),
        obfuscate: y['obfuscate'] as bool?,
        splitPerAbi: y['split_per_abi'] as bool?,
        target: y['target'] as String?,
        dartDefineFile: y['dart_define_file'] as String?,
        packageName: y['package_name'] as String?,
        extraArgs: _stringList(y['extra_args']),
        checks: AppConfig._checks(y['checks'], '$where.checks'),
      );
    } on FormatException catch (e) {
      throw ConfigException('$where: ${e.message}');
    }
  }
}

/// Which pre-build steps are ticked by default in the build menu.
class PreBuildConfig {
  /// Creates the pre-build defaults: no clean, build_runner and gen-l10n on.
  const PreBuildConfig({
    this.clean = false,
    this.buildRunner = true,
    this.genL10n = true,
    this.buildRunnerArgs = const [],
  });

  /// Run `flutter clean` and `pub get` first (`pre_build.clean`, default false).
  final bool clean;

  /// Run `build_runner build` first (`pre_build.build_runner`, default true).
  final bool buildRunner;

  /// Run `flutter gen-l10n` first (`pre_build.gen_l10n`, default true).
  final bool genL10n;

  /// Arguments for `build_runner build` (`pre_build.build_runner_args`).
  final List<String> buildRunnerArgs;
}

/// Google Play upload settings, from the `play:` section.
class PlayConfig {
  /// Creates Play settings; uploads default to the internal track.
  const PlayConfig({
    this.serviceAccountJson,
    this.defaultTrack = 'internal',
    this.defaultReleaseStatus = 'draft',
    this.uploadMapping = true,
  });

  /// Path to the Google Play service account key (JSON).
  final String? serviceAccountJson;

  /// Track to upload to by default (`play.default_track`), e.g. `internal`.
  final String defaultTrack;

  /// Release status for uploads (`play.default_release_status`), `draft`
  /// unless set. A draft is finished in Play Console, so a wrong pick never
  /// rolls out to users.
  final String defaultReleaseStatus;

  /// Also upload R8 mapping.txt as the deobfuscation file.
  final bool uploadMapping;

  /// Whether a service account key path is configured.
  bool get hasCredentials => serviceAccountJson != null;
}

/// Firebase Crashlytics symbol upload settings, from the `crashlytics:` section.
class CrashlyticsConfig {
  /// Creates Crashlytics settings; enabled and using `firebase` by default.
  const CrashlyticsConfig({this.enabled = true, this.cli = const ['firebase']});

  /// Whether Crashlytics symbol upload is offered (`crashlytics.enabled`).
  final bool enabled;

  /// Command used to run the Firebase CLI (`crashlytics.cli`).
  final List<String> cli;
}

/// Sentry symbol upload settings, from the `sentry:` section.
class SentryConfig {
  /// Creates Sentry settings; enabled and using `sentry-cli` by default.
  const SentryConfig({
    this.enabled = true,
    this.cli = const ['sentry-cli'],
    this.org,
    this.project,
    this.authToken,
    this.url,
  });

  /// Whether Sentry upload is offered (`sentry.enabled`).
  final bool enabled;

  /// Command used to run Sentry CLI (`sentry.cli`).
  final List<String> cli;

  /// Sentry organization slug (`sentry.org`, or SENTRY_ORG); null when unset.
  final String? org;

  /// Sentry project slug (`sentry.project`, or SENTRY_PROJECT); null when unset.
  final String? project;

  /// Prefer the SENTRY_AUTH_TOKEN environment variable over the config file.
  final String? authToken;

  /// Self-hosted Sentry URL; null for sentry.io.
  final String? url;
}

/// GitHub Releases settings (`github`).
class GitHubConfig {
  /// Creates the settings.
  const GitHubConfig({
    this.repo,
    this.tag = 'v{versionName}',
    this.updateFile,
    this.cli = const ['gh'],
  });

  /// Repository that gets the releases, `owner/name`. It may be another than
  /// the one with the code.
  final String? repo;

  /// Tag of a release; may use `{versionName}`, `{versionCode}`, `{flavor}`
  /// and `{profile}`.
  final String tag;

  /// Name of the update file to upload, or null for none.
  final String? updateFile;

  /// Command that runs the GitHub CLI.
  final List<String> cli;

  /// Reads the settings from the YAML map [y].
  factory GitHubConfig.fromYaml(Map<Object?, Object?> y) {
    final repo = y['repo'] as String?;
    if (repo != null && !RegExp(r'^[\w.-]+/[\w.-]+$').hasMatch(repo)) {
      throw ConfigException('github.repo must look like owner/name.');
    }
    final tag = y['tag'] as String? ?? 'v{versionName}';
    final bare = tag.replaceAll(
        RegExp(r'\{(versionName|versionCode|flavor|profile)\}'), 'x');
    if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$').hasMatch(bare)) {
      throw ConfigException('github.tag may hold letters, digits, ".", "-", '
          '"_" and {versionName}, {versionCode}, {flavor}, {profile}.');
    }
    final update = y['update_file'];
    if (update is String &&
        !RegExp(r'^[A-Za-z0-9._-]+\.json$').hasMatch(update)) {
      throw ConfigException('github.update_file must be true, false or a name '
          'such as update.json.');
    }
    return GitHubConfig(
      repo: repo,
      tag: tag,
      updateFile: switch (update) {
        null || false => null,
        true => 'update.json',
        _ => '$update',
      },
      cli: AppConfig._command(y['cli'], const ['gh']),
    );
  }
}

/// Settings for one Flutter project, read from `flutter_buildkit.yaml`
/// in the project root, with secrets taken from environment variables.
class AppConfig {
  /// Creates a config for [projectDir]; unset options take their defaults.
  const AppConfig({
    required this.projectDir,
    this.configFile,
    this.localConfigFile,
    this.outputDir = 'app_builds',
    this.outputLayout,
    this.fileName,
    this.entryPoints = const {},
    this.ledgerFile,
    this.flutter = const ['flutter'],
    this.obfuscate = true,
    this.splitPerAbi = false,
    this.extraBuildArgs = const [],
    this.preBuild = const PreBuildConfig(),
    this.androidRetrace,
    this.androidNdkStack,
    this.flavors = const {},
    this.profiles = const {},
    this.abis = const [],
    this.checks = const {},
    this.expectedSigner,
    this.knownClasses = const [],
    this.buildIdPattern,
    this.changelogs = const {},
    this.beforeBuild = const [],
    this.afterBuild = const [],
    this.github = const GitHubConfig(),
    this.play = const PlayConfig(),
    this.crashlytics = const CrashlyticsConfig(),
    this.sentry = const SentryConfig(),
    this.retainOn = const {'published', 'alpha', 'beta', 'production'},
    this.logRetentionDays = 90,
    this.symbolsKeepLast,
    this.sharedCommands = const {},
    this.warnings = const [],
  });

  /// Config file names looked for in the project root, in order.
  static const fileNames = ['flutter_buildkit.yaml', 'flutter_buildkit.yml'];

  /// Absolute or relative path of the Flutter project root.
  final String projectDir;

  /// The file this config was read from, or null when defaults are used.
  final String? configFile;

  /// The personal overlay (`flutter_buildkit.local.yaml`) merged over
  /// [configFile], or null when there is none.
  final String? localConfigFile;

  /// What keeps a build's symbols and row when it is deleted: `published`,
  /// `play` (any upload) or Play track names. See `BuildRecord.isRetainedBy`.
  final Set<String> retainOn;

  /// `prune` removes `build.log` files, and failed builds, older than this
  /// many days. Null keeps them forever.
  final int? logRetentionDays;

  /// `prune` removes the local symbols of released builds beyond the newest
  /// N per app and flavor, but only those already uploaded to a crash tool.
  /// Null keeps every build's symbols.
  final int? symbolsKeepLast;

  /// Executables the shared config file chooses (`flutter`, `sentry.cli`, ...),
  /// by key. Running a cloned repo's config launches these, so the front ends
  /// ask before the first run (see `ConfigTrust`). Empty when the user's own
  /// overlay or environment supplies them.
  final Map<String, String> sharedCommands;

  /// Problems noticed while loading, such as a token stored in the YAML.
  final List<String> warnings;

  /// Root of the build folder tree, relative to [projectDir] unless absolute.
  final String outputDir;

  /// Folder layout inside [outputDir]: a preset id or a template (see
  /// [LayoutPreset], [PathTemplate]). Null means the default.
  final String? outputLayout;

  /// Artifact file name template, without extension.
  final String? fileName;

  /// Named entry points shared by all flavors (`name: path`). A path may use
  /// `{flavor}`, e.g. `lib/main_{flavor}.dart`.
  final Map<String, String> entryPoints;

  /// Ledger path; defaults to `<outputDir>/ledger.json`.
  final String? ledgerFile;

  /// Command used to run Flutter, e.g. `[fvm, flutter]`.
  final List<String> flutter;

  /// Obfuscate release and profile builds (`obfuscate`, default true).
  final bool obfuscate;

  /// Build one APK per ABI (`split_per_abi`, default false).
  final bool splitPerAbi;

  /// Extra arguments added to every build (`extra_build_args`).
  final List<String> extraBuildArgs;

  /// Default pre-build steps (`pre_build`).
  final PreBuildConfig preBuild;

  /// Paths to `retrace` and `ndk-stack` when they are not on PATH or found
  /// through ANDROID_HOME / ANDROID_NDK_HOME.
  final String? androidRetrace;

  /// Path to `ndk-stack` (`android.ndk_stack`, or FBK_NDK_STACK).
  final String? androidNdkStack;

  /// Per-flavor settings by flavor name (`flavors`).
  final Map<String, FlavorConfig> flavors;

  /// Named builds (`profiles`).
  final Map<String, ProfileConfig> profiles;

  /// Processors to build APKs and AABs for (`abis`); empty for Flutter's own
  /// choice.
  final List<Abi> abis;

  /// Release checks (`checks`); a check that is not named is off.
  final Map<ReleaseCheck, CheckMode> checks;

  /// SHA-256 of the certificate that must sign releases (`expected_signer`).
  final String? expectedSigner;

  /// Classes of the app whose names must not be readable in a release
  /// (`known_classes`).
  final List<String> knownClasses;

  /// How the app's own crash log names its build (`trace.build_id_pattern`);
  /// null for Dart's `build_id: '...'`.
  final RegExp? buildIdPattern;

  /// Changelog files by language (`changelogs`), the source of release notes.
  final Map<String, String> changelogs;

  /// Commands run before each build (`hooks.before_build`).
  final List<List<String>> beforeBuild;

  /// Commands run after each build that succeeded (`hooks.after_build`).
  final List<List<String>> afterBuild;

  /// The checks for a build of [profile]: the profile's over the config's.
  Map<ReleaseCheck, CheckMode> checksFor(String? profile) =>
      {...checks, ...?profiles[profile]?.checks};

  /// GitHub Releases settings (`github`).
  final GitHubConfig github;

  /// Google Play settings (`play`).
  final PlayConfig play;

  /// Crashlytics settings (`crashlytics`).
  final CrashlyticsConfig crashlytics;

  /// Sentry settings (`sentry`).
  final SentryConfig sentry;

  /// [outputDir] resolved to a normalized absolute path.
  String get outputRoot => _resolve(outputDir);

  /// True when [outputRoot] is inside the Flutter project, where the app
  /// name is already known from the project folder.
  bool get outputInsideProject => p.isWithin(projectDir, outputRoot);

  /// The layout actually used. A preset that starts with `{app}/` drops that
  /// folder while the output lives inside the project (it would only repeat
  /// the project's name) and keeps it when the output is somewhere else, so
  /// several apps can share one folder. Custom templates are used as written.
  String get effectiveLayout {
    final layout = outputLayout ?? LayoutPreset.byFlavor.template;
    final isPreset = LayoutPreset.values.any((x) => x.template == layout);
    const prefix = '{app}/';
    if (isPreset && layout.startsWith(prefix) && outputInsideProject) {
      return layout.substring(prefix.length);
    }
    return layout;
  }

  /// Resolved path of the ledger file, `<outputRoot>/ledger.json` by default.
  String get ledgerPath => ledgerFile == null
      ? p.join(outputRoot, 'ledger.json')
      : _resolve(ledgerFile!);

  /// Settings for the flavor [name]; empty defaults when null or unknown.
  FlavorConfig flavor(String? name) => name == null
      ? const FlavorConfig()
      : flavors[name] ?? const FlavorConfig();

  String _resolve(String path) =>
      p.normalize(p.isAbsolute(path) ? path : p.join(projectDir, path));

  /// Loads config for [projectDir]. [explicitPath] wins over the default
  /// file names; [env] overrides secrets (defaults to the process env).
  static AppConfig load(String projectDir,
      {String? explicitPath, Map<String, String>? env}) {
    env ??= Platform.environment;
    String? path = explicitPath;
    if (path == null) {
      for (final name in fileNames) {
        final candidate = p.join(projectDir, name);
        if (File(candidate).existsSync()) {
          path = candidate;
          break;
        }
      }
    }
    Map<Object?, Object?> y = const {};
    final warnings = <String>[];
    if (path != null) {
      final file = File(path);
      if (!file.existsSync()) {
        throw ConfigException('Config file not found: $path');
      }
      final doc = loadYaml(file.readAsStringSync());
      if (doc != null && doc is! Map) {
        throw ConfigException('$path must contain a YAML map.');
      }
      y = (doc as Map?) ?? const {};
    }
    final shared = Map<Object?, Object?>.of(y);
    // A personal overlay next to the config (`flutter_buildkit.local.yaml`)
    // wins over it: commit the shared file, keep secrets and machine paths
    // in the overlay and out of git.
    String? local;
    final base = path ?? p.join(projectDir, fileNames.first);
    for (final candidate in [
      '${p.withoutExtension(base)}.local${p.extension(base)}',
      if (path == null) p.join(projectDir, 'flutter_buildkit.local.yml'),
    ]) {
      if (File(candidate).existsSync()) {
        local = candidate;
        break;
      }
    }
    if (local != null) {
      final doc = loadYaml(File(local).readAsStringSync());
      if (doc != null && doc is! Map) {
        throw ConfigException('$local must contain a YAML map.');
      }
      y = _merge(y, (doc as Map?) ?? const {});
    }
    final config = fromYaml(projectDir, y,
        env: env, configFile: path, localConfigFile: local);
    if (_map(shared['sentry'])['auth_token'] != null &&
        env['SENTRY_AUTH_TOKEN'] == null) {
      warnings.add('sentry.auth_token is stored in ${p.basename(path!)}. '
          'Use SENTRY_AUTH_TOKEN or the local overlay so it stays out of git.');
    }
    final key = config.play.serviceAccountJson;
    if (key != null &&
        p.isWithin(projectDir, key) &&
        !_gitIgnored(projectDir, key)) {
      warnings.add('The Play key $key is inside the project and not ignored '
          'by git. Move it out or add it to .gitignore.');
    }
    return AppConfig._withShared(
        config, _sharedCommands(shared, y, env), warnings);
  }

  static const _commandKeys = {
    'flutter': ['flutter'],
    'crashlytics.cli': ['crashlytics', 'cli'],
    'sentry.cli': ['sentry', 'cli'],
    'github.cli': ['github', 'cli'],
    'hooks.before_build': ['hooks', 'before_build'],
    'hooks.after_build': ['hooks', 'after_build'],
    'android.retrace': ['android', 'retrace'],
    'android.ndk_stack': ['android', 'ndk_stack'],
  };

  static const _commandEnv = {
    'flutter': 'FBK_FLUTTER',
    'android.retrace': 'FBK_RETRACE',
    'android.ndk_stack': 'FBK_NDK_STACK',
  };

  /// Commands set by the shared file that neither the overlay nor the
  /// environment replaced.
  static Map<String, String> _sharedCommands(Map<Object?, Object?> shared,
      Map<Object?, Object?> merged, Map<String, String> env) {
    Object? at(Map<Object?, Object?> m, List<String> path) {
      Object? cur = m;
      for (final k in path) {
        cur = cur is Map ? cur[k] : null;
      }
      return cur;
    }

    final out = <String, String>{};
    for (final e in _commandKeys.entries) {
      final v = at(shared, e.value);
      if (v == null || env.containsKey(_commandEnv[e.key])) continue;
      if ('${at(merged, e.value)}' != '$v') continue;
      out[e.key] =
          v is List ? v.join(e.key.startsWith('hooks') ? ' ; ' : ' ') : '$v';
    }
    return out;
  }

  static bool _gitIgnored(String dir, String file) {
    try {
      final r = Process.runSync('git', ['check-ignore', '-q', file],
          workingDirectory: dir);
      return r.exitCode != 1;
    } on ProcessException {
      return true; // no git: nothing to say
    }
  }

  AppConfig._withShared(
      AppConfig c, Map<String, String> commands, List<String> warnings)
      : this(
          projectDir: c.projectDir,
          configFile: c.configFile,
          localConfigFile: c.localConfigFile,
          outputDir: c.outputDir,
          outputLayout: c.outputLayout,
          fileName: c.fileName,
          entryPoints: c.entryPoints,
          ledgerFile: c.ledgerFile,
          flutter: c.flutter,
          obfuscate: c.obfuscate,
          splitPerAbi: c.splitPerAbi,
          extraBuildArgs: c.extraBuildArgs,
          preBuild: c.preBuild,
          androidRetrace: c.androidRetrace,
          androidNdkStack: c.androidNdkStack,
          flavors: c.flavors,
          profiles: c.profiles,
          abis: c.abis,
          checks: c.checks,
          expectedSigner: c.expectedSigner,
          knownClasses: c.knownClasses,
          buildIdPattern: c.buildIdPattern,
          changelogs: c.changelogs,
          beforeBuild: c.beforeBuild,
          afterBuild: c.afterBuild,
          github: c.github,
          play: c.play,
          crashlytics: c.crashlytics,
          sentry: c.sentry,
          retainOn: c.retainOn,
          logRetentionDays: c.logRetentionDays,
          symbolsKeepLast: c.symbolsKeepLast,
          sharedCommands: commands,
          warnings: warnings,
        );

  /// Builds a config from the parsed YAML map [y].
  ///
  /// [env] overrides some keys and supplies secrets; [configFile] is only
  /// recorded. Throws [ConfigException] for invalid values.
  static AppConfig fromYaml(String projectDir, Map<Object?, Object?> y,
      {Map<String, String> env = const {},
      String? configFile,
      String? localConfigFile}) {
    _checkKeys(y, _keys, '');
    final playY = _map(y['play']);
    final crashY = _map(y['crashlytics']);
    final sentryY = _map(y['sentry']);
    final flavorsY = _map(y['flavors']);
    final preY = _map(y['pre_build']);
    final androidY = _map(y['android']);

    String? expand(String? path) {
      if (path == null || path.isEmpty) return null;
      final home = env['HOME'] ?? env['USERPROFILE'];
      if (path.startsWith('~') && home != null) {
        path = p.join(home, path.substring(path.startsWith('~/') ? 2 : 1));
      }
      return p.isAbsolute(path) ? path : p.join(projectDir, path);
    }

    return AppConfig(
      projectDir: projectDir,
      configFile: configFile,
      localConfigFile: localConfigFile,
      logRetentionDays: _map(y['retention']).containsKey('log_days')
          ? _positiveInt(_map(y['retention'])['log_days'], 'retention.log_days')
          : 90,
      symbolsKeepLast: _positiveInt(_map(y['retention'])['symbols_keep_last'],
          'retention.symbols_keep_last'),
      retainOn: y['delete_policy'] == null
          ? const {'published', 'alpha', 'beta', 'production'}
          : _stringList(_map(y['delete_policy'])['retain_on']).toSet(),
      outputDir: y['output_dir'] as String? ?? 'app_builds',
      outputLayout: _layout(y['output_layout']),
      fileName: _fileName(y['file_name']),
      entryPoints: parseEntryPoints(y['entry_points'], 'entry_points'),
      ledgerFile: y['ledger'] as String?,
      flutter: _command(env['FBK_FLUTTER'] ?? y['flutter'], const ['flutter']),
      obfuscate: y['obfuscate'] as bool? ?? true,
      splitPerAbi: y['split_per_abi'] as bool? ?? false,
      extraBuildArgs: _stringList(y['extra_build_args']),
      androidRetrace: env['FBK_RETRACE'] ?? androidY['retrace'] as String?,
      androidNdkStack: env['FBK_NDK_STACK'] ?? androidY['ndk_stack'] as String?,
      preBuild: PreBuildConfig(
        clean: preY['clean'] as bool? ?? false,
        buildRunner: preY['build_runner'] as bool? ?? true,
        genL10n: preY['gen_l10n'] as bool? ?? true,
        buildRunnerArgs: preY['build_runner_args'] == null
            ? const []
            : _stringList(preY['build_runner_args']),
      ),
      flavors: {
        for (final e in flavorsY.entries)
          '${e.key}': FlavorConfig.fromYaml(_map(e.value)),
      },
      profiles: {
        for (final e in _map(y['profiles']).entries)
          '${e.key}': ProfileConfig.fromYaml('${e.key}', e.value),
      },
      abis: _abis(y['abis']),
      checks: _checks(y['checks'], 'checks'),
      expectedSigner: _signer(y['expected_signer']),
      knownClasses: _stringList(y['known_classes']),
      changelogs: {
        for (final e in _map(y['changelogs']).entries) '${e.key}': '${e.value}',
      },
      beforeBuild: _hooks(y, 'before_build'),
      afterBuild: _hooks(y, 'after_build'),
      buildIdPattern: _pattern(_map(y['trace'])['build_id_pattern']),
      github: GitHubConfig.fromYaml(_map(y['github'])),
      play: PlayConfig(
        serviceAccountJson: expand(env['PLAY_SERVICE_ACCOUNT_JSON'] ??
            playY['service_account_json'] as String?),
        defaultTrack: playY['default_track'] as String? ?? 'internal',
        defaultReleaseStatus:
            playY['default_release_status'] as String? ?? 'draft',
        uploadMapping: playY['upload_mapping'] as bool? ?? true,
      ),
      crashlytics: CrashlyticsConfig(
        enabled: crashY['enabled'] as bool? ?? true,
        cli: _command(crashY['cli'], const ['firebase']),
      ),
      sentry: SentryConfig(
        enabled: sentryY['enabled'] as bool? ?? true,
        cli: _command(sentryY['cli'], const ['sentry-cli']),
        org: env['SENTRY_ORG'] ?? sentryY['org'] as String?,
        project: env['SENTRY_PROJECT'] ?? sentryY['project'] as String?,
        authToken: env['SENTRY_AUTH_TOKEN'] ?? sentryY['auth_token'] as String?,
        url: env['SENTRY_URL'] ?? sentryY['url'] as String?,
      ),
    );
  }

  /// Every setting. A map holds the settings below a key, `*` stands for any
  /// name, and null means that the reader of that key checks what is in it.
  static const _keys = <String, Object?>{
    'output_dir': null,
    'output_layout': null,
    'file_name': null,
    'entry_points': null,
    'ledger': null,
    'flutter': null,
    'obfuscate': null,
    'split_per_abi': null,
    'extra_build_args': null,
    'abis': null,
    'checks': null,
    'expected_signer': null,
    'known_classes': null,
    'changelogs': null,
    'profiles': null,
    'hooks': {'before_build': null, 'after_build': null},
    'trace': {'build_id_pattern': null},
    'github': {'repo': null, 'tag': null, 'update_file': null, 'cli': null},
    'pre_build': {
      'clean': null,
      'build_runner': null,
      'gen_l10n': null,
      'build_runner_args': null,
    },
    'flavors': {
      '*': {
        'target': null,
        'dart_define_file': null,
        'package_name': null,
        'firebase_app_id': null,
        'sentry_project': null,
        'extra_args': null,
        'entry_points': null,
      },
    },
    'play': {
      'service_account_json': null,
      'default_track': null,
      'default_release_status': null,
      'upload_mapping': null,
    },
    'crashlytics': {'enabled': null, 'cli': null},
    'sentry': {
      'enabled': null,
      'cli': null,
      'org': null,
      'project': null,
      'auth_token': null,
      'url': null,
    },
    'android': {'retrace': null, 'ndk_stack': null},
    'retention': {'log_days': null, 'symbols_keep_last': null},
    'delete_policy': {'retain_on': null},
  };

  /// A typing mistake must not turn off a check in silence.
  static void _checkKeys(
      Map<Object?, Object?> y, Map<String, Object?> known, String where) {
    for (final e in y.entries) {
      final key = '${e.key}';
      if (!known.containsKey(key) && !known.containsKey('*')) {
        final near = known.keys
            .where((k) => _distance(key, k) <= 1 + k.length ~/ 5)
            .toList()
          ..sort((a, b) => _distance(key, a).compareTo(_distance(key, b)));
        throw ConfigException('Unknown setting "$where$key". '
            '${near.isEmpty ? 'Use ${known.keys.join(', ')}.' : 'Did you mean "$where${near.first}"?'}');
      }
      final below = known[key] ?? known['*'];
      if (below is! Map<String, Object?> || e.value == null) continue;
      final value = e.value;
      if (value is! Map) {
        throw ConfigException('$where$key must hold settings, such as '
            '${below.keys.first == '*' ? 'a name' : below.keys.first}.');
      }
      _checkKeys(value, below, '$where$key.');
    }
  }

  /// How many letters to add, drop or change to get from [a] to [b].
  static int _distance(String a, String b) {
    var row = List.generate(b.length + 1, (i) => i);
    for (var i = 0; i < a.length; i++) {
      final next = [i + 1];
      for (var j = 0; j < b.length; j++) {
        next.add([
          row[j + 1] + 1,
          next[j] + 1,
          row[j] + (a[i] == b[j] ? 0 : 1),
        ].reduce((x, y) => x < y ? x : y));
      }
      row = next;
    }
    return row.last;
  }

  static Map<ReleaseCheck, CheckMode> _checks(Object? v, String where) {
    if (v == null) return const {};
    if (v is! Map) {
      throw ConfigException('$where must map a check to off, warn or error.');
    }
    return {
      for (final e in v.entries)
        ReleaseCheck.values.firstWhere((c) => c.key == e.key,
                orElse: () => throw ConfigException(
                    '$where: unknown check "${e.key}". Use '
                    '${ReleaseCheck.values.map((c) => c.key).join(', ')}.')):
            CheckMode.values.firstWhere((m) => m.name == e.value,
                orElse: () => throw ConfigException(
                    '$where.${e.key} must be off, warn or error.')),
    };
  }

  static List<List<String>> _hooks(Map<Object?, Object?> y, String key) {
    final v = _map(y['hooks'])[key];
    if (v == null) return const [];
    if (v is! List) {
      throw ConfigException('hooks.$key must be a list of commands.');
    }
    return [
      for (final command in v)
        switch (_command(command, const [])) {
          [] => throw ConfigException('hooks.$key has an empty command.'),
          final parts => parts,
        },
    ];
  }

  static RegExp? _pattern(Object? v) {
    if (v == null) return null;
    const where = 'trace.build_id_pattern';
    try {
      final pattern = RegExp('$v');
      // With an empty alternative it matches '' and shows its group count.
      if (RegExp('$v|').firstMatch('')!.groupCount == 1) return pattern;
    } on FormatException catch (e) {
      throw ConfigException('$where: ${e.message}.');
    }
    throw ConfigException('$where needs one group around the id, such as '
        "'Build ([0-9a-f]{32})'.");
  }

  static String? _signer(Object? v) {
    if (v == null) return null;
    final hex = '$v'.replaceAll(':', '').toLowerCase();
    if (RegExp(r'^[0-9a-f]{64}$').hasMatch(hex)) return hex;
    throw ConfigException(
        'expected_signer must be the SHA-256 of a certificate, 64 hex digits.');
  }

  static List<Abi> _abis(Object? v) {
    try {
      return Abi.parseAll(v);
    } on FormatException catch (e) {
      throw ConfigException('abis: ${e.message}');
    }
  }

  static int? _positiveInt(Object? v, String key) {
    if (v == null) return null;
    if (v is int && v > 0) return v;
    throw ConfigException('$key must be a whole number above 0 (or left out).');
  }

  static String? _layout(Object? v) {
    if (v == null) return null;
    final resolved = BuildPaths.resolveLayout('$v');
    try {
      PathTemplate.parse(resolved, isFolder: true);
    } on PathTemplateException catch (e) {
      throw ConfigException('output_layout: $e Presets: '
          '${LayoutPreset.values.map((p) => p.id).join(', ')}.');
    }
    return resolved;
  }

  static String? _fileName(Object? v) {
    if (v == null) return null;
    try {
      PathTemplate.parse('$v', isFolder: false);
    } on PathTemplateException catch (e) {
      throw ConfigException('file_name: $e');
    }
    return '$v';
  }

  /// Reads `entry_points:` (`name: path`), checking names and paths.
  static Map<String, String> parseEntryPoints(Object? v, String where) {
    if (v == null) return const {};
    if (v is! Map) {
      throw ConfigException('$where must map a name to a Dart file, e.g. '
          'admin: lib/main_admin.dart.');
    }
    final out = <String, String>{};
    for (final e in v.entries) {
      final name = '${e.key}';
      if (!RegExp(r'^[A-Za-z][A-Za-z0-9_-]*$').hasMatch(name)) {
        throw ConfigException('$where: "$name" is not a valid name (letters, '
            'digits, "_" or "-", starting with a letter).');
      }
      final path = e.value;
      if (path is! String || path.trim().isEmpty) {
        throw ConfigException('$where.$name needs a path to a Dart file.');
      }
      out[name] = path.trim().replaceAll(r'\', '/');
    }
    return out;
  }

  /// [overlay] merged over [base]: maps are merged key by key, everything
  /// else (including lists) is replaced.
  static Map<Object?, Object?> _merge(
      Map<Object?, Object?> base, Map<Object?, Object?> overlay) {
    final result = Map<Object?, Object?>.of(base);
    for (final e in overlay.entries) {
      final old = result[e.key];
      result[e.key] = old is Map && e.value is Map
          ? _merge(old.cast<Object?, Object?>(),
              (e.value as Map).cast<Object?, Object?>())
          : e.value;
    }
    return result;
  }

  static Map<Object?, Object?> _map(Object? v) =>
      v is Map ? v.cast<Object?, Object?>() : const {};

  static List<String> _command(Object? v, List<String> fallback) {
    if (v is String && v.trim().isNotEmpty) {
      return splitCommandLine(v.trim());
    }
    if (v is List && v.isNotEmpty) return [for (final s in v) '$s'];
    return fallback;
  }

  /// The effective settings, one `key: value` per line, secrets masked.
  String describe() {
    String mask(String? v) =>
        v == null ? '(not set)' : 'set (${v.length} chars)';
    String list(List<String> v) => v.isEmpty ? '[]' : v.join(' ');
    final lines = <String, String>{
      'config file': configFile ?? '(none; defaults)',
      if (localConfigFile != null) 'local overlay': localConfigFile!,
      'project': projectDir,
      'output_dir': outputRoot,
      'output_layout': effectiveLayout,
      'file_name': fileName ?? BuildPaths.defaultFileName,
      'entry_points': entryPoints.isEmpty
          ? '(none; detected from lib/main*.dart)'
          : entryPoints.entries.map((e) => '${e.key}=${e.value}').join(' '),
      'ledger': ledgerPath,
      'flutter': flutter.join(' '),
      'obfuscate': '$obfuscate',
      'split_per_abi': '$splitPerAbi',
      'abis': list([for (final a in abis) a.name]),
      'extra_build_args': list(extraBuildArgs),
      'pre_build.clean': '${preBuild.clean}',
      'pre_build.build_runner': '${preBuild.buildRunner}',
      'pre_build.gen_l10n': '${preBuild.genL10n}',
      'pre_build.build_runner_args': list(preBuild.buildRunnerArgs),
      'play.service_account_json': play.serviceAccountJson ?? '(not set)',
      'play.default_track': play.defaultTrack,
      'play.default_release_status': play.defaultReleaseStatus,
      'play.upload_mapping': '${play.uploadMapping}',
      'github.repo': github.repo ?? '(not set)',
      'github.tag': github.tag,
      'github.update_file': github.updateFile ?? '(none)',
      'crashlytics.enabled': '${crashlytics.enabled}',
      'crashlytics.cli': crashlytics.cli.join(' '),
      'sentry.enabled': '${sentry.enabled}',
      'sentry.cli': sentry.cli.join(' '),
      'sentry.org': sentry.org ?? '(not set)',
      'sentry.project': sentry.project ?? '(not set)',
      'sentry.url': sentry.url ?? 'sentry.io',
      'sentry.auth_token': mask(sentry.authToken),
      'delete_policy.retain_on': (retainOn.toList()..sort()).join(' '),
      'retention.log_days': logRetentionDays?.toString() ?? '(forever)',
      'retention.symbols_keep_last': symbolsKeepLast?.toString() ?? '(all)',
      'android.retrace': androidRetrace ?? '(PATH / ANDROID_HOME)',
      'android.ndk_stack': androidNdkStack ?? '(PATH / ANDROID_NDK_HOME)',
    };
    for (final e in flavors.entries) {
      final f = e.value;
      lines['flavors.${e.key}'] = [
        if (f.target != null) 'target=${f.target}',
        if (f.dartDefineFile != null) 'dart_define_file=${f.dartDefineFile}',
        if (f.packageName != null) 'package_name=${f.packageName}',
        if (f.firebaseAppId != null) 'firebase_app_id=${f.firebaseAppId}',
        if (f.sentryProject != null) 'sentry_project=${f.sentryProject}',
        if (f.extraArgs.isNotEmpty) 'extra_args=${f.extraArgs.join(' ')}',
        if (f.entryPoints.isNotEmpty)
          'entry_points=${f.entryPoints.entries.map((e) => '${e.key}:${e.value}').join(',')}',
      ].join(' ');
    }
    if (checks.isNotEmpty) {
      lines['checks'] =
          checks.entries.map((e) => '${e.key.key}=${e.value.name}').join(' ');
    }
    for (final e in profiles.entries) {
      final f = e.value;
      lines['profiles.${e.key}'] = [
        if (f.flavor != null) 'flavor=${f.flavor}',
        f.type.name,
        f.mode.name,
        if (f.abis != null) 'abis=${f.abis!.map((a) => a.name).join(',')}',
        if (f.dartDefineFile != null) 'dart_define_file=${f.dartDefineFile}',
      ].join(' ');
    }
    final width =
        lines.keys.map((k) => k.length).reduce((a, b) => a > b ? a : b);
    return lines.entries
        .map((e) => '${e.key.padRight(width)}  ${e.value}')
        .join('\n');
  }

  /// Commented starter config written for new projects.
  static const template = '''
# flutter_buildkit config. Commit this file, so that the team builds alike.
#
# Everything is optional. A line that starts with "#" and no space is a setting
# that is not in use: take away the "#" to use it. Its value is an example, or
# the default where the comment says so.
#
# Put secrets and paths of your own computer in flutter_buildkit.local.yaml. It
# takes the same settings, wins over this file and stays out of Git.

# ---- Where builds go --------------------------------------------------------

# Folder for the builds and their ledger, relative to the project.
output_dir: app_builds

# Folders inside output_dir: one of these names, or a template of your own.
#   by-flavor   {app}/{flavor}/{mode}/{version}-{datetime}            (default)
#   by-version  {app}/{version}/{flavor}-{mode}-{datetime}
#   by-month    {year}-{month}/{app}-{flavor}-{mode}-{version}-{datetime}
#   flat        {app}-{flavor}-{mode}-{version}-{datetime}
# The four names leave out {app}/ while output_dir is inside the project.
# Tokens: {app} {flavor} {profile} {mode} {type} {entry} {versionName}
#         {versionCode} {version} {datetime} {date} {time} {year} {month}
output_layout: by-flavor

# Name of the built file, without its extension; takes the same tokens.
# {version} is <versionName>-b<versionCode>. The processors of an Android file
# are added at the end, such as -arm64-v8a or -universal.
file_name: "{app}-{flavor}-{mode}-{version}-{datetime}"

# The list of all builds (default: ledger.json in output_dir).
#ledger: app_builds/ledger.json

# ---- How to build -----------------------------------------------------------

# Command that runs Flutter, such as "fvm flutter". Quote a path with spaces:
# '"C:\\Program Files\\flutter\\bin\\flutter.bat"'. Environment: FBK_FLUTTER
flutter: flutter

# Hide the names in release and profile builds, and keep the Dart symbols that
# turn a crash back into names.
obfuscate: true

# Build one APK for each processor instead of one for all of them.
split_per_abi: false

# Processors for APKs and AABs: arm64 (nearly every phone), arm (old phones),
# x64 (emulators), or all (default: Flutter's choice).
#abis: all

# More arguments for every "flutter build", such as [--no-tree-shake-icons].
extra_build_args: []

# Main files to build, each with a name that is added to the file and folder
# names (default: lib/main_<flavor>.dart or lib/main.dart; other lib/main_*.dart
# files are offered). {flavor} stands for the flavor being built.
#entry_points:
#  main: lib/main.dart                    # the usual app
#  kiosk: lib/main_{flavor}_kiosk.dart    # a second app from the same code

# Steps that are ticked in the build menu, and that "build" runs first.
pre_build:
  clean: false             # flutter clean, then flutter pub get
  build_runner: true       # build_runner build, if the project uses it
  gen_l10n: true           # flutter gen-l10n, if the project uses it
  build_runner_args: []    # more arguments for build_runner

# ---- What to build ----------------------------------------------------------

# Settings of a flavor. Flavors are found in Gradle and Xcode by themselves;
# what stands here wins over what was found.
flavors:
#  example:                                    # name of the flavor
#    target: lib/main_example.dart             # its main file
#    dart_define_file: config/example.json     # for --dart-define-from-file
#    package_name: com.example.app             # Android application id
#    firebase_app_id: "1:123:android:abc"      # app that gets Crashlytics symbols
#    sentry_project: my-app-example            # wins over sentry.project
#    extra_args: [--no-tree-shake-icons]       # more "flutter build" arguments
#    entry_points: {main: lib/main.dart}       # wins over entry_points above

# Named builds, started with "flutter_buildkit build <name>". What a profile
# leaves out comes from its flavor, and then from this file.
#profiles:
#  example-staging:                            # name of the profile
#    flavor: example                           # flavor to build
#    type: apk                                 # apk, aab, ipa, web, windows, macos, linux
#    mode: release                             # release, profile, debug
#    abis: [arm64]                             # wins over abis above
#    obfuscate: true                           # wins over obfuscate above
#    split_per_abi: false                      # wins over split_per_abi above
#    target: lib/main.dart                     # wins over the flavor's main file
#    dart_define_file: config/staging.json     # wins over the flavor's file
#    package_name: com.example.app             # wins over the flavor's id
#    extra_args: [--dart-define=A=1]           # added to those of the flavor
#    checks: {clean_git: warn}                 # wins over single checks below

# Commands of your own around every build, run in the project folder without a
# shell. They get FBK_BUILD_DIR, FBK_FLAVOR, FBK_PROFILE, FBK_TYPE, FBK_MODE and
# FBK_VERSION.
#hooks:
#  before_build: [dart run tool/check.dart]    # one that fails stops the build
#  after_build: [dart run tool/notify.dart]    # one that fails keeps the build

# ---- Release checks ---------------------------------------------------------

# What must be right in a release build: off (default), warn or error. An error
# stops the build, or marks the finished one as rejected.
#checks:
#  clean_git: error         # everything is committed
#  version_code: error      # higher than that of the last released build
#  signer: error            # signed with expected_signer
#  version: error           # id and version in the file are the ones asked for
#  symbols: error           # the kept symbols belong to the file
#  hidden_names: warn       # known_classes cannot be read in the code
#  not_debuggable: error    # no debugger can be attached

# SHA-256 of the certificate for the signer check; a fingerprint, not a secret.
#expected_signer: "0000000000000000000000000000000000000000000000000000000000000000"

# Classes that are always in your app, for the hidden_names check.
#known_classes: [HomeScreen]

# ---- Crashes ----------------------------------------------------------------

# Finds the build in a crash log that your app writes itself: a regular
# expression with one group around the id (default: how Dart prints it).
#trace:
#  build_id_pattern: 'Build ([0-9a-f]{32})'    # matches "Build 1f2e..."

# Tools for native and Java crashes (default: found on PATH or in the SDK).
#android:
#  retrace: /path/to/cmdline-tools/latest/bin/retrace    # Environment: FBK_RETRACE
#  ndk_stack: /path/to/ndk/ndk-stack                     # Environment: FBK_NDK_STACK

# Uploading symbols to Firebase Crashlytics.
crashlytics:
  enabled: true            # offer it
  cli: firebase            # Firebase CLI; uses your "firebase login"

# Uploading symbols to Sentry.
sentry:
  enabled: true            # offer it
  cli: sentry-cli          # Sentry CLI
#  org: my-org                        # Environment: SENTRY_ORG
#  project: my-app                    # Environment: SENTRY_PROJECT
#  url: https://sentry.example.com    # self-hosted only. Environment: SENTRY_URL
#  auth_token: secret                 # never in this file: use SENTRY_AUTH_TOKEN

# ---- Publishing -------------------------------------------------------------

# Release notes for "publish", from the section of the version. The names are
# language codes of Google Play.
#changelogs:
#  en-US: CHANGELOG.md      # file with the notes in this language

# Uploading to Google Play.
play:
  default_track: internal          # internal, alpha, beta, production
  default_release_status: draft    # draft, completed, inProgress
  upload_mapping: true             # send the R8 mapping along
#  service_account_json: ~/.secrets/play.json    # path of the key. Environment: PLAY_SERVICE_ACCOUNT_JSON

# Publishing to GitHub Releases, through the GitHub CLI.
#github:
#  repo: my-name/my-app     # may be another repository than the code's
#  tag: "v{versionName}"    # default; also {versionCode}, {flavor}, {profile}
#  update_file: true        # add update.json, so the app can find new versions
#  cli: gh                  # default; uses your "gh auth login"

# ---- Cleaning up ------------------------------------------------------------

# Builds that keep their symbols and ledger row when they are deleted.
#delete_policy:
#  retain_on: [published, alpha, beta, production]    # default; "play" is any upload

# What "prune" removes.
#retention:
#  log_days: 90             # default; logs and failed builds older than this
#  symbols_keep_last: 10    # symbols of older releases, once they were uploaded
''';
}

List<String> _stringList(Object? v) =>
    v is List ? [for (final s in v) '$s'] : const [];

/// Thrown when the config file or one of its values is invalid.
class ConfigException implements Exception {
  /// Creates an exception with [message].
  ConfigException(this.message);

  /// What is wrong, phrased for the user.
  final String message;
  @override
  String toString() => message;
}
