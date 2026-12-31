import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'package:wukongimfluttersdk/db/const.dart';
import 'package:wukongimfluttersdk/db/message.dart';

import 'package:wukongimfluttersdk/db/wk_db_helper.dart';
import 'package:wukongimfluttersdk/entity/channel.dart';
import 'package:wukongimfluttersdk/entity/channel_member.dart';
import 'package:wukongimfluttersdk/entity/msg.dart';
import 'package:wukongimfluttersdk/proto/write_read.dart';
import 'package:wukongimfluttersdk/wkim.dart';
import 'package:wukongimfluttersdk/common/crypto_utils.dart';
import '../common/logs.dart';
import '../entity/conversation.dart';
import '../proto/packet.dart';
import '../proto/proto.dart';
import '../type/const.dart';

class _WKSocket {
  Socket? _socket; // 将 _socket 声明为可空类型
  bool _isListening = false;
  static _WKSocket? _instance;
  _WKSocket._internal(this._socket);

  factory _WKSocket.newSocket(Socket socket) {
    if (_instance != null) {
      // 销毁旧的 socket
      _instance!._destroySocket();
    }
    _instance = _WKSocket._internal(socket);
    return _instance!;
  }

  /// 内部方法：仅销毁 socket，不清除实例
  void _destroySocket() {
    _isListening = false;
    final socket = _socket;
    _socket = null;
    try {
      socket?.destroy();
    } catch (e) {
      Logs.debug('关闭socket错误: $e');
    }
  }

  void close() {
    _isListening = false;
    _instance = null;
    final socket = _socket;
    _socket = null;
    try {
      socket?.destroy();
    } catch (e) {
      Logs.debug('关闭socket错误: $e');
    }
  }

  Future<void> send(Uint8List data) async {
    try {
      final socket = _socket;
      if (socket != null && socket.remotePort > 0) {
        socket.add(data);
        await socket.flush();
      }
    } catch (e) {
      Logs.debug('发送消息错误$e');
    }
  }

  void listen(void Function(Uint8List data) onData, void Function() error) {
    if (!_isListening && _socket != null) {
      _socket!.listen(onData, onError: (err) {
        Logs.debug('socket断开了${err.toString()}');
      }, onDone: () {
        // close(); // 关闭和重置 Socket 连接
        // error();
      });
      _isListening = true;
    }
  }
}

class WKConnectionManager {
  WKConnectionManager._privateConstructor();
  static final WKConnectionManager _instance =
      WKConnectionManager._privateConstructor();
  static WKConnectionManager get shared => _instance;
  // bool _isLogout = false;
  bool isDisconnection = false;
  bool isReconnection = false;
  bool isNetworkUnavailable = false;
  final int reconnMilliseconds = 1500;
  Timer? heartTimer;
  Timer? checkNetworkTimer;
  final heartIntervalSecond = const Duration(seconds: 60);
  final checkNetworkSecond = const Duration(seconds: 1);
  @visibleForTesting
  Duration checkNetworkInterval = const Duration(seconds: 1);
  @visibleForTesting
  DateTime Function() nowProvider = DateTime.now;
  int unReceivePongCount = 0;
  int _accountSessionId = 0;
  int _connectGeneration = 0;
  final LinkedHashMap<int, SendingMsg> _sendingMsgMap = LinkedHashMap();
  HashMap<String, Function(int, int?, ConnectionInfo?)>? _connectionListenerMap;
  _WKSocket? _socket;
  ConnectivityResult? lastConnectivityResult;
  final Connectivity _connectivity = Connectivity();

  int get accountSessionId => _accountSessionId;

  bool isActiveAccountSession(String uid, int sessionId) {
    final currentUid = WKIM.shared.options.uid ?? '';
    return currentUid.isNotEmpty &&
        currentUid == uid &&
        sessionId == _accountSessionId;
  }

  bool _isActiveConnectionAttempt(int sessionId, int generation) {
    return !isDisconnection &&
        sessionId == _accountSessionId &&
        generation == _connectGeneration;
  }

