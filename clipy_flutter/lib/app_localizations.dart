import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum AppLanguage {
  zh('zh', '中文'),
  en('en', 'English');

  const AppLanguage(this.code, this.displayName);

  final String code;
  final String displayName;

  static AppLanguage fromCode(String? code) {
    return AppLanguage.values.firstWhere(
      (language) => language.code == code,
      orElse: () => systemDefault,
    );
  }

  static AppLanguage get systemDefault {
    return PlatformDispatcher.instance.locale.languageCode == 'zh'
        ? AppLanguage.zh
        : AppLanguage.en;
  }
}

class AppLanguageController extends ChangeNotifier {
  AppLanguageController._();

  static final instance = AppLanguageController._();
  static const _prefsKey = 'appLanguage';

  AppLanguage _language = AppLanguage.systemDefault;

  AppLanguage get language => _language;
  AppStrings get strings => AppStrings(_language);
  Locale get locale => _language == AppLanguage.zh
      ? const Locale('zh', 'CN')
      : const Locale('en', 'US');

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    _language = AppLanguage.fromCode(prefs.getString(_prefsKey));
  }

  Future<void> setLanguage(AppLanguage language) async {
    if (_language == language) return;
    _language = language;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, language.code);
    notifyListeners();
  }
}

extension AppStringsContext on BuildContext {
  AppStrings get l10n => AppLanguageController.instance.strings;
}

class AppStrings {
  AppStrings(this.language);

  final AppLanguage language;

  String get historySource => _t('来源', 'Source');
  String get historyCopiedAt => _t('复制时间', 'Copied at');

  String get syncStart => _t('开启同步', 'Enable sync');
  String get syncStarting => _t('正在开启同步…', 'Starting sync…');
  String get syncStopping => _t('正在关闭同步…', 'Stopping sync…');
  String get syncStopHint => _t('点击关闭同步', 'Tap to turn off sync');
  String get syncLanConnected => _t('局域网已连通', 'Connected over LAN');
  String get syncMixedConnected =>
      _t('局域网与中继均已连通', 'Connected over LAN and relay');
  String get syncRelayConnected => _t('当前在中继下', 'Syncing over relay');
  String get syncRelayConnecting => _t('正在连接中继中', 'Connecting to relay');
  String get syncRelayReady =>
      _t('中继已连接，等待设备上线', 'Relay ready · waiting for devices');
  String get syncRelayAccessDenied => _t(
    '中继访问被拒绝，请检查服务器密码或设备身份',
    'Relay access denied; check server password or device identity',
  );
  String get syncRelayRetrying =>
      _t('中继连接断开，正在重试', 'Relay disconnected · retrying');
  String get syncSearching => _t('正在查找局域网设备', 'Searching for LAN devices');
  String get syncWaiting =>
      _t('局域网尚未连通，等待设备连接', 'LAN not connected · waiting for devices');
  String get syncLanFirst =>
      _t('局域网优先，不可用时自动使用公网中继', 'LAN first, with Internet relay fallback');

