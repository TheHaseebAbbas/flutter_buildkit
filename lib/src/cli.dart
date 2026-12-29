import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'build_plan.dart';
import 'config.dart';
import 'entry_points.dart';
import 'flutter_project.dart';
import 'ledger/exporter.dart';
import 'ledger/ledger.dart';
import 'model/build_options.dart';
import 'model/build_record.dart';
import 'release_notes.dart';
import 'services/build_manager.dart';
import 'services/doctor.dart';
import 'services/maintenance.dart';
import 'services/crash_log.dart';
import 'services/flutter_builder.dart';
import 'services/github_publisher.dart';
import 'services/play_publisher.dart';
import 'services/pre_build.dart';
import 'services/process_runner.dart';
import 'services/symbol_uploader.dart';
import 'services/symbolicator.dart';
import 'ui/table.dart';
import 'versioning.dart';

/// Exit codes of the command line app. They follow `sysexits.h` where one
/// fits and are stable, so scripts and CI can rely on them.
abstract final class ExitCodes {
  /// Success.
  static const ok = 0;

  /// Wrong command, option or build id.
  static const usage = 64;

  /// No Flutter project (`pubspec.yaml`) found.
  static const noProject = 66;

  /// An upload to Google Play, Crashlytics or Sentry failed.
  static const uploadFailed = 69;

  /// At least one build failed.
  static const buildFailed = 70;

  /// A crash trace could not be symbolicated.
  static const traceFailed = 71;

  /// A build could not be deleted.
  static const deleteFailed = 72;

  /// The file to create already exists.
  static const cantCreate = 73;

  /// The ledger could not be read or written.
  static const ledger = 74;

  /// `doctor` found a problem that stops a command from working.
  static const checkFailed = 75;

  /// `verify` found differences between the ledger and the disk.
  static const verifyFailed = 76;

  /// The configuration is invalid.
  static const config = 78;

  /// Interrupted with Ctrl-C.
  static const interrupted = 130;
}

/// Adds the options of the non-interactive commands to [parser].
void addCommandOptions(ArgParser parser) {
  parser
    ..addFlag('json', negatable: false, help: 'Print machine readable JSON.')
    ..addFlag('yes',
        abbr: 'y',
        negatable: false,
        help: 'Confirm destructive or production actions (delete, publish to '
            'the production track).')
    ..addFlag('bom',
        negatable: false,
        help: 'export csv: start the file with a UTF-8 BOM (for Excel).')
    ..addFlag('force',
        negatable: false,
        help: 'delete: also remove symbols and rows of builds that were once '
            'published (their mark was cleared). trace: use the named build '
            'though the crash is of another.')
    ..addFlag('online',
        negatable: false,
        help: 'doctor: also try the Play key against Google Play.')
    ..addFlag('quick',
        negatable: false,
        help: 'verify: check existence and size only, skip SHA-256.')
    ..addOption('log-days',
        help: 'prune: remove build logs and failed builds older than N days '
            '(default: retention.log_days).')
    ..addOption('symbols-keep',
        help: 'prune: keep local symbols of the newest N released builds per '
            'flavor (default: retention.symbols_keep_last).')
    ..addFlag('commit', negatable: false, help: 'version: commit pubspec.yaml.')
    ..addFlag('tag',
        negatable: false,
        help: 'version: also tag the commit (implies --commit).')
    ..addFlag('dry-run',
        negatable: false,
        help: 'build, delete, prune: show what would happen; change nothing.')
    ..addMultiOption('flavor',
        help: 'build: flavors to build ("none" for no flavor). '
            'list/export: filter.')
    ..addMultiOption('type',
        help: 'build: apk, aab, ipa, web, windows, macos or linux '
            '(default apk).',
        splitCommas: true)
    ..addMultiOption('mode',
        help: 'build: release, profile or debug (default release).',
        splitCommas: true)
    ..addOption('version-name', help: 'build: default from pubspec.yaml.')
    ..addOption('build-number', help: 'build: default from pubspec.yaml.')
    ..addMultiOption('entry',
        help: 'build: named entry points (default: the first one).')
    ..addFlag('obfuscate',
        defaultsTo: true,
        help: 'build: obfuscate and keep Dart symbols (default: the config).')
    ..addFlag('split-per-abi',
        negatable: false, help: 'build: one APK per ABI.')
    ..addMultiOption('abi',
        help: 'build: processors, arm64, arm or x64 (default: the config).',
        splitCommas: true)
    ..addMultiOption('profile', help: 'list/export: filter by profile.')
    ..addMultiOption('arg',
        help: 'build: extra argument for flutter build (repeatable).')
    ..addFlag('skip-pre-build',
        negatable: false,
        help: 'build: skip the pre-build steps from the config.')
    ..addOption('notes', help: 'build/publish: free note or release notes.')
    ..addOption('notes-file', help: 'publish: read release notes from a file.')
    ..addOption('track', help: 'publish: Play track (default: the config).')
    ..addOption('release-status',
        help: 'publish: draft, completed, inProgress or halted '
            '(default: the config).')
    ..addOption('fraction', help: 'publish: rollout fraction for inProgress.')
    ..addFlag('replace-existing',
        negatable: false,
        help: 'publish: replace a staged or halted rollout on the track.')
    ..addFlag('mark-only',
        negatable: false,
        help: 'publish: only record in the ledger that it was uploaded.')
    ..addFlag('clear',
        negatable: false, help: 'mark: clear the published mark.')
    ..addMultiOption('to',
        help: 'symbols: crashlytics, sentry (default: the enabled ones). '
            'publish: play (default) or github.',
        splitCommas: true)
    ..addOption('file', help: 'trace: stack trace file (default: stdin).')
    ..addOption('kind', help: 'trace: dart, java or native (default: detect).')
    ..addOption('save', help: 'trace: also write the result to a file.')
    ..addOption('status',
        help: 'list/export: only builds with this status '
            '(failed, built, uploaded, published).')
    ..addOption('since',
        help: 'list/export: newer than 7d, 12h, 30m or a date (2026-10-01).')
    ..addOption('limit', help: 'list/export: newest N builds.');
}