  bool _isCurrentAccountSendingMsg(SendingMsg sendingMsg) {
    final currentUid = WKIM.shared.options.uid ?? '';
    if (currentUid.isEmpty) {
      return false;
    }
    if (sendingMsg.sessionId != _accountSessionId) {
      return false;
    }
    if (sendingMsg.uid.isNotEmpty && sendingMsg.uid != currentUid) {
      return false;
    }
    return true;
  }

  addOnConnectionStatus(String key, Function(int, int?, ConnectionInfo?) back) {
    _connectionListenerMap ??= HashMap();
    _connectionListenerMap![key] = back;
  }

  removeOnConnectionStatus(String key) {
    if (_connectionListenerMap != null) {
      _connectionListenerMap!.remove(key);
    }
  }

  setConnectionStatus(int status, {int? reasoncode, ConnectionInfo? info}) {
    if (_connectionListenerMap != null) {
      _connectionListenerMap!.forEach((key, back) {
        back(status, reasoncode, info);
      });
    }
  }

  connect() {
    var addr = WKIM.shared.options.addr;
    if ((addr == null || addr == "") && WKIM.shared.options.getAddr == null) {
      Logs.info("没有配置addr！");
      return;
    }
    if (WKIM.shared.options.uid == "" ||
        WKIM.shared.options.uid == null ||
        WKIM.shared.options.token == "" ||
        WKIM.shared.options.token == null) {
      Logs.error("没有初始化uid或token");
      return;
    }
    if (isNetworkUnavailable) {
      return;
    }
    disconnect(false);
    isDisconnection = false;
    final sessionId = _accountSessionId;
    final connectGeneration = ++_connectGeneration;
    if (WKIM.shared.options.getAddr != null) {
      WKIM.shared.options.getAddr!((String addr) {
        if (!_isActiveConnectionAttempt(sessionId, connectGeneration)) {
          return;
        }
        _socketConnect(addr, sessionId, connectGeneration);
      });
    } else {
      _socketConnect(addr!, sessionId, connectGeneration);
    }
  }

  disconnect(bool isLogout) {
    isDisconnection = true;
    _connectGeneration++;
    _closeAll();
    if (isLogout) {
      // _isLogout = true;
      _accountSessionId++;
      _sendingMsgMap.clear();
      isReconnection = false;
      isNetworkUnavailable = false;
      lastConnectivityResult = null;
      WKIM.shared.options.uid = '';
      WKIM.shared.options.token = '';
      WKIM.shared.messageManager.stopCheckMsgNeedUploadTimer();
      WKIM.shared.channelManager.clearCache();
      WKDBHelper.shared.close(
        beforeClose: (db) => MessageDB.shared.updateSendingMsgFailOnDB(db),
      );
    }
    WKIM.shared.connectionManager.setConnectionStatus(WKConnectStatus.fail);
  }

  _socketConnect(String addr, int sessionId, int connectGeneration) {
    Logs.info("连接地址--->$addr");
    if (addr == '') {
      _connectFail('连接地址为空', sessionId, connectGeneration);
      return;
    }
    var addrs = addr.split(":");
    var host = addrs[0];
    var port = addrs[1];
    try {
      setConnectionStatus(WKConnectStatus.connecting);
      Socket.connect(host, int.parse(port), timeout: const Duration(seconds: 5))
          .then((socket) {
        if (!_isActiveConnectionAttempt(sessionId, connectGeneration)) {
          try {
            socket.destroy();
          } catch (_) {}
          return;
        }
        _socket = _WKSocket.newSocket(socket);
        _connectSuccess(sessionId, connectGeneration);
      }).catchError((err) {
        if (!_isActiveConnectionAttempt(sessionId, connectGeneration)) {
          return;
        }
        _connectFail(err, sessionId, connectGeneration);
      });
    } catch (e) {
      Logs.error(e.toString());
    }
  }

  // socket 连接成功
  _connectSuccess(int sessionId, int connectGeneration) {
    // 监听消息
    _socket?.listen((Uint8List data) {
      if (!_isActiveConnectionAttempt(sessionId, connectGeneration)) {
        return;
      }
      _cutDatas(data);
      // _decodePacket(data);
    }, () {
      if (isDisconnection ||
          !_isActiveConnectionAttempt(sessionId, connectGeneration)) {
        Logs.debug("登出了");
        return;
      }
      //  isReconnection = true;
      Future.delayed(Duration(milliseconds: reconnMilliseconds), () {
        if (!_isActiveConnectionAttempt(sessionId, connectGeneration)) {
          return;
        }
        connect();
      });
    });
    // 发送连接包
    _sendConnectPacket(sessionId, connectGeneration);
  }