  String get internetRelay => _t('公网中继', 'Internet relay');
  String get appTitle => 'Clipy';
  String get languageLabel => _t('语言', 'Language');
  String get history => _t('历史记录', 'History');
  String get preferences => _t('偏好设置', 'Preferences');
  String get settings => _t('设置', 'Settings');
  String get status => _t('状态', 'Status');
  String get permissions => _t('权限', 'Permissions');
  String get advancedFeatures => _t('高级功能', 'Advanced');
  String get syncEnabled => _t('局域网同步', 'LAN Sync');
  String get connectedMac => _t('已连接 Mac', 'Connected Mac');
  String get notConnected => _t('未连接', 'Not Connected');
  String get enabled => _t('已启用', 'Enabled');
  String get disabled => _t('已停用', 'Disabled');
  String get permissionNotificationListener =>
      _t('通知监听', 'Notification Listener');
  String get permissionPostNotifications => _t('通知权限', 'Post Notifications');
  String get granted => _t('已授权', 'Granted');
  String get notGranted => _t('未授权', 'Not Granted');
  String get grant => _t('授权', 'Grant');
  String get openAppSettings => _t('打开设置', 'Open Settings');
  String get refreshPermissions => _t('刷新权限状态', 'Refresh Permissions');
  String get notificationListenerIssueTitle =>
      _t('通知同步异常', 'Notification Sync Issue');
  String get notificationListenerPermissionDenied => _t(
    '未授予通知监听权限，无法同步系统通知。请重新授权 Clipy Android。',
    'Notification listener permission is missing. Re-authorize Clipy Android to sync notifications.',
  );
  String get notificationListenerNotConnected => _t(
    '通知监听服务未连接（小米等机型常见）。可先点「重新授权」自动重连；若仍失败，请到系统设置关闭再打开 Clipy 的通知使用权，并允许自启动。',
    'Notification listener disconnected (common on Xiaomi). Tap Re-authorize to force reconnect; if that fails, toggle notification access OFF/ON and allow autostart.',
  );
  String get notificationListenerNotReceiving => _t(
    '手机上有通知但长时间未同步到数据。请重新授权通知监听权限。',
    'Notifications are present on the phone but none have been synced recently. Re-authorize notification access.',
  );
  String get notificationListenerBatteryOptimization => _t(
    '系统省电策略可能已限制后台通知监听。请允许 Clipy Android 后台运行（电池优化白名单）以保证持续同步。',
    'Battery optimization may be killing the background notification listener. Allow Clipy Android to run unrestricted to keep syncing.',
  );
  String get requestBatteryOptimizationExemption =>
      _t('允许后台运行', 'Allow Background');
  String get reauthorizeNotificationListener => _t('重新授权', 'Re-authorize');
  String get notificationListenerRecovered =>
      _t('通知监听已恢复', 'Notification listener recovered');
  String get notificationListenerStillUnavailable => _t(
    '通知监听仍未恢复，请在系统设置中手动开启',
    'Notification listener is still unavailable. Enable it manually in system settings.',
  );
  String get showAdvancedFeatures => _t('显示高级功能', 'Show Advanced Features');
  String get clearHistory => _t('清空历史记录', 'Clear History');
  String get fileTransfer => _t('文件传输', 'File transfer');
  String get screenshotOptions => _t('截图选项…', 'Screenshot options…');
  String get screenshotDelay => _t('延时', 'Delay');
  String get screenshotNoDelay => _t('不延时', 'No delay');
  String screenshotDelaySeconds(int seconds) =>
      _t('$seconds 秒', '$seconds seconds');
  String get screenshotDelayHint =>
      _t('延时期间可在托盘菜单取消截图。', 'Cancel a delayed capture from the tray menu.');
  String get screenshot => _t('截图', 'Screenshot');
  String get screenshotRegion => _t('区域截图', 'Capture Region');
  String get screenshotWindow => _t('窗口截图', 'Capture Window');
  String get screenshotFullscreen => _t('全屏截图', 'Capture Display');
  String get screenshotSaved =>
      _t('截图已复制并保存到历史', 'Screenshot copied and saved to history');
  String get screenshotCopyFailed => _t(
    '截图已保存到历史，但复制到剪贴板失败',
    'Screenshot saved to history, but clipboard copy failed',
  );
  String get screenshotFailed => _t(
    '截图失败，请重试或选择其他窗口',
    'Screenshot failed; retry or choose another window',
  );
  String get appLogs => _t('应用日志', 'App Logs');
  String get clearLogs => _t('清空日志', 'Clear Logs');
  String get clearLogsConfirm => _t(
    '删除本机全部运行日志？此操作无法撤销。',
    'Delete all runtime logs on this device? This cannot be undone.',
  );
  String get logsCopied => _t('日志已复制到剪贴板', 'Logs copied to clipboard');
  String get copyAll => _t('复制全部', 'Copy All');
  String get noLogs => _t('暂无日志。', 'No logs recorded yet.');
  String get noClipboardHistory => _t('暂无剪贴板历史', 'No clipboard history yet');
  String historyRange(int start, int end) =>
      _t('历史 $start-$end', 'History $start-$end');
  String sourceAndDate(String? source, String date) =>
      '${source ?? unknown} • $date';
  String get unknown => _t('未知', 'Unknown');
  String get copiedToClipboard => _t('已复制到剪贴板', 'Copied to clipboard');
  String get cancel => _t('取消', 'Cancel');
  String get save => _t('保存', 'Save');
  String get editShortcut => _t('修改快捷键', 'Edit shortcut');
  String get pressShortcut =>
      _t('按下新的快捷键，Esc 取消', 'Press a shortcut, Esc to cancel');
  String get invalidShortcut => _t(
    '请使用修饰键加字母、数字或 F1–F12；Win+V 为系统快捷键',
    'Use a modifier with a letter, number or F1–F12; Win+V is reserved',
  );
  String get shortcutConflict => _t(
    '快捷键已被占用，原快捷键保持不变',
    'Shortcut is in use; the previous shortcut remains active',
  );
  String get windowsShortcuts => _t('全局快捷键', 'Global shortcuts');
  String get shortcutUnavailable =>
      _t('不可用，可能已被其他应用占用', 'Unavailable; another application may use it');
  String get shortcutActive => _t('已启用', 'Active');
  String get fileSaved => _t('文件已保存', 'File saved');
  String get saveAs => _t('另存为', 'Save as');
  String get delete => _t('删除', 'Delete');
  String get historyLimit => _t('历史数量', 'History Limit');
  String keepRecentItems(int count) =>
      _t('保留最近 $count 条', 'Keep the most recent $count items');
  String get excludedApps =>
      _t('排除的应用（Bundle ID，每行一个）', 'Excluded Apps (bundle IDs, one per line)');
  String get windowsExcludedApps =>
      _t('排除的应用（程序名，每行一个）', 'Excluded apps (executable names, one per line)');
  String get saveExcludedApps => _t('保存排除应用', 'Save Excluded Apps');
  String get enableLanSync => _t('启用局域网同步', 'Enable LAN Sync');
  String get myIPAddress => _t('本机 IP', 'My IP');
  String get syncPort => _t('同步端口', 'Sync Port');
  String get authorizedDevicesComma =>
      _t('授权设备（用逗号分隔）', 'Authorized Devices (comma separated)');
  String get about => _t('关于', 'About');
  String receivedFile(String fileName) =>
      _t('已接收文件：$fileName', 'Received file: $fileName');
  String get view => _t('查看', 'View');
  String get openFolder => _t('打开文件夹', 'Open folder');
  String couldNotOpenFolder(Object error) =>
      _t('无法打开文件夹：$error', 'Could not open folder: $error');
  String get fileNotFound =>
      _t('文件不存在或已被删除', 'File not found or already deleted');
  String get noFileManager => _t('未找到可用的文件管理器', 'No file manager available');
  String get clipyHistory => _t('Clipy 历史', 'Clipy History');
  String get receivedFiles => _t('已接收文件', 'Received Files');
  String get viewLogs => _t('查看日志', 'View Logs');
  String receiving(String fileName) =>
      _t('正在接收：$fileName', 'Receiving: $fileName');
  String sending(String fileName) => _t('正在发送：$fileName', 'Sending: $fileName');
  String get deviceNameForSync => _t('设备名称（用于同步）', 'Device Name (for Sync)');
  String get enterDeviceName => _t('输入设备名称', 'Enter device name');
  String get deviceNameUpdated =>
      _t('设备名称已更新，同步已重启', 'Device name updated and sync restarted');
  String get syncPairingSecret => _t('同步配对密钥', 'Sync Pairing Secret');
  String get syncPairingSecretHint => _t(
    '同一组设备必须使用完全相同的配对密钥。可点「生成配对码」，或用相机扫描 Mac 偏好设置里的二维码导入。',
    'Every device in a group must use the exact same secret. Tap Generate, or scan the QR code in the Mac preferences with your camera.',
  );
  String get syncPairingRequired => _t(
    '尚未配对：同步已暂停。请在「连接设置」中输入或生成配对密钥。',
    'Not paired: sync is paused. Enter or generate a pairing secret in Connection Settings.',
  );
  String get syncPairingGenerate => _t('生成配对码', 'Generate Code');
  String get syncPairingLinkTitle => _t('导入配对密钥？', 'Import pairing secret?');
  String syncPairingLinkMessage(String device) => _t(
    '将使用「$device」提供的配对密钥替换本机密钥，并把它加入手动设备。只有在你刚扫描了自己设备上的二维码时才继续。',
    'This replaces this device\'s pairing secret with the one from "$device" and adds it as a manual device. Only continue if you just scanned the QR code on your own device.',
  );
  String get syncPairingLinkApplied => _t('已导入配对密钥', 'Pairing secret imported');
  String get syncPairingImport => _t('导入', 'Import');
  String get syncDiagnosticsTitle => _t('同步诊断', 'Sync Diagnostics');
  String get syncDiagnosticsSubtitle => _t(
    '连接状态、待发送队列、最近 ACK 与错误',
    'Connection, pending queue, last ACK and errors',
  );
  String get syncDiagnosticsHint => _t(
    '记录仅保存在内存中，App 进程重启后清空。',
    'Kept in memory only; cleared when the app process restarts.',
  );
  String get syncDiagnosticsEmpty => _t('暂无设备记录', 'No devices recorded yet');
  String get syncDiagnosticsReset => _t('清空记录', 'Clear records');
  String syncDiagnosticsPending(int count) =>
      _t('待发送 $count', '$count pending');
  String get syncDiagnosticsLastSent => _t('最近发送', 'Last sent');
  String get syncDiagnosticsLastAck => _t('最近 ACK', 'Last ACK');
  String get syncDiagnosticsLastReceived => _t('最近接收', 'Last received');
  String get syncDiagnosticsSessionUp => _t('连接于', 'Connected');
  String get syncDiagnosticsSessionDown => _t('断开于', 'Disconnected');
  String get syncDiagnosticsLastError => _t('最近错误', 'Last error');
  String get syncDiagnosticsNotAuthorized => _t('未授权', 'Not authorized');
  String get syncDiagnosticsOnline => _t('在线', 'Online');
  String get syncDiagnosticsOffline => _t('离线', 'Offline');
  String syncDiagnosticsSecondsAgo(int n) => _t('$n 秒前', '${n}s ago');
  String syncDiagnosticsMinutesAgo(int n) => _t('$n 分钟前', '${n}m ago');
  String syncDiagnosticsHoursAgo(int n) => _t('$n 小时前', '${n}h ago');
  String get syncPairingSecretUpdated =>
      _t('配对密钥已更新，同步已重启', 'Pairing secret updated and sync restarted');
  String get deviceSyncSettings => _t('自动同步设置', 'Automatic sync settings');
  String get authorizedDevices => _t('授权设备', 'Authorized Devices');
  String get syncTargetsSummary => _t(
    '选择每台设备接收的内容，也可以只发送一次文本或文件。',
    'Choose what each device receives, or send a text or file just once.',
  );
  String get syncTargetsHint => _t(
    '分别勾选要向哪些设备同步剪贴板 / 通知。只需本机授权即可发送，对方无需勾选也能接收。设备列表「发送文本 / 发送文件」连本机授权也不需要。',
    'Choose which devices receive clipboard and/or notifications. Authorization is one-sided: authorize on this device to send; the peer can receive without authorizing you. Device-list Send Text / Send File needs no authorization at all.',
  );
  String get syncClipboardToDevice => _t('同步剪贴板', 'Sync clipboard');
  String get syncNotificationsToDevice => _t('同步通知', 'Sync notifications');
  String get offlineAuthorizedDevices =>
      _t('离线已授权设备（可删除）', 'Offline authorized devices (tap to remove)');
  String get deviceOnline => _t('在线', 'Online');
  String get deviceOffline => _t('离线', 'Offline');
  String get syncLocalNameHint => _t(
    '本机名称：%s，设备 ID：%s…。勾选后即向该设备推送对应内容，对方无需勾选即可接收。',
    'Device: %s (ID: %s…). Check a capability to push; they can receive without checking you.',
  );
  String syncLocalNameHintFor(String displayName, String peerIdShort) =>
      syncLocalNameHint
          .replaceFirst('%s', displayName)
          .replaceFirst('%s', peerIdShort);
  String get lanDevices => _t('局域网设备', 'Devices on Network');
  String get sendFile => _t('发送文件…', 'Send File…');
  String get sharedFiles => _t('分享至 Clipy', 'Share to Clipy');
  String get closeShare => _t('完成', 'Done');
  String get sharedTextHint => _t(
    '选择设备，将以下内容作为文本发送。',
    'Choose a device to send the following content as text.',
  );
  String get sharedFilesHint => _t(
    '确认文件并选择接收设备。仅在点击发送后传输。',
    'Review the files and choose a device. Transfer starts only when you tap Send.',
  );
  String get shareNoDevices => _t(
    '暂无设备。请确认接收端已开启同步且连接同一 Wi-Fi，然后点击刷新。也可在局域网设备页添加 IP。',
    'No devices yet. Enable sync on the receiving device, use the same Wi-Fi, then tap Refresh. You can also add an IP in Devices.',
  );
  String get shareSyncDisabled => _t(
    '本机局域网同步未开启。请在下方局域网设备页开启后返回，分享内容会保留。',
    'LAN sync is off on this device. Enable it in Devices below, then return. Your shared content will stay available.',
  );
  String get shareImportFailed => _t(
    '部分文件无法读取。请先下载到本机，再重新分享并允许读取。',
    'Some files could not be read. Download them locally, then share again with read access.',
  );
  String shareImportError(String code) => switch (code) {
    'tooLarge' => _t(
      '部分文件超过单文件 1 GiB 上限，请选择较小文件。',
      'Some files exceed the 1 GiB per-file limit. Choose smaller files.',
    ),
    'storageFull' => _t(
      '临时存储空间不足，请关闭其它分享或释放手机空间后重试。',
      'Not enough temporary storage. Close other shares or free space and retry.',
    ),
    'tooMany' => _t('每次最多分享 32 个文件。', 'Share up to 32 files at a time.'),
    'busy' => _t(
      '待处理分享过多，请先完成或关闭其它分享。',
      'Too many pending shares. Finish or close another share first.',
    ),
    _ => shareImportFailed,
  };
  String get sendText => _t('发送文本…', 'Send Text…');
  String sendTextTo(String deviceName) =>
      _t('发送文本到 $deviceName', 'Send text to $deviceName');
  String get enterTextToSend => _t('输入要发送的文本', 'Enter text to send');
  String get send => _t('发送', 'Send');
  String textSentTo(String deviceName) =>
      _t('文本已发送至 $deviceName', 'Text sent to $deviceName');
  String fileSentTo(String deviceName) =>
      _t('已发送至 $deviceName', 'Sent to $deviceName');
  String get textDeliveryUnconfirmed => _t(
    '未收到对方的接收确认，请检查网络及两端版本；待发送文本可能稍后送达',
    'No receipt from the other device. Check network and app versions; queued text may arrive later',
  );
  String get sendFailed => _t(
    '发送失败，目标设备可能离线或网络异常',
    'Send failed. The target device may be offline or the network is unstable',
  );
  String get noDevicesFound => _t('未发现设备', 'No devices found');
  String get sameWifiHint =>
      _t('请确认其他设备连接到同一个 Wi-Fi', 'Ensure other devices are on the same WiFi');
  String get appVersionLabel => _t('版本', 'Version');
  String get refreshDevices => _t('刷新设备', 'Refresh Devices');
  String discoveryScanning(int completed, int total, int found) => total == 0
      ? _t('正在准备搜索…', 'Preparing discovery…')
      : _t(
          '正在搜索 $completed/$total · 已发现 $found 台设备',
          'Scanning $completed/$total · $found devices found',
        );
  String discoveryFinished(int found) => found == 0
      ? _t(
          '搜索完成，未发现设备。请确认两端已开启同步并连接同一 Wi-Fi。',
          'Search complete. No devices found. Enable sync on both devices and use the same Wi-Fi.',
        )
      : _t('搜索完成，已发现 $found 台设备', 'Search complete: $found devices found');
  String get refreshingDevices => _t('正在刷新…', 'Refreshing…');
  String get devicesRefreshed => _t('已刷新局域网设备', 'LAN devices refreshed');
  String get appRuntimeLogs =>
      _t('用于排查问题的应用运行日志', 'App runtime logs for troubleshooting');
  String get noFilesReceived => _t('暂无已接收文件', 'No files received yet');
  String fromSender(String senderName) =>
      _t('来自：$senderName', 'From: $senderName');

