import 'dart:io';

import 'package:path/path.dart' as p;

import '../auto_config.dart';
import '../config.dart';
import '../config_editor.dart';
import '../flutter_project.dart';
import '../settings.dart';
import 'launch_screen.dart';
import 'console.dart';

/// Interactive editor for `flutter_buildkit.yaml`.
///
/// Every change is validated and previewed before it is applied to an
/// in-memory copy of the file (comments are kept). Nothing is written until
/// "Save", which creates the file from the documented template when the
/// project has none yet.
class SettingsScreen {
  /// Creates the editor for [project].
  ///
  /// [configFile] is the file to edit, or null to create one. [env] defaults to
  /// the process environment.
  SettingsScreen({
    required this.console,
    required this.project,
    this.configFile,
    Map<String, String>? env,
  }) : env = env ?? Platform.environment {
    final existing = configFile != null && File(configFile!).existsSync();
    original = existing
        ? ConfigEditor(File(configFile!).readAsStringSync())
        : ConfigEditor.template();
    editor = original;
  }

  /// Where prompts and output go.
  final Console console;

  /// The Flutter project the settings belong to.
  final FlutterProject project;

  /// The file to edit; null when the project has none (it is created).
  final String? configFile;

  /// Environment variables used when building a preview of the config.
  final Map<String, String> env;

  /// The file contents as loaded, to detect unsaved changes.
  late ConfigEditor original;

  /// The in-memory copy that edits are applied to.
  late ConfigEditor editor;

  /// Where Save writes: [configFile], or the default file name in the project.
  String get savePath =>
      configFile ?? p.join(project.dir, AppConfig.fileNames.first);

  /// True when there are unsaved changes.
  bool get dirty => editor.text != original.text;

  AppConfig _build(ConfigEditor e) =>
      e.build(project.dir, env: env, configFile: savePath);

  PreviewContext get _context {
    final v = project.version;
    final flavors = project.flavors;
    return PreviewContext(
      appName: project.appName,
      versionName: v.name,
      versionCode: v.code,
      flavor: flavors.isEmpty ? null : flavors.first,
    );
  }

  /// Runs until the user saves (returns the saved path) or closes (null).
  Future<String?> run() async {
    console.heading('Settings');
    console.note(File(savePath).existsSync()
        ? 'Editing $savePath'
        : 'No config file '
            'yet; $savePath is created when you save.');
    console.note('Changes are previewed first and only written on "Save".');
    final defs = globalSettings();
    while (true) {
      AppConfig config;
      try {
        config = _build(editor);
      } on ConfigException catch (e) {
        console.error('$e');
        return null;
      }
      final options = [
        for (final d in defs) d.key,
        'Entry points',
        'Flavors',
        'Review changes',
        'Set up from this project',
        dirty ? 'Save and reload' : 'Save and reload (no changes)',
      ];
      final hints = [
        for (final d in defs)
          '${_changed(d) ? '* ' : ''}${d.current(config)}  ${d.summary}',
        _entrySummary(const ['entry_points']),
        'target, dart defines, package name, Firebase, Sentry per flavor',
        'what differs from the file on disk',
        'read flavors, entry points, tools and files; tick what to apply',
        savePath,
      ];
      final choice = await console.choose('Settings', options,
          hints: hints, backLabel: 'Close');
      if (choice == null) {
        if (!dirty ||
            console.inputEnded ||
            await console.confirm('Discard unsaved changes?')) {
          return null;
        }
        continue;
      }
      if (choice < defs.length) {
        await _edit(defs[choice]);
      } else if (choice == defs.length) {
        await _entryPoints(
            const ['entry_points'], 'Entry points (all flavors)');
      } else if (choice == defs.length + 1) {
        await _flavors();
      } else if (choice == defs.length + 2) {
        _review();
      } else if (choice == defs.length + 3) {
        if (await _autoConfigure()) return savePath;
      } else {
        if (await _save()) return savePath;
      }
    }
  }

  bool _changed(SettingDef d) =>
      '${editor.raw(d.path)}' != '${original.raw(d.path)}';

  // ---- editing one setting --------------------------------------------------