  _connectFail(error, int sessionId, int connectGeneration) {
    // _socket?.close();
    Future.delayed(Duration(milliseconds: reconnMilliseconds), () {
      if (!_isActiveConnectionAttempt(sessionId, connectGeneration)) {
        return;
      }
      connect();
    });
  }

  testCutData(Uint8List data) {
    _cutDatas(data);
  }

  Uint8List? _cacheData;
  _cutDatas(Uint8List data) {
    if (_cacheData == null || _cacheData!.isEmpty) {
      _cacheData = data;
    } else {
      // 上次存在未解析完的消息
      Uint8List temp = Uint8List(_cacheData!.length + data.length);
      for (var i = 0; i < _cacheData!.length; i++) {
        temp[i] = _cacheData![i];
      }
      for (var i = 0; i < data.length; i++) {
        temp[i + _cacheData!.length] = data[i];
      }
      _cacheData = temp;
    }
    Uint8List lastMsgBytes = _cacheData!;
    int readLength = 0;
    while (lastMsgBytes.isNotEmpty && readLength != lastMsgBytes.length) {
      readLength = lastMsgBytes.length;
      ReadData readData = ReadData(lastMsgBytes);
      var b = readData.readUint8();
      var packetType = b >> 4;
      if (PacketType.values[(b >> 4)] == PacketType.pong) {
        Logs.debug('pong');
        unReceivePongCount = 0;
        Uint8List bytes = lastMsgBytes.sublist(1, lastMsgBytes.length);
        _cacheData = lastMsgBytes = bytes;
      } else {
        if (packetType < 10) {
          if (lastMsgBytes.length < 5) {
            _cacheData = lastMsgBytes;
            break;
          }
          int remainingLength = readData.readVariableLength();
          if (remainingLength == -1) {
            //剩余长度被分包
            _cacheData = lastMsgBytes;
            break;
          }
          if (remainingLength > 1 << 21) {
            _cacheData = null;
            break;
          }
          List<int> bytes = encodeVariableLength(remainingLength);

          if (remainingLength + 1 + bytes.length > lastMsgBytes.length) {
            //半包情况
            _cacheData = lastMsgBytes;
          } else {
            Uint8List msg =
                lastMsgBytes.sublist(0, remainingLength + 1 + bytes.length);
            _decodePacket(msg);
            Uint8List temps =
                lastMsgBytes.sublist(msg.length, lastMsgBytes.length);
            _cacheData = lastMsgBytes = temps;
          }
        } else {
          _cacheData = null;
          // 数据包错误，重连
          connect();
          break;
        }
      }
    }
  }

