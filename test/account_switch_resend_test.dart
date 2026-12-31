import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wukongimfluttersdk/common/options.dart';
import 'package:wukongimfluttersdk/db/const.dart';
import 'package:wukongimfluttersdk/db/wk_db_helper.dart';
import 'package:wukongimfluttersdk/entity/channel.dart';
import 'package:wukongimfluttersdk/entity/conversation.dart';
import 'package:wukongimfluttersdk/entity/msg.dart';
import 'package:wukongimfluttersdk/model/wk_image_content.dart';
import 'package:wukongimfluttersdk/model/wk_text_content.dart';
import 'package:wukongimfluttersdk/proto/proto.dart';
import 'package:wukongimfluttersdk/proto/write_read.dart';
import 'package:wukongimfluttersdk/type/const.dart';
import 'package:wukongimfluttersdk/wkim.dart';
import 'package:x25519/x25519.dart';

class _PendingUpload {
  final WKMsg msg;
  final Function(bool isSuccess, WKMsg wkMsg) callback;

  _PendingUpload(this.msg, this.callback);
}

class _RecordedSend {
  final String connectionUid;
  final int clientSeq;
  final String clientMsgNO;
  final String channelID;
  final int channelType;
  final String payload;

  _RecordedSend({
    required this.connectionUid,
    required this.clientSeq,
    required this.clientMsgNO,
    required this.channelID,
    required this.channelType,
    required this.payload,
  });
}

class _ClientConnState {
  final Socket socket;
  String uid = '';
  String aesKey = '';
  String salt = '1234567890123456';
  Uint8List buffer = Uint8List(0);

  _ClientConnState(this.socket);
}

/// Real loopback TCP server speaking the WuKongIM v4 binary protocol.
class _MockWKServer {
  late final ServerSocket _server;
  final List<_ClientConnState> _clients = [];
  final List<_RecordedSend> recordedSends = [];
  final StreamController<_RecordedSend> _sendController =
      StreamController<_RecordedSend>.broadcast();
  final StreamController<String> _connectController =
      StreamController<String>.broadcast();
  int _nextMessageId = 10000;
  int _nextMessageSeq = 1;

  bool Function(_RecordedSend send) shouldAck = (_) => true;

  Stream<_RecordedSend> get onSend => _sendController.stream;
  Stream<String> get onConnectUid => _connectController.stream;
  String get addr => '127.0.0.1:${_server.port}';