class _Usage implements Exception {
  _Usage(this.message);
  final String message;
}

/// The commands that work without a menu: they take their input from
/// options and arguments, never prompt, and return an [ExitCodes] value.
class Cli {
  /// Creates the command set.
  ///
  /// [project] and [config] are only needed by `build`, `publish`, `symbols`
  /// and `trace`; `list`, `export`, `mark` and `delete` work on the [ledger]
  /// alone. Output goes to [out] and [err] (stdout and stderr by default).
  Cli({
    required this.ledger,
    this.project,
    this.config,
    StringSink? out,
    StringSink? err,
    this.runner = const ProcessRunner(),
  })  : out = out ?? stdout,
        err = err ?? stderr;

  /// The ledger the commands work on.
  final Ledger ledger;

  /// The project, for commands that run Flutter.
  final FlutterProject? project;

  /// The settings, for commands that run tools.
  final AppConfig? config;

  /// Where results go.
  final StringSink out;

  /// Where messages and errors go.
  final StringSink err;

  /// Runs `flutter` and other tools. Use `ProcessRunner(outputToStderr: true)`
  /// with `--json` so tool output cannot mix into the JSON on stdout.
  final ProcessRunner runner;

  /// Names of the commands [run] understands.
  static const commands = {
    'build',
    'publish',
    'mark',
    'symbols',
    'trace',
    'delete',
    'list',
    'export',
    'doctor',
    'verify',
    'prune',
    'version',
  };

  /// Commands that need the project and configuration.
  static const needsProject = {
    'build',
    'publish',
    'symbols',
    'trace',
    'doctor',
    'version',
  };

  late bool _json;

  /// Runs [command] with the parsed [args] (the command's own arguments are
  /// `args.rest.skip(1)`). Returns the exit code.
  Future<int> run(String command, ArgResults args) async {
    _json = args['json'] as bool;
    final rest = args.rest.skip(1).toList();
    try {
      return switch (command) {
        'build' => await _build(args, rest),
        'publish' => await _publish(args, rest),
        'mark' => await _mark(args, rest),
        'symbols' => await _symbols(args, rest),
        'trace' => await _trace(args, rest),
        'delete' => await _delete(args, rest),
        'list' => _list(args),
        'export' => await _export(args, rest),
        'doctor' => await _doctor(args),
        'verify' => await _verify(args),
        'prune' => await _prune(args),
        'version' => await _version(args, rest),
        _ => throw _Usage('Unknown command "$command".'),
      };
    } on _Usage catch (e) {
      err.writeln(e.message);
      return ExitCodes.usage;
    } on FormatException catch (e) {
      err.writeln(e.message);
      return ExitCodes.usage;
    } on VersionException catch (e) {
      err.writeln('$e');
      return ExitCodes.usage;
    } on ConfigException catch (e) {
      err.writeln('Config error: $e');
      return ExitCodes.config;
    }
  }

  AppConfig get _config => config ?? (throw _Usage('This needs a project.'));
  FlutterProject get _project =>
      project ?? (throw _Usage('This needs a Flutter project.'));

  void _say(String text) {
    if (!_json) out.writeln(text);
  }

