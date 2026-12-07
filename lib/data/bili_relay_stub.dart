class BiliRelay {
  Future<int> ensureStarted() =>
      throw UnsupportedError('bili relay requires dart:io');

  String register(List<String> urls) =>
      throw UnsupportedError('bili relay requires dart:io');

  List<String>? debugRegistered(String relayUrl) => null;

  Future<void> close() async {}
}

final biliRelay = BiliRelay();
