import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../build_paths.dart';
import '../config.dart';
import '../dart_entries.dart';
import '../flutter_project.dart';
import '../ledger/ledger.dart';
import '../model/build_options.dart';
import '../model/build_record.dart';
import 'build_inspector.dart';
import 'crash_log.dart';
import 'process_runner.dart';
import 'release_checks.dart';
import 'zip_folder.dart';

/// Everything the user chose for one build.
class BuildRequest {
  /// Creates a build request; [type], [mode], [versionName] and [versionCode] are required.
  const BuildRequest({
    required this.type,
    required this.mode,
    required this.versionName,
    required this.versionCode,
    this.flavor,
    this.target,
    this.entryPoint,
    this.dartDefineFile,
    this.obfuscate = true,
    this.splitPerAbi = false,
    this.abis = const [],
    this.profile,
    this.extraArgs = const [],
    this.packageName,
    this.preBuild = const [],
    this.notes,
  });

  /// Artifact to build (apk, aab, ...), passed to `flutter build <type>`.
  final ArtifactType type;

  /// Build mode, passed as `--debug`, `--profile` or `--release`.
  final BuildMode mode;

  /// Flavor passed to `--flavor`, or null for none.
  final String? flavor;

  /// Dart entry file passed to `--target`, or null for the default.
  final String? target;

  /// Name of the entry point, when a named one is built.
  final String? entryPoint;

  /// File passed to `--dart-define-from-file`, or null.
  final String? dartDefineFile;

  /// Value for `--build-name`.
  final String versionName;

  /// Value for `--build-number`.
  final int versionCode;

  /// Whether to request `--obfuscate`; see [willObfuscate] for the effective value.
  final bool obfuscate;

  /// Whether to pass `--split-per-abi` (APK builds only).
  final bool splitPerAbi;

  /// Processors to build an APK or AAB for; empty for Flutter's own choice.
  final List<Abi> abis;

  /// Name of the config profile this build comes from, or null.
  final String? profile;

  /// Additional raw arguments appended to the `flutter build` command.
  final List<String> extraArgs;

  /// Application id of the built app, recorded in the ledger, or null.
  final String? packageName;

  /// Labels of the pre-build steps that ran, for the ledger.
  final List<String> preBuild;

  /// Free-form note stored with the build in the ledger.
  final String? notes;

  /// Obfuscation is only valid for profile and release builds, and Flutter has
  /// none for the web, where release code is minified anyway.
  bool get willObfuscate =>
      obfuscate && mode.supportsObfuscation && type != ArtifactType.web;

  /// Short description for messages, e.g. `dev release apk`.
  String get label => profile == null
      ? '${flavor ?? 'default'} ${mode.name} ${type.name}'
          '${entryPoint == null ? '' : ' $entryPoint'}'
      : '$profile (${mode.name} ${type.name})';

  /// The same request with the pre-build [steps] that ran.
  BuildRequest withPreBuild(List<String> steps) => BuildRequest(
        type: type,
        mode: mode,
        flavor: flavor,
        target: target,
        entryPoint: entryPoint,
        dartDefineFile: dartDefineFile,
        versionName: versionName,
        versionCode: versionCode,
        obfuscate: obfuscate,
        splitPerAbi: splitPerAbi,
        abis: abis,
        profile: profile,
        extraArgs: extraArgs,
        packageName: packageName,
        preBuild: steps,
        notes: notes,
      );
}

/// Thrown when a build cannot be run or `flutter build` fails.
class BuildException implements Exception {
  /// Creates an exception carrying [message].
  BuildException(this.message);

  /// Human-readable description of what went wrong.
  final String message;
  @override
  String toString() => message;
}