  Future<void> _edit(SettingDef def) async {
    final ctx = _context;
    console
      ..heading(def.key)
      ..out(def.summary);
    final now = _build(editor);
    console.kv('Now', def.current(now), labelWidth: 8);
    for (final line in def.preview(now, ctx).skip(1)) {
      console.note('         $line');
    }
    if (def.hint != null) console.note(def.hint!);

    /// Applies [value] to a copy; null with an error message when invalid.
    ConfigEditor? tryValue(Object? value) {
      try {
        final next = editor.set(def.path, value);
        _build(next);
        return next;
      } on ConfigException catch (e) {
        console.error('$e');
        return null;
      }
    }

    String previewOf(Object? value) {
      try {
        final c = _build(editor.set(def.path, value));
        return def.preview(c, ctx).first;
      } on ConfigException catch (e) {
        return 'invalid: $e';
      }
    }

    ConfigEditor? next;
    switch (def.kind) {
      case SettingKind.boolean:
        final values = [true, false];
        final currentIndex = def.current(now) == 'true' ? 0 : 1;
        final pick = await console.choose(
          def.key,
          ['true', 'false', 'Remove from file (use the default)'],
          defaultIndex: currentIndex,
          hints: [
            previewOf(true),
            previewOf(false),
            previewOf(null),
          ],
        );
        if (pick == null) return;
        next = tryValue(pick < 2 ? values[pick] : null);
      case SettingKind.choice:
        final labels = [
          for (final c in def.choices) c.value,
          if (def.custom) 'Custom value...',
          'Remove from file (use the default)',
        ];
        final hints = [
          for (final c in def.choices)
            '${c.note == null ? '' : '${c.note}  =>  '}${previewOf(c.value)}',
          if (def.custom) 'type your own',
          previewOf(null),
        ];
        final pick = await console.choose(def.key, labels, hints: hints);
        if (pick == null) return;
        if (pick < def.choices.length) {
          next = tryValue(def.choices[pick].value);
        } else if (def.custom && pick == def.choices.length) {
          final text = await console.ask('Value for ${def.key}');
          if (text == null) return;
          next = tryValue(text);
        } else {
          next = tryValue(null);
        }
      case SettingKind.text || SettingKind.list:
        final isList = def.kind == SettingKind.list;
        final shown = def.current(now);
        final text = await console.ask(
          '${def.key} (- removes it)',
          defaultValue: shown.startsWith('(') ? null : shown,
        );
        if (text == null) return;
        final value = text == '-'
            ? null
            : isList
                ? text.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList()
                : text;
        next = tryValue(value);
    }
    if (next == null) return;

    final draft = _build(next);
    console.out('');
    console.out(console.style.bold('Preview'));
    for (final line in def.preview(draft, ctx)) {
      console.out('  $line');
    }
    if (def.kind == SettingKind.text || def.kind == SettingKind.list) {
      if (!await console.confirm('Use this value?', defaultValue: true)) {
        return;
      }
    }
    editor = next;
    console.success('${def.key} set (not saved yet)');
  }

  // ---- flavors -----------------------------------------------------------------

  Future<void> _flavors() async {
    while (true) {
      final names = {
        ...project.flavors,
        ...editor.keys(['flavors'])
      }.toList()
        ..sort();
      final choice = await console.choose(
        'Flavors',
        [...names, 'Add a flavor...'],
        hints: [
          for (final n in names)
            editor.keys(['flavors']).contains(n)
                ? 'configured'
                : 'detected, nothing set',
          'a name that is not detected from Gradle/Xcode',
        ],
      );
      if (choice == null) return;
      String name;
      if (choice < names.length) {
        name = names[choice];
      } else {
        final text = await console.ask('Flavor name');
        if (text == null) return;
        if (!RegExp(r'^[A-Za-z][A-Za-z0-9_-]*$').hasMatch(text)) {
          console.error('Use letters, digits, "_" or "-", starting with a '
              'letter.');
          continue;
        }
        name = text;
      }
      await _flavor(name);
    }
  }

  Future<void> _flavor(String name) async {
    final defs = flavorSettings(name);
    while (true) {
      final config = _build(editor);
      final choice = await console.choose(
        'Flavor $name',
        [for (final d in defs) d.path.last, 'entry_points'],
        hints: [
          for (final d in defs)
            '${_changed(d) ? '* ' : ''}${d.current(config)}  ${d.summary}',
          _entrySummary(['flavors', name, 'entry_points']),
        ],
      );
      if (choice == null) return;
      if (choice == defs.length) {
        await _entryPoints(
            ['flavors', name, 'entry_points'], 'Entry points of flavor $name',
            flavor: name);
      } else {
        await _edit(defs[choice]);
      }
    }
  }

  // ---- entry points -------------------------------------------------------------

  String _entrySummary(List<String> base) {
    final names = editor.keys(base);
    return names.isEmpty
        ? 'none set: lib/main.dart and detected lib/main_*.dart files'
        : names.join(', ');
  }

