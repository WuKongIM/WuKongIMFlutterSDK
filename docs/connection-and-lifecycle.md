# Connection Management, Heartbeat Timer, and App Lifecycle

## Automatic Heartbeat Timer & 60-Second Interval

You do **not** manually start the heartbeat timer. Inside `WKConnectionManager._decodePacket(...)` (`lib/manager/connect_manager.dart`), immediately after the server returns a `ConnackPacket` with `reasonCode == 1` (`WKConnectStatus.success`):

1. The SDK emits `WKConnectStatus.success` (with `ConnectionInfo(nodeId)`).
2. Triggers conversation sync (`conversationManager.setSyncConversation(...)`), emitting `WKConnectStatus.syncCompleted` and resending queued outgoing messages (`_resendMsg()`).
3. Automatically starts two internal periodic timers:
   - **`_startHeartTimer()`**: runs every **`60` seconds** (`heartIntervalSecond = const Duration(seconds: 60)`).
   - **`_startCheckNetworkTimer()`**: polls `connectivity_plus` every **`1` second** (`checkNetworkSecond = const Duration(seconds: 1)`) to detect network loss (`WKConnectStatus.noNetwork`) and trigger reconnect when connectivity returns or switches interfaces.

## PING / PONG Handling & Reconnect Behavior

- On each 60-second heartbeat tick:
  - If `unReceivePongCount > 0` (the previous `PingPacket` did not receive a response within 60 seconds), the SDK immediately triggers a reconnect (`isReconnection = false; connect();`).
  - Otherwise, it increments `unReceivePongCount++` and sends `PingPacket()`.
- Whenever a `PacketType.pong` frame arrives in `_cutDatas(...)` (or any valid packet is decoded in `_decodePacket(...)`), `unReceivePongCount` is reset to `0`.
- Calling `WKIM.shared.connectionManager.disconnect(isLogout)` calls `_closeAll()`, which cancels both `heartTimer` and `checkNetworkTimer`, closes the TCP socket, and emits `WKConnectStatus.fail`.
  - `disconnect(false)`: disconnects without clearing `uid`, `token`, or the local SQLite DB (intended for app backgrounding or temporary pause).
  - `disconnect(true)`: full logout — clears `options.uid` and `options.token`, marks in-flight sending messages as failed, and closes `WKDBHelper.shared`.

## Background & Foreground Lifecycle Handling

`WKConnectionManager` does **not** automatically subscribe to Flutter's `WidgetsBindingObserver` or `SystemChannels.lifecycle`. To avoid stale OS-suspended sockets and ensure clean status transitions on mobile platforms, connect app lifecycle transitions in your host app (as demonstrated in `example/lib/ui_main.dart`):

```dart
import 'package:flutter/widgets.dart';
import 'package:wukongimfluttersdk/type/const.dart';
import 'package:wukongimfluttersdk/wkim.dart';

class WuKongLifecycleObserver with WidgetsBindingObserver {
  void start() => WidgetsBinding.instance.addObserver(this);
  void stop() => WidgetsBinding.instance.removeObserver(this);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      // Backgrounded: close TCP socket & stop timers, keep uid/token/DB intact.
      // Emits WKConnectStatus.fail (0).
      WKIM.shared.connectionManager.disconnect(false);
    } else if (state == AppLifecycleState.resumed) {
      // Foregrounded: reconnect -> WKConnectStatus.connecting (4) ->
      // WKConnectStatus.success (1) -> sync -> WKConnectStatus.syncCompleted (6),
      // automatically restarting the 60s heartbeat timer and resending pending msgs.
      WKIM.shared.connectionManager.connect();
    }
  }
}
```

### `WKConnectStatus` Reference

| Constant | Value | Meaning |
| --- | --- | --- |
| `WKConnectStatus.fail` | `0` | Disconnected (including manual `disconnect(false)` on backgrounding) or auth/connection failure |
| `WKConnectStatus.success` | `1` | `CONNACK` succeeded (`reasonCode == 1`); 60s heartbeat & network timers active |
| `WKConnectStatus.kicked` | `2` | Kicked by server (`PacketType.disconnect`, e.g., another device logged in with same `deviceFlag`) |
| `WKConnectStatus.syncMsg` | `3` | Synchronizing offline messages/conversations |
| `WKConnectStatus.connecting` | `4` | TCP socket connecting or reconnecting |
| `WKConnectStatus.noNetwork` | `5` | `connectivity_plus` reported `ConnectivityResult.none` |
| `WKConnectStatus.syncCompleted` | `6` | Post-connect conversation sync finished |
