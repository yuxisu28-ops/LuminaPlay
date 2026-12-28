import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

/// Abstract bridge so UI & tests do not hard-couple to dynamic library loading.
abstract interface class OvpBridge {
  String get platformLabel;
  Future<String> ping();
  Future<Map<String, Object?>> openHost(String dataDir);
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]);
}

typedef _OvpNoArgNative = ffi.Pointer<Utf8> Function();
typedef _OvpNoArgDart = ffi.Pointer<Utf8> Function();
typedef _OvpStrArgNative = ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>);
typedef _OvpStrArgDart = ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>);
typedef _OvpTwoStrArgNative =
    ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>);
typedef _OvpTwoStrArgDart =
    ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>);
typedef _OvpFreeNative = ffi.Void Function(ffi.Pointer<Utf8>);
typedef _OvpFreeDart = void Function(ffi.Pointer<Utf8>);

const int _kCallNoArg = 0;
const int _kCallOneStr = 1;
const int _kCallTwoStr = 2;
const int _kShutdown = -1;

final class _WorkerHandle {
  _WorkerHandle(this.isolate, this.sendPort);

  final Isolate isolate;
  final SendPort sendPort;
  int inFlight = 0;
}

final class _FfiWorkerError {
  const _FfiWorkerError(this.message);
  final String message;
}

void _ffiWorkerEntry((SendPort initPort, String os) init) {
  final (initPort, os) = init;
  final receivePort = ReceivePort();
  initPort.send(receivePort.sendPort);

  final lib = os == 'ios'
      ? ffi.DynamicLibrary.process()
      : ffi.DynamicLibrary.open(OvpFfiBridge.resolveLibraryName(os));
  final freeFn = lib.lookupFunction<_OvpFreeNative, _OvpFreeDart>(
    'ovp_free_string',
  );
  final noArgCache = <String, _OvpNoArgDart>{};
  final oneStrCache = <String, _OvpStrArgDart>{};
  final twoStrCache = <String, _OvpTwoStrArgDart>{};

  receivePort.listen((dynamic message) {
    final (SendPort replyPort, int kind, String symbol, String? arg1, String? arg2) =
        message as (SendPort, int, String, String?, String?);
    if (kind == _kShutdown) {
      receivePort.close();
      replyPort.send(null);
      return;
    }

    try {
      String raw;
      switch (kind) {
        case _kCallNoArg:
          final fn = noArgCache.putIfAbsent(
            symbol,
            () => lib.lookupFunction<_OvpNoArgNative, _OvpNoArgDart>(symbol),
          );
          final ptr = fn();
          try {
            raw = ptr.toDartString();
          } finally {
            freeFn(ptr);
          }
        case _kCallOneStr:
          final fn = oneStrCache.putIfAbsent(
            symbol,
            () => lib.lookupFunction<_OvpStrArgNative, _OvpStrArgDart>(symbol),
          );
          final cArg = (arg1 ?? '').toNativeUtf8();
          try {
            final ptr = fn(cArg);
            try {
              raw = ptr.toDartString();
            } finally {
              freeFn(ptr);
            }
          } finally {
            malloc.free(cArg);
          }
        case _kCallTwoStr:
          final fn = twoStrCache.putIfAbsent(
            symbol,
            () => lib.lookupFunction<_OvpTwoStrArgNative, _OvpTwoStrArgDart>(
              symbol,
            ),
          );
          final cArg1 = (arg1 ?? '').toNativeUtf8();
          final cArg2 = (arg2 ?? '').toNativeUtf8();
          try {
            final ptr = fn(cArg1, cArg2);
            try {
              raw = ptr.toDartString();
            } finally {
              freeFn(ptr);
            }
          } finally {
            malloc.free(cArg1);
            malloc.free(cArg2);
          }
        default:
          throw StateError('Unknown FFI worker call kind: $kind');
      }
      replyPort.send(raw);
    } catch (err) {
      replyPort.send(_FfiWorkerError(err.toString()));
    }
  });
}

/// Persistent lazy pool of Dart worker isolates that open `libovp_ffi` and
/// resolve C ABI symbols once per worker instead of per call.
final class _FfiWorkerPool {
  _FfiWorkerPool({required this.os});

  static const int _maxWorkers = 4;

  final String os;
  final List<_WorkerHandle> _workers = [];
  final List<Future<_WorkerHandle>> _spawning = [];
  bool _disposed = false;

  Future<_WorkerHandle> _spawnWorker() async {
    final initPort = ReceivePort();
    final isolate = await Isolate.spawn(_ffiWorkerEntry, (initPort.sendPort, os));
    final sendPort = (await initPort.first) as SendPort;
    initPort.close();
    final handle = _WorkerHandle(isolate, sendPort);
    _workers.add(handle);
    return handle;
  }

  Future<_WorkerHandle> _acquireWorker() async {
    if (_disposed) {
      throw StateError('OvpFfiBridge has been disposed');
    }
    _WorkerHandle? idle;
    _WorkerHandle? leastBusy;
    for (final w in _workers) {
      if (w.inFlight == 0) {
        idle = w;
        break;
      }
      if (leastBusy == null || w.inFlight < leastBusy.inFlight) {
        leastBusy = w;
      }
    }
    if (idle != null) return idle;
    if (_workers.length + _spawning.length < _maxWorkers) {
      final future = _spawnWorker();
      _spawning.add(future);
      try {
        return await future;
      } finally {
        _spawning.remove(future);
      }
    }
    if (leastBusy != null) return leastBusy;
    return await _spawning.first;
  }