  void _emit(Object? json) =>
      out.writeln(const JsonEncoder.withIndent('  ').convert(json));

  // ---- helpers -----------------------------------------------------------

  List<BuildRecord> _pick(List<String> ids, {bool allowLatest = true}) {
    if (ids.isEmpty) {
      throw _Usage('Give a build id (see "list"), or "latest".');
    }
    final records = ledger.records;
    return [
      for (final id in ids)
        if (id == 'latest' && allowLatest)
          records.where((r) => r.isUsable).firstOrNull ??
              (throw _Usage('The ledger has no finished build.'))
        else if (ledger.byId(id) case final exact?)
          exact
        else
          switch (records.where((r) => r.id.startsWith(id)).toList()) {
            [final only] => only,
            [] => throw _Usage('No build with id "$id".'),
            final many => throw _Usage('"$id" matches ${many.length} builds; '
                'use more of the id.'),
          },
    ];
  }

  List<BuildRecord> _filtered(ArgResults a) {
    var records = ledger.records.toList();
    final flavors = a['flavor'] as List<String>;
    if (flavors.isNotEmpty) {
      records = [
        for (final r in records)
          if (flavors.contains(r.flavor ?? 'none') ||
              flavors.contains(r.flavorLabel))
            r,
      ];
    }
    final profiles = a['profile'] as List<String>;
    if (profiles.isNotEmpty) {
      records = [
        for (final r in records)
          if (profiles.contains(r.profile)) r,
      ];
    }
    if (a['status'] case final String status) {
      if (!BuildStatus.values.any((s) => s.code == status)) {
        throw _Usage('Unknown status "$status". Use '
            '${BuildStatus.values.map((s) => s.code).join(', ')}.');
      }
      records = [
        for (final r in records)
          if (r.status.code == status) r,
      ];
    }
    if (a['since'] case final String since) {
      final cutoff = _since(since);
      records = [
        for (final r in records)
          if (!r.createdAt.isBefore(cutoff)) r,
      ];
    }
    if (a['limit'] case final String limit) {
      final n = int.tryParse(limit);
      if (n == null || n < 0) throw _Usage('--limit needs a number.');
      records = records.take(n).toList();
    }
    return records;
  }

  static DateTime _since(String value) {
    final m = RegExp(r'^(\d+)([dhm])$').firstMatch(value);
    if (m != null) {
      final n = int.parse(m.group(1)!);
      final d = switch (m.group(2)) {
        'd' => Duration(days: n),
        'h' => Duration(hours: n),
        _ => Duration(minutes: n),
      };
      return DateTime.now().subtract(d).toUtc();
    }
    return DateTime.tryParse(value)?.toUtc() ??
        (throw _Usage('--since needs 7d, 12h, 30m or a date like 2026-10-01.'));
  }

  // ---- list and export ---------------------------------------------------

  int _list(ArgResults a) {
    final records = _filtered(a);
    if (_json) {
      _emit([for (final r in records) r.toJson()]);
      return ExitCodes.ok;
    }
    out.writeln(records.isEmpty
        ? 'No builds.'
        : renderTable([
            'ID',
            'Created',
            'Flavor',
            'Mode',
            'Type',
            'Processors',
            'Version',
            'Size',
            'Status',
          ], [
            for (final r in records)
              [
                r.id,
                r.createdAt.toLocal().toIso8601String().substring(0, 16),
                r.flavorLabel,
                r.mode.name,
                r.type.name,
                r.processorsShort,
                r.version,
                r.artifactsDeleted || r.isFailed
                    ? '-'
                    : formatBytes(r.totalSize),
                r.status.code,
              ]
          ]));
    return ExitCodes.ok;
  }

  Future<int> _export(ArgResults a, List<String> rest) async {
    if (rest.isEmpty) throw _Usage('Usage: export <csv|tsv|json> [file]');
    final format = ExportFormat.values
        .where((f) => f.extension == rest.first.toLowerCase())
        .firstOrNull;
    if (format == null) {
      throw _Usage('Unknown format "${rest.first}". Use csv, tsv or json.');
    }
    final text = const LedgerExporter()
        .export(_filtered(a), format, bom: a['bom'] as bool);
    if (rest.length > 1) {
      final file = File(rest[1]);
      await file.parent.create(recursive: true);
      await file.writeAsString(text);
    } else {
      out.write(text);
    }
    return ExitCodes.ok;
  }

  // ---- doctor, verify, prune ---------------------------------------------