  // Notification Sync
  String get notificationSync => _t('通知同步', 'Notification Sync');
  String get enableNotificationSync => _t('启用通知同步', 'Enable Notification Sync');
  String get notificationPermissionRequired =>
      _t('需要通知监听权限', 'Notification listener permission required');
  String get grantPermission => _t('去授权', 'Grant Permission');
  String get syncNotificationsFrom =>
      _t('同步以下应用的通知', 'Sync notifications from these apps');
  String get syncThisApp => _t('同步此应用', 'Sync this app');
  String get stopSyncingThisApp => _t('停止同步此应用', 'Stop syncing this app');
  String get collectThisApp => _t('收集此应用', 'Collect this app');
  String get stopCollectingThisApp => _t('停止收集此应用', 'Stop collecting this app');
  String get appCollectDisabled => _t('未收集', 'Not collecting');
  String get appSyncEnabled => _t('已开启同步', 'Sync enabled');
  String get appSyncDisabled => _t('未同步', 'Not syncing');
  String get noAppsAvailable => _t('暂无可用应用', 'No apps available');
  String get phoneNotifications => _t('手机通知', 'Phone Notifications');
  String get noNotifications => _t('暂无通知', 'No notifications');
  String get clearAllNotifications => _t('清空通知', 'Clear Notifications');
  String get notificationSettings => _t('通知设置', 'Notification Settings');
  String get dismissOnPhone => _t('在手机上清除', 'Dismiss on Phone');
  String get notificationArchivedBadge => _t('历史', 'History');
  String get notificationListenerPermission =>
      _t('通知监听权限', 'Notification Listener Permission');
  String get permissionGranted => _t('已授权', 'Permission Granted');
  String get permissionNotGranted => _t('未授权', 'Not Granted');
  String notificationFrom(String appName) => _t('来自 $appName', 'From $appName');
  String get searchApps => _t('搜索应用...', 'Search apps...');
  String get selectedAppsCount => _t('已选择应用', 'Selected apps');
  String get notificationHistory => _t('通知历史', 'Notification History');
  String get noNotificationHistory =>
      _t('暂无通知历史记录', 'No notification history yet');
  String get clearNotificationHistory =>
      _t('清空通知历史', 'Clear Notification History');
  String get clearNotificationHistoryConfirm =>
      _t('确定要清空所有通知历史吗？', 'Clear all notification history?');
  String get openNotificationSettings =>
      _t('打开系统通知设置', 'Open System Notification Settings');
  String get permissionGuide => _t(
    '授权后才能监听手机通知并同步到其他设备',
    'Grant permission to listen for and sync phone notifications',
  );
  String notificationsCount(int count) =>
      _t('$count 条通知', '$count notifications');
  String get selectAll => _t('全选', 'Select All');
  String get deselectAll => _t('全部取消', 'Deselect All');
  String get userApps => _t('用户应用', 'User Apps');
  String get systemApps => _t('系统应用', 'System Apps');
  String appCount(int count) => _t('$count 个应用', '$count apps');

