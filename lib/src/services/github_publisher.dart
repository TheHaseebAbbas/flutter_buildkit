import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../config.dart';
import '../ledger/ledger.dart';
import '../model/build_options.dart';
import '../model/build_record.dart';
import 'build_inspector.dart';
import 'process_runner.dart';

/// Thrown when a build cannot be published to GitHub.
class GitHubException implements Exception {
  /// Creates an exception carrying [message].
  GitHubException(this.message);

  /// What is wrong, phrased for the user.
  final String message;
  @override
  String toString() => message;
}

/// Publishes a build as a GitHub release, through the `gh` command line tool
/// and its own sign-in. Uploads the built files, their checksums and, when the
/// config asks for it, an update file. Never symbols, mappings or the map of
/// names: they undo the obfuscation.
class GitHubPublisher {
  /// Creates a publisher; [log] receives progress lines.
  GitHubPublisher({
    required this.config,
    required this.ledger,
    this.runner = const ProcessRunner(),
    void Function(String)? log,
  }) : log = log ?? ((_) {});

  /// Settings with the repository and the tag.
  final AppConfig config;

  /// Ledger that records the release.
  final Ledger ledger;

  /// Runs `gh` and `aapt2`.
  final ProcessRunner runner;

  /// Receives progress lines.
  final void Function(String) log;

  /// Creates the release of [record] with [notes] by language; the first
  /// language is shown on the release page. A [draft] is seen only by people
  /// who can write to the repository.
  Future<BuildRecord> publish(BuildRecord record,
      {Map<String, String> notes = const {}, bool draft = true}) async {
    if (!record.isUsable) {
      throw GitHubException(
          'This build is ${record.status.code}; it cannot be published.');
    }
    if (record.mode != BuildMode.release) {
      throw GitHubException('This is a ${record.mode.name} build; only '
          'release builds are published.');
    }
    final repo = config.github.repo ??
        (throw GitHubException('Set github.repo in the config, such as '
            'my-name/my-app.'));
    final files = <File>[];
    for (final a in record.artifacts) {
      final file = File(ledger.resolve(a.path));
      if (!file.existsSync()) {
        throw GitHubException('${file.path} no longer exists.');
      }
      if ((await sha256.bind(file.openRead()).first).toString() != a.sha256) {
        throw GitHubException('${file.path} was changed after the build.');
      }
      // GitHub renames other files, and the links would be wrong.
      if (!RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(p.basename(file.path))) {
        throw GitHubException('The name ${p.basename(file.path)} may hold only '
            'letters, digits, ".", "-" and "_"; set file_name in the config.');
      }
      files.add(file);
    }
    if (files.isEmpty) throw GitHubException('This build has no files.');

    final tag = _tag(record);
    final updateName = config.github.updateFile;
    final update = updateName == null
        ? null
        : await updateFile(record, repo: repo, tag: tag, notes: notes);

    if ((await _gh(['repo', 'view', repo, '--json', 'name'])).exitCode != 0) {
      throw GitHubException('The repository $repo cannot be read. Does it '
          'exist, and are you signed in (gh auth login)?');
    }
    final existing =
        await _gh(['release', 'view', tag, '--repo', repo, '--json', 'url']);
    if (existing.exitCode == 0) {
      throw GitHubException('$repo has a release $tag already. Raise the '
          'version, or change github.tag.');
    }

    final tmp = Directory.systemTemp.createTempSync('fbk_github_');
    try {
      File write(String name, String text) =>
          File(p.join(tmp.path, name))..writeAsStringSync(text);
      final sums = write(
          'SHA256SUMS',
          [
            for (final a in record.artifacts)
              '${a.sha256}  ${p.basename(a.path)}\n',
          ].join());
      final uploads = [
        ...files,
        sums,
        if (update != null)
          write(
              updateName!, const JsonEncoder.withIndent('  ').convert(update)),
      ];
      log('Creating ${draft ? 'the draft' : 'the release'} $tag in $repo '
          'with ${uploads.length} files...');
      final result = await _gh([
        'release',
        'create',
        tag,
        ...uploads.map((f) => f.path),
        '--repo',
        repo,
        '--title',
        record.versionName,
        '--notes-file',
        write('notes.md', notes.values.firstOrNull ?? '').path,
        if (draft) '--draft',
      ]);
      if (result.exitCode != 0) {
        throw GitHubException('gh could not create the release: '
            '${'${result.stderr}'.trim()}. Look at the releases of $repo for '
            'an unfinished one before you try again.');
      }
      final url = const LineSplitter()
              .convert('${result.stdout}')
              .where((l) => l.startsWith('https://'))
              .lastOrNull ??
          'https://github.com/$repo/releases';
      return await ledger.update(
          record.id,
          (r) => r.copyWith(
              githubUrl: url,
              publishedAt: draft ? null : DateTime.now().toUtc()));
    } finally {
      tmp.deleteSync(recursive: true);
    }
  }

  /// The update file of [record], for an app that looks for new versions of
  /// itself. Everything about the files is read from the files. See
  /// `doc/update-file.md`.
  Future<Map<String, Object?>> updateFile(BuildRecord record,
      {required String repo,
      required String tag,
      Map<String, String> notes = const {}}) async {
    if (record.type != ArtifactType.apk) {
      throw GitHubException('An update file needs an APK build: phones cannot '
          'install an ${record.type.name.toUpperCase()}.');
    }
    final inspector = ManifestInspector(runner);
    AppManifest? first;
    final files = <Map<String, Object?>>[];
    for (final a in record.artifacts) {
      final file = File(ledger.resolve(a.path));
      final m = await inspector.inspect(file) ??
          (throw GitHubException('The manifest of ${p.basename(a.path)} could '
              'not be read. Is aapt2 in the Android SDK?'));
      first ??= m;
      files.add({
        'abis': artifactAbis(file),
        'versionCode': m.versionCode,
        'minSdk': m.minSdk,
        'url': 'https://github.com/$repo/releases/download/$tag/'
            '${p.basename(a.path)}',
        'size': a.sizeBytes,
        'sha256': a.sha256,
      });
    }
    return {
      'schema': 1,
      'packageName': first!.packageName,
      'versionName': first.versionName,
      'versionCode': record.versionCode,
      'publishedAt': DateTime.now().toUtc().toIso8601String(),
      if (record.signing != null) 'signer': record.signing!.sha256,
      'notes': notes,
      'files': files,
    };
  }

  String _tag(BuildRecord r) => config.github.tag
      .replaceAll('{versionName}', r.versionName)
      .replaceAll('{versionCode}', '${r.versionCode}')
      .replaceAll('{flavor}', r.flavor ?? 'default')
      .replaceAll('{profile}', r.profile ?? 'default');

  Future<ProcessResult> _gh(List<String> args) async {
    try {
      return await runner.run([...config.github.cli, ...args]);
    } on ProcessException catch (e) {
      throw GitHubException('Could not start ${config.github.cli.first}: '
          '${e.message}. Install it from https://cli.github.com or set '
          'github.cli in the config.');
    }
  }
}