/// Arguments after the flutter executable, e.g.
/// `build appbundle --release --flavor dev -t lib/main_dev.dart ...`.
List<String> flutterBuildArgs(BuildRequest r, {String? symbolsDir}) => [
      'build',
      r.type.flutterCommand,
      '--${r.mode.name}',
      if (r.flavor != null) ...['--flavor', r.flavor!],
      if (r.target != null) ...['--target', r.target!],
      '--build-name=${r.versionName}',
      '--build-number=${r.versionCode}',
      if (r.dartDefineFile != null)
        '--dart-define-from-file=${r.dartDefineFile}',
      if (r.willObfuscate && symbolsDir != null) ...[
        '--obfuscate',
        '--split-debug-info=$symbolsDir',
        if (_snapshotOptions(r, symbolsDir) case final options?) options,
      ],
      if (r.splitPerAbi && r.type == ArtifactType.apk) '--split-per-abi',
      if (r.abis.isNotEmpty && r.type.isAndroid)
        '--target-platform=${r.abis.map((a) => a.platform).join(',')}',
      for (final a in r.extraArgs)
        if (!(r.willObfuscate &&
            symbolsDir != null &&
            a.startsWith(_snapshotFlag)))
          a,
    ];

const _snapshotFlag = '--extra-gen-snapshot-options=';

/// Asks for the map of hidden names beside [symbolsDir], together with the
/// user's own options: Flutter uses only the last of several such arguments.
String? _snapshotOptions(BuildRequest r, String symbolsDir) {
  final options = [
    for (final a in r.extraArgs)
      if (a.startsWith(_snapshotFlag)) a.substring(_snapshotFlag.length),
    // Flutter splits the value at commas, so such a path cannot be given.
    if (!symbolsDir.contains(','))
      '--save-obfuscation-map=${p.join(p.dirname(symbolsDir), namesFileName)}',
  ];
  return options.isEmpty ? null : '$_snapshotFlag${options.join(',')}';
}

/// A warning for each Android app in [requests] whose version code the ledger
/// already has.
Set<String> versionCodeWarnings(
    Ledger ledger, String appName, Iterable<BuildRequest> requests) {
  final warnings = <String>{};
  for (final r in requests.where((r) => r.type.isAndroid)) {
    final highest = ledger.highestVersionCode(appName,
        packageName: r.packageName, flavor: r.flavor);
    if (highest == null || r.versionCode > highest) continue;
    warnings.add('Version code ${r.versionCode} is not higher than $highest, '
        'which the ledger already has for ${r.packageName ?? appName}. '
        'Google Play rejects a version code it has seen.');
  }
  return warnings;
}

/// Name of the file in each build folder that holds the `flutter build` output.
const buildLogName = 'build.log';

/// Name of the file in each build folder that holds the ledger row.
const buildInfoName = 'build_info.json';

/// Runs `flutter build`, copies the outputs into the build folder tree and
/// records the build in the ledger.
class FlutterBuilder {
  /// Creates a builder for [project] using [config] and [ledger]; [runner] runs `flutter` and [log] receives output lines.
  FlutterBuilder({
    required this.project,
    required this.config,
    required this.ledger,
    this.runner = const ProcessRunner(),
    void Function(String)? log,
  }) : log = log ?? ((_) {});

  /// Project being built; its directory is the working directory for `flutter`.
  final FlutterProject project;

  /// Configuration (flutter command, output layout and root).
  final AppConfig config;

  /// Ledger that records each finished build.
  final Ledger ledger;

  /// Runs the `flutter build` process.
  final ProcessRunner runner;

  /// Receives progress and process output lines.
  final void Function(String) log;

  /// Builds [request] with `flutter build`, copies outputs into the build folder and records it in the ledger.
  ///
  /// Returns the stored [BuildRecord]. Throws [BuildException] if the build fails.
  Future<BuildRecord> build(BuildRequest request) async {
    if (request.type.refusalOn(Platform.operatingSystem) case final no?) {
      throw BuildException(no);
    }
    if (request.type == ArtifactType.web && request.flavor != null) {
      throw BuildException('flutter build web has no flavors; build it without '
          'one and use dart_define_file for the differences.');
    }
    final problems = _split(await _checks.before(request));
    if (problems.isNotEmpty) {
      throw BuildException('Not built: ${problems.join('; ')}.');
    }
    final started = DateTime.now();
    // Pick the id first, so a collision cannot surface after the build.
    final id = _freshId(started);
    final outDir = _paths.uniqueBuildDir(_naming(request, started));
    await Directory(outDir).create(recursive: true);
    InterruptGuard.protect(outDir);
    try {
      return await _run(request, started, id, outDir);
    } finally {
      InterruptGuard.release(outDir);
    }
  }

