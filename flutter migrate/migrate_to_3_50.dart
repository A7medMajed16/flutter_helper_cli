// ============================================================
//  migrate_to_3_50 — move an old Flutter project to Flutter 3.50
//  Works on macOS and Windows (only needs Flutter installed).
//
//  Run from the project root (the folder with pubspec.yaml):
//    macOS:    flutter-migrate
//    Windows:  flutter-migrate.bat
//    or:       dart run <path>/migrate_to_3_50.dart
//
//  Options:
//    --major         also run `flutter pub upgrade --major-versions`
//    --skip-upgrade  don't run `flutter upgrade` even if Flutter < 3.50
//    --skip-ios      skip the iOS Swift Package Manager step
//    --yes, -y       don't ask before starting
// ============================================================

import 'dart:convert';
import 'dart:io';

// Colors only where the terminal supports them (old Windows CMD doesn't).
final _ansi = stdout.supportsAnsiEscapes;
final _red = _ansi ? '\x1B[31m' : '';
final _green = _ansi ? '\x1B[32m' : '';
final _yellow = _ansi ? '\x1B[33m' : '';
final _cyan = _ansi ? '\x1B[36m' : '';
final _bold = _ansi ? '\x1B[1m' : '';
final _reset = _ansi ? '\x1B[0m' : '';

/// Packages that ship with the Flutter SDK. `dart fix` adds them as
/// `name: any`, which pub.dev can't resolve — they need `sdk: flutter`.
const _sdkPackages = {
  'flutter_web_plugins',
  'flutter_localizations',
  'flutter_driver',
  'flutter_test',
  'integration_test',
};

final _warnings = <String>[];
var _sdkFixes = 0;
var _step = 0;

void step(String title) {
  _step++;
  stdout.writeln('\n$_bold$_cyan[$_step] $title$_reset');
}

void ok(String msg) => stdout.writeln('$_green✓ $msg$_reset');
void info(String msg) => stdout.writeln('  $msg');
void warn(String msg) {
  _warnings.add(msg);
  stdout.writeln('$_yellow⚠ $msg$_reset');
}

Never fail(String msg) {
  stderr.writeln('$_red✗ $msg$_reset');
  exit(1);
}

/// Runs a command with live output. `runInShell` makes `flutter` resolve to
/// `flutter.bat` on Windows.
Future<bool> run(String exe, List<String> args) async {
  stdout.writeln('$_bold> $exe ${args.join(' ')}$_reset');
  final process = await Process.start(
    exe,
    args,
    runInShell: true,
    mode: ProcessStartMode.inheritStdio,
  );
  return await process.exitCode == 0;
}

Future<String> capture(String exe, List<String> args) async {
  final result = await Process.run(exe, args, runInShell: true);
  return result.stdout.toString();
}

/// Returns [major, minor] of the installed Flutter, or null if unknown.
Future<List<int>?> flutterVersion() async {
  try {
    final out = await capture('flutter', ['--version', '--machine']);
    final json = jsonDecode(out.substring(out.indexOf('{'))) as Map;
    final parts = (json['frameworkVersion'] as String).split('.');
    return [int.parse(parts[0]), int.parse(parts[1])];
  } catch (_) {
    return null;
  }
}

bool atLeast350(List<int> v) => v[0] > 3 || (v[0] == 3 && v[1] >= 50);

/// Fixes the `name: any` lines `dart fix` adds:
///  - SDK packages become `sdk: flutter`
///  - pub.dev packages are returned so they can be pinned with `pub add`
List<String> repairPubspec(File pubspec) {
  final raw = pubspec.readAsStringSync();
  final newline = raw.contains('\r\n') ? '\r\n' : '\n';
  final anyLine = RegExp(r'^(\s+)([a-z0-9_]+):\s*any\s*$');

  final toPin = <String>[];
  final out = <String>[];
  for (final line in raw.split(RegExp(r'\r?\n'))) {
    final m = anyLine.firstMatch(line);
    if (m == null) {
      out.add(line);
      continue;
    }
    final indent = m[1]!;
    final name = m[2]!;
    if (_sdkPackages.contains(name)) {
      out
        ..add('$indent$name:')
        ..add('$indent  sdk: flutter');
      ok('$name: any  →  sdk: flutter');
      _sdkFixes++;
    } else {
      out.add(line);
      toPin.add(name);
    }
  }
  pubspec.writeAsStringSync(out.join(newline));
  return toPin;
}

/// Removes `enable-swift-package-manager: false` from pubspec.yaml.
/// A project-level value overrides `flutter config`, so the
/// "Swift Package Manager is currently disabled" warning keeps showing.
bool removeSwiftPmOptOut(File pubspec) {
  final raw = pubspec.readAsStringSync();
  final newline = raw.contains('\r\n') ? '\r\n' : '\n';
  final lines = raw.split(RegExp(r'\r?\n'));
  final optOut = RegExp(r'^\s+enable-swift-package-manager:\s*false\s*$');

  final index = lines.indexWhere(optOut.hasMatch);
  if (index == -1) return false;
  lines.removeAt(index);

  // Drop the `config:` line too if nothing else is left under it
  final configIndex = index - 1;
  if (configIndex >= 0 && lines[configIndex].trim() == 'config:') {
    final configIndent = lines[configIndex].indexOf('config:');
    final next = index < lines.length ? lines[index] : '';
    final nextIndent = next.length - next.trimLeft().length;
    if (next.trim().isEmpty || nextIndent <= configIndent) {
      lines.removeAt(configIndex);
    }
  }
  pubspec.writeAsStringSync(lines.join(newline));
  return true;
}

