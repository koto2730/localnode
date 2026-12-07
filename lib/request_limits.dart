// v1.13.5: DoS 耐性のための共有部品（CLI / GUI 両方から使う）。
//  - ConnectionLimitedServerSocket : 同時接続数の上限（全体 / IP ごと）
//  - requestBodyLimitMiddleware    : 未認証 POST のボディサイズ上限
//  - AuthAttemptTracker            : PIN 失敗回数 / ロックアウトの記録（掃除・上限付き）
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';

/// 既定値。0 を指定すると「無制限」（従来動作）。
const int kDefaultMaxConnections = 1024;
const int kDefaultMaxConnectionsPerIp = 128;

/// 認証系エンドポイントなど、未認証で到達できる POST のボディ上限。
const int kAuthBodyLimitBytes = 16 * 1024;

/// accept した接続数を数え、上限を超えたものは即座に破棄する ServerSocket ラッパ。
/// `HttpServer.listenOn()` に渡して使う（注意: listenOn は渡したソケットを
/// close しないので、停止時は呼び出し側で [close] すること）。
///
/// [securityContext] を渡すと、受け付けた接続を TLS サーバとして昇格させる
/// （HTTPS 用）。ハンドシェイクが [handshakeTimeout] 内に終わらない接続は破棄する。
class ConnectionLimitedServerSocket extends Stream<Socket>
    implements ServerSocket {
  ConnectionLimitedServerSocket(
    this._inner, {
    this.maxConnections = kDefaultMaxConnections,
    this.maxConnectionsPerIp = kDefaultMaxConnectionsPerIp,
    this.securityContext,
    this.handshakeTimeout = const Duration(seconds: 10),
    this.firstByteTimeout = const Duration(seconds: 30),
    this.onReject,
  });

  static Future<ConnectionLimitedServerSocket> bind(
    Object address,
    int port, {
    int maxConnections = kDefaultMaxConnections,
    int maxConnectionsPerIp = kDefaultMaxConnectionsPerIp,
    SecurityContext? securityContext,
    void Function(String ip)? onReject,
  }) async {
    final s = await ServerSocket.bind(address, port);
    return ConnectionLimitedServerSocket(s,
        maxConnections: maxConnections,
        maxConnectionsPerIp: maxConnectionsPerIp,
        securityContext: securityContext,
        onReject: onReject);
  }

  final ServerSocket _inner;
  final int maxConnections; // 0 = 無制限
  final int maxConnectionsPerIp; // 0 = 無制限
  final SecurityContext? securityContext;
  final Duration handshakeTimeout;

  /// 接続後この時間内に 1 バイトも届かない接続は破棄する（slowloris 対策。
  /// dart:io の HttpServer には「何も送ってこない接続」のタイムアウトが無い）。
  final Duration firstByteTimeout;
  final void Function(String ip)? onReject;

  int _active = 0;
  final Map<String, int> _perIp = {};
  int _rejected = 0;

  int get activeConnections => _active;
  int get rejectedConnections => _rejected;

  @override
  InternetAddress get address => _inner.address;

  @override
  int get port => _inner.port;

  @override
  Future<ServerSocket> close() => _inner.close().then((_) => this);

  @override
  StreamSubscription<Socket> listen(void Function(Socket event)? onData,
      {Function? onError, void Function()? onDone, bool? cancelOnError}) {
    final ctrl = StreamController<Socket>();
    final sub = _inner.listen(
      (raw) => _accept(raw, ctrl),
      onError: ctrl.addError,
      onDone: ctrl.close,
    );
    ctrl.onPause = sub.pause;
    ctrl.onResume = sub.resume;
    ctrl.onCancel = sub.cancel;
    return ctrl.stream.listen(onData,
        onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }

  void _accept(Socket raw, StreamController<Socket> ctrl) {
    String ip;
    try {
      ip = raw.remoteAddress.address;
    } catch (_) {
      raw.destroy();
      return;
    }
    final perIp = _perIp[ip] ?? 0;
    if ((maxConnections > 0 && _active >= maxConnections) ||
        (maxConnectionsPerIp > 0 && perIp >= maxConnectionsPerIp)) {
      _rejected++;
      raw.destroy();
      onReject?.call(ip);
      return;
    }
    _active++;
    _perIp[ip] = perIp + 1;

    var released = false;
    void release() {
      if (released) return;
      released = true;
      _active--;
      final n = (_perIp[ip] ?? 1) - 1;
      if (n <= 0) {
        _perIp.remove(ip);
      } else {
        _perIp[ip] = n;
      }
    }

    // 注意: Socket.done は「相手が切断した」だけでは完了せず、HttpServer 側が
    // 閉じるまで（keep-alive なら最大 idleTimeout、無通信なら永久に）解放されない。
    // そのため相手側 EOF を stream の onDone で直接検知する _TrackedSocket で包む。
    final ctx = securityContext;
    if (ctx == null) {
      if (ctrl.isClosed) {
        raw.destroy();
        release();
        return;
      }
      ctrl.add(_TrackedSocket(raw, release, firstByteTimeout));
      return;
    }

    // TLS: 上限判定の後で TLS に昇格させる（ハンドシェイク中の接続も数える）。
    SecureSocket.secureServer(raw, ctx).timeout(handshakeTimeout).then((s) {
      if (ctrl.isClosed) {
        s.destroy();
        release();
        return;
      }
      ctrl.add(_TrackedSocket(s, release, firstByteTimeout));
    }, onError: (_) {
      raw.destroy();
      release();
    });
  }
}

/// 未認証で到達できる POST が巨大ボディでメモリを食い潰すのを防ぐミドルウェア。
/// [paths] は `request.url.path`（先頭スラッシュ無し、例: `api/auth`）。
/// Content-Length が上限超過なら即 413、チャンク転送などで申告が無い場合は
/// 読み込み中に上限を超えた時点で打ち切って 413 を返す。
Middleware requestBodyLimitMiddleware(
  Set<String> paths, {
  int maxBytes = kAuthBodyLimitBytes,
}) {
  Response tooLarge() => Response(413,
      body: '{"error":"Request body too large."}',
      headers: {'Content-Type': 'application/json', 'Connection': 'close'});

  return (inner) => (request) async {
        if (!paths.contains(request.url.path)) return inner(request);
        final declared = request.contentLength;
        if (declared != null && declared > maxBytes) return tooLarge();

        var seen = 0;
        final limited = request.read().map((chunk) {
          seen += chunk.length;
          if (seen > maxBytes) throw const _BodyTooLarge();
          return chunk;
        });
        try {
          return await inner(request.change(body: limited));
        } on _BodyTooLarge {
          return tooLarge();
        }
      };
}

class _BodyTooLarge implements Exception {
  const _BodyTooLarge();
}

/// PIN 失敗回数とロックアウトの記録。IP をキーにするため、送信元を変え続ける
/// 攻撃（特に IPv6）で無制限に増えないよう、時間経過による失効と件数上限を持つ。
class AuthAttemptTracker {
  AuthAttemptTracker({
    required this.maxFailedAttempts,
    required this.lockoutDuration,
    this.failureWindow = const Duration(minutes: 15),
    this.maxEntries = 10000,
  });

  final int maxFailedAttempts;
  final Duration lockoutDuration;

  /// 最後の失敗からこの時間が経つと失敗カウントは忘れる。
  final Duration failureWindow;
  final int maxEntries;

  final Map<String, int> _failed = {};
  final Map<String, DateTime> _lastFailure = {};
  final Map<String, DateTime> _lockoutUntil = {};

  int get trackedCount => _failed.length + _lockoutUntil.length;

  /// ロック中なら残り秒数、そうでなければ null。失効済みなら記録を消す。
  int? lockedRemainingSeconds(String ip, [DateTime? now]) {
    final until = _lockoutUntil[ip];
    if (until == null) return null;
    final t = now ?? DateTime.now();
    if (t.isBefore(until)) return until.difference(t).inSeconds;
    _lockoutUntil.remove(ip);
    return null;
  }

  void recordSuccess(String ip) {
    _failed.remove(ip);
    _lastFailure.remove(ip);
    _lockoutUntil.remove(ip);
  }

  /// 失敗を記録し、今回ロックアウトに入ったら true。
  bool recordFailure(String ip, [DateTime? now]) {
    final t = now ?? DateTime.now();
    final n = (_failed[ip] ?? 0) + 1;
    var locked = false;
    if (n >= maxFailedAttempts) {
      _lockoutUntil[ip] = t.add(lockoutDuration);
      _failed.remove(ip);
      _lastFailure.remove(ip);
      locked = true;
    } else {
      _failed[ip] = n;
      _lastFailure[ip] = t;
    }
    if (trackedCount > maxEntries) prune(t);
    return locked;
  }

  int attemptsFor(String ip) => _failed[ip] ?? 0;

  void clear() {
    _failed.clear();
    _lastFailure.clear();
    _lockoutUntil.clear();
  }

  /// 失効分を掃除し、それでも上限を超えるなら古い失敗記録から落とす。
  /// （有効なロックアウトは最後まで残す。ロックアウト自体が上限を超えた場合のみ
  ///   解除時刻が最も早いものから落とす。）
  void prune([DateTime? now]) {
    final t = now ?? DateTime.now();
    _lockoutUntil.removeWhere((_, until) => !t.isBefore(until));
    _lastFailure.removeWhere((ip, at) {
      final expired = t.difference(at) > failureWindow;
      if (expired) _failed.remove(ip);
      return expired;
    });
    var over = trackedCount - maxEntries;
    if (over > 0 && _lastFailure.isNotEmpty) {
      final oldest = _lastFailure.entries.toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      for (final e in oldest) {
        if (over <= 0) break;
        _lastFailure.remove(e.key);
        _failed.remove(e.key);
        over--;
      }
    }
    if (over > 0) {
      final soonest = _lockoutUntil.entries.toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      for (final e in soonest) {
        if (over <= 0) break;
        _lockoutUntil.remove(e.key);
        over--;
      }
    }
  }
}

/// 相手側の切断・自側の close/destroy・無通信タイムアウトのいずれでも [onClose] を
/// ちょうど 1 回呼ぶ Socket ラッパ。HttpServer が必要とする機能は全て素通しで委譲する。
class _TrackedSocket extends Stream<Uint8List> implements Socket {
  _TrackedSocket(this._s, this._onClose, Duration firstByteTimeout) {
    if (firstByteTimeout > Duration.zero) {
      _timer = Timer(firstByteTimeout, destroy);
    }
    _s.done.then((_) => _release(), onError: (_) => _release());
  }

  final Socket _s;
  final void Function() _onClose;
  Timer? _timer;
  bool _closed = false;

  void _release() {
    _timer?.cancel();
    if (_closed) return;
    _closed = true;
    _onClose();
  }

  @override
  StreamSubscription<Uint8List> listen(void Function(Uint8List event)? onData,
      {Function? onError, void Function()? onDone, bool? cancelOnError}) {
    return _s.listen(
      (d) {
        _timer?.cancel();
        _timer = null;
        onData?.call(d);
      },
      onError: onError,
      onDone: () {
        _release();
        onDone?.call();
      },
      cancelOnError: cancelOnError,
    );
  }

  @override
  void destroy() {
    _release();
    _s.destroy();
  }

  @override
  Future close() {
    final f = _s.close();
    f.whenComplete(_release);
    return f;
  }

  @override
  InternetAddress get address => _s.address;
  @override
  InternetAddress get remoteAddress => _s.remoteAddress;
  @override
  int get port => _s.port;
  @override
  int get remotePort => _s.remotePort;
  @override
  Encoding get encoding => _s.encoding;
  @override
  set encoding(Encoding value) => _s.encoding = value;
  @override
  void add(List<int> data) => _s.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _s.addError(error, stackTrace);
  @override
  Future addStream(Stream<List<int>> stream) => _s.addStream(stream);
  @override
  Future get done => _s.done;
  @override
  Future flush() => _s.flush();
  @override
  void write(Object? object) => _s.write(object);
  @override
  void writeAll(Iterable objects, [String separator = '']) =>
      _s.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _s.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _s.writeln(object);
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _s.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) => _s.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _s.setRawOption(option);
}