  ReleaseChecks get _checks => ReleaseChecks(
      projectDir: project.dir, config: config, ledger: ledger, runner: runner);

  /// Logs the warnings in [findings] and returns the errors.
  List<String> _split(List<CheckFinding> findings) {
    final errors = <String>[];
    for (final f in findings) {
      final text = '${f.check.key}: ${f.message}';
      f.mode == CheckMode.error ? errors.add(text) : log('Warning: $text.');
    }
    return errors;
  }

  /// The folder [request] would be built into now, and the command that would
  /// run. Changes nothing.
  ({String outDir, List<String> command}) plan(BuildRequest request) {
    final outDir = _paths.uniqueBuildDir(_naming(request, DateTime.now()));
    return (outDir: outDir, command: _command(request, outDir));
  }

  BuildPaths get _paths => BuildPaths(config.outputRoot,
      layout: config.effectiveLayout, fileName: config.fileName);

  BuildNaming _naming(BuildRequest r, DateTime time) => BuildNaming(
        appName: project.appName,
        flavor: r.flavor,
        mode: r.mode,
        versionName: r.versionName,
        versionCode: r.versionCode,
        time: time,
        type: r.type,
        entry: r.entryPoint,
        profile: r.profile,
      );

  List<String> _command(BuildRequest r, String outDir) => [
        ...config.flutter,
        ...flutterBuildArgs(r, symbolsDir: _dartSymbols(r, outDir)),
      ];

  String? _dartSymbols(BuildRequest r, String outDir) =>
      r.willObfuscate ? p.join(outDir, BuildPaths.symbolsFolder, 'dart') : null;

  String _freshId(DateTime started) {
    var id = newBuildId(started);
    while (ledger.byId(id) != null) {
      id = newBuildId(started);
    }
    return id;
  }