  /// Edits the `name: path` map at [base]; [flavor] is the flavor it
  /// belongs to, or null for the shared list.
  Future<void> _entryPoints(List<String> base, String title,
      {String? flavor}) async {
    console
      ..note('Each entry point is a Dart file with its own main(). Its name is '
          'added to the artifact and folder names; "{flavor}" in a path is '
          'replaced by the flavor.')
      ..note(flavor == null
          ? 'Flavors with their own list ignore this one.'
          : 'This list replaces the shared one for $flavor.');
    while (true) {
      final names = editor.keys(base);
      final map = editor.raw(base);
      final config = _build(editor);
      final ctx = _context;
      final choice = await console.choose(
        title,
        [...names, 'Add an entry point...'],
        hints: [
          for (final n in names)
            '${(map as Map)[n]}  =>  '
                '${entryPointPreview(config, ctx, n, '${map[n]}', flavor: flavor)[3].substring(10)}',
          'name and path of a Dart file',
        ],
      );
      if (choice == null) return;
      String name;
      String? current;
      if (choice < names.length) {
        name = names[choice];
        current = '${(map as Map)[name]}';
        final action = await console.choose(
            'Entry point $name', ['Change path', 'Remove'],
            hints: [current, 'delete it from the file']);
        if (action == null) continue;
        if (action == 1) {
          editor = editor.set([...base, name], null);
          if (editor.keys(base).isEmpty) editor = editor.set(base, null);
          console.success('$name removed (not saved yet)');
          continue;
        }
      } else {
        final text = await console.ask('Entry point name (e.g. admin)');
        if (text == null) continue;
        name = text;
      }
      final path = await console.ask('Dart file for "$name"',
          defaultValue: current ?? 'lib/main_$name.dart');
      if (path == null) continue;
      try {
        final next = editor.set([...base, name], path);
        final c = _build(next);
        console.out(console.style.bold('Preview'));
        for (final line
            in entryPointPreview(c, ctx, name, path, flavor: flavor)) {
          console.out('  $line');
        }
        if (!File(p.join(
                    project.dir, path.replaceAll('{flavor}', flavor ?? '')))
                .existsSync() &&
            !path.contains('{flavor}')) {
          console.warn('  $path does not exist yet.');
        }
        if (await console.confirm('Use this entry point?',
            defaultValue: true)) {
          editor = next;
          console.success('$name set (not saved yet)');
        }
      } on ConfigException catch (e) {
        console.error('$e');
      }
    }
  }

  // ---- review and save ----------------------------------------------------------

  /// `key: before => after` for everything that differs from the file.
  List<String> changes() {
    final flavorNames = {
      ...original.keys(['flavors']),
      ...editor.keys(['flavors']),
    };
    final defs = [
      ...globalSettings(),
      for (final k in ['entry_points'])
        SettingDef(
            path: [k],
            summary: '',
            kind: SettingKind.text,
            current: (c) => '',
            preview: (c, x) => ['']),
      for (final f in flavorNames)
        SettingDef(
            path: ['flavors', f, 'entry_points'],
            summary: '',
            kind: SettingKind.text,
            current: (c) => '',
            preview: (c, x) => ['']),
      for (final f in flavorNames) ...flavorSettings(f),
    ];
    String show(Object? v) => v == null ? '(not set)' : '$v';
    return [
      for (final d in defs)
        if (_changed(d))
          '${d.key}: ${show(original.raw(d.path))}  =>  '
              '${show(editor.raw(d.path))}',
    ];
  }

  void _review() {
    final list = changes();
    console.heading('Changes');
    if (list.isEmpty) {
      console.out('Nothing changed.');
      return;
    }
    for (final line in list) {
      console.out('  ${console.style.cyan(console.style.bullet)} $line');
    }
  }

  /// Runs [_autoConfigure] on its own (the `autoconfig` command and the main
  /// menu). Returns the saved path or null.
  Future<String?> autoConfigure() async =>
      await _autoConfigure() ? savePath : null;

  /// Creates the file with everything that was found, without asking. Returns
  /// the saved path, or null when it could not be written.
  Future<String?> setUpWithoutAsking() async {
    for (final s in suggestConfig(project)) {
      editor = editor.set(s.path, s.value);
    }
    return await _save(confirm: false) ? savePath : null;
  }

  // ---- auto configuration -----------------------------------------------------