  // Notification Sync - two-layer filtering
  String get collect => _t('收集', 'Collect');
  String get sync => _t('同步', 'Sync');
  String get collectAll => _t('收集全部', 'Collect All');
  String get syncAll => _t('同步全部', 'Sync All');
  String get syncing => _t('正在同步', 'Syncing');
  String get paused => _t('已暂停', 'Paused');
  String get syncedSection => _t('可同步', 'Syncable');
  String get collectedSection => _t('可收集', 'Collected');
  String get notCollectedSection => _t('不可收集', 'Not Collected');

  String get clearAll => _t('清空', 'Clear All');
  String get copyContent => _t('复制内容', 'Copy Content');

  // Sync diagnostics card
  String get syncDiagnostics => _t('同步诊断', 'Sync Diagnostics');
  String get diagPeerId => _t('设备 ID', 'Peer ID');
  String get diagServerStatus => _t('服务状态', 'Server');
  String get diagRunning => _t('运行中', 'Running');
  String get diagStopped => _t('已停止', 'Stopped');
  String get diagAuthorizedTargets =>
      _t('已授权剪贴板目标', 'Authorized clipboard targets');
  String get diagConnectedPeers => _t('已连接设备', 'Connected peers');
  String get diagSyncOff => _t('局域网同步未开启', 'LAN sync is off');
  String get diagServerNotBound =>
      _t('服务端口未绑定，请尝试重启同步', 'Server socket not bound — try restarting sync');
  String get diagNoPairingSecret => _t(
    '未设置配对密钥（两端都留空可工作，但只要一端设了密钥就会全部失败）',
    'No pairing secret set (both empty works, but if one side sets a secret all sync fails silently)',
  );
  String get diagNoAuthTargets => _t(
    '未授权任何剪贴板目标——请在上方勾选设备，否则历史不会被投递',
    'No authorized clipboard target — check a device above or history will never be delivered',
  );
  String get diagNoConnection => _t(
    '暂无设备连接，请确认对端已开启同步且在同一局域网',
    'No device connected — make sure the peer has sync on and is on the same LAN',
  );
  String get diagAllGood => _t('同步状态正常', 'Sync looks healthy');