  Future<BuildRecord> _run(
    BuildRequest request,
    DateTime started,
    String id,
    String outDir,
  ) async {
    final symbolsDir = _dartSymbols(request, outDir);
    final command = _command(request, outDir);
    final commandLine = describeCommand(command);
    log('\$ $commandLine\n');
    final logFile = p.join(outDir, buildLogName);
    await File(logFile).writeAsString('\$ $commandLine\n');
    String? flutterVersion;
    Future<Never> fail(BuildFailure failure) async {
      await _recordFailure(
          request, id, started, outDir, commandLine, failure, flutterVersion);
      throw BuildException('${failure.message} The log is in '
          '${p.join(outDir, buildLogName)}.');
    }

    if (await _hooks(config.beforeBuild, request, outDir, logFile)
        case final problem?) {
      await fail(BuildFailure(1, 'before_build: $problem.'));
    }
    final flutterInfo = await _flutterInfo();
    flutterVersion = flutterInfo['frameworkVersion'] as String?;
    final before = _snapshot(request.type);
    final int exitCode;
    try {
      exitCode = await runner.stream(command,
          workingDirectory: project.dir, logFile: logFile);
    } on ProcessException catch (e) {
      await _discard(outDir);
      throw BuildException('Could not start "${config.flutter.join(' ')}": '
          '${e.message}. Is Flutter on your PATH? Set "flutter:" in the config '
          'or FBK_FLUTTER otherwise.');
    }
    if (exitCode != 0) {
      await fail(BuildFailure(
          exitCode, 'flutter build failed with exit code $exitCode.'));
    }

    final List<File> outputs;
    try {
      outputs = request.type.isFolder
          ? [await _zipOutput(request, outDir, logFile)]
          : _findOutputs(request, before: before, logFile: logFile);
    } on BuildException catch (e) {
      await fail(BuildFailure(0, e.message));
    }
    if (outputs.isEmpty) {
      await fail(BuildFailure(
          0,
          'flutter build succeeded but no new or changed '
          '.${request.type.extension} was found under '
          '${p.join(project.dir, 'build')}.'));
    }

    final artifacts = <BuildArtifact>[];
    for (final source in outputs) {
      final abis =
          request.type.isAndroid ? artifactAbis(source) : const <String>[];
      final name = _paths.artifactFileName(_naming(request, started),
          suffix: request.type.isFolder
              ? request.type.name
              : abis.isEmpty && outputs.length > 1
                  ? _abiSuffix(source.path)
                  : _processors(request.type, abis));
      final dest = File(p.join(outDir, BuildPaths.artifactsFolder, name));
      await dest.parent.create(recursive: true);
      request.type.isFolder
          ? await source.rename(dest.path)
          : await source.copy(dest.path);
      artifacts.add(BuildArtifact(
        path: ledger.relativize(dest.path),
        sizeBytes: await dest.length(),
        sha256: (await sha256.bind(dest.openRead()).first).toString(),
        abis: abis,
      ));
    }

    String? mappingFile;
    if (request.type.isAndroid) {
      mappingFile = await _storeAndroidSymbols(
          request, outDir, started, File(ledger.resolve(artifacts.first.path)));
    }
    if (request.type == ArtifactType.ipa) {
      final dsyms = Directory(p.join(
          project.dir, 'build', 'ios', 'archive', 'Runner.xcarchive', 'dSYMs'));
      if (dsyms.existsSync()) {
        await copyDirectory(dsyms,
            Directory(p.join(outDir, BuildPaths.symbolsFolder, 'dSYMs')));
      }
    }

    final (commit, branch) = await project.gitInfo();
    final signing = request.type.isAndroid
        ? await SigningInspector(runner)
            .inspect(File(ledger.resolve(artifacts.first.path)))
        : null;
    if (!config.checksFor(request.profile).containsKey(ReleaseCheck.signer)) {
      _checkSigning(request, signing);
    }
    final rejections = _split(await _checks.after(request,
        [for (final a in artifacts) File(ledger.resolve(a.path))], symbolsDir));
    final buildIds = symbolsDir == null
        ? const <String, String>{}
        : dartBuildIds(Directory(symbolsDir));
    if (request.willObfuscate && buildIds.isEmpty) {
      log('Warning: no Dart build id could be read from the symbols; crash '
          'reports cannot be matched to this build automatically.');
    }
    final record = BuildRecord(
      id: id,
      appName: project.appName,
      packageName: request.packageName,
      flavor: request.flavor,
      profile: request.profile,
      mode: request.mode,
      type: request.type,
      versionName: request.versionName,
      versionCode: request.versionCode,
      createdAt: started.toUtc(),
      target: request.target,
      entryPoint: request.entryPoint,
      outputDir: ledger.relativize(outDir),
      artifacts: artifacts,
      signing: signing,
      buildIds: buildIds,
      environment: await _environment(request, flutterInfo),
      symbolsDir:
          Directory(p.join(outDir, BuildPaths.symbolsFolder)).existsSync()
              ? ledger.relativize(p.join(outDir, BuildPaths.symbolsFolder))
              : null,
      mappingFile: mappingFile,
      obfuscated: request.willObfuscate,
      gitCommit: commit,
      gitBranch: branch,
      flutterVersion: flutterVersion,
      durationMs: DateTime.now().difference(started).inMilliseconds,
      preBuild: request.preBuild,
      notes: request.notes,
      command: commandLine,
      rejections: rejections,
    );
    await File(p.join(outDir, buildInfoName)).writeAsString(
        const JsonEncoder.withIndent('  ').convert(record.toJson()));
    await ledger.add(record);
    if (rejections.isNotEmpty) {
      throw BuildException('Built, but rejected: ${rejections.join('; ')}. '
          'The files are in $outDir.');
    }
    if (await _hooks(config.afterBuild, request, outDir, logFile)
        case final problem?) {
      throw BuildException('Built and kept in $outDir, but after_build: '
          '$problem.');
    }
    return record;
  }

