// Prepares the iOS build that `scripts/build_ios.sh` runs with
// `flutter build swift-package`, so that no step uses CocoaPods.
//
// Usage:
//   dart run scripts/prepare_ios.dart pre-build
//   dart run scripts/prepare_ios.dart post-build
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

final _projectDir = Directory.current.path;
final _buildDir = path.join(_projectDir, 'build', 'ios');

/// Output of `flutter build swift-package --output=build/ios/SwiftPackages`.
final _integrationPackageDir = path.join(_buildDir, 'SwiftPackages', 'FlutterNativeIntegration');

/// The xcframeworks that are archived and uploaded for the iOS SDK.
final _outputDir = path.join(_buildDir, 'ReclaimXCFrameworks');

void main(List<String> args) {
  switch (args.singleOrNull) {
    case 'pre-build':
      _removeCocoaPodsIntegration();
      _patchRiveNativeManifest();
    case 'post-build':
      _collectXCFrameworks();
      _preparePluginRegistrantPackage();
    default:
      stderr.writeln('Usage: dart run scripts/prepare_ios.dart <pre-build|post-build>');
      exit(64);
  }
}

/// Deletes the CocoaPods files that Flutter generates for the module's
/// ephemeral host app (`.ios/`).
///
/// `flutter build swift-package` runs `pod install` whenever `.ios/Podfile`
/// exists, even when every plugin supports Swift Package Manager. Flutter only
/// regenerates `.ios/` when `pubspec.yaml` or the Flutter tool changes, so run
/// this after `flutter pub get` and build with `--no-pub`.
void _removeCocoaPodsIntegration() {
  for (final name in ['Podfile', 'Podfile.lock', 'Pods']) {
    final entityPath = path.join(_projectDir, '.ios', name);
    final type = FileSystemEntity.typeSync(entityPath);
    if (type == FileSystemEntityType.notFound) continue;
    stdout.writeln('Removing ${path.relative(entityPath)}');
    if (type == FileSystemEntityType.directory) {
      Directory(entityPath).deleteSync(recursive: true);
    } else {
      File(entityPath).deleteSync();
    }
  }
}

/// Adds the missing `import Foundation` to rive_native's `Package.swift`.
///
/// rive_native 0.1.11 calls `String.replacingOccurrences` in its manifest
/// without importing Foundation. Xcode 27 no longer imports Foundation into
/// manifests implicitly, so `flutter build swift-package` fails to read it.
/// Remove this once rive_native ships a fixed manifest.
void _patchRiveNativeManifest() {
  final packageRoot = _resolvePackageRoot('rive_native');
  if (packageRoot == null) return;
  final manifest = File(path.join(packageRoot, 'ios', 'rive_native', 'Package.swift'));
  if (!manifest.existsSync()) return;
  final contents = manifest.readAsStringSync();
  if (contents.contains('import Foundation') || !contents.contains('replacingOccurrences')) {
    return;
  }
  stdout.writeln('Adding `import Foundation` to ${manifest.path}');
  manifest.writeAsStringSync(
    contents.replaceFirst('import PackageDescription', 'import Foundation\nimport PackageDescription'),
  );
}

String? _resolvePackageRoot(String packageName) {
  final configFile = File(path.join(_projectDir, '.dart_tool', 'package_config.json'));
  final config = jsonDecode(configFile.readAsStringSync()) as Map<String, dynamic>;
  for (final package in (config['packages'] as List).cast<Map<String, dynamic>>()) {
    if (package['name'] != packageName) continue;
    final rootUri = configFile.uri.resolve(package['rootUri'] as String);
    return path.fromUri(rootUri);
  }
  return null;
}