  _decodePacket(Uint8List data) {
    var packet = WKIM.shared.options.proto.decode(data);
    Logs.debug('解码出包->$packet');
    unReceivePongCount = 0;
    if (packet.header.packetType == PacketType.connack) {
      var connackPacket = packet as ConnackPacket;
      if (connackPacket.reasonCode == 1) {
        Logs.debug('连接成功！');
        WKIM.shared.options.protoVersion = connackPacket.serviceProtoVersion;
        CryptoUtils.setServerKeyAndSalt(
            connackPacket.serverKey, connackPacket.salt);
        setConnectionStatus(WKConnectStatus.success,
            reasoncode: connackPacket.reasonCode,
            info: ConnectionInfo(connackPacket.nodeId));
        // Future.delayed(Duration(seconds: 1), () {

        // });
        try {
          final syncSessionId = _accountSessionId;
          final syncGeneration = _connectGeneration;
          WKIM.shared.conversationManager.setSyncConversation(() {
            if (!_isActiveConnectionAttempt(syncSessionId, syncGeneration)) {
              return;
            }
            setConnectionStatus(WKConnectStatus.syncCompleted);
            _resendMsg();
          });
        } catch (e) {
          Logs.error(e.toString());
        }

        _startHeartTimer();
        _startCheckNetworkTimer();
      } else {
        setConnectionStatus(WKConnectStatus.fail,
            reasoncode: connackPacket.reasonCode);
        Logs.debug('连接失败！错误->${connackPacket.reasonCode}');
      }
    } else if (packet.header.packetType == PacketType.recv) {
      Logs.debug('收到消息');
      var recvPacket = packet as RecvPacket;
      _verifyRecvMsg(recvPacket);
      if (!recvPacket.header.noPersist) {
        _sendReceAckPacket(
            recvPacket.messageID, recvPacket.messageSeq, recvPacket.header);
      }
    } else if (packet.header.packetType == PacketType.sendack) {
      var sendack = packet as SendAckPacket;
      Logs.debug('发送结果：${sendack.reasonCode}');
      final sendingMsg = _sendingMsgMap[sendack.clientSeq];
      if (sendingMsg != null) {
        if (!_isCurrentAccountSendingMsg(sendingMsg)) {
          sendingMsg.isCanResend = false;
          _removeSendingMsg();
          return;
        }
        sendingMsg.isCanResend = false;
      }
      WKIM.shared.messageManager.updateSendResult(
        sendack.messageID,
        sendack.clientSeq,
        sendack.messageSeq,
        sendack.reasonCode,
        clientMsgNO: sendingMsg?.sendPacket.clientMsgNO,
      );
    } else if (packet.header.packetType == PacketType.disconnect) {
      disconnect(true);
      // _closeAll();
      setConnectionStatus(WKConnectStatus.kicked);
    } else if (packet.header.packetType == PacketType.pong) {
      Logs.info('pong...');
    }
  }

  _closeAll() {
    // _isLogout = true;
    // WKIM.shared.options.uid = '';
    // WKIM.shared.options.token = '';
    // WKIM.shared.messageManager.updateSendingMsgFail();
    _stopCheckNetworkTimer();
    _stopHeartTimer();
    _cacheData = null;
    unReceivePongCount = 0;
    if (_socket != null) {
      _socket!.close();
      _socket = null;
    }

    // WKDBHelper.shared.close();
  }

  _sendReceAckPacket(BigInt messageID, int messageSeq, PacketHeader header) {
    RecvAckPacket ackPacket = RecvAckPacket();
    ackPacket.header.noPersist = header.noPersist;
    ackPacket.header.syncOnce = header.syncOnce;
    ackPacket.header.showUnread = header.showUnread;
    ackPacket.messageID = messageID;
    ackPacket.messageSeq = messageSeq;
    _sendPacket(ackPacket);
  }

  _sendConnectPacket(int sessionId, int connectGeneration) async {
    final uid = WKIM.shared.options.uid ?? '';
    final token = WKIM.shared.options.token ?? '';
    if (uid.isEmpty || token.isEmpty) {
      return;
    }
    CryptoUtils.init();
    var deviceID = await _getDeviceID(uid);
    if (!_isActiveConnectionAttempt(sessionId, connectGeneration)) {
      return;
    }
    var connectPacket = ConnectPacket(
        uid: uid,
        token: token,
        version: WKIM.shared.options.protoVersion,
        clientKey: base64Encode(CryptoUtils.dhPublicKey!),
        deviceID: deviceID,
        clientTimestamp: nowProvider().millisecondsSinceEpoch);
    connectPacket.deviceFlag = WKIM.shared.deviceFlagApp;
    _sendPacket(connectPacket);
  }

  _sendPacket(Packet packet) async {
    var data = WKIM.shared.options.proto.encode(packet);
    if (!isReconnection) {
      await _socket?.send(data);
    }
  }