  Future<int> _doctor(ArgResults a) async {
    final checks = await Doctor(
            project: _project,
            config: _config,
            ledger: ledger,
            runner: ProcessRunner(outputToStderr: _json))
        .run(online: a['online'] as bool);
    if (_json) {
      _emit([for (final c in checks) c.toJson()]);
    } else {
      for (final c in checks) {
        final mark = switch (c.level) {
          CheckLevel.ok => 'ok  ',
          CheckLevel.warn => 'warn',
          CheckLevel.fail => 'FAIL',
        };
        out.writeln('[$mark] ${c.name}: ${c.detail}');
        if (c.level != CheckLevel.ok && c.hint != null) {
          out.writeln('       ${c.hint}');
        }
      }
    }
    return checks.any((c) => c.level == CheckLevel.fail)
        ? ExitCodes.checkFailed
        : ExitCodes.ok;
  }

  Future<int> _verify(ArgResults a) async {
    final report = await verifyLedger(ledger, hash: !(a['quick'] as bool));
    if (_json) {
      _emit({
        'checked': report.checked,
        'ok': report.ok,
        'issues': [for (final i in report.issues) i.toJson()],
      });
    } else if (report.ok) {
      out.writeln('${report.checked} build(s) checked; the ledger matches the '
          'disk.');
    } else {
      for (final i in report.issues) {
        out.writeln('${i.kind}: ${i.message}');
      }
      out.writeln('${report.issues.length} problem(s) in '
          '${report.checked} build(s).');
    }
    return report.ok ? ExitCodes.ok : ExitCodes.verifyFailed;
  }

  Future<int> _prune(ArgResults a) async {
    final dryRun = a['dry-run'] as bool;
    if (!dryRun && !(a['yes'] as bool)) {
      throw _Usage('prune removes files. Add --dry-run to see what would '
          'happen, or --yes to do it.');
    }
    int? number(String name, int? fallback) {
      final v = a[name] as String?;
      if (v == null) return fallback;
      final n = int.tryParse(v);
      if (n == null || n < 1) throw _Usage('--$name needs a number above 0.');
      return n;
    }

    final retainOn = config?.retainOn ?? BuildManager.defaultRetainOn;
    final result = await pruneBuilds(
      ledger,
      BuildManager(ledger, retainOn: retainOn),
      logDays: number('log-days', config?.logRetentionDays),
      symbolsKeepLast: number('symbols-keep', config?.symbolsKeepLast),
      dryRun: dryRun,
    );
    if (_json) {
      _emit({
        'dryRun': dryRun,
        'logs': [for (final r in result.logs) r.id],
        'failedBuilds': [for (final r in result.failedBuilds) r.id],
        'symbols': [for (final r in result.symbols) r.id],
        'failed': {
          for (final e in result.failed.entries) e.key.id: '${e.value}',
        },
      });
    } else {
      final verb = dryRun ? 'Would remove' : 'Removed';
      out.writeln('$verb ${result.logs.length} build log(s), '
          '${result.failedBuilds.length} failed build(s) and the local '
          'symbols of ${result.symbols.length} build(s).');
      for (final r in result.symbols) {
        out.writeln('  symbols of ${r.id} (${r.flavorLabel} ${r.version})');
      }
      for (final e in result.failed.entries) {
        err.writeln('Could not prune ${e.key.id}: ${e.value}');
      }
    }
    return result.failed.isEmpty ? ExitCodes.ok : ExitCodes.deleteFailed;
  }

  // ---- version -----------------------------------------------------------

  Future<int> _version(ArgResults a, List<String> rest) async {
    if (rest.length != 1) {
      throw _Usage('Usage: version <major|minor|patch|build|1.2.0[+7]> '
          '[--commit] [--tag]');
    }
    final project = _project;
    final tag = a['tag'] as bool;
    final commit = tag || a['commit'] as bool;
    final next = nextVersion(project.version, rest.single);
    final tagName = 'v${next.name}';
    final text = withVersion(project.pubspecFile.readAsStringSync(), next);

    Future<String> git(List<String> args) async {
      final r =
          await runner.run(['git', ...args], workingDirectory: project.dir);
      if (r.exitCode != 0) {
        throw VersionException('git ${args.first}: ${'${r.stderr}'.trim()}');
      }
      return '${r.stdout}'.trim();
    }

    if (commit) {
      if ((await git(['status', '--porcelain'])).isNotEmpty) {
        throw _Usage('Other changes are not committed; the version was not '
            'raised.');
      }
      if (tag && (await git(['tag', '--list', tagName])).isNotEmpty) {
        throw _Usage('The tag $tagName exists; the version was not raised.');
      }
    }
    project.pubspecFile.writeAsStringSync(text);
    if (commit) {
      await git(['commit', '-q', '-m', 'Version $next', '--', 'pubspec.yaml']);
      if (tag) await git(['tag', '-a', tagName, '-m', '$next']);
    }
    _json
        ? _emit({'version': next.name, 'code': next.code})
        : out.writeln('$next${tag ? ' ($tagName)' : ''}');
    return ExitCodes.ok;
  }