  // Timer home-screen widget
  String get homeWidgetSection => _t('桌面小部件', 'Home-Screen Widget');
  String get timerWidgetTitle => _t('计时部件', 'Timer Widget');
  String get timerWidgetDesc => _t(
    '最长 23:59:59 的桌面倒计时。点击读数打开时、分、秒滚轮，随时开始或暂停。',
    'A home-screen countdown up to 23:59:59. Tap the readout to set hours, minutes and seconds, then start or pause.',
  );
  String get addToHomeScreen => _t('添加到桌面', 'Add to Home Screen');
  String get timerWidgetPinRequested =>
      _t('已请求添加，请在桌面弹窗中确认', 'Pin requested — confirm on the home screen');
  String get timerWidgetPinFailed => _t(
    '无法自动添加：请长按桌面空白处 → 小部件 → Clipy Android 手动添加',
    'Could not pin automatically: long-press an empty area of the home screen → Widgets → Clipy Android',
  );
  String get timerWidgetAdded => _t('已添加到桌面', 'Added to home screen');

  // Mobile design and interaction.
  String get devices => _t('设备', 'Devices');
  String get notifications => _t('通知', 'Notifications');
  String get historyTagline =>
      _t('复制过的，随时找回来。', 'Everything you copied. Within reach.');
  String get iosHistoryTagline => _t(
    '点按粘贴导入文字，或查看其他设备同步的内容。',
    'Tap Paste to import text, or browse items synced from your devices.',
  );
  String get iosConnectionHint => _t(
    '允许本地网络访问，并保持 Clipy 在前台进行同步或文件传输。返回应用后会自动重连。',
    'Allow Local Network access and keep Clipy open to sync or transfer files. Reconnects automatically when you return.',
  );
  String get remoteNotificationIntro => _t(
    '查看 Android 设备共享的通知。',
    'View notifications shared by your Android devices.',
  );
  String get devicesTagline =>
      _t('让内容，在设备之间流动。', 'Your devices. Working together.');
  String get settingsTagline =>
      _t('按你的习惯，使用 Clipy。', 'Make Clipy feel like yours.');
  String get pinQuickPanel => _t('固定面板', 'Pin panel');
  String get unpinQuickPanel => _t('取消固定', 'Unpin panel');
  String get pasteUnavailable => _t(
    '已复制，但无法切回原窗口粘贴',
    'Copied, but could not paste into the original window',
  );
  String historyCharacterCount(int count) =>
      _t('$count 字', '$count characters');
  String get openMainWindow => _t('打开主窗口', 'Open main window');
  String get closeQuickPanel => _t('收起面板', 'Hide panel');
  String get quickTools => _t('快捷工具', 'Quick tools');
  String get quickRegion => _t('区域截图', 'Region');
  String get quickWindow => _t('窗口', 'Window');
  String get quickDisplay => _t('全屏', 'Display');
  String get quickDelay => _t('延时', 'Delay');
  String get quickSendFile => _t('发送文件', 'Send file');
  String get quickSendFileHint =>
      _t('在设备页选择设备并发送文件', 'Choose a device and send a file');
  String quickDelayedRegion(int seconds) =>
      _t('$seconds 秒后区域截图', 'Capture region in $seconds s');
  String screenshotShortcutHint(String shortcut) =>
      _t('截图 $shortcut', 'Screenshot $shortcut');
  String devicesOnline(int count) => _t('$count 台设备在线', '$count online');
  String get noDevicesOnline => _t('暂无设备在线', 'No devices online');
  String get openFullHistory => _t('打开完整历史', 'Open full history');
  String get searchNotifications => _t('搜索通知', 'Search notifications');
  String get searchHistory => _t('搜索内容或来源应用', 'Search content or source app');
  String get allItems => _t('全部', 'All');
  String get textItems => _t('文本', 'Text');
  String get linkItems => _t('链接', 'Links');
  String get fileItems => _t('文件', 'Files');
  String get imageItems => _t('图片', 'Images');
  String get filter => _t('筛选', 'Filter');
  String get windowsQuickPanel => _t('托盘快速面板', 'Tray quick panel');
  String get general => _t('常规', 'General');
  String get today => _t('今天', 'Today');
  String get yesterday => _t('昨天', 'Yesterday');
  String get older => _t('更早', 'Earlier');
  String get nothingFound => _t('没有匹配的内容', 'No matches yet');
  String get changeSearchHint =>
      _t('换个关键词，或试试其他类型。', 'Try another keyword or a different filter.');
  String get historyEmptyHint => _t(
    '在 Clipy 打开时复制文字，或从已连接的设备同步内容，历史会出现在这里。',
    'Copy text while Clipy is open, or sync it from a connected device. Your history appears here.',
  );
  String get iosHistoryEmptyHint => _t(
    '点击上方的系统粘贴按钮导入文字，或在前台从已连接的设备同步内容。',
    'Use the Paste button above to import text, or sync from a connected device while Clipy is open.',
  );
  String get loadFailed => _t('暂时无法加载', 'Could not load content');
  String get retryHint =>
      _t('请重试。已有内容会保留。', 'Try again. Your saved content is still there.');
  String get retry => _t('重试', 'Try again');
  String get clearSearch => _t('清除搜索', 'Clear search');
  String get clearHistoryConfirm => _t(
    '这会删除本机的全部剪贴板历史，无法撤销。',
    'This permanently deletes all clipboard history on this device.',
  );
  String get historyCleared => _t('历史记录已清空', 'History cleared');
  String get operationFailed =>
      _t('操作未完成，请重试', 'Could not complete the action. Try again.');
  String get tapToCopy => _t('点击复制 · 长按查看', 'Tap to copy · Hold to preview');
  String get preview => _t('查看内容', 'Preview');
  String get localNetwork => _t('局域网连接', 'Local connection');
  String get syncReady => _t('同步已开启', 'Sync is on');
  String get syncPaused => _t('同步已关闭', 'Sync is off');
  String get connectionHint => _t(
    '开启局域网同步并刷新设备列表，即可主动发送或开启自动共享。',
    'Enable LAN sync and refresh devices to send directly or turn on automatic sharing.',
  );
  String get connectionSettings => _t('连接设置', 'Connection settings');
  String get advancedConnection => _t('高级连接设置', 'Advanced connection');
  String get deviceIdentity => _t('本机信息', 'This device');
  String get appearance => _t('外观', 'Appearance');
  String get systemTheme => _t('跟随系统', 'System');
  String get lightTheme => _t('浅色', 'Light');
  String get darkTheme => _t('深色', 'Dark');
  String get personalize => _t('个性化', 'Personalize');
  String get toolsAndSupport => _t('工具与支持', 'Tools & support');
  String get aboutClipy => _t(
    '连接 Mac 与 Android 的剪贴板工具。',
    'A clipboard companion for Mac and Android.',
  );
  String get invalidPort =>
      _t('请输入 1–65535 之间的端口', 'Enter a port between 1 and 65535');
  String get portUpdated => _t('同步端口已更新', 'Sync port updated');
  String get nameRequired => _t('请输入设备名称', 'Enter a device name');
  String get addDevice => _t('添加设备', 'Add device');
  String get add => _t('添加', 'Add');
  String get ipAddress => _t('IP 地址', 'IP address');
  String get invalidIP => _t('请输入合法 IPv4 地址', 'Enter a valid IPv4 address');
  String get manualDevices => _t('手动连接', 'Connect manually');
  String get manualDevicesHint => _t(
    '找不到设备？输入对端 IP 地址，连接其他子网中的设备。',
    'Device missing? Enter its IP address to connect across subnets.',
  );
  String get filesEmptyHint => _t(
    '从 Mac 发送文件后，在这里查看并打开所在文件夹。',
    'Send a file from your Mac, then find it here and open its folder.',
  );
  String get deleteFileConfirm => _t(
    '这会删除已接收的文件及本机记录，无法撤销。',
    'This permanently deletes the received file and its record from this device.',
  );
  String get fileDeleteFailed => _t(
    '文件未能删除，记录已保留。请在文件管理器中检查权限。',
    'The file could not be deleted. Its record was kept. Check access in your file manager.',
  );
  String get notificationEmptyHint => _t(
    '允许通知访问并选择应用后，在这里查看收到的通知。',
    'Allow notification access and choose your apps to see their notifications here.',
  );
  String get notificationIntro => _t(
    '重要消息，在 Mac 上也能看到。',
    'Keep your phone notifications within reach on Mac.',
  );
  String get removeDeviceConfirm => _t(
    '停止向这台设备自动同步剪贴板和通知？',
    'Stop automatically sharing clipboard and notifications with this device?',
  );
  String get settingsSaved => _t('设置已保存', 'Settings saved');
  String get showSecret => _t('显示密钥', 'Show secret');
  String get hideSecret => _t('隐藏密钥', 'Hide secret');
  String get moreActions => _t('更多操作', 'More actions');
  String get filesHint => _t('接收的文件，一处整理。', 'Your received files, together.');
  String packageSelection(
    int collected,
    int synced, {
    bool? collectAll,
    bool? syncAll,
  }) {
    final cAll = collectAll ?? (collected == 0);
    final sAll = syncAll ?? (synced == 0);
    return _t(
      '收集 ${cAll ? "全部" : collected} · 同步 ${sAll ? "全部" : synced}',
      'Collect ${cAll ? "all" : collected} · Sync ${sAll ? "all" : synced}',
    );
  }

  String _t(String zh, String en) => language == AppLanguage.zh ? zh : en;
}
