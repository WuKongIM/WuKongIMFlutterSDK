# Platform Support, Local Database (`WKDBHelper`), and Device Registration

## Desktop & Mobile Platform Database Dependencies

`wukongimfluttersdk` (`1.7.9`) declares `sqflite: ^2.4.1` and `shared_preferences: ^2.2.0` in `pubspec.yaml`. `WKDBHelper.shared.init()` opens a per-user SQLite file via `getDatabasesPath()` + `openDatabase(...)` and applies bundled SQL migrations from `packages/wukongimfluttersdk/assets/sql.txt` and `<version>.sql` (recording the highest applied schema version in `SharedPreferences` under `wk_max_sql_version_<uid>`).

| Platform | `sqflite` Support | Extra Setup Required |
| --- | --- | --- |
| **Android & iOS** | Built in via `sqflite` | None — works out of the box. |
| **macOS** | Built in via `sqflite` (`sqflite_darwin`) | None — `sqflite` natively supports macOS. |
| **Windows & Linux** | **Not built into default `sqflite`** | Add `sqflite_common_ffi` to your host app and initialize `databaseFactory = databaseFactoryFfi` **before** calling `WKIM.shared.setup(...)`. |
| **Web** | Unsupported (`sqflite` requires native SQLite) | Use `wukongimjssdk` or `easyjssdk` for browser targets. |

### Windows / Linux Desktop Initialization

```dart
import 'dart:io';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wukongimfluttersdk/common/options.dart';
import 'package:wukongimfluttersdk/wkim.dart';

Future<void> initWuKongDesktop(String uid, String token) async {
  if (Platform.isWindows || Platform.isLinux) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }

  final opts = Options.newDefault(uid, token);
  opts.deviceFlag = 2; // PC (app-configured; see below)
  await WKIM.shared.setup(opts);
}
```

## Local Database Naming & Data Sharing

- Each authenticated user gets a dedicated SQLite file named **`wk_<uid>.db`** inside `await getDatabasesPath()` (`p.join(databasesPath, 'wk_${WKIM.shared.options.uid}.db')`).
- **Can local data be shared across users or platforms?** **No.** Local SQLite files live inside the OS-private application directory and are isolated per `uid` and per device/OS installation. Switching accounts closes the previous DB on `disconnect(true)` (`WKDBHelper.shared.close()`) and opens `wk_<newUid>.db` on the next `WKIM.shared.setup(...)`. Cross-device history sync is handled by the WuKongIM server via `addOnSyncConversationListener` and `addOnSyncChannelMsgListener`.

## `deviceFlag` Is App-Configured (Not OS-Detected)

`WuKongIMFlutterSDK` **does not auto-detect the operating system** to choose `deviceFlag`:

- `Options.deviceFlag` defaults to `0` (`APP`).
- During `WKIM.shared.setup(opts)`, the SDK copies `deviceFlagApp = opts.deviceFlag` and transmits `connectPacket.deviceFlag = WKIM.shared.deviceFlagApp` in every `ConnectPacket`.
- Set `opts.deviceFlag` explicitly to match the `device_flag` provisioned by your trusted backend in `POST /user/token`:
  - `0` — Mobile App (`APP`, default)
  - `1` — Web (`WEB`)
  - `2` — Desktop (`PC`, recommended on Windows, macOS, and Linux)
- Use `Options.deviceFlag` instead of the deprecated `WKIM.shared.setDeviceFlag(...)`.

## Per-User UUID Device Registration Persistence

Before sending each `ConnectPacket`, `WKConnectionManager._sendConnectPacket()` calls `_getDeviceID()` (`lib/manager/connect_manager.dart`):

1. Looks up key **`"${wkUid}_device_id"`** in `SharedPreferences`.
2. If not found or empty, generates a random UUID v4 with hyphens removed (`const Uuid().v4().replaceAll('-', '')`) and persists it in `SharedPreferences` under `"${wkUid}_device_id"`.
3. Returns `"${deviceID}F"` as `ConnectPacket.deviceID`.

Cross-platform persistence behavior follows `shared_preferences`:
- **iOS / macOS**: Persisted in `NSUserDefaults` for the app container.
- **Android**: Persisted in app-private `SharedPreferences` XML.
- **Windows / Linux**: Persisted in the app-specific local storage file managed by `shared_preferences_windows` / `shared_preferences_linux`.
- The generated UUID remains stable per user across app restarts and reconnects, and resets only when app data is cleared or the app is uninstalled.
