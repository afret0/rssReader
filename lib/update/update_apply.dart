bool hasQuarantineMark(String xattrOutput) => xattrOutput
    .split('\n')
    .any((l) => l.trim().endsWith('com.apple.quarantine'));

String? macAppBundlePath(String executablePath) {
  final idx = executablePath.indexOf('.app/');
  if (idx < 0) return null;
  return executablePath.substring(0, idx + 4);
}

String macInstallScript(
        {required int pid,
        required String stagingPath,
        required String target}) =>
    '#!/bin/sh\n'
    'while kill -0 $pid 2>/dev/null; do sleep 0.3; done\n'
    'open "$target"\n'
    'rm -rf "$stagingPath"\n';

class UpdateReplaceException implements Exception {
  const UpdateReplaceException(this.message);

  final String message;

  @override
  String toString() => message;
}

class MacInstallSwap {
  const MacInstallSwap(
      {required this.target, required this.retired, required this.stagedApp});

  final String target;
  final String retired;
  final String stagedApp;

  String get incoming => '$target.new';

  List<List<String>> get commands => [
        ['cp', '-R', stagedApp, incoming],
        ['mv', target, retired],
        ['mv', incoming, target],
      ];
}

MacInstallSwap macInstallSwapPaths(
        {required String target,
        required String stagingPath,
        required String suffix}) =>
    MacInstallSwap(
      target: target,
      retired: '$stagingPath/old-$suffix.app',
      stagedApp: '$stagingPath/rssReader.app',
    );