  Future<void> start() async {
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handleClient);
  }

  void _handleClient(Socket socket) {
    final conn = _ClientConnState(socket);
    _clients.add(conn);
    socket.listen(
      (Uint8List data) {
        conn.buffer = Uint8List.fromList([...conn.buffer, ...data]);
        _drainFrames(conn);
      },
      onError: (_) {},
      onDone: () {
        _clients.remove(conn);
      },
    );
  }

  void _drainFrames(_ClientConnState conn) {
    while (conn.buffer.isNotEmpty) {
      final firstByte = conn.buffer[0];
      final packetTypeIndex = firstByte >> 4;
      if (packetTypeIndex == PacketType.ping.index) {
        conn.buffer = conn.buffer.sublist(1);
        conn.socket.add(Uint8List.fromList([PacketType.pong.index << 4]));
        continue;
      }
      if (conn.buffer.length < 2) {
        return;
      }
      final reader = ReadData(conn.buffer);
      reader.readUint8();
      final remainingLen = reader.readVariableLength();
      if (remainingLen == -1) {
        return;
      }
      final headerLen = 1 + encodeVariableLength(remainingLen).length;
      final totalLen = headerLen + remainingLen;
      if (conn.buffer.length < totalLen) {
        return;
      }
      final frame = conn.buffer.sublist(0, totalLen);
      conn.buffer = conn.buffer.sublist(totalLen);
      _handleFrame(conn, packetTypeIndex, frame.sublist(headerLen));
    }
  }

  void _handleFrame(
      _ClientConnState conn, int packetTypeIndex, Uint8List bodyBytes) {
    final reader = ReadData(bodyBytes);
    if (packetTypeIndex == PacketType.connect.index) {
      final version = reader.readUint8();
      reader.readUint8(); // deviceFlag
      reader.readString(); // deviceID
      final uid = reader.readString();
      reader.readString(); // token
      reader.readUint64(); // clientTimestamp
      final clientKey = reader.readString();

      conn.uid = uid;
      final kp = generateKeyPair();
      final sharedSecret = X25519(kp.privateKey, base64Decode(clientKey));
      final keyMd5 =
          md5.convert(utf8.encode(base64Encode(sharedSecret))).toString();
      conn.aesKey = keyMd5.length > 16 ? keyMd5.substring(0, 16) : keyMd5;

      _sendConnack(
        conn.socket,
        serverVersion: version,
        serverKey: base64Encode(kp.publicKey),
        salt: conn.salt,
      );
      _connectController.add(uid);
    } else if (packetTypeIndex == PacketType.send.index) {
      final settingByte = reader.readUint8();
      final setting = Setting().decode(settingByte);
      final clientSeq = reader.readUint32();
      final clientMsgNO = reader.readString();
      if (setting.stream == 1) {
        reader.readString();
      }
      final channelID = reader.readString();
      final channelType = reader.readUint8();
      reader.readUint32(); // expire (protoVersion >= 3)
      reader.readString(); // msgKey
      if (setting.topic == 1) {
        reader.readString();
      }
      final encryptedPayload = String.fromCharCodes(reader.readRemaining());
      String payload = encryptedPayload;
      if (conn.aesKey.isNotEmpty) {
        final iv = enc.IV(Uint8List.fromList(conn.salt.codeUnits));
        final key = enc.Key(Uint8List.fromList(conn.aesKey.codeUnits));
        final decrypter = enc.Encrypter(enc.AES(key, mode: enc.AESMode.cbc));
        payload = decrypter.decrypt(
          enc.Encrypted(base64Decode(encryptedPayload)),
          iv: iv,
        );
      }

      final recorded = _RecordedSend(
        connectionUid: conn.uid,
        clientSeq: clientSeq,
        clientMsgNO: clientMsgNO,
        channelID: channelID,
        channelType: channelType,
        payload: payload,
      );
      recordedSends.add(recorded);
      _sendController.add(recorded);

      if (shouldAck(recorded)) {
        _sendSendAck(
          conn.socket,
          messageId: _nextMessageId++,
          clientSeq: clientSeq,
          messageSeq: _nextMessageSeq++,
          reasonCode: WKSendMsgResult.sendSuccess,
        );
      }
    }
  }

  void _safeWrite(Socket socket, Uint8List bytes) {
    try {
      socket.add(bytes);
    } catch (_) {}
  }

  void _sendConnack(
    Socket socket, {
    required int serverVersion,
    required String serverKey,
    required String salt,
  }) {
    final body = WriteData();
    body.writeUint8(serverVersion);
    body.writeUint64(BigInt.zero); // timeDiff
    body.writeUint8(1); // reasonCode = success
    body.writeString(serverKey);
    body.writeString(salt);
    if (serverVersion >= 4) {
      body.writeUint64(BigInt.from(1)); // nodeId
    }
    final bodyBytes = body.toUint8List();
    final header = WriteData();
    header.writeUint8((PacketType.connack.index << 4) | 0x01);
    header.writeBytes(encodeVariableLength(bodyBytes.length));
    header.writeBytes(bodyBytes);
    _safeWrite(socket, header.toUint8List());
  }

  void _sendSendAck(
    Socket socket, {
    required int messageId,
    required int clientSeq,
    required int messageSeq,
    required int reasonCode,
  }) {
    final body = WriteData();
    body.writeUint64(BigInt.from(messageId));
    body.writeUint32(clientSeq);
    body.writeUint32(messageSeq);
    body.writeUint8(reasonCode);
    final bodyBytes = body.toUint8List();
    final header = WriteData();
    header.writeUint8(PacketType.sendack.index << 4);
    header.writeBytes(encodeVariableLength(bodyBytes.length));
    header.writeBytes(bodyBytes);
    _safeWrite(socket, header.toUint8List());
  }

  void kickUid(String uid) {
    final body = WriteData();
    body.writeUint8(1);
    body.writeString('kicked');
    final bodyBytes = body.toUint8List();
    final header = WriteData();
    header.writeUint8(PacketType.disconnect.index << 4);
    header.writeBytes(encodeVariableLength(bodyBytes.length));
    header.writeBytes(bodyBytes);
    final packet = header.toUint8List();

    for (final client in List<_ClientConnState>.from(_clients)) {
      if (client.uid == uid) {
        _safeWrite(client.socket, packet);
      }
    }
  }

  Future<void> close() async {
    for (final client in List<_ClientConnState>.from(_clients)) {
      await client.socket.close();
    }
    _clients.clear();
    await _server.close();
    await _sendController.close();
    await _connectController.close();
  }
}