/// Copies the prebuilt xcframeworks from the Swift package output into
/// [_outputDir].
///
/// Ships the Release frameworks, with the Debug `App.xcframework` simulator
/// slice, because Flutter doesn't run release (AOT) Dart code on simulators.
void _collectXCFrameworks() {
  final releaseFrameworks = path.join(_integrationPackageDir, 'Release', 'Frameworks');
  final debugFrameworks = path.join(_integrationPackageDir, 'Debug', 'Frameworks');

  for (final frameworks in [releaseFrameworks, debugFrameworks]) {
    final cocoaPodsFrameworks = Directory(path.join(frameworks, 'CocoaPods'));
    if (cocoaPodsFrameworks.existsSync() && cocoaPodsFrameworks.listSync().isNotEmpty) {
      final names = cocoaPodsFrameworks.listSync().map((e) => path.basename(e.path)).join(', ');
      stderr.writeln(
        'Error: these plugins were built with CocoaPods because they lack Swift '
        'Package Manager support: $names. Upgrade or replace them.',
      );
      exit(1);
    }
  }

  final outputDir = Directory(_outputDir);
  if (outputDir.existsSync()) outputDir.deleteSync(recursive: true);
  outputDir.createSync(recursive: true);

  final xcframeworks = [
    ..._listXCFrameworks(releaseFrameworks),
    ..._listXCFrameworks(path.join(releaseFrameworks, 'NativeAssets')),
  ];
  if (xcframeworks.isEmpty) {
    stderr.writeln('Error: no xcframeworks found in $releaseFrameworks');
    exit(1);
  }
  for (final xcframework in xcframeworks) {
    _copyDirectory(xcframework, path.join(_outputDir, path.basename(xcframework)));
  }

  const simulatorSlice = 'ios-arm64_x86_64-simulator';
  final releaseSimulatorApp = path.join(_outputDir, 'App.xcframework', simulatorSlice);
  final debugSimulatorApp = path.join(debugFrameworks, 'App.xcframework', simulatorSlice);
  if (!Directory(debugSimulatorApp).existsSync()) {
    stderr.writeln('Error: $debugSimulatorApp not found. Build with --build-mode debug.');
    exit(1);
  }
  Directory(releaseSimulatorApp).deleteSync(recursive: true);
  _copyDirectory(debugSimulatorApp, releaseSimulatorApp);
}

List<String> _listXCFrameworks(String directory) {
  if (!Directory(directory).existsSync()) return const [];
  return Directory(directory)
      .listSync()
      .whereType<Directory>()
      .map((e) => e.path)
      .where((p) => p.endsWith('.xcframework'))
      .toList()
    ..sort();
}

void _copyDirectory(String source, String destination) {
  // `cp -R` keeps symlinks and code signatures intact.
  final result = Process.runSync('cp', ['-R', source, destination]);
  if (result.exitCode != 0) {
    stderr.writeln('Error: failed to copy $source: ${result.stderr}');
    exit(1);
  }
}

/// Prepares the generated `FlutterPluginRegistrant` Swift package so that
/// `scripts/build_ios.sh` can archive it into a dynamic xcframework that
/// contains every plugin.
///
/// Flutter generates a static library product whose sources publicly import
/// every plugin module. A binary framework must not expose those modules,
/// because apps don't have them, so the plugin imports become `internal`. The
/// registrant's public API only uses `Flutter`.
void _preparePluginRegistrantPackage() {
  final packageDir = path.join(_integrationPackageDir, 'Release');

  final manifest = File(path.join(packageDir, 'Package.swift'));
  const staticProduct = '.library(name: "FlutterPluginRegistrant", type: .static,';
  const dynamicProduct = '.library(name: "FlutterPluginRegistrant", type: .dynamic,';
  final manifestContents = manifest.readAsStringSync();
  if (!manifestContents.contains(dynamicProduct)) {
    if (!manifestContents.contains(staticProduct)) {
      stderr.writeln('Error: FlutterPluginRegistrant product not found in ${manifest.path}');
      exit(1);
    }
    manifest.writeAsStringSync(manifestContents.replaceFirst(staticProduct, dynamicProduct));
  }

  final registrant = File(
    path.join(packageDir, 'Sources', 'FlutterPluginRegistrant', 'GeneratedPluginRegistrant.swift'),
  );
  const publicModules = {'Flutter', 'UIKit'};
  final importPattern = RegExp(r'^import (\w+)$', multiLine: true);
  registrant.writeAsStringSync(
    registrant.readAsStringSync().replaceAllMapped(importPattern, (match) {
      final module = match[1]!;
      return publicModules.contains(module) ? match[0]! : 'internal import $module';
    }),
  );
}
