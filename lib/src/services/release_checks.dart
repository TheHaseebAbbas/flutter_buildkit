import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../config.dart';
import '../ledger/ledger.dart';
import '../model/build_options.dart';
import 'build_inspector.dart';
import 'flutter_builder.dart';
import 'process_runner.dart';

/// A problem that a release check found.
typedef CheckFinding = ({ReleaseCheck check, CheckMode mode, String message});

/// Runs the checks that the config asks for on release builds.
class ReleaseChecks {
  /// Creates the checks for the project in [projectDir].
  ReleaseChecks({
    required this.projectDir,
    required this.config,
    required this.ledger,
    this.runner = const ProcessRunner(),
  });

  /// Folder of the project, for git.
  final String projectDir;

  /// Settings with the checks, the expected signer and the known classes.
  final AppConfig config;

  /// Earlier builds to compare with.
  final Ledger ledger;

  /// Runs `git`, `aapt2` and `apksigner`.
  final ProcessRunner runner;

  /// The checks that need no built file: `clean_git` and `version_code`.
  Future<List<CheckFinding>> before(BuildRequest r) => _run(r, {
        ReleaseCheck.cleanGit: _cleanGit,
        ReleaseCheck.versionCode: () async => _versionCode(r),
      });

  /// The checks on the built [artifacts] of an Android build; [symbolsDir]
  /// holds the Dart symbols kept for them.
  Future<List<CheckFinding>> after(
      BuildRequest r, List<File> artifacts, String? symbolsDir) async {
    if (!r.type.isAndroid) return const [];
    final manifests = <String, AppManifest?>{};
    Future<AppManifest?> manifest(File f) async => manifests.containsKey(f.path)
        ? manifests[f.path]
        : manifests[f.path] = await ManifestInspector(runner).inspect(f);
    Future<String?> each(Future<String?> Function(File) check) async {
      for (final f in artifacts) {
        if (await check(f) case final problem?) {
          return '${p.basename(f.path)}: $problem';
        }
      }
      return null;
    }

    return _run(r, {
      ReleaseCheck.signer: () => each((f) => _signer(r, f)),
      ReleaseCheck.version: () =>
          each((f) async => _version(r, await manifest(f))),
      ReleaseCheck.symbols: () => each((f) async => _symbols(r, f, symbolsDir)),
      ReleaseCheck.hiddenNames: () => each((f) async => _hiddenNames(r, f)),
      ReleaseCheck.notDebuggable: () =>
          each((f) async => switch (await manifest(f)) {
                null => _unreadable,
                final m => m.debuggable ? 'it is debuggable' : null,
              }),
    });
  }

  static const _unreadable =
      'its manifest could not be read (is aapt2 in the Android SDK?)';

  Future<List<CheckFinding>> _run(BuildRequest r,
      Map<ReleaseCheck, Future<String?> Function()> checks) async {
    if (r.mode != BuildMode.release) return const [];
    final modes = config.checksFor(r.profile);
    final found = <CheckFinding>[];
    for (final e in checks.entries) {
      final mode = modes[e.key] ?? CheckMode.off;
      if (mode == CheckMode.off) continue;
      if (await e.value() case final message?) {
        found.add((check: e.key, mode: mode, message: message));
      }
    }
    return found;
  }

  Future<String?> _cleanGit() async {
    try {
      final r = await runner
          .run(['git', 'status', '--porcelain'], workingDirectory: projectDir);
      if (r.exitCode != 0) return 'git could not read the project';
      final lines = const LineSplitter().convert('${r.stdout}'.trimRight());
      return lines.isEmpty
          ? null
          : '${lines.length} file(s) are not committed, such as '
              '${lines.first.substring(3)}';
    } on ProcessException {
      return 'git could not be started';
    }
  }

  String? _versionCode(BuildRequest r) {
    int? last;
    for (final b in ledger.records) {
      if (!b.isReleased || b.packageName != r.packageName) continue;
      if (last == null || b.versionCode > last) last = b.versionCode;
    }
    return last == null || r.versionCode > last
        ? null
        : 'version code ${r.versionCode} is not higher than the released $last';
  }

  Future<String?> _signer(BuildRequest r, File f) async {
    final signing = await SigningInspector(runner).inspect(f);
    if (signing == null) return 'its certificate could not be read';
    if (signing.debugKey) return 'it is signed with the Android debug key';
    final expected = config.expectedSigner ??
        ledger.records
            .where((b) =>
                b.isReleased &&
                b.packageName == r.packageName &&
                b.signing != null)
            .firstOrNull
            ?.signing!
            .sha256;
    return expected == null || expected == signing.sha256
        ? null
        : 'it is signed with ${signing.sha256}, not $expected';
  }

  String? _version(BuildRequest r, AppManifest? m) {
    if (m == null) return _unreadable;
    if (r.packageName != null && m.packageName != r.packageName) {
      return 'its id is ${m.packageName}, not ${r.packageName}';
    }
    if (m.versionName != r.versionName) {
      return 'its version is ${m.versionName}, not ${r.versionName}';
    }
    // Flutter adds 1000, 2000 or 4000 to the code of an APK for one processor.
    final codes = [
      r.versionCode,
      if (r.splitPerAbi)
        for (final add in const [1000, 2000, 4000]) r.versionCode + add,
    ];
    return codes.contains(m.versionCode)
        ? null
        : 'its version code is ${m.versionCode}, not ${r.versionCode}';
  }

  String? _symbols(BuildRequest r, File f, String? symbolsDir) {
    if (!r.willObfuscate) return null; // Its crashes are readable as they are.
    final code = artifactCode(f);
    if (code.isEmpty) return 'it has no Dart code that can be read';
    for (final e in code.entries) {
      final abi = Abi.values.where((a) => a.folder == e.key).firstOrNull;
      final kept = File(
          p.join(symbolsDir ?? '', 'app.${abi?.platform ?? e.key}.symbols'));
      final id = elfBuildId(e.value);
      if (id == null || !kept.existsSync() || readElfBuildId(kept) != id) {
        return 'the kept symbols do not belong to its ${e.key} code';
      }
    }
    return null;
  }

  String? _hiddenNames(BuildRequest r, File f) {
    if (!r.willObfuscate) return 'the build is not obfuscated';
    if (config.knownClasses.isEmpty) return 'known_classes is empty';
    final code = artifactCode(f);
    if (code.isEmpty) return 'it has no Dart code that can be read';
    for (final e in code.entries) {
      final text = latin1.decode(e.value);
      for (final name in config.knownClasses) {
        if (text.contains(name)) {
          return 'the name $name can be read in its ${e.key} code';
        }
      }
    }
    return null;
  }
}