  // ---- mark and delete ---------------------------------------------------

  Future<int> _mark(ArgResults a, List<String> rest) async {
    final clear = a['clear'] as bool;
    final manager = BuildManager(ledger);
    final changed = <BuildRecord>[];
    for (final r in _pick(rest)) {
      if (!r.isUsable && !clear) {
        throw _Usage('${r.id} is ${r.status.code}; it cannot be published.');
      }
      changed.add(clear
          ? await manager.unmarkPublished(r)
          : await manager.markPublished(r));
    }
    if (_json) {
      _emit([for (final r in changed) r.toJson()]);
    } else {
      for (final r in changed) {
        out.writeln('${r.id}: ${clear ? 'published mark cleared' : 'marked '
            'published'}');
      }
    }
    return ExitCodes.ok;
  }

  Future<int> _delete(ArgResults a, List<String> rest) async {
    final dryRun = a['dry-run'] as bool;
    if (!dryRun && !(a['yes'] as bool)) {
      throw _Usage('delete removes files. Add --dry-run to see what would '
          'happen, or --yes to do it.');
    }
    final picks = _pick(rest, allowLatest: false);
    final retainOn = config?.retainOn ?? BuildManager.defaultRetainOn;
    final once = [
      for (final r in picks)
        if (!r.isRetainedBy(retainOn) && r.everPublished) r.id,
    ];
    if (once.isNotEmpty && !dryRun && !(a['force'] as bool)) {
      throw _Usage('${once.join(', ')} was published once and the mark was '
          'cleared, so delete would remove its symbols and row too. Add '
          '--force to do that.');
    }
    final result = await BuildManager(ledger, retainOn: retainOn)
        .delete(picks, dryRun: dryRun);
    if (_json) {
      _emit({
        'dryRun': dryRun,
        'deleted': [for (final r in result.deleted) r.id],
        'filesOnly': [for (final r in result.filesOnly) r.id],
        'failed': {
          for (final e in result.failed.entries) e.key.id: '${e.value}',
        },
      });
    } else {
      final verb = dryRun ? 'Would delete' : 'Deleted';
      for (final r in result.deleted) {
        out.writeln('$verb ${ledger.resolve(r.outputDir)} and its ledger row');
      }
      for (final r in result.filesOnly) {
        out.writeln('$verb the files of released build ${r.id} '
            '(symbols and row stay)');
      }
      for (final e in result.failed.entries) {
        err.writeln('Could not delete ${e.key.id}: ${e.value}');
      }
    }
    return result.failed.isEmpty ? ExitCodes.ok : ExitCodes.deleteFailed;
  }

  // ---- publish, symbols, trace -------------------------------------------

  Future<int> _publish(ArgResults a, List<String> rest) async {
    final r = _pick(rest).single;
    if (!r.isUsable) {
      throw _Usage('${r.id} is ${r.status.code}; it cannot be published.');
    }
    final config = _config;
    switch (a['to'] as List<String>) {
      case [] || ['play']:
        break;
      case ['github']:
        return _publishToGitHub(a, r);
      case _:
        throw _Usage('publish --to takes play or github.');
    }
    final track = (a['track'] as String?) ?? config.play.defaultTrack;
    final status =
        (a['release-status'] as String?) ?? config.play.defaultReleaseStatus;
    if (!const ['draft', 'completed', 'inProgress', 'halted']
        .contains(status)) {
      throw _Usage('Unknown release status "$status".');
    }
    final fraction = a['fraction'] == null
        ? null
        : (double.tryParse(a['fraction'] as String) ??
            (throw _Usage('--fraction needs a number like 0.1.')));
    if (a['mark-only'] as bool) {
      final updated =
          await PlayPublisher(config: config, ledger: ledger).markUploaded(
        r,
        track: track,
      );
      _json
          ? _emit(updated.toJson())
          : out.writeln('${r.id}: marked as uploaded to $track');
      return ExitCodes.ok;
    }
    if (track == 'production' && !(a['yes'] as bool)) {
      throw _Usage('Publishing to the production track needs --yes.');
    }
    final notes = _notes(a);
    try {
      final updated = await PlayPublisher(
              config: config, ledger: ledger, log: (l) => _log(l))
          .publish(r,
              track: track,
              releaseStatus: status,
              releaseNotes: notes,
              localizedNotes: notes == null
                  ? releaseNotes(config, r.versionName)
                  : const {},
              userFraction: fraction,
              replaceExisting: a['replace-existing'] as bool);
      _json
          ? _emit(updated.toJson())
          : out.writeln('${r.id}: uploaded to the $track track ($status)');
      return ExitCodes.ok;
    } on PlayException catch (e) {
      err.writeln('Google Play: $e');
      return ExitCodes.uploadFailed;
    }
  }