  /// Runs [commands] in order and returns what went wrong, or null.
  Future<String?> _hooks(List<List<String>> commands, BuildRequest r,
      String outDir, String logFile) async {
    for (final command in commands) {
      final text = describeCommand(command);
      log('\$ $text\n');
      try {
        final code = await runner.stream(command,
            workingDirectory: project.dir,
            logFile: logFile,
            environment: {
              'FBK_BUILD_DIR': outDir,
              'FBK_FLAVOR': r.flavor ?? '',
              'FBK_PROFILE': r.profile ?? '',
              'FBK_TYPE': r.type.name,
              'FBK_MODE': r.mode.name,
              'FBK_VERSION': '${r.versionName}+${r.versionCode}',
            });
        if (code != 0) return '"$text" failed with exit code $code';
      } on ProcessException catch (e) {
        return '"$text" could not be started: ${e.message}';
      }
    }
    return null;
  }

  /// Keeps the folder (with `build.log`) and adds a `failed` row, so a
  /// failed build is not silently forgotten.
  Future<void> _recordFailure(
    BuildRequest request,
    String id,
    DateTime started,
    String outDir,
    String commandLine,
    BuildFailure failure,
    String? flutterVersion,
  ) async {
    final (commit, branch) = await project.gitInfo();
    final record = BuildRecord(
      id: id,
      appName: project.appName,
      packageName: request.packageName,
      flavor: request.flavor,
      profile: request.profile,
      mode: request.mode,
      type: request.type,
      versionName: request.versionName,
      versionCode: request.versionCode,
      createdAt: started.toUtc(),
      target: request.target,
      entryPoint: request.entryPoint,
      outputDir: ledger.relativize(outDir),
      artifacts: const [],
      obfuscated: request.willObfuscate,
      gitCommit: commit,
      gitBranch: branch,
      flutterVersion: flutterVersion,
      durationMs: DateTime.now().difference(started).inMilliseconds,
      preBuild: request.preBuild,
      notes: request.notes,
      failure: failure,
      command: commandLine,
    );
    await File(p.join(outDir, buildInfoName)).writeAsString(
        const JsonEncoder.withIndent('  ').convert(record.toJson()));
    await ledger.add(record);
  }

  List<String> _outputDirs(ArtifactType type) {
    final base = p.join(project.dir, 'build');
    return switch (type) {
      ArtifactType.apk => [p.join(base, 'app', 'outputs', 'flutter-apk')],
      ArtifactType.aab => [p.join(base, 'app', 'outputs', 'bundle')],
      ArtifactType.ipa => [p.join(base, 'ios', 'ipa')],
      _ => const [],
    };
  }

  /// Zips the app that Flutter reported in [logFile] into [outDir].
  Future<File> _zipOutput(BuildRequest r, String outDir, String logFile) async {
    String? built;
    for (final line in File(logFile).readAsLinesSync()) {
      built = RegExp(r'Built\s+(.+?)(?:\s+\([\d.]+\s*\w+\))?\.?\s*$')
              .firstMatch(line)
              ?.group(1) ??
          built;
    }
    final path =
        built == null ? null : p.normalize(p.absolute(project.dir, built));
    // A program is reported by its file; the folder around it is the app.
    final folder = path == null
        ? null
        : Directory(File(path).existsSync() ? p.dirname(path) : path);
    if (folder == null || !folder.existsSync()) {
      throw BuildException('flutter build succeeded but did not say where the '
          '${r.type.name} app is.');
    }
    final zip = File(p.join(outDir, 'output.zip'));
    if (r.type == ArtifactType.macos) {
      final ditto = await runner
          .run(['ditto', '-c', '-k', '--keepParent', folder.path, zip.path]);
      if (ditto.exitCode != 0) {
        throw BuildException('ditto could not zip ${folder.path}: '
            '${'${ditto.stderr}'.trim()}');
      }
    } else {
      await zipFolder(folder, zip);
    }
    return zip;
  }

