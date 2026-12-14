part of 'semantic_search_assets.dart';

class _NativeVectorsEngine implements SemanticVectorsEngine {
  _NativeVectorsEngine(this._engine);

  static Future<void>? _initialization;

  static Future<_NativeVectorsEngine> open(
    String workDir,
    ExternalLibrary? library,
  ) async {
    await (_initialization ??= RustLib.init(externalLibrary: library));
    final index = await Directory(p.join(workDir, 'index')).create();
    return _NativeVectorsEngine(
      await SearchEngine.newInstance(path: index.path),
    );
  }

  final SearchEngine _engine;

  @override
  Future<SemanticEngineInfo> info(String vectorsDir) async {
    final info = await _engine.semanticVectorsInfo(vectorsDir: vectorsDir);
    return (
      present: info.present,
      libraryVersion: info.libraryVersion,
      identityDigest: info.identityDigest,
    );
  }

  @override
  Future<void> verify(String vectorsDir) =>
      _withCancellation(null, (token) async {
        await _engine.verifySemanticVectors(
          vectorsDir: vectorsDir,
          cancellation: token,
        );
      });

  @override
  Future<({int libraryVersion, bool alreadyApplied})> install(
    SemanticVectorsInstallInput input, {
    bool Function()? isCancelled,
  }) async {
    return _withCancellation(isCancelled, (token) async {
      final report = await _engine.installSemanticVectors(
        input: input,
        cancellation: token,
      );
      return (
        libraryVersion: report.libraryVersion,
        alreadyApplied: report.alreadyApplied,
      );
    });
  }

  Future<T> _withCancellation<T>(
    bool Function()? isCancelled,
    Future<T> Function(SemanticCancellationToken) operation,
  ) async {
    final token = SemanticCancellationToken();
    final poll = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (isCancelled?.call() ?? false) token.cancel();
    });
    try {
      if (isCancelled?.call() ?? false) token.cancel();
      return await operation(token);
    } on SemanticError catch (error) {
      if (error.kind == SemanticErrorKind.cancelled) {
        throw const PatchDownloadCancelled();
      }
      rethrow;
    } finally {
      poll.cancel();
      token.dispose();
    }
  }

  @override
  void dispose() => _engine.dispose();
}