  _startCheckNetworkTimer() {
    _stopCheckNetworkTimer();
    final sessionId = _accountSessionId;
    final connectGeneration = _connectGeneration;
    checkNetworkTimer = Timer.periodic(checkNetworkInterval, (timer) {
      if (!_isActiveConnectionAttempt(sessionId, connectGeneration)) {
        _stopCheckNetworkTimer();
        return;
      }
      var connectivityResult = _connectivity.checkConnectivity();
      connectivityResult.then((value) {
        if (!_isActiveConnectionAttempt(sessionId, connectGeneration)) {
          return;
        }
        /**
         * 经过查阅 connectivity_plus 官方文档和源码确认：                                                                                                   
          checkConnectivity() 返回的 List<ConnectivityResult> 中，ConnectivityResult.none 只会单独出现，不会和其他连接类型（如 wifi、mobile）混合在同一个列表中。官方文档原文：               
          "The returned list is never empty. In case of no connectivity, the list contains a single element of [ConnectivityResult.none]. Note also that this is the only case where
          ConnectivityResult.none is present."
          参考链接：
          - https://pub.dev/documentation/connectivity_plus_platform_interface/latest/connectivity_plus_platform_interface/ConnectivityResult.html
          - https://github.com/fluttercommunity/plus_plugins/blob/main/packages/connectivity_plus/connectivity_plus/lib/connectivity_plus.dart
          所以 value.contains(ConnectivityResult.none) 在真机上的判断是可靠的，不会出现混合值误触发的情况。
          如果你是在模拟器上遇到反复触发"网络断开了"的问题，这通常是模拟器本身网络状态不稳定导致的，建议在真机上验证一下。
        */
        if (value.contains(ConnectivityResult.none)) {
          isReconnection = true;
          isNetworkUnavailable = true;
          Logs.debug('网络断开了');
          _checkSedingMsg();
          setConnectionStatus(WKConnectStatus.noNetwork);
          lastConnectivityResult = ConnectivityResult.none;
        } else {
          isNetworkUnavailable = false;
          if (lastConnectivityResult != null &&
              !value.contains(lastConnectivityResult)) {
            isReconnection = true;
          }
          if (isReconnection) {
            isReconnection = false;
            connect();
          }
        }
        if (value.isNotEmpty) {
          lastConnectivityResult = value[0];
        }
      });
    });
  }

  _stopCheckNetworkTimer() {
    // if (_connectivitySubscription != null) {
    // _connectivitySubscription?.cancel();
    // }
    if (checkNetworkTimer != null) {
      checkNetworkTimer!.cancel();
      checkNetworkTimer = null;
    }
  }

  _startHeartTimer() {
    _stopHeartTimer();
    final sessionId = _accountSessionId;
    final connectGeneration = _connectGeneration;
    heartTimer = Timer.periodic(heartIntervalSecond, (timer) {
      if (!_isActiveConnectionAttempt(sessionId, connectGeneration)) {
        _stopHeartTimer();
        return;
      }
      if (unReceivePongCount > 0) {
        Logs.debug('心跳包未收到pong，重连中...');
        isReconnection = false;
        connect();
        return;
      }
      Logs.info('ping...');
      unReceivePongCount++;
      _sendPacket(PingPacket());
    });
  }

  _stopHeartTimer() {
    if (heartTimer != null) {
      heartTimer!.cancel();
      heartTimer = null;
    }
  }

  sendMessage(WKMsg wkMsg) {
    final currentUid = WKIM.shared.options.uid ?? '';
    if (currentUid.isEmpty) {
      Logs.debug('当前未登录，忽略发送消息：${wkMsg.clientMsgNO}');
      return;
    }
    if (wkMsg.fromUID.isNotEmpty && wkMsg.fromUID != currentUid) {
      Logs.debug(
          '账号已切换，忽略旧账号消息发送：from=${wkMsg.fromUID}, current=$currentUid');
      return;
    }
    SendPacket packet = SendPacket();
    packet.setting = wkMsg.setting;
    packet.header.noPersist = wkMsg.header.noPersist;
    packet.header.showUnread = wkMsg.header.redDot;
    packet.header.syncOnce = wkMsg.header.syncOnce;
    packet.channelID = wkMsg.channelID;
    packet.channelType = wkMsg.channelType;
    packet.clientSeq = wkMsg.clientSeq;
    packet.clientMsgNO = wkMsg.clientMsgNO;
    packet.topic = wkMsg.topicID;
    packet.expire = wkMsg.expireTime;
    packet.payload = wkMsg.content;
    _addSendingMsg(packet, uid: currentUid, sessionId: _accountSessionId);
    _sendPacket(packet);
  }