  /// Path, modification time and size of every output-type file now in the
  /// build output folders. Taken before `flutter build`, so afterwards the
  /// files this build wrote can be told from older ones by what changed, not
  /// by comparing clocks.
  Map<String, (int, int)> _snapshot(ArtifactType type) {
    final result = <String, (int, int)>{};
    for (final d in _outputDirs(type).map(Directory.new)) {
      if (!d.existsSync()) continue;
      for (final f in d.listSync(recursive: true).whereType<File>()) {
        if (p.extension(f.path) != '.${type.extension}') continue;
        final stat = f.statSync();
        result[p.normalize(f.path)] =
            (stat.modified.millisecondsSinceEpoch, stat.size);
      }
    }
    return result;
  }

  /// The files this build produced.
  ///
  /// First choice is what Flutter itself reported (`Built <path>` lines in
  /// [logFile]). Otherwise the files that are new or changed since [before]
  /// are used, narrowed to the requested flavor by matching whole name parts
  /// (`dev` matches `app-dev-release.apk`, not `app-device-release.apk`).
  /// Throws [BuildException] when more than one candidate is left and the
  /// build was not split per ABI, instead of guessing.
  List<File> _findOutputs(BuildRequest r,
      {required Map<String, (int, int)> before, String? logFile}) {
    final ext = '.${r.type.extension}';
    final reported = <File>[];
    if (logFile != null && File(logFile).existsSync()) {
      final built = RegExp(r'Built\s+(\S.*?\.' + r.type.extension + r')\b');
      for (final line in File(logFile).readAsLinesSync()) {
        final m = built.firstMatch(line);
        if (m == null) continue;
        final file = File(p.normalize(p.absolute(project.dir, m.group(1))));
        if (file.existsSync() && !reported.any((f) => f.path == file.path)) {
          reported.add(file);
        }
      }
    }
    if (reported.isNotEmpty) return reported;

    final found = <File>[];
    for (final d in _outputDirs(r.type).map(Directory.new)) {
      if (!d.existsSync()) continue;
      for (final f in d.listSync(recursive: true).whereType<File>()) {
        if (p.extension(f.path) != ext) continue;
        final stat = f.statSync();
        final old = before[p.normalize(f.path)];
        if (old != null &&
            old.$1 == stat.modified.millisecondsSinceEpoch &&
            old.$2 == stat.size) {
          continue;
        }
        // flutter build apk also refreshes app.apk as a copy of the last
        // variant; skip it when the variant-named file is there too.
        if (p.basename(f.path) == 'app.apk' && r.flavor != null) continue;
        found.add(f);
      }
    }
    var candidates = found;
    if (r.flavor != null) {
      final flavor = r.flavor!.toLowerCase();
      final matching = found
          .where((f) => p
              .basenameWithoutExtension(f.path)
              .toLowerCase()
              .split(RegExp(r'[-_.]'))
              .contains(flavor))
          .toList();
      if (matching.isNotEmpty) candidates = matching;
    }
    if (candidates.length > 1 &&
        !(r.splitPerAbi && r.type == ArtifactType.apk)) {
      throw BuildException('flutter build succeeded but more than one '
          '$ext file is new, so the right one is unclear: '
          '${candidates.map((f) => p.basename(f.path)).join(', ')}.');
    }
    return candidates;
  }

  /// [t] cut to whole seconds, so file systems with 1 s timestamps still see
  /// this build's outputs as new, while earlier builds' files stay old.
  static DateTime _wholeSecond(DateTime t) =>
      DateTime.fromMillisecondsSinceEpoch(
          t.millisecondsSinceEpoch ~/ 1000 * 1000);

  /// Gradle variant name: `release`, or `devRelease` for flavor `dev`.
  static String variantName(BuildRequest r) =>
      r.flavor == null ? r.mode.name : '${r.flavor}${r.mode.capitalized}';

