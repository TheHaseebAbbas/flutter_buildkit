import 'dart:io';

import 'package:args/args.dart';
import 'package:flutter_buildkit/flutter_buildkit.dart';
import 'package:flutter_buildkit/src/app.dart';
import 'package:flutter_buildkit/src/ui/console.dart';
import 'package:flutter_buildkit/src/ui/settings_screen.dart';
import 'package:flutter_buildkit/src/ui/windows_console.dart';
import 'package:path/path.dart' as p;

const _usage = '''
flutter_buildkit: build Flutter apps and keep a ledger of the builds.

Usage: flutter_buildkit [options] [command]

Commands:
  (none)   Open the interactive menu.
  init     Set the project up: read it and write flutter_buildkit.yaml, step by
           step. Without a terminal it asks nothing and takes what it finds.
  vscode   Add run configurations to .vscode/launch.json.
  settings Edit flutter_buildkit.yaml interactively, with previews.
  config   Show the settings in effect (secrets masked).
  list     Print the ledger as a table (--flavor, --status, --since, --limit, --json).
  export   Write the ledger as csv, tsv or json: export <format> [file]

Commands for scripts and CI (no prompts; see "Exit codes"):
  build    Build: --flavor dev,prod --type aab --mode release [--version-name 1.2.0 --build-number 42]
           or a profile from the config: build beta-staging [--dry-run]
  version  Raise the version in pubspec.yaml: version <major|minor|patch|build|1.2.0+7> [--commit] [--tag]
  publish  Upload an AAB to Google Play: publish <id|latest> --track internal [--release-status draft]
  mark     Mark builds as published: mark <id...> [--clear]
  symbols  Upload debug symbols: symbols <id|latest> --to crashlytics,sentry
  trace    De-obfuscate a crash: trace <id|latest|auto> [--file crash.txt]  (auto: match by build_id)
  delete   Delete builds: delete <id...> --dry-run | --yes [--force]
  doctor   Check Flutter, JDK, Android SDK, CLIs, Play key (--online), disk.
  verify   Compare the ledger with the disk: files, hashes, symbols, orphans.
  prune    Apply retention: old logs, failed builds, uploaded symbols: --dry-run | --yes

Exit codes: 0 ok, 64 usage, 66 no project, 69 upload failed, 70 build failed,
71 trace failed, 72 delete/prune failed, 73 file exists, 74 ledger,
75 doctor found a failure, 76 verify found differences, 78 config,
130 interrupted.

Options:
''';

// Dart ignores a value returned from main, so the code is set explicitly.
Future<void> main(List<String> arguments) async {
  exitCode = await _main(arguments);
}

Future<int> _main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption('project',
        abbr: 'C', help: 'Flutter project folder.', defaultsTo: '.')
    ..addOption('config',
        abbr: 'c',
        help: 'Config file (default: <project>/flutter_buildkit.yaml).')
    ..addOption('ledger', help: 'Ledger file (overrides the config).')
    ..addOption('ui', help: 'How prompts read input (also FBK_UI).', allowed: [
      'auto',
      'keys',
      'plain'
    ], allowedHelp: {
      'auto': 'arrow keys on a terminal, numbers otherwise (default)',
      'keys': 'always arrow keys',
      'plain': 'always numbered questions: type 2, or 1,3 for several',
    })
    ..addFlag('trust-config',
        negatable: false,
        help: 'Run the executables the config names without asking '
            '(also FBK_TRUST_CONFIG=1). Needed in CI for a config that sets them.')
    ..addFlag('help', abbr: 'h', negatable: false);
  addCommandOptions(parser);

  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n\n$_usage${parser.usage}');
    return ExitCodes.usage;
  }
  if (args['help'] as bool) {
    stdout.writeln('$_usage${parser.usage}');
    return 0;
  }

  // Windows: switch on ANSI input/output so arrows and colors work in
  // PowerShell and cmd. Restored on exit.
  final windows = WindowsConsole.enable();
  Console.windowsKeysReady = windows.ready;
  // Ctrl-C raises SIGINT even in raw mode: put the terminal back first.
  final sigint = ProcessSignal.sigint.watch().listen((_) {
    try {
      stdout.write('\x1b[?25h\n');
      if (stdin.hasTerminal) {
        stdin.echoMode = true;
        stdin.lineMode = true;
      }
    } on Object {
      // Best effort while exiting.
    }
    InterruptGuard.interrupt();
    windows.restore();
    exit(ExitCodes.interrupted);
  });
  try {
    return await _run(args, parser);
  } finally {
    await sigint.cancel();
    windows.restore();
  }
}