  _verifyRecvMsg(RecvPacket recvMsg) {
    StringBuffer sb = StringBuffer();
    sb.writeAll([
      recvMsg.messageID,
      recvMsg.messageSeq,
      recvMsg.clientMsgNO,
      recvMsg.messageTime,
      recvMsg.fromUID,
      recvMsg.channelID,
      recvMsg.channelType,
      recvMsg.payload
    ]);
    var encryptContent = sb.toString();
    var result = CryptoUtils.aesEncrypt(encryptContent);
    String localMsgKey = CryptoUtils.generateMD5(result);
    if (recvMsg.msgKey != localMsgKey) {
      Logs.error('非法消息-->期望msgKey：$localMsgKey，实际msgKey：${recvMsg.msgKey}');
      return;
    } else {
      recvMsg.payload = CryptoUtils.aesDecrypt(recvMsg.payload);
      Logs.debug(recvMsg.toString());
      _saveRecvMsg(recvMsg);
    }
  }

  _saveRecvMsg(RecvPacket recvMsg) async {
    WKMsg msg = WKMsg();
    msg.header.redDot = recvMsg.header.showUnread;
    msg.header.noPersist = recvMsg.header.noPersist;
    msg.header.syncOnce = recvMsg.header.syncOnce;
    msg.setting = recvMsg.setting;
    msg.channelType = recvMsg.channelType;
    msg.channelID = recvMsg.channelID;
    msg.content = recvMsg.payload;
    msg.messageID = recvMsg.messageID.toString();
    msg.messageSeq = recvMsg.messageSeq;
    msg.timestamp = recvMsg.messageTime;
    msg.fromUID = recvMsg.fromUID;
    msg.clientMsgNO = recvMsg.clientMsgNO;
    msg.expireTime = recvMsg.expire;
    if (msg.expireTime > 0) {
      msg.expireTimestamp = msg.expireTime + msg.timestamp;
    }
    msg.status = WKSendMsgResult.sendSuccess;
    msg.topicID = recvMsg.topic;
    msg.orderSeq = await WKIM.shared.messageManager
        .getMessageOrderSeq(msg.messageSeq, msg.channelID, msg.channelType);
    dynamic contentJson = jsonDecode(msg.content);
    msg.contentType = WKDBConst.readInt(contentJson, 'type');
    msg.isDeleted = _isDeletedMsg(contentJson);
    msg.messageContent = WKIM.shared.messageManager
        .getMessageModel(msg.contentType, contentJson);
    WKChannel? fromChannel = await WKIM.shared.channelManager
        .getChannel(msg.fromUID, WKChannelType.personal);
    if (fromChannel != null) {
      msg.setFrom(fromChannel);
    }
    if (msg.channelType == WKChannelType.group) {
      WKChannelMember? memberChannel = await WKIM.shared.channelMemberManager
          .getMember(msg.channelID, WKChannelType.group, msg.fromUID);
      if (memberChannel != null) {
        msg.setMemberOfFrom(memberChannel);
      }
    }
    WKIM.shared.messageManager.parsingMsg(msg);
    if (msg.isDeleted == 0 &&
        !msg.header.noPersist &&
        msg.contentType != WkMessageContentType.insideMsg) {
      int row = await WKIM.shared.messageManager.saveMsg(msg);
      msg.clientSeq = row;
      WKUIConversationMsg? uiMsg = await WKIM.shared.conversationManager
          .saveWithWKMsg(msg, msg.header.redDot ? 1 : 0);
      if (uiMsg != null) {
        List<WKUIConversationMsg> list = [];
        list.add(uiMsg);
        WKIM.shared.conversationManager.setRefreshUIMsgs(list);
      }
    } else {
      Logs.debug(
          '消息不能存库:is_deleted=${msg.isDeleted},no_persist=${msg.header.noPersist},content_type:${msg.contentType}');
    }
    if (msg.contentType != WkMessageContentType.insideMsg) {
      List<WKMsg> list = [];
      list.add(msg);
      WKIM.shared.messageManager.pushNewMsg(list);
    }
  }

