import 'config.dart';
import 'entry_points.dart';
import 'flutter_project.dart';
import 'model/build_options.dart';
import 'services/flutter_builder.dart';

/// The build that the config profile [name] stands for: the profile's own
/// settings first, then its flavor's, then those of the config. Values passed
/// here win over all of them. Throws [ConfigException] for an unknown name.
BuildRequest profileRequest(
  AppConfig config,
  FlutterProject project,
  String name, {
  ArtifactType? type,
  BuildMode? mode,
  String? versionName,
  int? versionCode,
  bool? obfuscate,
  bool? splitPerAbi,
  List<Abi>? abis,
  List<String> extraArgs = const [],
  String? notes,
}) {
  final profile = config.profiles[name];
  if (profile == null) {
    throw ConfigException(
        'Unknown profile "$name". ${config.profiles.isEmpty ? 'The config has no profiles.' : 'Use ${config.profiles.keys.join(', ')}.'}');
  }
  final flavor = profile.flavor;
  final settings = config.flavor(flavor);
  final entry = profile.target == null
      ? entryPointsFor(config, project, flavor).first
      : EntryPoint(null, profile.target);
  final built = type ?? profile.type;
  final version = project.version;
  return BuildRequest(
    profile: name,
    type: built,
    mode: mode ?? profile.mode,
    flavor: flavor,
    target: entry.path,
    entryPoint: entry.name,
    dartDefineFile: profile.dartDefineFile ?? settings.dartDefineFile,
    versionName: versionName ?? version.name,
    versionCode: versionCode ?? version.code,
    obfuscate: obfuscate ?? profile.obfuscate ?? config.obfuscate,
    splitPerAbi: (splitPerAbi ?? profile.splitPerAbi ?? config.splitPerAbi) &&
        built == ArtifactType.apk,
    abis: abis ?? profile.abis ?? config.abis,
    extraArgs: [
      ...config.extraBuildArgs,
      ...settings.extraArgs,
      ...profile.extraArgs,
      ...extraArgs,
    ],
    packageName: built.isAndroid
        ? profile.packageName ??
            settings.packageName ??
            project.packageName(flavor)
        : null,
    notes: notes,
  );
}