/// Persistent per-path in-memory store simulating separate SQLite files per UID.
class _InMemoryTableStore {
  int userVersion = 0;
  int nextMessageClientSeq = 1;
  final List<Map<String, Object?>> messages = [];
  final List<Map<String, Object?>> conversations = [];
  final List<Map<String, Object?>> channels = [];
  final List<Map<String, Object?>> messageExtras = [];
  final List<Map<String, Object?>> reactions = [];
}

/// Mock handler for `com.tekartik.sqflite` MethodChannel backing each DB path
/// with its own isolated table store and auto-increment `client_seq`.
class _MockSqfliteChannel {
  static const MethodChannel channel = MethodChannel('com.tekartik.sqflite');

  int _nextDbId = 1;
  final Map<String, _InMemoryTableStore> _stores = {};
  final Map<int, _InMemoryTableStore> _openDbs = {};

  _InMemoryTableStore storeForUid(String uid) {
    return _stores.putIfAbsent('/mock_dbs/wk_$uid.db', _InMemoryTableStore.new);
  }

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, _handleMethodCall);
  }

  void uninstall() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  }

  Future<dynamic> _handleMethodCall(MethodCall call) async {
    final args = call.arguments;
    switch (call.method) {
      case 'getDatabasesPath':
        return '/mock_dbs';
      case 'openDatabase':
        final map = Map<String, dynamic>.from(args as Map);
        final path = map['path'] as String;
        final store = _stores.putIfAbsent(path, _InMemoryTableStore.new);
        final id = _nextDbId++;
        _openDbs[id] = store;
        return id;
      case 'closeDatabase':
        final map = Map<String, dynamic>.from(args as Map);
        final id = map['id'] as int;
        _openDbs.remove(id);
        return null;
      case 'execute':
        final map = Map<String, dynamic>.from(args as Map);
        final store = _requireOpenStore(map['id'] as int);
        final sql = (map['sql'] as String).trim();
        final verMatch =
            RegExp(r'^PRAGMA\s+user_version\s*=\s*(\d+)', caseSensitive: false)
                .firstMatch(sql);
        if (verMatch != null) {
          store.userVersion = int.parse(verMatch.group(1)!);
        }
        return null;
      case 'insert':
        final map = Map<String, dynamic>.from(args as Map);
        final store = _requireOpenStore(map['id'] as int);
        final sql = (map['sql'] as String).trim();
        final sqlArgs = (map['arguments'] as List?) ?? const [];
        return _handleInsert(store, sql, sqlArgs);
      case 'update':
        final map = Map<String, dynamic>.from(args as Map);
        final store = _requireOpenStore(map['id'] as int);
        final sql = (map['sql'] as String).trim();
        final sqlArgs = (map['arguments'] as List?) ?? const [];
        return _handleUpdate(store, sql, sqlArgs);
      case 'query':
        final map = Map<String, dynamic>.from(args as Map);
        final store = _requireOpenStore(map['id'] as int);
        final sql = (map['sql'] as String).trim();
        final sqlArgs = (map['arguments'] as List?) ?? const [];
        return _handleQuery(store, sql, sqlArgs);
      default:
        return null;
    }
  }

  _InMemoryTableStore _requireOpenStore(int id) {
    final store = _openDbs[id];
    if (store == null) {
      throw PlatformException(
          code: 'sqlite_error', message: 'error database_closed (id=$id)');
    }
    return store;
  }

  List<Map<String, Object?>> _tableRows(
      _InMemoryTableStore store, String table) {
    switch (table) {
      case WKDBConst.tableMessage:
        return store.messages;
      case WKDBConst.tableConversation:
        return store.conversations;
      case WKDBConst.tableChannel:
        return store.channels;
      case WKDBConst.tableMessageExtra:
        return store.messageExtras;
      case WKDBConst.tableMessageReaction:
        return store.reactions;
      default:
        return [];
    }
  }

  int _handleInsert(
      _InMemoryTableStore store, String sql, List<dynamic> sqlArgs) {
    final match = RegExp(
      r'^INSERT(?:\s+OR\s+\w+)?\s+INTO\s+(\w+)\s*\(([^)]+)\)\s*VALUES',
      caseSensitive: false,
    ).firstMatch(sql);
    if (match == null) {
      return 0;
    }
    final table = match.group(1)!.trim();
    final cols = match
        .group(2)!
        .split(',')
        .map((c) => c.trim().replaceAll('"', ''))
        .toList();
    final row = <String, Object?>{};
    for (int i = 0; i < cols.length && i < sqlArgs.length; i++) {
      row[cols[i]] = sqlArgs[i];
    }

    if (table == WKDBConst.tableMessage) {
      final seq = store.nextMessageClientSeq++;
      row['client_seq'] = seq;
      row.putIfAbsent('message_id', () => '');
      row.putIfAbsent('message_seq', () => 0);
      row.putIfAbsent('status', () => 0);
      row.putIfAbsent('is_deleted', () => 0);
      row.putIfAbsent('order_seq', () => 0);
      row.putIfAbsent('type', () => 0);
      row.putIfAbsent('content', () => '');
      row.putIfAbsent('from_uid', () => '');
      row.putIfAbsent('client_msg_no', () => '');
      store.messages.add(row);
      return seq;
    }
    if (table == WKDBConst.tableChannel) {
      store.channels.removeWhere((r) =>
          r['channel_id'] == row['channel_id'] &&
          r['channel_type'] == row['channel_type']);
      store.channels.add(row);
      return store.channels.length;
    }
    if (table == WKDBConst.tableConversation) {
      store.conversations.removeWhere((r) =>
          r['channel_id'] == row['channel_id'] &&
          r['channel_type'] == row['channel_type']);
      store.conversations.add(row);
      return store.conversations.length;
    }
    final rows = _tableRows(store, table);
    rows.add(row);
    return rows.length;
  }

  int _handleUpdate(
      _InMemoryTableStore store, String sql, List<dynamic> sqlArgs) {
    final match = RegExp(
      r'^UPDATE\s+(\w+)\s+SET\s+(.+?)(?:\s+WHERE\s+(.+))?$',
      caseSensitive: false,
    ).firstMatch(sql);
    if (match == null) {
      return 0;
    }
    final table = match.group(1)!.trim();
    final setPart = match.group(2)!.trim();
    final wherePart = match.group(3)?.trim();

    final setAssignments = setPart.split(',');
    final updates = <String, Object?>{};
    int argIdx = 0;
    for (final assign in setAssignments) {
      final parts = assign.split('=');
      final col = parts[0].trim().replaceAll('"', '');
      final rhs = parts[1].trim();
      if (rhs == '?') {
        updates[col] = sqlArgs[argIdx++];
      } else {
        updates[col] = int.tryParse(rhs) ?? rhs;
      }
    }
    final whereArgs = sqlArgs.sublist(argIdx);

    final rows = _tableRows(store, table);
    int updated = 0;
    for (final row in rows) {
      if (_matchesWhere(row, wherePart, whereArgs)) {
        row.addAll(updates);
        updated++;
      }
    }
    return updated;
  }

  List<Map<String, Object?>> _handleQuery(
      _InMemoryTableStore store, String sql, List<dynamic> sqlArgs) {
    final lower = sql.toLowerCase();

    if (lower.startsWith('pragma user_version')) {
      return [
        {'user_version': store.userVersion}
      ];
    }

    if (lower.contains('select max(order_seq)')) {
      final channelId = sqlArgs[0];
      final channelType = sqlArgs[1];
      int maxSeq = 0;
      for (final row in store.messages) {
        if (row['channel_id'] == channelId &&
            row['channel_type'] == channelType &&
            row['is_deleted'] == 0 &&
            row['type'] != 99 &&
            row['type'] != 0) {
          final v = (row['order_seq'] as int?) ?? 0;
          if (v > maxSeq) maxSeq = v;
        }
      }
      return [
        {'order_seq': maxSeq}
      ];
    }

    if (lower.contains('where message.client_seq=?')) {
      return store.messages
          .where((row) => row['client_seq'] == sqlArgs[0])
          .map((row) => Map<String, Object?>.from(row))
          .toList();
    }

    if (lower.contains('where message.client_msg_no=?')) {
      return store.messages
          .where((row) => row['client_msg_no'] == sqlArgs[0])
          .map((row) => Map<String, Object?>.from(row))
          .toList();
    }

    if (lower.contains('select max(version) version from conversation')) {
      int maxVer = 0;
      for (final row in store.conversations) {
        final v = (row['version'] as int?) ?? 0;
        if (v > maxVer) maxVer = v;
      }
      return [
        {'version': maxVer}
      ];
    }

    if (lower.contains('group_concat')) {
      return [
        {'synckey': ''}
      ];
    }

    final simpleSelect = RegExp(
      r'^SELECT\s+\*\s+FROM\s+(\w+)(?:\s+WHERE\s+(.+))?$',
      caseSensitive: false,
    ).firstMatch(sql);
    if (simpleSelect != null) {
      final table = simpleSelect.group(1)!.trim();
      final wherePart = simpleSelect.group(2)?.trim();
      return _tableRows(store, table)
          .where((row) => _matchesWhere(row, wherePart, sqlArgs))
          .map((row) => Map<String, Object?>.from(row))
          .toList();
    }

    return [];
  }

  bool _matchesWhere(
      Map<String, Object?> row, String? where, List<dynamic> whereArgs) {
    if (where == null || where.trim().isEmpty) {
      return true;
    }
    final normalized =
        where.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    if (normalized == 'status=0' || normalized == 'status = 0') {
      return row['status'] == 0;
    }
    if (normalized == 'client_seq=?' || normalized == 'client_seq = ?') {
      return row['client_seq'] == whereArgs[0];
    }
    if (normalized == 'client_msg_no=?' || normalized == 'client_msg_no = ?') {
      return row['client_msg_no'] == whereArgs[0];
    }
    if (normalized == 'client_seq=? and client_msg_no=? and status=?' ||
        normalized == 'client_seq = ? and client_msg_no = ? and status = ?') {
      return row['client_seq'] == whereArgs[0] &&
          row['client_msg_no'] == whereArgs[1] &&
          row['status'] == whereArgs[2];
    }
    if (normalized == 'channel_id=? and channel_type=?' ||
        normalized == 'channel_id = ? and channel_type = ?') {
      return row['channel_id'] == whereArgs[0] &&
          row['channel_type'] == whereArgs[1];
    }
    if (normalized == 'message_id=?' || normalized == 'message_id = ?') {
      return row['message_id'] == whereArgs[0];
    }
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const connectivityChannel =
      MethodChannel('dev.fluttercommunity.plus/connectivity');

  late _MockWKServer server;
  late _MockSqfliteChannel mockSqflite;
  late List<String> connectivityState;
  late DateTime fakeNow;
  VoidCallback? onConnectivityChecked;

  setUpAll(() {
    databaseFactory = databaseFactorySqflitePlugin;
  });

  Future<void> loginAccount(String uid) async {
    final opts = Options.newDefault(uid, 'token_$uid', addr: server.addr);
    opts.debug = false;
    final ok = await WKIM.shared.setup(opts);
    expect(ok, isTrue);

    final syncCompleted = Completer<void>();
    final listenerKey = 'test_conn_$uid';
    WKIM.shared.connectionManager.addOnConnectionStatus(listenerKey,
        (status, reason, info) {
      if (status == WKConnectStatus.syncCompleted &&
          !syncCompleted.isCompleted) {
        syncCompleted.complete();
      }
    });
    WKIM.shared.conversationManager.addOnSyncConversationListener(
        (lastMsgSeqs, msgCount, version, back) {
      back(WKSyncConversation());
    });

    WKIM.shared.connectionManager.connect();
    await syncCompleted.future.timeout(const Duration(seconds: 5));
    WKIM.shared.connectionManager.removeOnConnectionStatus(listenerKey);
  }

  Future<void> seedSentHistoryMessages(
      String uid, String peerChannelId, int count) async {
    for (int i = 1; i <= count; i++) {
      final msg = WKMsg();
      msg.fromUID = uid;
      msg.channelID = peerChannelId;
      msg.channelType = WKChannelType.personal;
      msg.contentType = WkMessageContentType.text;
      msg.content = jsonEncode({'type': 1, 'content': '${uid}_hist_$i'});
      msg.messageID = '${uid}_mid_$i';
      msg.messageSeq = i;
      msg.orderSeq = i * 1000;
      msg.status = WKSendMsgResult.sendSuccess;
      msg.clientMsgNO = '${uid}_hist_no_$i';
      final seq = await WKIM.shared.messageManager.saveMsg(msg);
      expect(seq, i);
    }
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    connectivityState = ['wifi'];
    fakeNow = DateTime(2026, 1, 1, 12, 0, 0);
    onConnectivityChecked = null;
    WKIM.shared.connectionManager.nowProvider = () => fakeNow;
    WKIM.shared.connectionManager.checkNetworkInterval =
        const Duration(milliseconds: 10);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(connectivityChannel, (MethodCall call) async {
      if (call.method == 'check') {
        onConnectivityChecked?.call();
        return connectivityState;
      }
      return null;
    });

    mockSqflite = _MockSqfliteChannel();
    mockSqflite.install();

    server = _MockWKServer();
    await server.start();
  });

  tearDown(() async {
    WKIM.shared.connectionManager.disconnect(true);
    WKIM.shared.connectionManager.nowProvider = DateTime.now;
    WKIM.shared.connectionManager.checkNetworkInterval =
        const Duration(seconds: 1);
    WKIM.shared.messageManager.addOnUploadAttachmentListener((msg, back) {});
    // Let pending DB close finish before uninstalling mock sqflite channel.
    await WKDBHelper.shared.close();
    await server.close();
    mockSqflite.uninstall();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(connectivityChannel, null);
  });

  test(
      'Issue #59: logging out account A and logging in account B must not resend A pending messages or corrupt B history status',
      () async {
    // 1. Login B, prepare 8 sent history messages (clientSeq 1..8).
    await loginAccount('userB');
    await seedSentHistoryMessages('userB', 'peer_b', 8);
    final b7Before =
        await WKIM.shared.messageManager.getWithClientMsgNo('userB_hist_no_7');
    final b8Before =
        await WKIM.shared.messageManager.getWithClientMsgNo('userB_hist_no_8');
    expect(b7Before?.clientSeq, 7);
    expect(b7Before?.status, WKSendMsgResult.sendSuccess);
    expect(b8Before?.clientSeq, 8);
    expect(b8Before?.status, WKSendMsgResult.sendSuccess);

    WKIM.shared.connectionManager.disconnect(true);

    // 2. Login A, prepare 6 history messages, then send msg 7 without SENDACK.
    await loginAccount('userA');
    await seedSentHistoryMessages('userA', 'peer_a', 6);
    server.shouldAck = (_) => false;

    final aSentFuture = server.onSend.first;
    await WKIM.shared.messageManager.sendMessage(
      WKTextContent('secret from A'),
      WKChannel('peer_a', WKChannelType.personal),
    );
    final aSent = await aSentFuture.timeout(const Duration(seconds: 5));
    expect(aSent.connectionUid, 'userA');
    expect(aSent.clientSeq, 7);

    // 3. Logout A while msg 7 is still awaiting SENDACK, then login B.
    WKIM.shared.connectionManager.disconnect(true);
    server.recordedSends.clear();

    await loginAccount('userB');
    // Give any async _resendMsg() time to flush packets.
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // 4. B must NOT encode/resend A's pending SendPacket.
    expect(
      server.recordedSends.where((s) => s.clientMsgNO == aSent.clientMsgNO),
      isEmpty,
      reason: 'Account B should not resend account A pending message',
    );
    expect(server.recordedSends, isEmpty);

    // 5. Simulate continuous no-network for > 1 minute (8 offline ticks x 11s).
    int offlineTicks = 0;
    final offlineWindowDone = Completer<void>();
    onConnectivityChecked = () {
      if (connectivityState.contains('none')) {
        fakeNow = fakeNow.add(const Duration(seconds: 11));
        offlineTicks++;
        if (offlineTicks >= 8 && !offlineWindowDone.isCompleted) {
          offlineWindowDone.complete();
        }
      }
    };
    connectivityState = ['none'];
    await offlineWindowDone.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // B's history messages 7 and 8 must remain sendSuccess with intact fields.
    final b7After =
        await WKIM.shared.messageManager.getWithClientMsgNo('userB_hist_no_7');
    final b8After =
        await WKIM.shared.messageManager.getWithClientMsgNo('userB_hist_no_8');
    expect(b7After?.status, WKSendMsgResult.sendSuccess);
    expect(b7After?.messageID, 'userB_mid_7');
    expect(b7After?.content, jsonEncode({'type': 1, 'content': 'userB_hist_7'}));
    expect(b8After?.status, WKSendMsgResult.sendSuccess);

    // Verify account A's own pending message #7 was marked sendFail before A's DB closed.
    final aStore = mockSqflite.storeForUid('userA');
    final aRow7 = aStore.messages.firstWhere((row) => row['client_seq'] == 7);
    expect(aRow7['status'], WKSendMsgResult.sendFail);
  });

  test(
      'same-account offline timeout still marks that account pending message as sendFail',
      () async {
    await loginAccount('userA');
    server.shouldAck = (_) => false;

    final sendFuture = server.onSend.first;
    await WKIM.shared.messageManager.sendMessage(
      WKTextContent('will timeout offline'),
      WKChannel('peer_a', WKChannelType.personal),
    );
    final sent = await sendFuture.timeout(const Duration(seconds: 5));

    int offlineTicks = 0;
    final offlineWindowDone = Completer<void>();
    onConnectivityChecked = () {
      if (connectivityState.contains('none')) {
        fakeNow = fakeNow.add(const Duration(seconds: 11));
        offlineTicks++;
        if (offlineTicks >= 7 && !offlineWindowDone.isCompleted) {
          offlineWindowDone.complete();
        }
      }
    };
    connectivityState = ['none'];
    await offlineWindowDone.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final updated =
        await WKIM.shared.messageManager.getWithClientMsgNo(sent.clientMsgNO);
    expect(updated?.status, WKSendMsgResult.sendFail);
  });

  test(
      'logging out while offline resets network flag so next account can connect when network returns',
      () async {
    await loginAccount('userA');

    final noNetObserved = Completer<void>();
    WKIM.shared.connectionManager.addOnConnectionStatus('offline_logout_test',
        (status, reason, info) {
      if (status == WKConnectStatus.noNetwork && !noNetObserved.isCompleted) {
        noNetObserved.complete();
      }
    });
    connectivityState = ['none'];
    await noNetObserved.future.timeout(const Duration(seconds: 5));
    WKIM.shared.connectionManager
        .removeOnConnectionStatus('offline_logout_test');
    expect(WKIM.shared.connectionManager.isNetworkUnavailable, isTrue);

    // Logout A while offline, restore WiFi, and login B.
    WKIM.shared.connectionManager.disconnect(true);
    expect(WKIM.shared.connectionManager.isNetworkUnavailable, isFalse);
    connectivityState = ['wifi'];

    await loginAccount('userB');
    expect(WKIM.shared.options.uid, 'userB');
  });

  test(
      'updateMsgStatusFail and updateSendResult with mismatched clientMsgNO do not overwrite existing message',
      () async {
    await loginAccount('userB');
    await seedSentHistoryMessages('userB', 'peer_b', 7);

    await WKIM.shared.messageManager
        .updateMsgStatusFail(7, clientMsgNO: 'userA_other_msg_no');
    await WKIM.shared.messageManager.updateSendResult(
      '999999',
      7,
      999,
      WKSendMsgResult.sendFail,
      clientMsgNO: 'userA_other_msg_no',
    );

    final b7 =
        await WKIM.shared.messageManager.getWithClientMsgNo('userB_hist_no_7');
    expect(b7?.status, WKSendMsgResult.sendSuccess);
    expect(b7?.messageID, 'userB_mid_7');
    expect(b7?.messageSeq, 7);
  });

  test(
      'same-account temporary disconnect(false) and reconnect preserves message retry',
      () async {
    await loginAccount('userA');
    server.shouldAck = (_) => false;

    final firstSendFuture = server.onSend.first;
    await WKIM.shared.messageManager.sendMessage(
      WKTextContent('retry me after reconnect'),
      WKChannel('peer_a', WKChannelType.personal),
    );
    final firstSend = await firstSendFuture.timeout(const Duration(seconds: 5));
    expect(firstSend.connectionUid, 'userA');
    expect(firstSend.clientSeq, 1);

    // Temporary disconnect (not logout) and reconnect same account.
    WKIM.shared.connectionManager.disconnect(false);
    server.recordedSends.clear();
    server.shouldAck = (_) => true;

    final resendFuture = server.onSend.first;
    final syncDone = Completer<void>();
    WKIM.shared.connectionManager.addOnConnectionStatus('same_acct_reconn',
        (status, reason, info) {
      if (status == WKConnectStatus.syncCompleted && !syncDone.isCompleted) {
        syncDone.complete();
      }
    });
    WKIM.shared.connectionManager.connect();
    await syncDone.future.timeout(const Duration(seconds: 5));
    WKIM.shared.connectionManager.removeOnConnectionStatus('same_acct_reconn');

    final resent = await resendFuture.timeout(const Duration(seconds: 5));
    expect(resent.connectionUid, 'userA');
    expect(resent.clientMsgNO, firstSend.clientMsgNO);
    expect(resent.clientSeq, firstSend.clientSeq);

    // Wait briefly for SENDACK DB update.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final updated = await WKIM.shared.messageManager
        .getWithClientMsgNo(firstSend.clientMsgNO);
    expect(updated?.status, WKSendMsgResult.sendSuccess);
  });

  test(
      'direct setup() to account B without calling disconnect(true) clears A pending queue',
      () async {
    await loginAccount('userA');
    server.shouldAck = (_) => false;

    final aSendFuture = server.onSend.first;
    await WKIM.shared.messageManager.sendMessage(
      WKTextContent('direct switch leak'),
      WKChannel('peer_a', WKChannelType.personal),
    );
    final aSent = await aSendFuture.timeout(const Duration(seconds: 5));
    server.recordedSends.clear();

    // Switch directly to B via setup() without calling disconnect(true).
    await loginAccount('userB');
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(
      server.recordedSends.where((s) => s.clientMsgNO == aSent.clientMsgNO),
      isEmpty,
    );
  });

  test(
      'stale attachment upload callback from account A must not corrupt account B message or send on B connection',
      () async {
    // Prepare B with clientSeq = 1 sent successfully.
    await loginAccount('userB');
    await seedSentHistoryMessages('userB', 'peer_b', 1);
    WKIM.shared.connectionManager.disconnect(true);

    // Login A and send media messages whose upload callbacks complete AFTER switching to B.
    await loginAccount('userA');
    final pendingUploadCallbacks = <_PendingUpload>[];
    WKIM.shared.messageManager.addOnUploadAttachmentListener((wkMsg, back) {
      pendingUploadCallbacks.add(_PendingUpload(wkMsg, back));
    });

    await WKIM.shared.messageManager.sendMessage(
      WKImageContent(100, 100),
      WKChannel('peer_a', WKChannelType.personal),
    );
    await WKIM.shared.messageManager.sendMessage(
      WKImageContent(200, 200),
      WKChannel('peer_a', WKChannelType.personal),
    );
    expect(pendingUploadCallbacks.length, 2);
    expect(pendingUploadCallbacks[0].msg.clientSeq, 1);

    // Logout A and login B.
    WKIM.shared.connectionManager.disconnect(true);
    server.recordedSends.clear();
    await loginAccount('userB');

    // Fire A's failed upload callback (clientSeq=1) and successful upload callback (clientSeq=2).
    pendingUploadCallbacks[0].callback(false, pendingUploadCallbacks[0].msg);
    pendingUploadCallbacks[1].callback(true, pendingUploadCallbacks[1].msg);
    await Future<void>.delayed(const Duration(milliseconds: 200));

    // B's clientSeq=1 history message must remain sendSuccess.
    final b1 =
        await WKIM.shared.messageManager.getWithClientMsgNo('userB_hist_no_1');
    expect(b1?.status, WKSendMsgResult.sendSuccess);

    // B must NOT send A's uploaded image message.
    expect(server.recordedSends, isEmpty);
  });

  test(
      'kicked by server (DisconnectPacket) clears pending queue before account switch',
      () async {
    await loginAccount('userA');
    server.shouldAck = (_) => false;

    final aSendFuture = server.onSend.first;
    await WKIM.shared.messageManager.sendMessage(
      WKTextContent('before kicked'),
      WKChannel('peer_a', WKChannelType.personal),
    );
    await aSendFuture.timeout(const Duration(seconds: 5));

    final kicked = Completer<void>();
    WKIM.shared.connectionManager.addOnConnectionStatus('kick_test',
        (status, reason, info) {
      if (status == WKConnectStatus.kicked && !kicked.isCompleted) {
        kicked.complete();
      }
    });
    server.kickUid('userA');
    await kicked.future.timeout(const Duration(seconds: 5));
    WKIM.shared.connectionManager.removeOnConnectionStatus('kick_test');

    server.recordedSends.clear();
    await loginAccount('userB');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(server.recordedSends, isEmpty);
  });

  test('channel memory cache is cleared on logout when switching accounts',
      () async {
    await loginAccount('userA');
    final chA = WKChannel('shared_peer', WKChannelType.personal)
      ..channelRemark = 'A remark';
    WKIM.shared.channelManager.addOrUpdateChannel(chA);
    expect(
      (await WKIM.shared.channelManager
              .getChannel('shared_peer', WKChannelType.personal))
          ?.channelRemark,
      'A remark',
    );
    WKIM.shared.connectionManager.disconnect(true);

    await loginAccount('userB');
    // Seed B's DB directly for the same channel ID.
    await WKDBHelper.shared.getDB()!.insert(WKDBConst.tableChannel, {
      'channel_id': 'shared_peer',
      'channel_type': WKChannelType.personal,
      'channel_remark': 'B remark',
      'channel_name': 'Shared Peer',
    });

    final chB = await WKIM.shared.channelManager
        .getChannel('shared_peer', WKChannelType.personal);
    expect(chB?.channelRemark, 'B remark');
  });
}
