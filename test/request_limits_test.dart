import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localnode/request_limits.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

void main() {
  group('AuthAttemptTracker', () {
    test('locks out after max failures and expires', () {
      final t = AuthAttemptTracker(
          maxFailedAttempts: 3, lockoutDuration: const Duration(minutes: 10));
      final t0 = DateTime(2026, 1, 1);
      expect(t.recordFailure('a', t0), isFalse);
      expect(t.recordFailure('a', t0), isFalse);
      expect(t.recordFailure('a', t0), isTrue);
      expect(t.lockedRemainingSeconds('a', t0), 600);
      expect(t.lockedRemainingSeconds('a', t0.add(const Duration(minutes: 11))),
          isNull);
      expect(t.trackedCount, 0);
    });

    test('stale failure counts are forgotten by prune', () {
      final t = AuthAttemptTracker(
          maxFailedAttempts: 5, lockoutDuration: const Duration(minutes: 5));
      final t0 = DateTime(2026, 1, 1);
      t.recordFailure('a', t0);
      t.prune(t0.add(const Duration(minutes: 16)));
      expect(t.trackedCount, 0);
    });

    test('entry count stays bounded under many source IPs', () {
      final t = AuthAttemptTracker(
          maxFailedAttempts: 5,
          lockoutDuration: const Duration(minutes: 5),
          maxEntries: 100);
      final t0 = DateTime(2026, 1, 1);
      for (var i = 0; i < 5000; i++) {
        t.recordFailure('ip$i', t0.add(Duration(milliseconds: i)));
      }
      expect(t.trackedCount, lessThanOrEqualTo(101));
    });

    test('active lockouts survive pressure from failed-attempt entries', () {
      final t = AuthAttemptTracker(
          maxFailedAttempts: 2,
          lockoutDuration: const Duration(minutes: 5),
          maxEntries: 10);
      final t0 = DateTime(2026, 1, 1);
      t.recordFailure('victim', t0);
      t.recordFailure('victim', t0);
      for (var i = 0; i < 200; i++) {
        t.recordFailure('x$i', t0);
      }
      expect(t.lockedRemainingSeconds('victim', t0), isNotNull);
    });
  });

  group('requestBodyLimitMiddleware', () {
    late HttpServer server;
    late Handler handler;
    setUp(() async {
      handler = const Pipeline()
          .addMiddleware(requestBodyLimitMiddleware({'api/auth'}, maxBytes: 100))
          .addHandler((req) async => Response.ok(
              'len=${(await req.readAsString()).length}'));
      server = await shelf_io.serve(handler, InternetAddress.loopbackIPv4, 0);
    });
    tearDown(() => server.close(force: true));

    Future<(int, String)> post(String path, List<int> body, {bool chunked = false}) async {
      final c = HttpClient();
      final r = await c.postUrl(
          Uri.parse('http://127.0.0.1:${server.port}/$path'));
      if (chunked) {
        r.headers.chunkedTransferEncoding = true;
      } else {
        r.contentLength = body.length;
      }
      r.add(body);
      final res = await r.close();
      final text = await res.transform(utf8.decoder).join();
      c.close(force: true);
      return (res.statusCode, text);
    }

    test('small body passes, oversize is 413, other paths unaffected', () async {
      expect((await post('api/auth', List.filled(50, 97))).$1, 200);
      expect((await post('api/auth', List.filled(500, 97))).$1, 413);
      expect((await post('api/auth', List.filled(500, 97), chunked: true)).$1, 413);
      expect((await post('api/other', List.filled(500, 97))).$1, 200);
    });
  });

  group('ConnectionLimitedServerSocket', () {
    test('drops connections over the global and per-IP limits, frees slots', () async {
      final sock = await ConnectionLimitedServerSocket.bind(
          InternetAddress.loopbackIPv4, 0,
          maxConnections: 3, maxConnectionsPerIp: 2);
      final server = HttpServer.listenOn(sock);
      shelf_io.serveRequests(server, (r) => Response.ok('ok'));

      Future<Socket> open() => Socket.connect('127.0.0.1', sock.port);
      final a = await open();
      final b = await open();
      final c = await open(); // per-IP (2) exceeded -> dropped by server
      await Future.delayed(const Duration(milliseconds: 200));
      expect(sock.activeConnections, 2);
      expect(sock.rejectedConnections, 1);

      a.destroy();
      await Future.delayed(const Duration(milliseconds: 200));
      expect(sock.activeConnections, 1);

      // 解放後は再び受け付ける
      final d = await open();
      d.write('GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n');
      final body = await d.cast<List<int>>().transform(utf8.decoder).join();
      expect(body, contains('200 OK'));

      b.destroy();
      c.destroy();
      await server.close(force: true);
      await sock.close();
    });

    test('0 means unlimited', () async {
      final sock = await ConnectionLimitedServerSocket.bind(
          InternetAddress.loopbackIPv4, 0,
          maxConnections: 0, maxConnectionsPerIp: 0);
      final server = HttpServer.listenOn(sock);
      shelf_io.serveRequests(server, (r) => Response.ok('ok'));
      final socks = [
        for (var i = 0; i < 300; i++) await Socket.connect('127.0.0.1', sock.port)
      ];
      await Future.delayed(const Duration(milliseconds: 300));
      expect(sock.rejectedConnections, 0);
      for (final s in socks) {
        s.destroy();
      }
      await server.close(force: true);
      await sock.close();
    });
  });
}