  void _log(String line) => (_json ? err : out).writeln(line);

  Future<int> _publishToGitHub(ArgResults a, BuildRecord r) async {
    final draft = !(a['yes'] as bool);
    final typed = _notes(a);
    try {
      final updated = await GitHubPublisher(
              config: _config, ledger: ledger, runner: runner, log: _log)
          .publish(r,
              draft: draft,
              notes: typed == null
                  ? releaseNotes(_config, r.versionName)
                  : {'en': typed});
      _json
          ? _emit(updated.toJson())
          : out.writeln('${r.id}: ${draft ? 'draft' : 'published'} at '
              '${updated.githubUrl}'
              '${draft ? '\nPublish it there, then run "mark ${r.id}".' : ''}');
      return ExitCodes.ok;
    } on GitHubException catch (e) {
      err.writeln('GitHub: $e');
      return ExitCodes.uploadFailed;
    }
  }

  static String? _notes(ArgResults a) {
    if (a['notes-file'] case final String path) {
      final file = File(path);
      if (!file.existsSync()) throw _Usage('Notes file not found: $path');
      return file.readAsStringSync();
    }
    return a['notes'] as String?;
  }

  Future<int> _symbols(ArgResults a, List<String> rest) async {
    final r = _pick(rest).single;
    final config = _config;
    var targets = a['to'] as List<String>;
    if (targets.isEmpty) {
      targets = [
        if (config.crashlytics.enabled) SymbolTargets.crashlytics,
        if (config.sentry.enabled) SymbolTargets.sentry,
      ];
    }
    for (final t in targets) {
      if (!SymbolTargets.all.contains(t)) {
        throw _Usage('Unknown target "$t". Use '
            '${SymbolTargets.all.join(', ')}.');
      }
    }
    if (targets.isEmpty) throw _Usage('Both crash tools are disabled.');
    final uploader = SymbolUploader(
        project: _project,
        config: config,
        ledger: ledger,
        runner: runner,
        log: _log);
    var current = r;
    final failed = <String, String>{};
    for (final t in targets) {
      try {
        current = await uploader.upload(current, t);
        _say('${r.id}: symbols uploaded to $t');
      } on SymbolUploadException catch (e) {
        failed[t] = '$e';
        err.writeln('$t: $e');
      }
    }
    if (_json) {
      _emit({
        'id': r.id,
        'uploaded': current.symbolUploads.keys.toList()..sort(),
        'failed': failed
      });
    }
    return failed.isEmpty ? ExitCodes.ok : ExitCodes.uploadFailed;
  }

  Future<int> _trace(ArgResults a, List<String> rest) async {
    final String text;
    if (a['file'] case final String path) {
      final file = File(path);
      if (!file.existsSync()) throw _Usage('File not found: $path');
      text = file.readAsStringSync();
    } else {
      text = await _readStdin();
    }
    if (text.trim().isEmpty) throw _Usage('The stack trace is empty.');
    final kind = switch (a['kind'] as String?) {
      null => null,
      final k => TraceKind.values.where((t) => t.name == k).firstOrNull ??
          (throw _Usage('Unknown kind "$k". Use dart, java or native.')),
    };
    final symbolicator =
        Symbolicator(config: _config, ledger: ledger, runner: runner);
    final auto = rest.length == 1 && rest.first == 'auto';
    final crashes = splitCrashes(text, buildIdPattern: _config.buildIdPattern);
    final ids = [
      for (final c in crashes)
        if (c.buildId case final id?) id,
    ];
    // One crash of a build that recorded no ids can still match by version.
    final byId = ids.length > 1 ||
        ids.isNotEmpty &&
            (matchBuild(ledger.records, text)?.buildIds.isNotEmpty ?? true);
    if (auto && byId && (kind == null || kind == TraceKind.dart)) {
      return _traceAll(a, symbolicator, text);
    }
    BuildRecord r;
    if (auto) {
      r = matchBuild(ledger.records, text) ??
          (throw _Usage('No build in the ledger matches this trace (no '
              'recorded build_id or version). Name the build: trace <id>.'));
      err.writeln('Using build ${r.id} (${r.version}).');
      if (buildMismatchWarning(r, text) case final w?) {
        err.writeln('Warning: $w');
      }
    } else {
      r = _pick(rest).single;
      final other = [
        for (final c in crashes)
          if (c.buildId != null && !r.buildIds.values.contains(c.buildId))
            c.buildId!,
      ];
      if (other.isNotEmpty) {
        final problem = 'the log names build id ${other.join(', ')}, which is '
            'not one of ${r.id}';
        if (r.buildIds.isNotEmpty && !(a['force'] as bool)) {
          throw _Usage('Not read: $problem. Use "trace auto", or --force to '
              'use its symbols anyway.');
        }
        err.writeln('Warning: $problem. The frames below may be wrong.');
      }
    }
    try {
      final result =
          await symbolicator.trace(r, expandAddresses(text), kind: kind);
      final output = showBuildNames(ledger, r, result.output);
      if (a['save'] case final String path) {
        await File(path).writeAsString('$output\n');
      }
      if (_json) {
        _emit({
          'id': r.id,
          'kind': result.kind.name,
          'exitCode': result.exitCode,
          'output': output,
        });
      } else {
        out.writeln(output);
      }
      return result.exitCode == 0 ? ExitCodes.ok : ExitCodes.traceFailed;
    } on TraceException catch (e) {
      err.writeln('$e');
      return ExitCodes.traceFailed;
    }
  }

