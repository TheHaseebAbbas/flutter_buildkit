import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../ledger/ledger.dart';
import '../model/build_record.dart';
import 'symbolicator.dart';

/// Name of the map of hidden Dart names in a build's symbols folder.
const namesFileName = 'names.json';

/// The build id Dart prints: `build_id: '...'`.
final defaultBuildIdPattern = RegExp(r'''build_id:\s*['"]?([0-9a-fA-F]{8,})''');

final _frame = RegExp(r'^\s*#\d+\s');
final _bareAddress = RegExp(r'^\s*#(\d+)\s+0x([0-9a-fA-F]{1,16})\s*$');

/// One crash of a log.
class Crash {
  /// Creates a crash from its [text] and the [buildId] it names.
  const Crash(this.text, this.buildId);

  /// The lines of the log that belong to it.
  final String text;

  /// The id of its build, or null when it names none.
  final String? buildId;
}

/// Splits [log] into its crashes. A crash ends with its last stack frame, so
/// the message before the next stack belongs to the next crash. The text is
/// complete: joined with line breaks, the crashes give the log again.
List<Crash> splitCrashes(String log, {RegExp? buildIdPattern}) {
  final pattern = buildIdPattern ?? defaultBuildIdPattern;
  final crashes = <Crash>[];
  var lines = <String>[];
  String? id;
  var lastFrame = -1;
  for (final line in const LineSplitter().convert(log)) {
    final found = pattern.firstMatch(line)?.group(1)?.toLowerCase();
    if (found != null && id != null && lastFrame >= 0) {
      crashes.add(Crash(lines.take(lastFrame + 1).join('\n'), id));
      lines = lines.sublist(lastFrame + 1);
      id = null;
      lastFrame = -1;
    }
    id ??= found;
    if (id != null && _frame.hasMatch(line)) lastFrame = lines.length;
    lines.add(line);
  }
  if (lines.isNotEmpty) crashes.add(Crash(lines.join('\n'), id));
  return crashes;
}

/// [text] with frames that hold only an address (`#0 0x8da2b1`) written the
/// way Dart does, which is what `flutter symbolize` reads.
String expandAddresses(String text) => const LineSplitter()
    .convert(text)
    .map((line) => switch (_bareAddress.firstMatch(line)) {
          null => line,
          final m => '    #${m.group(1)!.padLeft(2, '0')} '
              'abs ${m.group(2)!.padLeft(16, '0')} '
              'virt ${m.group(2)!.padLeft(16, '0')} '
              '_kDartSnapshotText+0x0',
        })
    .join('\n');

/// The names that obfuscation hid in [build], by their hidden form; empty when
/// the build has no map of them.
Map<String, String> hiddenNames(Ledger ledger, BuildRecord build) {
  if (build.symbolsDir == null) return const {};
  final file = File(p.join(ledger.resolve(build.symbolsDir!), namesFileName));
  if (!file.existsSync()) return const {};
  // Pairs in one list: the name in the code, then the hidden one.
  final list = (jsonDecode(file.readAsStringSync()) as List).cast<String>();
  return {
    for (var i = 0; i + 1 < list.length; i += 2)
      if (list[i] != list[i + 1]) list[i + 1]: list[i],
  };
}

/// [text] with the hidden type names in its messages replaced by [names].
///
/// Only the places where Dart writes a type are looked at: `Instance of 'x'`,
/// `type 'x'` and a line that starts with a type, alone or before a colon.
/// There a short word can be anything, so that one is marked as a guess.
String showNames(String text, Map<String, String> names) =>
    _showNames(text, names, sure: true);

/// [text] of a crash of [build] with the names that were hidden in it. A build
/// for several processors has the map of only one, and others can differ, so
/// there every name is marked as a guess.
String showBuildNames(Ledger ledger, BuildRecord build, String text) =>
    _showNames(text, hiddenNames(ledger, build),
        sure: build.buildIds.length < 2);

String _showNames(String text, Map<String, String> names,
    {required bool sure}) {
  if (names.isEmpty) return text;
  String quoted(String line) => line.replaceAllMapped(
      RegExp(r"\b(Instance of|type) '([A-Za-z_$][\w$]*)'"),
      (m) => names[m[2]] == null
          ? m[0]!
          : "${m[1]} '${names[m[2]]}'${sure ? '' : ' (a guess, from ${m[2]})'}");
  String leading(String line) => line.replaceFirstMapped(
      RegExp(r'^((?:Cause: |Unhandled exception: ?)?)([A-Za-z_$][\w$]*)'
          r'(?=:|$)'),
      (m) => names[m[2]] == null
          ? m[0]!
          : '${m[1]}${names[m[2]]} (a guess, from ${m[2]})');
  return const LineSplitter()
      .convert(text)
      .map((line) => _frame.hasMatch(line) ? line : leading(quoted(line)))
      .join('\n');
}

/// What came out of reading a log.
class CrashLogResult {
  /// Creates a result.
  const CrashLogResult(this.text, this.problems, this.builds);

  /// The log with everything readable that could be read.
  final String text;

  /// Why a crash was left as it is; empty when all were read.
  final List<String> problems;

  /// The builds that were used.
  final Set<BuildRecord> builds;
}

/// Reads [log], which may hold several crashes of different builds, each with
/// the symbols of the build it names. A crash whose build is not in the ledger
/// stays as it is.
Future<CrashLogResult> readCrashLog(
    Ledger ledger, Symbolicator symbolicator, String log,
    {RegExp? buildIdPattern}) async {
  final out = <String>[];
  final problems = <String>[];
  final builds = <BuildRecord>{};
  for (final crash in splitCrashes(log, buildIdPattern: buildIdPattern)) {
    if (crash.buildId == null) {
      out.add(crash.text);
      continue;
    }
    final build = ledger.records
        .where((r) => r.buildIds.values.contains(crash.buildId))
        .firstOrNull;
    if (build == null) {
      problems.add('No build in the ledger has the id ${crash.buildId}.');
      out.add('${crash.text}\n(no symbols: build ${crash.buildId} is not in '
          'the ledger)');
      continue;
    }
    try {
      final result = await symbolicator.trace(
          build, expandAddresses(crash.text),
          kind: TraceKind.dart, buildId: crash.buildId);
      if (result.exitCode != 0) throw TraceException(result.output);
      builds.add(build);
      out.add(showBuildNames(ledger, build, result.output));
    } on TraceException catch (e) {
      problems.add('Build ${build.id}: $e');
      out.add('${crash.text}\n(could not be read with build ${build.id})');
    }
  }
  return CrashLogResult(out.join('\n'), problems, builds);
}
