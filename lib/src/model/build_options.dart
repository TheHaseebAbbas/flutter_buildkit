/// The kind of artifact `flutter build` produces.
enum ArtifactType {
  /// Android APK.
  apk('apk', 'apk', 'APK (Android package)'),

  /// Android App Bundle.
  aab('appbundle', 'aab', 'AAB (Android App Bundle, for Google Play)'),

  /// iOS archive.
  ipa('ipa', 'ipa', 'IPA (iOS archive, macOS only)'),

  /// Web site, zipped.
  web('web', 'zip', 'Web (zipped)'),

  /// Windows app with its files, zipped.
  windows('windows', 'zip', 'Windows (zipped, on Windows only)'),

  /// macOS app bundle, zipped.
  macos('macos', 'zip', 'macOS (zipped, on macOS only)'),

  /// Linux app with its files, zipped.
  linux('linux', 'zip', 'Linux (zipped, on Linux only)');

  const ArtifactType(this.flutterCommand, this.extension, this.label);

  /// Sub-command passed to `flutter build`.
  final String flutterCommand;

  /// File extension of the produced artifact.
  final String extension;

  /// Human readable description for menus.
  final String label;

  /// Whether this artifact is built for Android (everything but [ipa]).
  bool get isAndroid => this == apk || this == aab;

  /// Whether Flutter writes a folder for it, which is stored as one zip.
  bool get isFolder => extension == 'zip';

  /// Name of its platform folder in a project.
  String get platform => switch (this) {
        apk || aab => 'android',
        ipa => 'ios',
        _ => name,
      };

  /// Why it cannot be built on [os] (`Platform.operatingSystem`), or null.
  String? refusalOn(String os) {
    final needed = switch (this) {
      ipa || macos => 'macos',
      windows => 'windows',
      linux => 'linux',
      _ => os,
    };
    return needed == os ? null : '${name.toUpperCase()} builds need $needed.';
  }

  /// Finds a type by enum name or [flutterCommand].
  ///
  /// Throws [FormatException] for an unknown [value].
  static ArtifactType parse(String value) => ArtifactType.values.firstWhere(
        (t) => t.name == value || t.flutterCommand == value,
        orElse: () => throw FormatException('Unknown artifact type: $value'),
      );
}

/// Flutter build mode.
enum BuildMode {
  /// Debug build; no obfuscation.
  debug,

  /// Profile build, for performance analysis.
  profile,

  /// Release build.
  release;

  /// Whether `--obfuscate` / `--split-debug-info` may be used.
  bool get supportsObfuscation => this != debug;

  /// `Release`, `Debug`, `Profile` as used in Gradle variant names.
  String get capitalized => name[0].toUpperCase() + name.substring(1);

  /// Finds a mode by enum name.
  ///
  /// Throws [FormatException] for an unknown [value].
  static BuildMode parse(String value) => BuildMode.values.firstWhere(
        (m) => m.name == value,
        orElse: () => throw FormatException('Unknown build mode: $value'),
      );
}

/// An Android processor type.
enum Abi {
  /// 64-bit ARM, nearly every phone.
  arm64('arm64-v8a', 'android-arm64'),

  /// 32-bit ARM, old phones.
  arm('armeabi-v7a', 'android-arm'),

  /// 64-bit Intel, emulators.
  x64('x86_64', 'android-x64');

  const Abi(this.folder, this.platform);

  /// Name of its folder in an APK.
  final String folder;

  /// Value for `--target-platform`.
  final String platform;

  /// Parses [value], such as `arm64` or `arm64-v8a`.
  static Abi parse(String value) => Abi.values.firstWhere(
        (a) => value == a.name || value == a.folder || value == a.platform,
        orElse: () => throw FormatException(
            'Unknown processor "$value". Use arm64, arm, x64 or all.'),
      );

  /// Parses one processor or a list of them; `all` stands for every one.
  static List<Abi> parseAll(Object? value) {
    final names = [
      if (value is Iterable)
        ...value.map((v) => '$v')
      else if (value != null)
        '$value',
    ];
    final parsed = {
      for (final n in names) ...n == 'all' ? Abi.values : [parse(n)],
    };
    return [...parsed];
  }
}

/// What the release checks look at (`checks` in the config).
enum ReleaseCheck {
  /// Everything is committed.
  cleanGit('clean_git'),

  /// The version code is higher than that of the last released build.
  versionCode('version_code'),

  /// The right certificate signed every file.
  signer('signer'),

  /// Application id and version inside the file are the ones asked for.
  version('version'),

  /// The kept Dart symbols belong to the code in the file.
  symbols('symbols'),

  /// None of `known_classes` can be read in the code.
  hiddenNames('hidden_names'),

  /// The app is not debuggable.
  notDebuggable('not_debuggable');

  const ReleaseCheck(this.key);

  /// Name in the config.
  final String key;
}

/// What happens when a release check finds a problem.
enum CheckMode {
  /// The check does not run.
  off,

  /// The problem is shown.
  warn,

  /// The build is not started, or is rejected.
  error,
}
