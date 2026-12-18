import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../../../domain/app_failure.dart';
import '../domain/sync_room_transport.dart';
import 'sync_room_codec.dart';

/// Opens room connections over `dart:io`.
///
/// `WebSocket.connect` cannot set an `Origin` header, and the room server
/// requires one, so the upgrade is issued by hand the same way the live chat
/// socket does. Redirects are never followed: a join token must not travel to
/// a host the user did not type.
final class IoSyncRoomTransport implements SyncRoomTransport {
  const IoSyncRoomTransport();

  @override
  bool allows(Uri server) {
    const loopback = {'127.0.0.1', 'localhost', '::1'};
    if (server.scheme == 'wss') return true;
    return server.scheme == 'ws' && loopback.contains(server.host);
  }

  @override
  Future<SyncRoomConnection> connect(Uri server, Duration timeout) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final nonce = base64Encode(
        List<int>.generate(16, (_) => Random.secure().nextInt(256)),
      );
      final request = await client
          .getUrl(
            server.replace(scheme: server.scheme == 'wss' ? 'https' : 'http'),
          )
          .timeout(timeout);
      request.followRedirects = false;
      request.headers
        ..set(HttpHeaders.connectionHeader, 'Upgrade')
        ..set(HttpHeaders.upgradeHeader, 'websocket')
        ..set('Sec-WebSocket-Key', nonce)
        ..set('Sec-WebSocket-Version', '13')
        ..set('Origin', SyncRoomMessage.origin)
        ..set(HttpHeaders.userAgentHeader, 'BiliSail');
      final response = await request.close().timeout(timeout);
      if (response.statusCode == HttpStatus.forbidden) {
        // Drain so the socket can be released before it is closed.
        await response.drain<void>().catchError((Object _) {});
        throw const AppFailure(AppFailureKind.permission, 'originNotAllowed');
      }
      final expected = base64Encode(
        sha1.convert(utf8.encode('$nonce$_acceptGuid')).bytes,
      );
      final upgraded =
          response.statusCode == HttpStatus.switchingProtocols &&
          response.headers.value('Sec-WebSocket-Accept') == expected &&
          response.headers.value(HttpHeaders.upgradeHeader)?.toLowerCase() ==
              'websocket';
      if (!upgraded) {
        await response.drain<void>().catchError((Object _) {});
        throw const AppFailure(AppFailureKind.network, 'disconnected');
      }
      final socket = await response.detachSocket();
      return _IoSyncRoomConnection(
        WebSocket.fromUpgradedSocket(
          socket,
          serverSide: false,
          compression: CompressionOptions.compressionOff,
          maxPayloadLength: 64 * 1024,
        ),
      );
    } on TimeoutException {
      throw const AppFailure(AppFailureKind.timeout, 'disconnected');
    } on SocketException {
      throw const AppFailure(AppFailureKind.network, 'disconnected');
    } on AppFailure {
      rethrow;
    } on Object {
      // A refused handshake surfaces as several exception types depending on
      // where it fails; none of them carries information worth showing.
      throw const AppFailure(AppFailureKind.network, 'disconnected');
    } finally {
      // The upgraded socket was detached, so closing the client leaves it
      // alive; this only releases the idle connection pool.
      client.close(force: true);
    }
  }

  static const _acceptGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
}

final class _IoSyncRoomConnection implements SyncRoomConnection {
  _IoSyncRoomConnection(this._socket);

  final WebSocket _socket;
  final _codec = const SyncRoomCodec();
  final _incoming = StreamController<SyncRoomMessage>.broadcast();
  StreamSubscription<Object?>? _subscription;
  bool _closed = false;

  @override
  Stream<SyncRoomMessage> get messages {
    _subscription ??= _socket.listen(
      _onData,
      onError: (Object _) => _finish(),
      onDone: _finish,
      cancelOnError: true,
    );
    return _incoming.stream;
  }

  void _onData(Object? frame) {
    if (frame is! String) return;
    final message = _codec.decode(frame);
    if (message != null) _incoming.add(message);
  }

  void _finish() {
    if (_closed) return;
    _closed = true;
    unawaited(_subscription?.cancel());
    _incoming.close();
  }

  @override
  void send(SyncRoomMessage message) {
    if (_closed || _socket.readyState != WebSocket.open) return;
    _socket.add(_codec.encode(message));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    unawaited(_subscription?.cancel());
    _incoming.close();
    try {
      await _socket.close().timeout(const Duration(seconds: 1));
    } on Object {
      // Shutdown is best effort and must not hold up the caller.
    }
  }
}