  Future<int> _traceAll(
      ArgResults a, Symbolicator symbolicator, String text) async {
    final result = await readCrashLog(ledger, symbolicator, text,
        buildIdPattern: _config.buildIdPattern);
    if (a['save'] case final String path) {
      await File(path).writeAsString('${result.text}\n');
    }
    for (final p in result.problems) {
      err.writeln(p);
    }
    if (_json) {
      _emit({
        'builds': [for (final b in result.builds) b.id],
        'problems': result.problems,
        'output': result.text,
      });
    } else {
      out.writeln(result.text);
    }
    return result.problems.isEmpty ? ExitCodes.ok : ExitCodes.traceFailed;
  }

  static Future<String> _readStdin() async {
    final buffer = StringBuffer();
    await for (final chunk in stdin.transform(utf8.decoder)) {
      buffer.write(chunk);
    }
    return buffer.toString();
  }

  // ---- build -------------------------------------------------------------

  Future<int> _build(ArgResults a, List<String> profiles) async {
    final project = _project;
    final config = _config;
    if (profiles.isNotEmpty) {
      for (final name in profiles) {
        if (!config.profiles.containsKey(name)) {
          throw _Usage('No profile "$name" in the config. '
              '${config.profiles.isEmpty ? 'It has none.' : 'Use ${config.profiles.keys.join(', ')}.'}');
        }
      }
      for (final o in const ['flavor', 'entry']) {
        if (a.wasParsed(o)) {
          throw _Usage('A profile already decides --$o; leave one out.');
        }
      }
    }

    var flavors = <String?>[
      for (final f in profiles.isEmpty
          ? a['flavor'] as List<String>
          : [for (final name in profiles) config.profiles[name]?.flavor])
        f == 'none' ? null : f,
    ];
    if (flavors.isEmpty) {
      if (project.flavors.isNotEmpty) {
        throw _Usage('Pass --flavor with one or more of '
            '${project.flavors.join(', ')} (or "none")'
            '${config.profiles.isEmpty ? '' : ', or a profile: ${config.profiles.keys.join(', ')}'}.');
      }
      flavors = [null];
    } else {
      for (final f in flavors.whereType<String>().toSet()) {
        if (project.flavors.isNotEmpty && !project.flavors.contains(f)) {
          err.writeln('Note: "$f" is not among the detected flavors '
              '(${project.flavors.join(', ')}).');
        }
      }
    }
    final types = [
      for (final t in a['type'] as List<String>) ArtifactType.parse(t),
    ];
    final modes = [
      for (final m in a['mode'] as List<String>) BuildMode.parse(m),
    ];
    final abis = a.wasParsed('abi')
        ? [for (final x in a['abi'] as List<String>) Abi.parse(x)]
        : null;
    final versionName = a['version-name'] as String?;
    final versionCode = a['build-number'] == null
        ? null
        : (int.tryParse(a['build-number'] as String) ??
            (throw _Usage('--build-number needs a whole number.')));
    final obfuscate = a.wasParsed('obfuscate') ? a['obfuscate'] as bool : null;
    final splitPerAbi = (a['split-per-abi'] as bool) ? true : null;
    final wantedEntries = a['entry'] as List<String>;

    final requests = <BuildRequest>[
      for (final name in profiles)
        for (final type in types.isEmpty ? [null] : types)
          for (final mode in modes.isEmpty ? [null] : modes)
            profileRequest(config, project, name,
                type: type,
                mode: mode,
                versionName: versionName,
                versionCode: versionCode,
                obfuscate: obfuscate,
                splitPerAbi: splitPerAbi,
                abis: abis,
                extraArgs: a['arg'] as List<String>,
                notes: a['notes'] as String?),
    ];
    for (final flavor in profiles.isEmpty ? flavors : const <String?>[]) {
      var entries = entryPointsFor(config, project, flavor);
      if (wantedEntries.isEmpty) {
        entries = entries.take(1).toList();
      } else {
        entries = [
          for (final e in entries)
            if (wantedEntries.contains(e.name ?? 'default')) e,
        ];
        for (final w in wantedEntries) {
          if (!entries.any((e) => (e.name ?? 'default') == w)) {
            err.writeln('Note: ${flavor ?? 'default'} has no entry point '
                '"$w"; skipped.');
          }
        }
      }
      final fc = config.flavor(flavor);
      for (final entry in entries) {
        for (final type in types.isEmpty ? [ArtifactType.apk] : types) {
          for (final mode in modes.isEmpty ? [BuildMode.release] : modes) {
            requests.add(BuildRequest(
              type: type,
              mode: mode,
              flavor: flavor,
              target: entry.path,
              entryPoint: entry.name,
              dartDefineFile: fc.dartDefineFile,
              versionName: versionName ?? project.version.name,
              versionCode: versionCode ?? project.version.code,
              obfuscate: obfuscate ?? config.obfuscate,
              splitPerAbi: (splitPerAbi ?? config.splitPerAbi) &&
                  type == ArtifactType.apk,
              abis: abis ?? config.abis,
              extraArgs: [
                ...config.extraBuildArgs,
                ...(a['arg'] as List<String>),
                ...fc.extraArgs,
              ],
              packageName: type.isAndroid
                  ? (fc.packageName ?? project.packageName(flavor))
                  : null,
              notes: a['notes'] as String?,
            ));
          }
        }
      }
    }
    if (requests.isEmpty) throw _Usage('Nothing to build.');
    for (final r in requests) {
      if (r.type.refusalOn(Platform.operatingSystem) case final no?) {
        throw _Usage(no);
      }
    }
    for (final w in versionCodeWarnings(ledger, project.appName, requests)) {
      err.writeln('Warning: $w');
    }

    final steps = (a['skip-pre-build'] as bool)
        ? const <PreBuildStep>[]
        : defaultPreBuildSteps(config, availablePreBuildSteps(project));
    if (a['dry-run'] as bool) return _dryRun(requests, steps);

    var ran = const <String>[];
    if (steps.isNotEmpty) {
      try {
        ran = await PreBuildRunner(
                project: project, config: config, runner: runner, log: _log)
            .run(steps);
      } on PreBuildException catch (e) {
        err.writeln('$e');
        return ExitCodes.buildFailed;
      }
    }

    final builder = FlutterBuilder(
        project: project,
        config: config,
        ledger: ledger,
        runner: runner,
        log: _log);
    final done = <BuildRecord>[];
    final failed = <Map<String, String>>[];
    for (final r in requests) {
      final label = r.label;
      _log('\n== Building $label');
      try {
        done.add(await builder.build(r.withPreBuild(ran)));
      } on BuildException catch (e) {
        failed.add({'build': label, 'message': e.message});
        err.writeln('FAILED $label: ${e.message}');
      }
    }
    if (_json) {
      _emit({
        'built': [for (final r in done) r.toJson()],
        'failed': failed,
      });
    } else {
      out.writeln('\n${done.length} built, ${failed.length} failed');
      for (final r in done) {
        out.writeln('  ${r.id}  ${p.normalize(ledger.resolve(r.outputDir))}');
      }
    }
    return failed.isEmpty ? ExitCodes.ok : ExitCodes.buildFailed;
  }

  int _dryRun(List<BuildRequest> requests, List<PreBuildStep> steps) {
    final builder = FlutterBuilder(
        project: _project, config: _config, ledger: ledger, runner: runner);
    final before = [
      for (final c in planPreBuild(_config, steps)) describeCommand(c.command),
    ];
    final plans = [for (final r in requests) builder.plan(r)];
    if (_json) {
      _emit({
        'dryRun': true,
        'before': before,
        'builds': [
          for (final plan in plans)
            {
              'command': describeCommand(plan.command),
              'outputDir': plan.outDir,
            },
        ],
      });
      return ExitCodes.ok;
    }
    for (final c in before) {
      out.writeln('\$ $c');
    }
    for (final plan in plans) {
      out
        ..writeln('\$ ${describeCommand(plan.command)}')
        ..writeln('  -> ${plan.outDir}');
    }
    return ExitCodes.ok;
  }
}