  /// The folder under [parent] whose name is [variant], matched ignoring case
  /// and punctuation (Gradle spells multi-dimension variants its own way,
  /// such as `devFreeRelease`). Falls back to [variant] itself.
  static String _existingVariant(String parent, String variant) {
    final dir = Directory(parent);
    if (!dir.existsSync()) return variant;
    final want = normalizeName(variant);
    for (final e in dir.listSync()) {
      final name = p.basename(e.path);
      if (e is Directory && (name == variant || normalizeName(name) == want)) {
        return name;
      }
    }
    return variant;
  }

  /// Copies the R8/ProGuard output (`mapping.txt`, `usage.txt`, `seeds.txt`,
  /// ...) to `symbols/mapping/` and the unstripped native libraries to
  /// `symbols/native/`. Returns the ledger path of `mapping.txt`, if any.
  Future<String?> _storeAndroidSymbols(
      BuildRequest r, String outDir, DateTime since, File artifact) async {
    final cutoff = _wholeSecond(since);
    final intermediates = p.join(project.dir, 'build', 'app');
    final variant = _existingVariant(
        p.join(intermediates, 'outputs', 'mapping'), variantName(r));

    String? mappingFile;
    final mappingDir =
        Directory(p.join(intermediates, 'outputs', 'mapping', variant));
    final mappingTxt = File(p.join(mappingDir.path, 'mapping.txt'));
    if (mappingTxt.existsSync() &&
        _mappingBelongs(mappingTxt, artifact, cutoff)) {
      final dest =
          Directory(p.join(outDir, BuildPaths.symbolsFolder, 'mapping'));
      await copyDirectory(mappingDir, dest);
      mappingFile = ledger.relativize(p.join(dest.path, 'mapping.txt'));
    }

    // AGP 7/8 write native libraries to .../out/lib/<abi>/*.so.
    final native = Directory(
        p.join(intermediates, 'intermediates', 'merged_native_libs', variant));
    if (native.existsSync()) {
      for (final entity in native.listSync(recursive: true)) {
        if (entity is Directory &&
            p.split(entity.path).reversed.take(2).toList().join('/') ==
                'lib/out') {
          final dest =
              Directory(p.join(outDir, BuildPaths.symbolsFolder, 'native'));
          await copyDirectory(entity, dest);
          dest
              .listSync()
              .whereType<Directory>()
              .forEach((abi) => _shrinkEngine(abi, variant));
        }
      }
    }
    return mappingFile;
  }

  /// Replaces Flutter's own library in [abi] by Gradle's copy without debug
  /// information, which is 150 MB for each processor. The names of its
  /// functions stay. Left as it is when there is no copy of this very library.
  void _shrinkEngine(Directory abi, String variant) {
    final lib = File(p.join(abi.path, 'libflutter.so'));
    if (!lib.existsSync()) return;
    final small = zipEntry(
        File(p.join(project.dir, 'build', 'app', 'outputs',
            'native-debug-symbols', variant, 'native-debug-symbols.zip')),
        '${p.basename(abi.path)}/libflutter.so.sym');
    final id = small == null ? null : elfBuildId(small);
    if (id != null && id == readElfBuildId(lib)) lib.writeAsBytesSync(small!);
  }

  /// Whether [mapping] was made with [artifact]. Gradle leaves the file as it
  /// is when the Android code did not change, so its date is used only when
  /// there are no ids to compare.
  bool _mappingBelongs(File mapping, File artifact, DateTime cutoff) {
    final id = mappingFileId(mapping);
    final ids = artifactMappingIds(artifact);
    if (id != null && ids != null && ids.isNotEmpty) {
      if (ids.contains(id)) return true;
      log('Warning: ${mapping.path} belongs to another build and was not '
          'kept; Java and Kotlin crashes of this build cannot be traced.');
      return false;
    }
    if (!mapping.lastModifiedSync().isBefore(cutoff)) return true;
    if (id == null || ids == null) {
      log('Warning: ${mapping.path} is older than this build and has no id to '
          'compare, so it was not kept.');
    }
    return false;
  }