Future<void> main(List<String> args) async {
  final major = args.contains('--major');
  final skipUpgrade = args.contains('--skip-upgrade');
  final skipIos = args.contains('--skip-ios');
  final yes = args.contains('--yes') || args.contains('-y');

  final pubspec = File('pubspec.yaml');
  if (!pubspec.existsSync()) {
    fail('No pubspec.yaml here. Run this from the root of a Flutter project.');
  }

  stdout.writeln('$_bold╔══════════════════════════════════════════╗');
  stdout.writeln('║     Migrate project to Flutter 3.50      ║');
  stdout.writeln('╚══════════════════════════════════════════╝$_reset');
  info('Project: ${Directory.current.path}');

  // ── Safety: uncommitted changes ───────────────────────────
  final gitStatus = await capture('git', ['status', '--porcelain']);
  if (gitStatus.trim().isNotEmpty) {
    warn('You have uncommitted changes. Commit first so you can undo.');
  }
  if (!yes) {
    stdout.write('\nStart the migration? [y/N] ');
    final answer = stdin.readLineSync()?.trim().toLowerCase();
    if (answer != 'y' && answer != 'yes') {
      info('Cancelled.');
      return;
    }
  }

  // ── 1. Flutter version ────────────────────────────────────
  step('Check Flutter version');
  var version = await flutterVersion();
  if (version == null) fail('Flutter not found. Is it on your PATH?');
  info('Installed: Flutter ${version.join('.')}');
  if (!atLeast350(version)) {
    if (skipUpgrade) {
      fail('Flutter 3.50+ is required (remove --skip-upgrade to upgrade).');
    }
    if (!await run('flutter', ['upgrade'])) fail('flutter upgrade failed.');
    version = await flutterVersion();
    if (version == null || !atLeast350(version)) {
      fail('Still below Flutter 3.50 after upgrade. Check your channel.');
    }
  }
  ok('Flutter ${version.join('.')}');

  // ── 2. Packages ───────────────────────────────────────────
  step('Update packages');
  final upgradeArgs = ['pub', 'upgrade', if (major) '--major-versions'];
  if (!await run('flutter', upgradeArgs)) {
    warn('flutter pub upgrade failed — check the output above.');
  }

  // ── 3. material_ui / cupertino_ui ─────────────────────────
  step('Add material_ui and cupertino_ui');
  if (!await run('flutter', ['pub', 'add', 'material_ui', 'cupertino_ui'])) {
    fail('Could not add material_ui / cupertino_ui.');
  }

  step('Migrate Material & Cupertino imports');
  await run('dart', ['fix', '--apply', '--code=migrate_design_widgets']);

  // ── 4. Repair what dart fix added ─────────────────────────
  step('Repair pubspec.yaml (dart fix adds packages as "any")');
  final toPin = repairPubspec(pubspec);
  if (toPin.isNotEmpty) {
    info('Pinning real versions for: ${toPin.join(', ')}');
    if (!await run('flutter', ['pub', 'add', ...toPin])) {
      warn('Could not pin: ${toPin.join(', ')}');
    }
  } else if (_sdkFixes == 0) {
    ok('Nothing to repair');
  }
  if (!await run('flutter', ['pub', 'get'])) {
    fail('flutter pub get failed — check pubspec.yaml.');
  }

  step('Turn on Swift Package Manager in pubspec.yaml');
  if (removeSwiftPmOptOut(pubspec)) {
    ok('Removed "enable-swift-package-manager: false" (it overrode flutter config)');
  } else {
    ok('No opt-out found');
  }

  step('Apply remaining automatic fixes');
  await run('dart', ['fix', '--apply']);

  // ── 5. iOS: Swift Package Manager ─────────────────────────
  step('iOS: Swift Package Manager (replaces pod install)');
  if (skipIos) {
    info('Skipped (--skip-ios).');
  } else if (!Platform.isMacOS) {
    info('Skipped — iOS can only be set up on macOS.');
  } else if (!Directory('ios').existsSync()) {
    info('Skipped — no ios/ folder.');
  } else {
    await run('flutter', ['config', '--enable-swift-package-manager']);
    await run('flutter', ['clean']);
    await run('flutter', ['pub', 'get']);
    if (!await run('flutter', ['build', 'ios', '--config-only'])) {
      warn('iOS config failed. If it says "requires minimum platform version", '
          'raise Minimum Deployments in Xcode and run: '
          'flutter build ios --config-only');
    }
  }

  // ── 6. Generated code ─────────────────────────────────────
  step('Regenerate generated code');
  if (pubspec.readAsStringSync().contains('build_runner:')) {
    if (!await run('dart', [
      'run',
      'build_runner',
      'build',
      '--delete-conflicting-outputs',
    ])) {
      warn('build_runner failed — check the output above.');
    }
  } else {
    info('Skipped — project does not use build_runner.');
  }

  // ── 7. Analyze ────────────────────────────────────────────
  step('Analyze');
  final clean = await run('flutter', ['analyze']);

  stdout.writeln('\n$_bold══════════════ Summary ══════════════$_reset');
  if (clean && _warnings.isEmpty) {
    ok('Migration finished with no issues.');
  } else {
    if (!clean) warn('flutter analyze reported issues — fix the errors above.');
    for (final w in _warnings.toSet()) {
      stdout.writeln('$_yellow  • $w$_reset');
    }
  }
  info('Then run the app: flutter run');
}