  Future<String> call(int kind, String symbol, [String? arg1, String? arg2]) async {
    final worker = await _acquireWorker();
    worker.inFlight++;
    final replyPort = ReceivePort();
    try {
      worker.sendPort.send((replyPort.sendPort, kind, symbol, arg1, arg2));
      final dynamic result = await replyPort.first;
      if (result is _FfiWorkerError) {
        throw StateError(result.message);
      }
      return result as String;
    } finally {
      replyPort.close();
      worker.inFlight--;
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (_spawning.isNotEmpty) {
      await Future.wait(_spawning.toList(), eagerError: false);
    }
    final stale = List<_WorkerHandle>.from(_workers);
    _workers.clear();
    for (final w in stale) {
      final replyPort = ReceivePort();
      try {
        w.sendPort.send((replyPort.sendPort, _kShutdown, '', null, null));
        await replyPort.first.timeout(const Duration(seconds: 2));
      } catch (_) {
        w.isolate.kill(priority: Isolate.immediate);
      } finally {
        replyPort.close();
      }
    }
  }
}

/// Universal C ABI FFI bridge targeting Android, iOS, Windows, macOS, Linux,
/// and HarmonyOS (OHOS).
class OvpFfiBridge implements OvpBridge {
  OvpFfiBridge({ffi.DynamicLibrary? library}) : _overrideLibrary = library;

  final ffi.DynamicLibrary? _overrideLibrary;
  ffi.DynamicLibrary? _cachedLibrary;
  _FfiWorkerPool? _pool;

  @override
  String get platformLabel => Platform.operatingSystem;

  _FfiWorkerPool _ensurePool() {
    return _pool ??= _FfiWorkerPool(os: Platform.operatingSystem);
  }

  Future<void> dispose() async {
    final pool = _pool;
    _pool = null;
    if (pool != null) {
      await pool.dispose();
    }
  }

  static String resolveLibraryName(String operatingSystem) {
    switch (operatingSystem) {
      case 'windows':
        return 'ovp_ffi.dll';
      case 'macos':
        return 'libovp_ffi.dylib';
      case 'android':
      case 'linux':
      case 'ohos':
        return 'libovp_ffi.so';
      default:
        return 'libovp_ffi.so';
    }
  }

  ffi.DynamicLibrary _loadLibrary() {
    final existing = _overrideLibrary ?? _cachedLibrary;
    if (existing != null) return existing;

    final lib = Platform.isIOS
        ? ffi.DynamicLibrary.process()
        : ffi.DynamicLibrary.open(resolveLibraryName(Platform.operatingSystem));
    _cachedLibrary = lib;
    return lib;
  }

  Object? _consumeEnvelope(ffi.DynamicLibrary lib, ffi.Pointer<Utf8> ptr) {
    final freeFn = lib.lookupFunction<_OvpFreeNative, _OvpFreeDart>(
      'ovp_free_string',
    );
    try {
      final raw = ptr.toDartString();
      return parseEnvelope(raw);
    } finally {
      freeFn(ptr);
    }
  }

  static Object? parseEnvelope(String rawJson) {
    final decoded = jsonDecode(rawJson) as Map<String, Object?>;
    if (decoded['ok'] != true) {
      throw StateError(
        (decoded['error'] ?? 'unknown Rust FFI error').toString(),
      );
    }
    return decoded['data'];
  }

  Future<Object?> _runNoArg(String symbol) async {
    if (_overrideLibrary != null) {
      final lib = _loadLibrary();
      final fn = lib.lookupFunction<_OvpNoArgNative, _OvpNoArgDart>(symbol);
      return _consumeEnvelope(lib, fn());
    }
    final raw = await _ensurePool().call(_kCallNoArg, symbol);
    return parseEnvelope(raw);
  }

  Future<Object?> _runOneStr(String symbol, String arg) async {
    if (_overrideLibrary != null) {
      final lib = _loadLibrary();
      final fn = lib.lookupFunction<_OvpStrArgNative, _OvpStrArgDart>(symbol);
      final cArg = arg.toNativeUtf8();
      try {
        return _consumeEnvelope(lib, fn(cArg));
      } finally {
        malloc.free(cArg);
      }
    }
    final raw = await _ensurePool().call(_kCallOneStr, symbol, arg);
    return parseEnvelope(raw);
  }

  Future<Object?> _runTwoStr(String symbol, String arg1, String arg2) async {
    if (_overrideLibrary != null) {
      final lib = _loadLibrary();
      final fn = lib.lookupFunction<_OvpTwoStrArgNative, _OvpTwoStrArgDart>(
        symbol,
      );
      final cArg1 = arg1.toNativeUtf8();
      final cArg2 = arg2.toNativeUtf8();
      try {
        return _consumeEnvelope(lib, fn(cArg1, cArg2));
      } finally {
        malloc.free(cArg1);
        malloc.free(cArg2);
      }
    }
    final raw = await _ensurePool().call(_kCallTwoStr, symbol, arg1, arg2);
    return parseEnvelope(raw);
  }

  @override
  Future<String> ping() async {
    return (await _runNoArg('ovp_ping'))! as String;
  }

  @override
  Future<Map<String, Object?>> openHost(String dataDir) async {
    return (await _runOneStr('ovp_host_open', dataDir))!
        as Map<String, Object?>;
  }

  @override
  Future<Object?> hostDispatch(
    String action, [
    Map<String, Object?> params = const {},
  ]) async {
    return _runTwoStr('ovp_host_dispatch', action, jsonEncode(params));
  }
}