  /// `flutter --version --machine` as a map; empty when it cannot be read.
  Future<Map<String, Object?>> _flutterInfo() async {
    try {
      final r = await runner.run([...config.flutter, '--version', '--machine'],
          workingDirectory: project.dir);
      final out = '${r.stdout}';
      final start = out.indexOf('{');
      if (r.exitCode != 0 || start < 0) return const {};
      return (jsonDecode(out.substring(start)) as Map).cast<String, Object?>();
    } on Object {
      return const {};
    }
  }

  /// Where the build ran, for reproducing it later.
  Future<Map<String, String>> _environment(
      BuildRequest request, Map<String, Object?> info) async {
    String? defineHash;
    final defineFile = request.dartDefineFile;
    if (defineFile != null) {
      final f = File(p.isAbsolute(defineFile)
          ? defineFile
          : p.join(project.dir, defineFile));
      if (f.existsSync()) {
        defineHash = (await sha256.bind(f.openRead()).first).toString();
      }
    }
    final values = <String, String?>{
      'os': '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      'host': Platform.localHostname,
      'flutterChannel': info['channel'] as String?,
      'flutterRevision': info['frameworkRevisionShort'] as String? ??
          info['frameworkRevision'] as String?,
      'dartSdk': info['dartSdkVersion'] as String?,
      'engineRevision': info['engineRevision'] as String?,
      'dartDefineFileSha256': defineHash,
    };
    return {
      for (final e in values.entries)
        if (e.value != null && e.value!.isNotEmpty) e.key: e.value!,
    };
  }

  /// Warns about a debug-signed release build, or a certificate that
  /// differs from the app's earlier release builds.
  void _checkSigning(BuildRequest request, BuildSigning? signing) {
    if (signing == null) return;
    if (request.mode == BuildMode.release && signing.debugKey) {
      log('Warning: this release build is signed with the Android DEBUG key. '
          'Google Play will reject it; check the release signing config.');
    }
    final earlier = ledger.records
        .where((r) =>
            !r.isFailed &&
            r.mode == BuildMode.release &&
            r.packageName != null &&
            r.packageName == request.packageName &&
            r.signing != null)
        .toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    if (earlier.isNotEmpty &&
        request.mode == BuildMode.release &&
        earlier.first.signing!.sha256 != signing.sha256) {
      log('Warning: the signing certificate (${signing.sha256.substring(0, 16)}...) '
          'differs from build ${earlier.first.id} '
          '(${earlier.first.signing!.sha256.substring(0, 16)}...).');
    }
  }

  Future<void> _discard(String outDir) async {
    final d = Directory(outDir);
    if (await d.exists()) await d.delete(recursive: true);
    await pruneEmptyParents(config.outputRoot, d.parent);
  }

  /// How a file name says which processors [abis] the file is for. A bundle
  /// normally holds all of them, so only one that lacks some says so.
  static String? _processors(ArtifactType type, List<String> abis) {
    if (Abi.values.every((a) => abis.contains(a.folder))) {
      return type == ArtifactType.apk ? 'universal' : null;
    }
    return abis.isEmpty ? null : abis.join('-');
  }

  static String? _abiSuffix(String path) {
    final m = RegExp(r'(armeabi-v7a|arm64-v8a|x86_64|x86|universal)')
        .firstMatch(p.basename(path));
    return m?.group(1) ?? p.basenameWithoutExtension(path);
  }
}

/// `20261001-071230-a1b2`: sortable and unique enough for a local ledger.
String newBuildId(DateTime time) {
  final rand =
      Random.secure().nextInt(0x10000).toRadixString(16).padLeft(4, '0');
  return '${BuildPaths.timestamp(time)}-$rand';
}

/// Recursively copies the contents of [from] into [to], creating [to] if needed.
Future<void> copyDirectory(Directory from, Directory to) async {
  await to.create(recursive: true);
  await for (final entity in from.list(recursive: true, followLinks: false)) {
    final target = p.join(to.path, p.relative(entity.path, from: from.path));
    if (entity is Directory) {
      await Directory(target).create(recursive: true);
    } else if (entity is File) {
      await Directory(p.dirname(target)).create(recursive: true);
      await entity.copy(target);
    }
  }
}