  int _isDeletedMsg(dynamic jsonObject) {
    int isDelete = 0;
    if (jsonObject != null) {
      var visibles = jsonObject['visibles'];
      if (visibles != null && visibles is List) {
        bool isIncludeLoginUser = false;
        for (int i = 0, size = visibles.length; i < size; i++) {
          if (visibles[i] == WKIM.shared.options.uid) {
            isIncludeLoginUser = true;
            break;
          }
        }
        isDelete = isIncludeLoginUser ? 0 : 1;
      }
    }
    return isDelete;
  }

  _resendMsg() async {
    _removeSendingMsg();
    if (_sendingMsgMap.isEmpty) {
      return;
    }
    final sessionId = _accountSessionId;
    final pendingList = List<SendingMsg>.from(_sendingMsgMap.values);
    for (var sendingMsg in pendingList) {
      if (sessionId != _accountSessionId || isDisconnection) {
        break;
      }
      if (!sendingMsg.isCanResend || !_isCurrentAccountSendingMsg(sendingMsg)) {
        sendingMsg.isCanResend = false;
        continue;
      }
      Logs.debug("重发消息：${sendingMsg.sendPacket.clientSeq}");
      await _sendPacket(sendingMsg.sendPacket);
    }
    _removeSendingMsg();
  }

  _addSendingMsg(SendPacket sendPacket,
      {required String uid, required int sessionId}) {
    _removeSendingMsg();
    _sendingMsgMap[sendPacket.clientSeq] = SendingMsg(
      sendPacket,
      uid: uid,
      sessionId: sessionId,
      now: nowProvider(),
    );
  }

  _removeSendingMsg() {
    if (_sendingMsgMap.isNotEmpty) {
      List<int> ids = [];
      _sendingMsgMap.forEach((key, sendingMsg) {
        if (!sendingMsg.isCanResend) {
          ids.add(key);
        }
      });
      if (ids.isNotEmpty) {
        for (var i = 0; i < ids.length; i++) {
          _sendingMsgMap.remove(ids[i]);
        }
      }
    }
  }

  _checkSedingMsg() {
    if (_sendingMsgMap.isNotEmpty) {
      final entries = _sendingMsgMap.entries.toList();
      for (var entry in entries) {
        var key = entry.key;
        var wkSendingMsg = entry.value;
        if (!_isCurrentAccountSendingMsg(wkSendingMsg)) {
          wkSendingMsg.isCanResend = false;
          continue;
        }
        if (wkSendingMsg.sendCount == 5 && wkSendingMsg.isCanResend) {
          WKIM.shared.messageManager.updateMsgStatusFail(
            key,
            clientMsgNO: wkSendingMsg.sendPacket.clientMsgNO,
          );
          wkSendingMsg.isCanResend = false;
        } else if (wkSendingMsg.isCanResend) {
          var nowTime = (nowProvider().millisecondsSinceEpoch / 1000).truncate();
          if (nowTime - wkSendingMsg.sendTime > 10) {
            wkSendingMsg.sendTime = nowTime;
            wkSendingMsg.sendCount++;
            _sendingMsgMap[key] = wkSendingMsg;
            _sendPacket(wkSendingMsg.sendPacket);
            Logs.debug("消息发送失败，尝试重发中...");
          }
        }
      }

      _removeSendingMsg();
    }
  }
}

Future<String> _getDeviceID(String wkUid) async {
  SharedPreferences preferences = await SharedPreferences.getInstance();
  String key = "${wkUid}_device_id";
  var deviceID = preferences.getString(key);
  if (deviceID == null || deviceID == "") {
    deviceID = const Uuid().v4().toString().replaceAll("-", "");
    preferences.setString(key, deviceID);
  }
  return "${deviceID}F";
}

class SendingMsg {
  SendPacket sendPacket;
  String uid;
  int sessionId;
  int sendCount = 0;
  int sendTime = 0;
  bool isCanResend = true;
  SendingMsg(
    this.sendPacket, {
    this.uid = '',
    this.sessionId = 0,
    DateTime? now,
  }) {
    sendTime =
        ((now ?? DateTime.now()).millisecondsSinceEpoch / 1000).truncate();
  }
}

class ConnectionInfo {
  int nodeId;
  ConnectionInfo(this.nodeId);
}