  /// The setup wizard: what was found, a preview, saving, and the run
  /// configurations of VS Code. Cancelling before the file is saved writes
  /// nothing. True when the file was written.
  Future<bool> _autoConfigure() async {
    console
      ..heading('Step 1 of 4: what was found')
      ..note('Reading ${project.dir} ...');
    final all = suggestConfig(project);
    final fresh = <Suggestion>[];
    var same = 0;
    for (final s in all) {
      final now = editor.raw(s.path);
      final wanted = s.value;
      final equal = now is Iterable && wanted is Iterable
          ? '${now.toList()}' == '${wanted.toList()}'
          : '$now' == '$wanted';
      if (now != null && equal) {
        same++;
      } else {
        fresh.add(s);
      }
    }
    final hasFile = File(savePath).existsSync();
    if (fresh.isEmpty && hasFile) {
      console.out('Nothing to change: ${all.length} detected '
          'setting${all.length == 1 ? '' : 's'} already match the file.');
      return false;
    }
    if (same > 0) {
      console.note(hasFile
          ? '$same detected settings already match.'
          : '$same detected settings are the defaults already.');
    }

    String show(Object? v) => v is List ? '[${v.join(', ')}]' : '$v';
    final labels = [for (final s in fresh) '${s.key} = ${show(s.value)}'];
    // With no file yet everything is new. With one, keys that are not set
    // are ticked, and changing a value you already set is opt-in.
    bool isSet(Suggestion s) => hasFile && editor.raw(s.path) != null;
    final hints = [
      for (final s in fresh)
        isSet(s)
            ? '${s.reason}; file has ${show(editor.raw(s.path))}'
            : s.reason,
    ];
    final picks = fresh.isEmpty
        ? const <int>[]
        : await console.chooseMany('Detected settings', labels,
            ticked: {
              for (var i = 0; i < fresh.length; i++)
                if (!isSet(fresh[i])) i,
            },
            hints: hints);
    // With no file yet, nothing ticked still means a file with the defaults.
    if (picks == null || (picks.isEmpty && hasFile)) {
      console.note('Nothing was written.');
      return false;
    }

    var next = editor;
    try {
      for (final i in picks) {
        next = next.set(fresh[i].path, fresh[i].value);
      }
      final draft = _build(next);
      final ctx = _context;
      console.heading('Step 2 of 4: preview');
      final layout =
          globalSettings().firstWhere((d) => d.key == 'output_layout');
      for (final line in layout.preview(draft, ctx).take(3)) {
        console.out('  $line');
      }
      final flavors = project.flavors;
      final command = globalSettings().firstWhere((d) => d.key == 'flutter');
      console.out('  ${command.preview(draft, ctx).first}');
      if (flavors.length > 1) {
        console.note(
            '  (shown for ${flavors.first}; ${flavors.length - 1} more '
            'flavor${flavors.length == 2 ? '' : 's'} configured the same way)');
      }
    } on ConfigException catch (e) {
      console.error('$e');
      return false;
    }
    console.heading('Step 3 of 4: save');
    if (!await console.confirm('Write $savePath?', defaultValue: true)) {
      console.note('Nothing was written.');
      return false;
    }
    editor = next;
    final saved = await _save(confirm: false);
    if (saved) {
      await _offerGitignore();
      console.heading('Step 4 of 4: VS Code');
      if (await console.confirm(
          'Also create or update .vscode/launch.json with run '
          'configurations for these flavors and entry points?',
          defaultValue: true)) {
        await runLaunchJsonFlow(console, project, _build(editor));
      }
    }
    return saved;
  }

  Future<void> _offerGitignore() async {
    final missing = missingGitignoreEntries(project,
        outputDir: _build(editor).outputDir,
        configFileName:
            '${p.basenameWithoutExtension(savePath)}.local${p.extension(savePath)}');
    if (missing.isEmpty) return;
    if (await console.confirm(
        'Add ${missing.join(', ')} to .gitignore? (builds are large; the '
        '.local file is for secrets and machine paths, commit the main '
        'config)',
        defaultValue: true)) {
      try {
        addToGitignore(project, missing);
        console.success('.gitignore updated');
      } on FileSystemException catch (e) {
        console.error('$e');
      }
    }
  }

  Future<bool> _save({bool confirm = true}) async {
    if (!dirty && File(savePath).existsSync()) {
      console.out('Nothing to save.');
      return false;
    }
    if (confirm) {
      _review();
      if (!await console.confirm('Write $savePath and reload?',
          defaultValue: true)) {
        return false;
      }
    }
    try {
      _build(editor);
      final tmp = File('$savePath.tmp');
      await tmp.writeAsString(editor.text);
      await tmp.rename(savePath);
    } on Object catch (e) {
      console.error('Could not save: $e');
      return false;
    }
    original = editor;
    console.success('Saved $savePath');
    return true;
  }
}