Future<int> _run(ArgResults args, ArgParser parser) async {
  var projectDir = p.normalize(p.absolute(args['project'] as String));
  final command = args.rest.isEmpty ? null : args.rest.first;
  final apps = appsInWorkspace(projectDir);
  if (apps.isNotEmpty) {
    var pick = 0;
    if (apps.length > 1) {
      if (!_interactive.contains(command) || !stdin.hasTerminal) {
        stderr.writeln('$projectDir holds several apps; name one:\n'
            '${apps.map((a) => '  -C ${p.join(args['project'] as String, a)}').join('\n')}');
        return ExitCodes.noProject;
      }
      try {
        final i = await Console(mode: _ui(args))
            .choose('Which app?', apps, backLabel: 'Quit');
        if (i == null) return 0;
        pick = i;
      } on ConsoleAbort {
        return ExitCodes.interrupted;
      }
    }
    projectDir = p.join(projectDir, apps[pick]);
    stderr.writeln('Using ${apps[pick]}.');
  }
  final project = FlutterProject(projectDir);

  if (!project.isFlutterProject) {
    // list, export, mark and delete only need the ledger.
    const ledgerOnly = {'list', 'export', 'mark', 'delete', 'verify', 'prune'};
    if (ledgerOnly.contains(command) && args['ledger'] != null) {
      try {
        final ledger = await Ledger.open(p.absolute(args['ledger'] as String));
        return await Cli(ledger: ledger).run(command!, args);
      } on LedgerException catch (e) {
        stderr.writeln('$e');
        return ExitCodes.ledger;
      }
    }
    stderr.writeln('No pubspec.yaml in $projectDir. Run this from a Flutter '
        'project or pass --project (list, export, mark, delete, verify and prune also work '
        'with just --ledger).');
    return ExitCodes.noProject;
  }

  // `autoconfig` is the former name of the wizard.
  final setUp = command == 'init' || command == 'autoconfig';
  if (setUp && !stdin.hasTerminal && _ui(args) != UiMode.plain) {
    for (final name in [
      if (args['config'] case final String path) path,
      ...AppConfig.fileNames.map((n) => p.join(projectDir, n)),
    ]) {
      if (File(name).existsSync()) {
        stderr.writeln('$name already exists.');
        return ExitCodes.cantCreate;
      }
    }
    final saved = await SettingsScreen(
            console: Console(mode: UiMode.plain),
            project: project,
            configFile: args['config'] as String?)
        .setUpWithoutAsking();
    return saved == null ? ExitCodes.cantCreate : 0;
  }

  try {
    final config =
        AppConfig.load(projectDir, explicitPath: args['config'] as String?);
    for (final w in config.warnings) {
      stderr.writeln('Warning: $w');
    }
    if (command != 'config' && !await _trusted(config, command, args)) {
      return ExitCodes.config;
    }
    final ledgerPath = args['ledger'] != null
        ? p.absolute(args['ledger'] as String)
        : config.ledgerPath;
    final ledger = await Ledger.open(ledgerPath);

    switch (command) {
      case null:
        await App(
                project: project,
                config: config,
                ledger: ledger,
                console: Console(mode: _ui(args)),
                ledgerOverride: args['ledger'] as String?)
            .run();
      case 'init' || 'autoconfig':
        await App(
                project: project,
                config: config,
                ledger: ledger,
                console: Console(mode: _ui(args)),
                ledgerOverride: args['ledger'] as String?)
            .setUpFromProject();
      case 'vscode':
        await App(
                project: project,
                config: config,
                ledger: ledger,
                console: Console(mode: _ui(args)),
                ledgerOverride: args['ledger'] as String?)
            .createLaunchJson();
      case 'settings':
        await App(
                project: project,
                config: config,
                ledger: ledger,
                console: Console(mode: _ui(args)),
                ledgerOverride: args['ledger'] as String?)
            .editSettings();
      case 'config':
        stdout.writeln(config.describe());
      case 'build' ||
            'publish' ||
            'mark' ||
            'symbols' ||
            'trace' ||
            'delete' ||
            'list' ||
            'export' ||
            'doctor' ||
            'verify' ||
            'prune' ||
            'version':
        return await Cli(
                ledger: ledger,
                project: project,
                config: config,
                runner: ProcessRunner(outputToStderr: args['json'] as bool))
            .run(command, args);
      default:
        stderr.writeln('Unknown command "$command".\n\n$_usage${parser.usage}');
        return ExitCodes.usage;
    }
    return 0;
  } on ConsoleAbort {
    stdout.writeln('\nAborted.');
    return ExitCodes.interrupted;
  } on ConfigException catch (e) {
    stderr.writeln('Config error: $e');
    return ExitCodes.config;
  } on LedgerException catch (e) {
    stderr.writeln('$e');
    return ExitCodes.ledger;
  }
}

const _interactive = {null, 'init', 'settings', 'autoconfig', 'vscode'};

UiMode _ui(ArgResults args) =>
    UiMode.parse(args['ui'] as String? ?? Platform.environment['FBK_UI']);

/// True when [config] may run. A config that names executables is shown to
/// the user once (per project and per set of commands).
Future<bool> _trusted(
    AppConfig config, String? command, ArgResults args) async {
  final trust = ConfigTrust();
  if (trust.isTrusted(config)) return true;
  final lines = ConfigTrust.describe(config);
  final forced = args['trust-config'] as bool ||
      Platform.environment['FBK_TRUST_CONFIG'] == '1';
  if (forced) {
    trust.trust(config);
    return true;
  }
  stderr.writeln('${config.configFile} sets executables this tool will run:');
  for (final l in lines) {
    stderr.writeln('  $l');
  }
  if (!_interactive.contains(command) || !stdin.hasTerminal) {
    stderr.writeln('Review them, then run once with --trust-config '
        '(or set FBK_TRUST_CONFIG=1).');
    return false;
  }
  final ok = await Console(mode: _ui(args)).confirm('Trust this config?');
  if (ok) trust.trust(config);
  return ok;
}
