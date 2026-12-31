# History Query Synchronization & Callback Requirements

`WuKongIMFlutterSDK` stores messages locally in SQLite (`MessageDB`) and delegates server history retrieval to your application via a registered sync callback.

## Method Signatures

```dart
// 1. Register the remote history sync callback (required for server synchronization)
WKIM.shared.messageManager.addOnSyncChannelMsgListener(
  (
    String channelID,
    int channelType,
    int startMessageSeq,
    int endMessageSeq,
    int limit,
    int pullMode,
    Function(WKSyncChannelMsg?) back,
  ) {
    // Call your trusted backend (which proxies WuKongIM POST /channel/messagesync)
  },
);

// 2. Query local SQLite history and automatically trigger server sync on gaps
WKIM.shared.messageManager.getOrSyncHistoryMessages(
  String channelId,
  int channelType,
  int oldestOrderSeq, // Pass 0 when entering a chat for the newest page
  bool contain,       // Whether to include oldestOrderSeq in results
  int pullMode,       // 0 = pull older messages (down), 1 = pull newer messages (up)
  int limit,          // Page size
  int aroundMsgOrderSeq, // Pass 0 for normal paging, or a target orderSeq to jump around it
  Function(List<WKMsg>) iGetOrSyncHistoryMsgBack,
  Function() syncBack, // Invoked once when remote server synchronization begins
);
```

## Does Server History Synchronization Require a Registered Callback?

**Yes.** `WKMessageManager` does not make HTTP requests directly to WuKongIM. To synchronize missing or older messages from your server:

1. You **must** register a callback with `WKIM.shared.messageManager.addOnSyncChannelMsgListener(...)` during app initialization.
2. If no callback is registered when a gap or under-filled page is detected, `WKMessageManager.setSyncChannelMsgListener(...)` logs an error (`未提供同步频道消息事件`), passes `null` back, and `getOrSyncHistoryMessages` immediately returns only whatever rows already exist in local SQLite.
3. Keep WuKongIM HTTP API (`:5001` `POST /channel/messagesync`) inside your **trusted backend (BFF)**; your Flutter callback calls your authenticated app backend and maps the JSON response (reading `message_idstr` as a string) into `WKSyncChannelMsg`.

## How `getOrSyncHistoryMessages` Interacts with `addOnSyncChannelMsgListener`

1. **Local SQLite query first**: `MessageDB.shared.getOrSyncHistoryMessages(...)` queries local SQLite via `getMessages(...)` using `order_seq` (`messageSeq * 1000` for committed messages, or `maxOrderSeq + 1` for local unsent messages).
2. **Continuity & gap detection**:
   - **Cross-page gap**: Checks whether `oldestMsgSeq - maxMessageSeq > 1` (`pullMode == 0`) or `minMessageSeq - oldestMsgSeq > 1` (`pullMode == 1`).
   - **Intra-page gap**: Scans adjacent messages in the local page for `next.messageSeq - current.messageSeq > 1`, excluding rows already marked `is_deleted = 1` via `getDeletedCount(...)`.
   - **Under-filled page**: If `tempList.length < limit` (and `minMessageSeq != 1`), schedules a remote sync for the missing boundary.
3. **Bounded remote fetch**:
   - When remote sync is needed, `syncBack()` is invoked on the first sync attempt (`requestCount == 0`), allowing the UI to display a loading indicator.
   - `WKIM.shared.messageManager.setSyncChannelMsgListener(...)` invokes your registered `addOnSyncChannelMsgListener` callback with the computed `(channelID, channelType, startMessageSeq, endMessageSeq, limit, pullMode, back)`.
   - Up to `5` remote sync attempts are allowed per `getOrSyncHistoryMessages` call (`requestCount < 5`). If `oldestMsgSeq == 0` or the server returns fewer than `limit` messages, `requestCount` is set to `5` so the next re-query terminates cleanly.

## How Callback Results Are Saved

When your callback calls `back(WKSyncChannelMsg? result)`:

1. If `result != null && result.messages != null`, `WKMessageManager._saveSyncChannelMSGs(result.messages!)` automatically converts each `WKSyncMsg` into `WKMsg` and persists three tables in local SQLite before invoking the continuation:
   - **Message extras** (`MessageDB.shared.insertMsgExtras`): edits, revokes, read/unread counts, and `extra_version`.
   - **Messages** (`MessageDB.shared.insertMsgList`): inserts/updates message rows while deduplicating `clientMsgNO`.
   - **Reactions** (`ReactionDB.shared.insertOrUpdateReactionList`): inserts/updates message reactions.
2. Once persistence completes, `MessageDB.shared.getOrSyncHistoryMessages(...)` re-runs the local query and delivers the final merged, ordered `List<WKMsg>` to `iGetOrSyncHistoryMsgBack`.
3. If your callback passes `null` (for example on a network failure), `requestCount` resets to `0` and `iGetOrSyncHistoryMsgBack` receives the local SQLite `list` already loaded.

## Complete Example

```dart
import 'package:wukongimfluttersdk/entity/msg.dart';
import 'package:wukongimfluttersdk/type/const.dart';
import 'package:wukongimfluttersdk/wkim.dart';

void registerHistorySyncCallback() {
  WKIM.shared.messageManager.addOnSyncChannelMsgListener((
    String channelID,
    int channelType,
    int startMessageSeq,
    int endMessageSeq,
    int limit,
    int pullMode,
    Function(WKSyncChannelMsg?) back,
  ) async {
    try {
      // Call your trusted backend endpoint (which proxies POST /channel/messagesync)
      final WKSyncChannelMsg synced = await myBackendApi.syncChannelMessages(
        channelId: channelID,
        channelType: channelType,
        startMessageSeq: startMessageSeq,
        endMessageSeq: endMessageSeq,
        limit: limit,
        pullMode: pullMode,
      );
      back(synced);
    } catch (_) {
      back(null);
    }
  });
}

void loadChatHistory({
  required String channelId,
  required int channelType,
  int oldestOrderSeq = 0,
}) {
  WKIM.shared.messageManager.getOrSyncHistoryMessages(
    channelId,
    channelType,
    oldestOrderSeq,
    false, // contain
    0,     // pullMode: 0 = older messages, 1 = newer messages
    20,    // limit
    0,     // aroundMsgOrderSeq
    (List<WKMsg> messages) {
      // Render local + newly synced messages
    },
    () {
      // Optional: show loading spinner while remote sync runs
    },
  );
}
```
