import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qlink_ui/app_logger.dart';
import 'package:qlink_ui/bridge.dart';
import 'package:qlink_ui/device_store.dart';
import 'package:qlink_ui/l10n/l10n.dart';
import 'package:qlink_ui/main.dart';
import 'package:qlink_ui/pages/devices_page.dart';
import 'package:qlink_ui/pages/home_page.dart';
import 'package:qlink_ui/theme.dart';
import 'package:qlink_ui/widgets.dart';
import 'package:qlink_ui/widgets/device_card.dart';
import 'package:qlink_ui/widgets/device_tools.dart';
import 'package:qlink_ui/window_manager.dart';
import 'package:xterm/xterm.dart';

void main() {
  testWidgets(
    'Redesigned QLink UI supports Home (connect + host), Day/Night theme, zh/en i18n, Present & Clipboard',
    (tester) async {
      tester.view.physicalSize = const Size(1360, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final tmpDir = Directory.systemTemp.createTempSync('qlink_ui_test_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final storePath = '${tmpDir.path}/devices.json';
      final seedStore = DeviceStore(customPath: storePath);
      final sampleFp1 = 'a' * 64;
      final sampleFp2 = 'b' * 64;
      const sampleSecret = 'QLinkTestSecret2026!';
      seedStore.upsertConnected(
        target: '192.168.1.20:21116',
        deviceId: '482-910-374',
        hostname: 'macmini',
        linkType: LinkRouteType.lanDirect,
        rttMs: 2.3,
        jitterMs: 0.4,
        lossPct: 0.0,
        throughputMbps: 420.0,
        certFingerprint: sampleFp1,
        accessSecret: sampleSecret,
      );
      final macDev = seedStore.devices.first;
      macDev.remark = '我的苹果';
      macDev.notes = '实验室主机';
      macDev.group = '教室';
      seedStore.upsertConnected(
        target: '10.0.0.8:21116',
        deviceId: '777-111-222',
        hostname: 'ubuntu-lab',
        linkType: LinkRouteType.p2pPunch,
        rttMs: 28.0,
        lossPct: 0.0,
        certFingerprint: sampleFp2,
        accessSecret: sampleSecret,
      );
      seedStore.save();

      await tester.pumpWidget(
        QlinkApp(deviceStorePath: storePath, autoProbeOnInit: false),
      );

      // 1. Minimalist 3-Tab shell: 主页 (Host only) / 设备列表 (Devices + FAB) / 设置 (Theme & Lang ONLY here!).
      expect(find.text('主页'), findsOneWidget);
      expect(find.text('设备列表'), findsOneWidget);
      expect(find.text('设置'), findsOneWidget);
      expect(find.text('工作区'), findsNothing);
      // Theme & language shortcut buttons MUST NOT appear on sidebar/top bar!
      expect(find.text('夜晚'), findsNothing);
      expect(find.text('EN'), findsNothing);
      // Home tab shows ONLY Host Settings (no remote device list, no FAB!)
      expect(find.text('本机被控设置'), findsOneWidget);
      expect(find.text('本机设备'), findsOneWidget);
      expect(find.text('公网 IP'), findsOneWidget);
      expect(find.text('没有'), findsOneWidget);
      expect(find.text('局域网 IP'), findsOneWidget);
      expect(find.text('复制快速连接码'), findsOneWidget);
      expect(find.text('我的远程设备'), findsNothing);
      expect(find.byKey(const ValueKey('fab_add_device')), findsNothing);

      // Expand host permissions on demand -> shows port, permissions, revoke codes & reset cert button
      await tester.tap(find.textContaining('访问权限 (5/5)'));
      await tester.pumpAndSettle();
      expect(find.text('UDP 监听端口'), findsOneWidget);
      expect(find.text('允许双向剪切板同步'), findsOneWidget);
      expect(find.text('吊销全部连接码'), findsOneWidget);
      expect(find.text('重置本机证书'), findsOneWidget);

      // 2. Switch to 「设备列表」 Tab -> shows device cards + bottom-right FAB 「新增远程设备」!
      await tester.tap(find.text('设备列表'));
      await tester.pumpAndSettle();
      expect(find.text('我的远程设备'), findsOneWidget);
      expect(find.text('我的苹果（macmini）'), findsOneWidget);
      expect(find.text('ubuntu-lab'), findsOneWidget);
      expect(find.text('实验室主机'), findsOneWidget);
      expect(find.text('本机被控设置'), findsNothing);
      // Before online probe completes, remote-control buttons are hidden and only 「测试连接」 is shown!
      expect(find.text('远程桌面控制'), findsNothing);
      expect(find.text('测试连接'), findsNWidgets(2));

      // Bottom-right FAB opens 「新增连接设备」 dialog!
      expect(find.byKey(const ValueKey('fab_add_device')), findsOneWidget);
      expect(find.text('新增远程设备'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('fab_add_device')));
      await tester.pumpAndSettle();
      expect(find.text('仅保存卡片'), findsOneWidget);
      expect(find.text('立即远程控制'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // Top-right `⋮` menu has NO 「新增连接设备」 (moved to FAB!), keeps 「屏幕演示」 / 「刷新在线状态」 / 「查看连接日志」!
      await tester.tap(find.byKey(const ValueKey('devices_more_menu')));
      await tester.pumpAndSettle();
      expect(find.text('新增连接设备'), findsNothing);
      expect(find.text('屏幕演示'), findsOneWidget);
      expect(find.text('刷新在线状态'), findsOneWidget);
      expect(find.text('查看连接日志'), findsOneWidget);

      // 3. Open 「屏幕演示」 modal from `⋮` menu -> verify saved cards + intuitive 360p-4K/原画 presets!
      await tester.tap(find.text('屏幕演示'));
      await tester.pumpAndSettle();
      expect(find.text('窗口模式'), findsOneWidget);
      expect(find.text('全屏强制模式'), findsOneWidget);
      expect(find.text('⚪ 我的苹果（macmini）'), findsOneWidget);
      expect(find.text('⚪ ubuntu-lab'), findsOneWidget);
      expect(find.text('✨ 自动最佳'), findsOneWidget);
      expect(find.text('🎯 原画高清'), findsOneWidget);
      expect(find.text('⚡ 1080p 高刷'), findsOneWidget);
      expect(find.text('🪶 480p 省流'), findsOneWidget);
      expect(find.text('✨ 自动画质'), findsOneWidget);
      expect(find.text('✨ 自动帧率'), findsOneWidget);

      // Live preset switching inside Presentation modal: Original -> 480p -> Auto!
      await tester.drag(find.byType(ListView).last, const Offset(0, -420));
      await tester.pumpAndSettle();
      await tester.tap(find.text('🎯 原画高清'));
      await tester.pumpAndSettle();
      expect(find.text('原画'), findsOneWidget);
      expect(find.text('60 fps'), findsOneWidget);

      await tester.tap(find.text('🪶 480p 省流'));
      await tester.pumpAndSettle();
      expect(find.text('480p 标清'), findsOneWidget);
      expect(find.text('30 fps'), findsOneWidget);

      await tester.tap(find.text('✨ 自动最佳'));
      await tester.pumpAndSettle();
      expect(find.text('✨ 自动画质'), findsOneWidget);
      expect(find.text('✨ 自动帧率'), findsOneWidget);

      // Close Presentation modal cleanly
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();

      // 4. Settings tab is the ONLY place for Theme & Language switching!
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();
      expect(find.text('外观与语言'), findsOneWidget);
      expect(find.text('自建公网 Server（NAT 打洞与盲中继）'), findsOneWidget);
      expect(
        Theme.of(tester.element(find.text('外观与语言'))).brightness,
        Brightness.light,
      );
      await tester.tap(find.text('夜晚'));
      await tester.pumpAndSettle();
      expect(
        Theme.of(tester.element(find.text('外观与语言'))).brightness,
        Brightness.dark,
      );

      await tester.tap(find.text('English'));
      await tester.pumpAndSettle();
      expect(find.text('Appearance & Language'), findsOneWidget);
      expect(find.text('Home'), findsOneWidget);
      expect(find.text('Devices'), findsOneWidget);
      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Workspace'), findsNothing);
    },
  );

  test('SelfHostedSettings share code roundtrip', () {
    final s = SelfHostedSettings(
      rendezvous: 'rv.example.com:21115',
      serverKey: 'mykey',
      plaintextDefault: false,
      allowRelay: true,
    );
    final code = s.toShareCode();
    expect(code.startsWith('qlink://'), isTrue);
    final parsed = SelfHostedSettings.fromShareCode(code);
    expect(parsed, isNotNull);
    expect(parsed!.rendezvous, 'rv.example.com:21115');
    expect(parsed.serverKey, 'mykey');
    expect(parsed.allowRelay, isTrue);
  });

  test('LiveTelemetry JSON parsing and speed/traffic formatting', () {
    const raw =
        '{"session_id":"s1","rtt_ms":3,"actual_fps":59.8,"target_fps":60,"width":3024,"height":1964,"quality":94,"last_frame_kb":260,"strategy_label":"✨ 自动 · 原画","auto_fps":true,"auto_clarity":true,"auto_quality":true,"policy_fps":0,"policy_width":-1,"policy_quality":0,"transport_label":"🔒 QUIC-TLS · LAN直连","targets_count":1,"frames_sent":120,"bytes_per_sec":2936012,"total_bytes":44564480}';
    final tel = LiveTelemetry.tryParse(raw);
    expect(tel, isNotNull);
    expect(tel!.rttMs, 3);
    expect(tel.actualFps, closeTo(59.8, 0.01));
    expect(tel.width, 3024);
    expect(tel.quality, 94);
    expect(tel.bytesPerSec, 2936012);
    expect(tel.totalBytes, 44564480);
    expect(formatByteRate(tel.bytesPerSec), '2.8 MB/s');
    expect(formatTrafficBytes(tel.totalBytes), '42.5 MB');
    expect(formatByteRate(512 * 1024), '512 KB/s');
    expect(formatTrafficBytes(1536 * 1024 * 1024), '1.50 GB');
    expect(tel.strategyLabel, contains('自动'));
  });

  test('RemoteDevice displayTitle and DeviceStore persistence', () {
    final noRemark = RemoteDevice(
      id: '1',
      hostname: 'macmini',
      address: '192.168.1.20:21116',
    );
    expect(noRemark.displayTitle, 'macmini');

    final withRemark = RemoteDevice(
      id: '2',
      hostname: 'macmini',
      remark: '我的苹果',
      address: '192.168.1.20:21116',
    );
    expect(withRemark.displayTitle, '我的苹果（macmini）');

    final sameRemark = RemoteDevice(
      id: '3',
      hostname: 'macmini',
      remark: 'macmini',
      address: '192.168.1.20:21116',
    );
    expect(sameRemark.displayTitle, 'macmini');

    // Network quality grading sanity
    withRemark.onlineState = DeviceOnlineState.online;
    withRemark.rttMs = 3.2;
    withRemark.lossPct = 0.0;
    expect(withRemark.qualityGrade, NetworkQualityGrade.excellent);
    expect(withRemark.signalBars, 4);

    withRemark.rttMs = 32.0;
    expect(withRemark.qualityGrade, NetworkQualityGrade.good);
    expect(withRemark.signalBars, 3);

    withRemark.rttMs = 80.0;
    expect(withRemark.qualityGrade, NetworkQualityGrade.fair);
    expect(withRemark.signalBars, 2);

    withRemark.onlineState = DeviceOnlineState.offline;
    expect(withRemark.qualityGrade, NetworkQualityGrade.offline);
    expect(withRemark.signalBars, 0);

    // Store persistence + deduplication keeps remark across reconnects
    final dir = Directory.systemTemp.createTempSync('qlink_store_test_');
    try {
      final path = '${dir.path}/devices.json';
      final store = DeviceStore(customPath: path);
      final sampleFp = 'c' * 64;
      const sampleSecret = 'MyPermanentSecret2026!';
      final d = store.upsertConnected(
        target: '192.168.1.20:21116',
        deviceId: '482-910-374',
        hostname: 'macmini',
        linkType: LinkRouteType.lanDirect,
        rttMs: 2.0,
        certFingerprint: sampleFp,
        accessSecret: sampleSecret,
      );
      d.remark = '我的苹果';
      d.notes = '主力机';
      store.save();

      final reloaded = DeviceStore(customPath: path)..load();
      expect(reloaded.devices.length, 1);
      expect(reloaded.devices.first.displayTitle, '我的苹果（macmini）');
      expect(reloaded.devices.first.accessSecret, sampleSecret);
      expect(reloaded.devices.first.certFingerprint, sampleFp);
      expect(reloaded.devices.first.hasValidCredentials, isTrue);

      // Reconnecting from WAN (P2P Punch) updates route & keeps remark!
      reloaded.upsertConnected(
        target: '482-910-374',
        deviceId: '482-910-374',
        hostname: 'macmini',
        linkType: LinkRouteType.p2pPunch,
        rttMs: 18.5,
      );
      expect(reloaded.devices.length, 1);
      expect(reloaded.devices.first.displayTitle, '我的苹果（macmini）');
      expect(reloaded.devices.first.linkType, LinkRouteType.p2pPunch);
      expect(reloaded.devices.first.notes, '主力机');
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  testWidgets(
    'RemoteDeviceCard hides remote actions when offline and shows active probe button',
    (tester) async {
      final onlineDev = RemoteDevice(
        id: 'on-1',
        deviceId: '620-310-427',
        hostname: 'macmini',
        osType: 'macos',
        osArch: 'aarch64',
        remark: '我的苹果',
        address: '192.168.1.20:21116',
        onlineState: DeviceOnlineState.online,
        linkType: LinkRouteType.lanDirect,
        rttMs: 2.1,
        lossPct: 0.0,
      );
      final authFailedDev = RemoteDevice(
        id: 'af-1',
        deviceId: '888-111-222',
        hostname: 'win-desk',
        osType: 'windows',
        osArch: 'x86_64',
        address: '192.168.1.33:21116',
        onlineState: DeviceOnlineState.authFailed,
        authError: 'bad_secret',
      );
      final offlineDev = RemoteDevice(
        id: 'off-1',
        hostname: 'ubuntu-lab',
        osType: 'linux',
        osArch: 'x86_64',
        address: '10.0.0.8:21116',
        onlineState: DeviceOnlineState.offline,
        linkType: LinkRouteType.p2pPunch,
        rttMs: 25.0,
      );

      var updatePinTapped = false;
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildQlinkTheme(Brightness.light),
          home: Scaffold(
            body: Row(
              children: [
                Expanded(
                  child: RemoteDeviceCard(
                    device: onlineDev,
                    isControlling: false,
                    onControl: () {},
                    onSpeedTest: () {},
                    onUpdatePin: () {},
                    onFiles: () {},
                    onTerminal: () {},
                    onClipboard: () {},
                    onPresent: () {},
                    onTogglePin: () {},
                    onEdit: () {},
                    onDelete: () {},
                    onCopyText: (_) {},
                  ),
                ),
                Expanded(
                  child: RemoteDeviceCard(
                    device: authFailedDev,
                    isControlling: false,
                    onControl: () {},
                    onSpeedTest: () {},
                    onUpdatePin: () => updatePinTapped = true,
                    onFiles: () {},
                    onTerminal: () {},
                    onClipboard: () {},
                    onPresent: () {},
                    onTogglePin: () {},
                    onEdit: () {},
                    onDelete: () {},
                    onCopyText: (_) {},
                  ),
                ),
                Expanded(
                  child: RemoteDeviceCard(
                    device: offlineDev,
                    isControlling: false,
                    onControl: () {},
                    onSpeedTest: () {},
                    onUpdatePin: () {},
                    onFiles: () {},
                    onTerminal: () {},
                    onClipboard: () {},
                    onPresent: () {},
                    onTogglePin: () {},
                    onEdit: () {},
                    onDelete: () {},
                    onCopyText: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      // OS computer icons render for macOS, Windows, and Linux
      expect(find.byType(QOsComputerIcon), findsNWidgets(3));

      // 1. Online card shows Remote Control + LAN Direct + Speed Test
      expect(find.text('我的苹果（macmini）'), findsOneWidget);
      expect(find.text('局域网直连'), findsOneWidget);
      expect(find.text('远程桌面控制'), findsOneWidget);
      expect(find.text('测速'), findsOneWidget);

      // 2. Online · Auth Failed card hides Remote Control, shows amber reason + 「更新 PIN / 密码」 + 「重测」
      expect(find.text('win-desk'), findsOneWidget);
      expect(find.text('在线 · 验证未通过'), findsOneWidget);
      expect(find.text('密码错误或已轮换过期'), findsOneWidget);
      expect(find.text('更新 PIN / 密码'), findsOneWidget);
      expect(find.text('重测'), findsOneWidget);
      await tester.tap(find.text('更新 PIN / 密码'));
      expect(updatePinTapped, isTrue);

      // 3. Offline card hides Remote Control & stale NAT P2P badge, shows ONLY 「测试连接」
      expect(find.text('ubuntu-lab'), findsOneWidget);
      expect(find.text('NAT 打洞'), findsNothing);
      expect(find.text('测试连接'), findsOneWidget);

      // Offline card's `⋮` menu hides Files/SSH/Clipboard/Present, keeping Edit/Delete!
      await tester.tap(find.byIcon(Icons.more_vert_rounded).last);
      await tester.pumpAndSettle();
      expect(find.text('文件传输'), findsNothing);
      expect(find.text('SSH 终端'), findsNothing);
      expect(find.text('编辑远程设备'), findsOneWidget);
      expect(find.text('删除设备'), findsOneWidget);
    },
  );

  test('formatVideoQualityLabel maps pixel widths to 360p/480p/720p/1080p/2K/4K/Original', () {
    final zh = lookupAppLocalizations(const Locale('zh'));
    expect(formatVideoQualityLabel(zh, -1), '✨ 自动画质');
    expect(formatVideoQualityLabel(zh, 640), '360p 极省流');
    expect(formatVideoQualityLabel(zh, 854), '480p 标清');
    expect(formatVideoQualityLabel(zh, 1280), '720p 准清');
    expect(formatVideoQualityLabel(zh, 1920), '1080p 高清');
    expect(formatVideoQualityLabel(zh, 2560), '2K 超清');
    expect(formatVideoQualityLabel(zh, 3840), '4K 极清');
    expect(formatVideoQualityLabel(zh, 0), '原画');

    final en = lookupAppLocalizations(const Locale('en'));
    expect(formatVideoQualityLabel(en, -1), '✨ Auto Quality');
    expect(formatVideoQualityLabel(en, 1920), '1080p FHD');
    expect(formatVideoQualityLabel(en, 0), 'Original');
  });

  test('validateConnectionPin enforces 256-bit SHA-256 cert hash and >=14-char secret', () {
    final fp64 = '0123456789abcdef' * 4;
    const validSec = 'A8xK9pQ2mZ7vR4nW';

    // Valid full 256-bit PIN passes
    final ok = validateConnectionPin('$fp64-$validSec');
    expect(ok.isValid, isTrue);
    expect(ok.parsed!.certFingerprint, fp64);
    expect(ok.parsed!.accessSecret, validSec);

    // Custom >=14-char secret containing hyphens passes
    final withHyphens = validateConnectionPin('$fp64-my-custom-pass-2026!');
    expect(withHyphens.isValid, isTrue);
    expect(withHyphens.parsed!.accessSecret, 'my-custom-pass-2026!');

    // Truncated 12-char hash MUST fail!
    expect(validateConnectionPin('a7f39c214b8e-$validSec').isValid, isFalse);

    // Short (<14 chars) secret MUST fail!
    expect(validateConnectionPin('$fp64-short13chars!').isValid, isFalse);

    // Pinned 256-bit fingerprint allows entering fresh >=14-char rotated secret alone
    final rotated = validateConnectionPin(validSec, pinnedCertFp: fp64);
    expect(rotated.isValid, isTrue);
    expect(rotated.parsed!.certFingerprint, fp64);

    // Mismatched 256-bit cert fingerprint against pinned cert MUST trigger security error!
    final wrongFp = 'f' * 64;
    final mismatch = validateConnectionPin('$wrongFp-$validSec', pinnedCertFp: fp64);
    expect(mismatch.isValid, isFalse);
    expect(mismatch.error, contains('不匹配'));
  });

  testWidgets(
    'Host HomePage hides raw PIN/password, handles Public-only IP, and opens TTL quick-code picker',
    (tester) async {
      tester.view.physicalSize = const Size(1360, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      QuickCodeDuration? issuedDuration;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildQlinkTheme(Brightness.light),
          home: Scaffold(
            body: HomePage(
              hostConfig: HostConfig(),
              hostInfo: LocalAgentInfo(
                deviceId: '620-310-427',
                hostname: 'macmini',
                osType: 'macos',
                osArch: 'aarch64',
                publicAddr: '',
                lanAddrs: '192.168.1.20:21116',
                primaryLan: '192.168.1.20:21116',
                certFingerprint: 'a' * 64,
                pinInfo: LocalPinInfo(
                  deviceId: '620-310-427',
                  certFingerprint: 'a' * 64,
                  secret: 'TestSecret2026!!',
                  pin: '${'a' * 64}-TestSecret2026!!',
                  policy: PinRotationPolicy.hourly,
                  policyLabel: '每1小时',
                  createdAtUnix: 0,
                ),
              ),
              hostRunning: false,
              hostError: 'UDP 端口 21116 已被占用',
              hostPortInUse: true,
              onIssueQuickCode: (dur) async {
                issuedDuration = dur;
                return IssuedQuickCode(
                  qlUri: 'ql://620-310-427?pin=${'a' * 64}-FreshSecret2026!!',
                  ttlSlug: quickCodeDurationSlug(dur),
                  ttlLabel: '1 周',
                  createdAtUnix: 0,
                  expiresAtUnix: 1823158800,
                  activeGrants: 1,
                );
              },
              onRevokeQuickCodes: () {},
              onResetHostCert: () {},
              onToggleHostRunning: () {},
              onStartHostFreePort: () {},
              onHostPortChanged: (_) {},
              onHostConfigChanged: (_) {},
            ),
          ),
        ),
      );

      // Host card shows Local Device, Public IP ("没有"), LAN IP, port-conflict recovery,
      // hides raw PIN/password completely, and keeps ONLY ONE copy button: 「复制快速连接码」!
      expect(find.text('macmini'), findsOneWidget);
      expect(find.text('ID 620-310-427'), findsOneWidget);
      expect(find.text('公网 IP'), findsOneWidget);
      expect(find.text('没有'), findsOneWidget);
      expect(find.text('局域网 IP'), findsOneWidget);
      expect(find.text('192.168.1.20:21116'), findsOneWidget);
      expect(find.text('复制快速连接码'), findsOneWidget);
      expect(find.text('换空闲端口启动'), findsOneWidget);
      // Raw secret & raw PIN & extra copy buttons MUST NOT appear!
      expect(find.text('TestSecret2026!!'), findsNothing);
      expect(find.textContaining('SHA-256:'), findsNothing);
      expect(find.text('复制完整 PIN'), findsNothing);
      expect(find.text('纯设备ID'), findsNothing);
      expect(find.byIcon(Icons.copy_rounded), findsNothing);

      // Tap 「复制快速连接码」 -> opens duration selector (1h / 1d / 1w / 1m / Permanent)
      await tester.tap(find.text('复制快速连接码'));
      await tester.pumpAndSettle();
      expect(find.text('选择快速连接码有效期'), findsOneWidget);
      expect(find.text('1 小时'), findsOneWidget);
      expect(find.text('1 天'), findsOneWidget);
      expect(find.text('1 周'), findsOneWidget);
      expect(find.text('1 个月'), findsOneWidget);
      expect(find.text('永久有效'), findsOneWidget);
      await tester.tap(find.text('1 周'));
      await tester.pumpAndSettle();
      expect(issuedDuration, QuickCodeDuration.oneWeek);

      // Public-IP-only host MUST show Public IP and HIDE 「局域网 IP」 completely!
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildQlinkTheme(Brightness.light),
          home: Scaffold(
            body: HomePage(
              hostConfig: HostConfig(),
              hostInfo: LocalAgentInfo(
                deviceId: '999-888-777',
                hostname: 'cloud-vps',
                osType: 'linux',
                publicAddr: '47.100.20.30:21116',
                lanAddrs: '',
              ),
              hostRunning: true,
              onIssueQuickCode: (_) async => null,
              onRevokeQuickCodes: () {},
              onResetHostCert: () {},
              onToggleHostRunning: () {},
              onStartHostFreePort: () {},
              onHostPortChanged: (_) {},
              onHostConfigChanged: (_) {},
            ),
          ),
        ),
      );
      expect(find.text('cloud-vps'), findsOneWidget);
      expect(find.text('47.100.20.30:21116'), findsOneWidget);
      expect(find.text('公网 IP'), findsOneWidget);
      expect(find.text('局域网 IP'), findsNothing);
    },
  );

  testWidgets(
    'Live strategy panel auto-closes when tapping outside on DevicesPage, and DeviceTerminalDialog mounts live xterm',
    (tester) async {
      tester.view.physicalSize = const Size(1360, 920);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildQlinkTheme(Brightness.light),
          home: DevicesPage(
            busy: false,
            phases: const [],
            consoleLog: '',
            lanPeers: const [],
            savedDevices: const [],
            refreshingAll: false,
            controllingTarget: '127.0.0.1:21116',
            onRefreshAllDevices: () {},
            onAddConnectDevice: () {},
            onControlDevice: (_) {},
            onSpeedTestDevice: (_) {},
            onUpdatePinDevice: (_) {},
            onFilesDevice: (_) {},
            onTerminalDevice: (_) {},
            onClipboardDevice: (_) {},
            onPresentDevice: (_) {},
            onTogglePinDevice: (_) {},
            onEditDevice: (_) {},
            onDeleteDevice: (_) {},
            controlling: true,
            onOpenPresentation: () {},
            onStopPresentation: () {},
            presenting: true,
            presentTargetCount: 1,
            presentTelemetry: null,
            presentFps: 0,
            presentWidth: -1,
            onPresentPreset: (_) {},
            onPresentFpsChanged: (_) {},
            onPresentWidthChanged: (_) {},
            onScanLan: () {},
            onSelectLanPeer: (_) {},
          ),
        ),
      );

      // Remote control live strip is removed even while controlling
      expect(find.text('远程控制实时画质与策略'), findsNothing);

      // Initially strategy panel is collapsed
      expect(find.text('🎯 原画高清'), findsNothing);
      await tester.tap(find.text('调策略'));
      await tester.pumpAndSettle();
      expect(find.text('🎯 原画高清'), findsOneWidget);

      // Tap outside -> automatically closes strategy panel!
      await tester.tap(find.text('我的远程设备'));
      await tester.pumpAndSettle();
      expect(find.text('🎯 原画高清'), findsNothing);

      // Interactive SSH Terminal standalone page mounts real xterm TerminalView (no command+execute input box!)
      final dev = RemoteDevice(
        id: 'mac-1',
        deviceId: '620-310-427',
        hostname: 'macmini',
        osType: 'macos',
        osArch: 'aarch64',
        address: '192.168.1.20:21116',
      );
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildQlinkTheme(Brightness.dark),
          home: DeviceTerminalWindowPage(
            bridge: QlinkBridge(),
            settings: SelfHostedSettings(),
            device: dev,
            credentials: ParsedConnectionPin(
              certFingerprint: 'a' * 64,
              accessSecret: 'TestSecret2026!!',
            ),
            autoConnect: false,
          ),
        ),
      );
      expect(find.byType(TerminalView), findsOneWidget);
      expect(find.text('SSH 终端 · macmini'), findsOneWidget);
      expect(find.text('执行'), findsNothing);
    },
  );

  testWidgets(
    'ToolWindowPayload roundtrips all 4 tool types and QlinkToolWindowApp renders standalone OS window pages',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      // Empty or main-window arguments must return null so main QlinkApp boots cleanly.
      expect(ToolWindowPayload.tryDecode(''), isNull);
      expect(ToolWindowPayload.tryDecode('{}'), isNull);

      final dev = RemoteDevice(
        id: 'win-1',
        deviceId: '777-888-999',
        hostname: 'win-lab',
        remark: '实验室主机',
        osType: 'windows',
        osArch: 'x86_64',
        address: '192.168.3.40:21116',
      );
      final fp64 = 'b' * 64;
      const secret = 'WindowSecret2026!!';
      final settings = SelfHostedSettings(
        rendezvous: 'rv.example.com:21115',
        serverKey: 'k1',
        allowRelay: true,
      );

      for (final kind in ToolWindowKind.values) {
        final (w, h) = ToolWindowPayload.defaultDimensions(kind);
        final payload = ToolWindowPayload(
          kind: kind,
          mainWindowId: 'main-0',
          instanceKey: ToolWindowPayload.buildInstanceKey(kind, dev),
          device: dev,
          certFingerprint: fp64,
          accessSecret: secret,
          settings: settings,
          themeMode: ThemeMode.dark,
          localeCode: 'en',
          title: 'QLink Tool',
          width: w,
          height: h,
          initialFps: 120,
          initialWidth: 1920,
          initialQuality: 85,
        );
        final encoded = payload.encode();
        final decoded = ToolWindowPayload.tryDecode(encoded);
        expect(decoded, isNotNull);
        expect(decoded!.kind, kind);
        expect(decoded.mainWindowId, 'main-0');
        expect(decoded.instanceKey, '${toolWindowKindSlug(kind)}:777-888-999');
        expect(decoded.device.displayTitle, '实验室主机（win-lab）');
        expect(decoded.credentials.fullPin, '$fp64-$secret');
        expect(decoded.settings.rendezvous, 'rv.example.com:21115');
        expect(decoded.themeMode, ThemeMode.dark);
        expect(decoded.locale, const Locale('en'));
        expect(decoded.initialFps, 120);
        expect(decoded.initialWidth, 1920);
        expect(decoded.initialQuality, 85);
        expect(
          decoded.isSingleInstancePerDevice,
          kind != ToolWindowKind.terminal,
        );

        await tester.pumpWidget(
          QlinkToolWindowApp(
            payload: decoded,
            autoConnectOrLoad: false,
          ),
        );
        await tester.pumpAndSettle();
        switch (kind) {
          case ToolWindowKind.terminal:
            expect(find.byType(DeviceTerminalWindowPage), findsOneWidget);
            expect(find.byType(TerminalView), findsOneWidget);
          case ToolWindowKind.files:
            expect(find.byType(DeviceFilesWindowPage), findsOneWidget);
            expect(find.text('Upload'), findsOneWidget);
          case ToolWindowKind.clipboard:
            expect(find.byType(DeviceClipboardWindowPage), findsOneWidget);
            expect(find.text('Local Clipboard'), findsOneWidget);
            expect(find.text('Remote Clipboard'), findsOneWidget);
          case ToolWindowKind.remoteDesktop:
            expect(find.byType(DeviceRemoteDesktopWindowPage), findsOneWidget);
            expect(find.text('Remote Desktop Standby'), findsOneWidget);
        }
      }
    },
  );

  test('formatQuickCodeShareText outputs exact YYYY-MM-DD HH:MM expiry & extractQlUri parses full message', () {
    final fp64 = '0123456789abcdef' * 4;
    const sec = 'Pass+With&Spec=99!';
    final uri = formatQlUri(
      deviceId: '620-310-427',
      certFingerprint: fp64,
      secret: sec,
      lanAddr: '192.168.1.20:21116',
    );
    final expDt = DateTime(2027, 10, 10, 17, 0);
    final expUnix = expDt.millisecondsSinceEpoch ~/ 1000;

    final shareZh = formatQuickCodeShareText(
      deviceName: 'appledeMac-mini',
      ttlLabel: '1 小时',
      qlUri: uri,
      expiresAtUnix: expUnix,
    );
    expect(shareZh, contains('设备：appledeMac-mini'));
    expect(shareZh, contains('有效期：1 小时（至 2027-10-10 17:00 失效）'));
    expect(shareZh, contains('连接码：$uri'));
    expect(shareZh, contains('粘贴到 QLink'));

    // Whole multi-line share message MUST parse cleanly back into target + LAN hint + 256-bit PIN!
    final extracted = extractQlUri(shareZh);
    expect(extracted, uri);
    final parsedShare = parseQlUri(shareZh);
    expect(parsedShare.isValid, isTrue);
    expect(parsedShare.parsed!.deviceId, '620-310-427');
    expect(parsedShare.parsed!.lanHint, '192.168.1.20:21116');
    expect(parsedShare.parsed!.accessSecret, sec);

    // Permanent share message omits expiry timestamp
    final sharePerm = formatQuickCodeShareText(
      deviceName: 'appledeMac-mini',
      ttlLabel: '永久有效',
      qlUri: uri,
      expiresAtUnix: null,
    );
    expect(sharePerm, contains('有效期：永久有效'));
    expect(sharePerm.contains('失效'), isFalse);
  });

  test('formatQlUri & parseQlUri roundtrip DeviceID, LAN hint, and special chars (no name=)', () {
    final fp64 = '0123456789abcdef' * 4;
    const sec = 'Pass+With&Spec=99!';

    // Standard URI with DeviceID + LAN hint (no hostname parameter)
    final uri = formatQlUri(
      deviceId: '620-310-427',
      certFingerprint: fp64,
      secret: sec,
      lanAddr: '192.168.1.20:21116',
    );
    expect(uri.startsWith('ql://620-310-427?pin='), isTrue);
    expect(uri.contains('name='), isFalse);

    final parsed = parseQlUri(uri);
    expect(parsed.isValid, isTrue);
    expect(parsed.parsed!.target, '620-310-427');
    expect(parsed.parsed!.deviceId, '620-310-427');
    expect(parsed.parsed!.lanHint, '192.168.1.20:21116');
    expect(parsed.parsed!.address, '192.168.1.20:21116');
    expect(parsed.parsed!.certFingerprint, fp64);
    expect(parsed.parsed!.accessSecret, sec);

    // Pure DeviceID URI (for cross-NAT / future backend API hole punching)
    final idOnly = formatQlUri(
      deviceId: '620-310-427',
      certFingerprint: fp64,
      secret: sec,
    );
    final p2 = parseQlUri(idOnly);
    expect(p2.isValid, isTrue);
    expect(p2.parsed!.target, '620-310-427');
    expect(p2.parsed!.lanHint, isNull);

    // Path shorthand & invalid short secret rejection
    final p3 = parseQlUri('ql://127.0.0.1:21116/$fp64-A8xK9pQ2mZ7vR4nW');
    expect(p3.isValid, isTrue);
    expect(p3.parsed!.targetIsDirectAddress, isTrue);
    expect(parseQlUri('ql://620-310-427?pin=$fp64-short').isValid, isFalse);
  });

  test('IssuedQuickCode & LocalAgentInfo build ql:// purely in Dart from structured Rust JSON', () {
    final fp64 = '0123456789abcdef' * 4;
    const sec = 'IssuedGrant2026!#Pass';
    final agentGrantJson =
        '{"device_id":"620-310-427","cert_fingerprint":"$fp64","secret":"$sec","direct_hint":"192.168.1.20:21116","ttl_slug":"1h","created_at_unix":1700000000,"expires_at_unix":1700003600,"active_grants":2}';
    final issued = IssuedQuickCode.tryParse(agentGrantJson);
    expect(issued, isNotNull);
    expect(issued!.ttlSlug, '1h');
    expect(issued.activeGrants, 2);
    expect(issued.qlUri, startsWith('ql://620-310-427?pin='));
    final parsed = parseQlUri(issued.qlUri);
    expect(parsed.isValid, isTrue);
    expect(parsed.parsed!.deviceId, '620-310-427');
    expect(parsed.parsed!.lanHint, '192.168.1.20:21116');
    expect(parsed.parsed!.certFingerprint, fp64);
    expect(parsed.parsed!.accessSecret, sec);

    // Reject too-short secret from structured JSON
    final badSecretJson =
        '{"device_id":"620-310-427","cert_fingerprint":"$fp64","secret":"short","direct_hint":"","ttl_slug":"1h","created_at_unix":1700000000,"expires_at_unix":1700003600,"active_grants":1}';
    expect(IssuedQuickCode.tryParse(badSecretJson), isNull);

    // LocalAgentInfo builds qlUri and qlUriIdOnly purely in Dart without any `ql_uri` JSON field
    final infoJson =
        '{"device_id":"620-310-427","name":"macmini","os":"macos","arch":"aarch64","port":21116,"public_addr":"","lan_addrs":"192.168.1.20:21116","primary_lan":"192.168.1.20:21116","direct_hint":"192.168.1.20:21116","cert_fingerprint":"$fp64","secret":"$sec","pin":"$fp64-$sec","policy":"hourly","policy_label":"每1小时","created_at_unix":1700000000,"expires_at_unix":1700003600,"active_grants":2}';
    final info = LocalAgentInfo.tryParseInfoJson(infoJson);
    expect(info, isNotNull);
    expect(info!.qlUri, startsWith('ql://620-310-427?pin='));
    expect(info.qlUri, contains('&lan='));
    expect(info.qlUriIdOnly, startsWith('ql://620-310-427?pin='));
    expect(info.qlUriIdOnly.contains('&lan='), isFalse);
  });

  testWidgets(
    'Official AppLocalizations & flutter_localizations localize custom strings and native Material controls (zh & en)',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (ctx) => Column(
              children: [
                Text('COPY:${MaterialLocalizations.of(ctx).copyButtonLabel}'),
                Text('NAV:${ctx.l10n.navDevices}'),
              ],
            ),
          ),
        ),
      );
      expect(find.text('COPY:复制'), findsOneWidget);
      expect(find.text('NAV:设备列表'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (ctx) => Column(
              children: [
                Text('COPY:${MaterialLocalizations.of(ctx).copyButtonLabel}'),
                Text('NAV:${ctx.l10n.navDevices}'),
              ],
            ),
          ),
        ),
      );
      expect(find.text('COPY:Copy'), findsOneWidget);
      expect(find.text('NAV:Devices'), findsOneWidget);

      final en = lookupAppLocalizations(const Locale('en'));
      expect(validateConnectionPin('', l10n: en).error, contains('Connection PIN'));
      expect(parseQlUri('invalid', l10n: en).error, contains('ql://'));
      final enInvite = formatQuickCodeShareText(
        deviceName: 'lab-pc',
        ttlLabel: en.ttl1h,
        qlUri: 'ql://620-310-427?pin=${'a' * 64}-Secret2026Pass!',
        l10n: en,
      );
      expect(enInvite, contains('[QLink Remote Access]'));
    },
  );

  test('QlinkBridge resolves compiled qlink-cli and qlink-agent binaries', () {
    final cli = QlinkBridge.resolveBinary('qlink-cli');
    final agent = QlinkBridge.resolveBinary('qlink-agent');
    expect(cli.contains('target'), isTrue, reason: 'resolved cli: $cli');
    expect(agent.contains('target'), isTrue, reason: 'resolved agent: $agent');
  });

  testWidgets(
    'RemoteDeviceCard warns before unencrypted connection and uses larger 40px footer buttons',
    (tester) async {
      final plainDev = RemoteDevice(
        id: 'plain-1',
        deviceId: '111-222-333',
        hostname: 'lab-plain',
        osType: 'linux',
        osArch: 'x86_64',
        address: '192.168.1.50:21116',
        onlineState: DeviceOnlineState.online,
        linkType: LinkRouteType.lanDirect,
        rttMs: 1.5,
        preferPlaintext: true,
      );
      final encryptedDev = RemoteDevice(
        id: 'enc-1',
        deviceId: '444-555-666',
        hostname: 'lab-tls',
        osType: 'macos',
        osArch: 'aarch64',
        address: '192.168.1.51:21116',
        onlineState: DeviceOnlineState.online,
        linkType: LinkRouteType.lanDirect,
        rttMs: 1.5,
        preferPlaintext: false,
      );

      var plainControlCalls = 0;
      var encControlCalls = 0;
      var stopCalls = 0;

      Widget wrapCard(RemoteDevice dev, {required bool isControlling, required VoidCallback onControl}) {
        return MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildQlinkTheme(Brightness.light),
          home: Scaffold(
            body: SizedBox(
              width: 380,
              child: RemoteDeviceCard(
                device: dev,
                isControlling: isControlling,
                onControl: onControl,
                onSpeedTest: () {},
                onUpdatePin: () {},
                onFiles: () {},
                onTerminal: () {},
                onClipboard: () {},
                onPresent: () {},
                onTogglePin: () {},
                onEdit: () {},
                onDelete: () {},
                onCopyText: (_) {},
              ),
            ),
          ),
        );
      }

      // 1. Plaintext online card: >=40px footer buttons, warns on connect, respects Cancel & Confirm
      await tester.pumpWidget(
        wrapCard(plainDev, isControlling: false, onControl: () => plainControlCalls++),
      );
      final primarySize = tester.getSize(find.byType(FilledButton).first);
      final secondarySize = tester.getSize(find.byType(OutlinedButton).first);
      expect(primarySize.height, greaterThanOrEqualTo(40.0));
      expect(secondarySize.height, greaterThanOrEqualTo(40.0));

      await tester.tap(find.text('远程桌面控制'));
      await tester.pumpAndSettle();
      expect(find.text('未加密连接安全警告'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(plainControlCalls, 0);

      await tester.tap(find.text('远程桌面控制'));
      await tester.pumpAndSettle();
      expect(find.text('未加密连接安全警告'), findsOneWidget);
      await tester.tap(find.text('仍然连接'));
      await tester.pumpAndSettle();
      expect(plainControlCalls, 1);

      // 2. Plaintext card while already controlling: stopping does NOT show warning dialog
      await tester.pumpWidget(
        wrapCard(plainDev, isControlling: true, onControl: () => stopCalls++),
      );
      await tester.tap(find.text('停止远程控制'));
      await tester.pumpAndSettle();
      expect(find.text('未加密连接安全警告'), findsNothing);
      expect(stopCalls, 1);

      // 3. Encrypted card: connects directly without warning dialog
      await tester.pumpWidget(
        wrapCard(encryptedDev, isControlling: false, onControl: () => encControlCalls++),
      );
      await tester.tap(find.text('远程桌面控制'));
      await tester.pumpAndSettle();
      expect(find.text('未加密连接安全警告'), findsNothing);
      expect(encControlCalls, 1);
    },
  );

  testWidgets(
    'HomePage displays active TCC capture permission guidance and triggers open settings callback',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      var openScreenCalls = 0;
      var recheckCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildQlinkTheme(Brightness.light),
          home: Scaffold(
            body: HomePage(
              hostConfig: HostConfig(),
              hostInfo: LocalAgentInfo(
                deviceId: '111-222-333',
                hostname: 'macmini',
                osType: 'macos',
              ),
              hostRunning: true,
              hostCaptureAlert: '被控端 macOS 录屏权限被系统拒绝（TCC）',
              hostCaptureHint: '请先删除旧的 qlink_ui 条目再重新勾选',
              macScreenRecordingMissing: true,
              onOpenScreenRecordingSettings: () => openScreenCalls++,
              onRecheckPermissions: () => recheckCalls++,
              onIssueQuickCode: (_) async => null,
              onRevokeQuickCodes: () {},
              onResetHostCert: () {},
              onToggleHostRunning: () {},
              onStartHostFreePort: () {},
              onHostPortChanged: (_) {},
              onHostConfigChanged: (_) {},
            ),
          ),
        ),
      );

      expect(find.byType(QAlertBanner), findsOneWidget);
      expect(find.text('被控端 macOS 录屏权限被系统拒绝（TCC）'), findsOneWidget);
      expect(find.text('请先删除旧的 qlink_ui 条目再重新勾选'), findsOneWidget);
      await tester.tap(find.text('前往开启录屏权限'));
      await tester.pump();
      expect(openScreenCalls, 1);

      await tester.tap(find.text('重新检测'));
      await tester.pump();
      expect(recheckCalls, 1);
    },
  );

  testWidgets(
    'HomePage shows bottom-right FAB to start/stop host and anti-fraud dialog before starting',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      var toggleCalls = 0;
      Future<void> pumpHome(bool running) async {
        await tester.pumpWidget(
          MaterialApp(
            locale: kZhCnLocale,
            localizationsDelegates: qlinkLocalizationsDelegates,
            supportedLocales: qlinkSupportedLocales,
            localeResolutionCallback: resolveQlinkLocale,
            theme: buildQlinkTheme(Brightness.light),
            home: HomePage(
              hostConfig: HostConfig(),
              hostInfo: LocalAgentInfo(
                deviceId: '111-222-333',
                hostname: 'macmini',
                osType: 'macos',
              ),
              hostRunning: running,
              onIssueQuickCode: (_) async => null,
              onRevokeQuickCodes: () {},
              onResetHostCert: () {},
              onToggleHostRunning: () => toggleCalls++,
              onStartHostFreePort: () {},
              onHostPortChanged: (_) {},
              onHostConfigChanged: (_) {},
            ),
          ),
        );
      }

      await pumpHome(false);
      expect(find.byKey(const ValueKey('fab_toggle_host')), findsOneWidget);
      expect(find.text('启动本机被控'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('fab_toggle_host')));
      await tester.pumpAndSettle();

      expect(find.byType(QAlertBanner), findsOneWidget);
      expect(find.text('谨防诈骗'), findsOneWidget);
      expect(
        find.textContaining('没有跟任何机构、政府等合作'),
        findsOneWidget,
      );

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(toggleCalls, 0);

      await tester.tap(find.byKey(const ValueKey('fab_toggle_host')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('已知晓，继续启动'));
      await tester.pumpAndSettle();
      expect(toggleCalls, 1);

      await pumpHome(true);
      expect(find.text('停止被控服务'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('fab_toggle_host')));
      await tester.pump();
      expect(find.text('谨防诈骗'), findsNothing);
      expect(toggleCalls, 2);

      // English locale renders translated l10n strings for FAB & anti-fraud dialog
      await tester.pumpWidget(
        MaterialApp(
          locale: kEnUsLocale,
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: qlinkSupportedLocales,
          localeResolutionCallback: resolveQlinkLocale,
          theme: buildQlinkTheme(Brightness.light),
          home: HomePage(
            hostConfig: HostConfig(),
            hostInfo: LocalAgentInfo(
              deviceId: '111-222-333',
              hostname: 'macmini',
              osType: 'macos',
            ),
            hostRunning: false,
            onIssueQuickCode: (_) async => null,
            onRevokeQuickCodes: () {},
            onResetHostCert: () {},
            onToggleHostRunning: () {},
            onStartHostFreePort: () {},
            onHostPortChanged: (_) {},
            onHostConfigChanged: (_) {},
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('fab_toggle_host')));
      await tester.pumpAndSettle();
      expect(find.text('Beware of Scams'), findsOneWidget);
      expect(find.text('I Understand, Start Host'), findsOneWidget);
    },
  );

  testWidgets(
    'RemoteDeviceCard shows launching spinner and disables duplicate taps while opening remote window',
    (tester) async {
      final dev = RemoteDevice(
        id: 'launch-1',
        hostname: 'Mac Studio',
        address: '192.168.10.20:21116',
        deviceId: '444-555-666',
        osType: 'macos',
        osArch: 'aarch64',
        onlineState: DeviceOnlineState.online,
        linkType: LinkRouteType.lanDirect,
        rttMs: 1.5,
      );
      var controlTaps = 0;

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: buildQlinkTheme(Brightness.light),
          home: Scaffold(
            body: SizedBox(
              width: 380,
              child: RemoteDeviceCard(
                device: dev,
                isControlling: false,
                isControlLaunching: true,
                onControl: () => controlTaps++,
                onSpeedTest: () {},
                onUpdatePin: () {},
                onFiles: () {},
                onTerminal: () {},
                onClipboard: () {},
                onPresent: () {},
                onTogglePin: () {},
                onEdit: () {},
                onDelete: () {},
                onCopyText: (_) {},
              ),
            ),
          ),
        ),
      );

      expect(find.text('正在打开窗口...'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      final btnFinder = find.ancestor(
        of: find.text('正在打开窗口...'),
        matching: find.byType(FilledButton),
      );
      expect(tester.getSize(btnFinder).height, greaterThanOrEqualTo(40.0));
      await tester.tap(find.text('正在打开窗口...'));
      await tester.pump();
      expect(controlTaps, 0);
    },
  );

  test('QlinkFonts & buildQlinkTheme configure cross-platform CJK and monospace font fallbacks', () {
    expect(QlinkFonts.uiFallback, isNotEmpty);
    expect(QlinkFonts.monoFamily, isNotEmpty);
    expect(QlinkFonts.monoFallback, isNotEmpty);

    final light = buildQlinkTheme(Brightness.light);
    expect(light.textTheme.bodyMedium?.fontFamilyFallback, isNotEmpty);

    final mono = QlinkFonts.mono(fontSize: 12);
    expect(mono.fontFamily, QlinkFonts.monoFamily);
    expect(mono.fontFamilyFallback, QlinkFonts.monoFallback);

    expect(qlinkLocalizationsDelegates, contains(AppLocalizations.delegate));
    for (final d in GlobalMaterialLocalizations.delegates) {
      expect(qlinkLocalizationsDelegates, contains(d));
    }
    expect(qlinkSupportedLocales, contains(kZhCnLocale));
    expect(qlinkSupportedLocales, contains(kEnUsLocale));
    expect(resolveQlinkLocale(null, qlinkSupportedLocales), kZhCnLocale);
    expect(
      resolveQlinkLocale(const Locale('zh'), qlinkSupportedLocales),
      kZhCnLocale,
    );
    expect(resolveQlinkLocale(kZhCnLocale, qlinkSupportedLocales), kZhCnLocale);
    expect(
      resolveQlinkLocale(const Locale('en'), qlinkSupportedLocales),
      kEnUsLocale,
    );
    expect(localeToSlug(kZhCnLocale), 'zh_CN');
    expect(parseLocaleSlug('zh_CN'), kZhCnLocale);
    expect(parseLocaleSlug('en'), const Locale('en'));
  });

  testWidgets('AppLogStore records entries and showAppLogDialog renders & copies report', (tester) async {
    AppLogStore.instance.clear();
    AppLogStore.instance.info('remote', 'Connecting to linux-host');
    AppLogStore.instance.error('decoder', 'VideoToolbox H.264 status=-12909');

    expect(AppLogStore.instance.entries.value.length, 2);
    expect(AppLogStore.instance.errorCount.value, 1);
    final exported = AppLogStore.instance.exportText();
    expect(exported, contains('Connecting to linux-host'));
    expect(exported, contains('VideoToolbox H.264 status=-12909'));

    String? copiedText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData' && call.arguments is Map) {
          copiedText = (call.arguments as Map)['text']?.toString();
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildQlinkTheme(Brightness.light),
        locale: kZhCnLocale,
        localizationsDelegates: qlinkLocalizationsDelegates,
        supportedLocales: qlinkSupportedLocales,
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => showAppLogDialog(ctx),
                child: const Text('打开日志'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开日志'));
    await tester.pumpAndSettle();

    expect(find.text('运行与诊断日志'), findsOneWidget);
    expect(find.textContaining('VideoToolbox H.264 status=-12909'), findsOneWidget);
    expect(find.text('复制日志'), findsOneWidget);

    await tester.tap(find.text('复制日志'));
    await tester.pump();
    expect(copiedText, contains('VideoToolbox H.264 status=-12909'));
  });

  test('DeviceStore keeps card order stable after remote desktop connect', () {
    final dir = Directory.systemTemp.createTempSync('qlink_order_test_');
    try {
      final store = DeviceStore(customPath: '${dir.path}/devices.json');
      store.addOrUpdateManual(
        RemoteDevice(
          id: 'dev-a',
          deviceId: '100-000-001',
          hostname: 'alpha-host',
          address: '192.168.1.10:21116',
          onlineState: DeviceOnlineState.online,
        ),
      );
      store.addOrUpdateManual(
        RemoteDevice(
          id: 'dev-b',
          deviceId: '100-000-002',
          hostname: 'beta-host',
          address: '192.168.1.11:21116',
          onlineState: DeviceOnlineState.online,
        ),
      );
      store.addOrUpdateManual(
        RemoteDevice(
          id: 'dev-c',
          deviceId: '100-000-003',
          hostname: 'gamma-host',
          address: '192.168.1.12:21116',
          onlineState: DeviceOnlineState.unknown,
        ),
      );

      final before = store.devices.map((d) => d.id).toList();
      expect(before, ['dev-a', 'dev-b', 'dev-c']);

      // Simulate connecting via remote desktop to the unknown/offline third device
      // or the second device: existing card positions must not jump.
      store.upsertConnected(
        target: '100-000-002',
        deviceId: '100-000-002',
        hostname: 'beta-host',
        rttMs: 1.5,
      );
      store.upsertConnected(
        target: '100-000-003',
        deviceId: '100-000-003',
        hostname: 'gamma-host',
        rttMs: 3.2,
      );
      expect(store.devices.map((d) => d.id).toList(), before);

      // Even an explicit sort does not reorder by lastConnectedAt.
      store.sort();
      expect(store.devices.map((d) => d.id).toList(), before);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  test('ToolWindowPayload.tryParseLinuxWindowArgs roundtrips base64 CLI args', () {
    final payload = ToolWindowPayload(
      kind: ToolWindowKind.remoteDesktop,
      mainWindowId: 'linux_main',
      instanceKey: 'remote_desktop:100-000-001',
      device: RemoteDevice(
        id: 'dev-1',
        deviceId: '100-000-001',
        hostname: 'linux-host',
        address: '192.168.1.20:21116',
        osType: 'linux',
      ),
      certFingerprint: '0123456789abcdef',
      accessSecret: 'secret-pass-1234',
      settings: SelfHostedSettings(),
      themeMode: ThemeMode.dark,
      localeCode: 'zh_CN',
      title: '远程控制 · linux-host',
      width: 1280,
      height: 820,
    );
    final b64 = base64Encode(utf8.encode(payload.encode()));
    final parsed = ToolWindowPayload.tryParseLinuxWindowArgs([
      '--some-flag',
      ToolWindowPayload.linuxWindowArgFlag,
      b64,
    ]);
    expect(parsed, isNotNull);
    expect(parsed!.kind, ToolWindowKind.remoteDesktop);
    expect(parsed.instanceKey, 'remote_desktop:100-000-001');
    expect(parsed.device.hostname, 'linux-host');
    expect(ToolWindowPayload.tryParseLinuxWindowArgs(['--other']), isNull);
    expect(
      ToolWindowPayload.tryParseLinuxWindowArgs([
        ToolWindowPayload.linuxWindowArgFlag,
        'not-valid-base64!!!',
      ]),
      isNull,
    );
  });
}
