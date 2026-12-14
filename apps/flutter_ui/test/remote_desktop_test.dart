import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qlink_ui/bridge.dart';
import 'package:qlink_ui/device_store.dart';
import 'package:qlink_ui/keyboard_mapper.dart';
import 'package:qlink_ui/l10n/l10n.dart';
import 'package:qlink_ui/pages/remote_desktop_page.dart';
import 'package:qlink_ui/remote_native_bridge.dart';
import 'package:qlink_ui/theme.dart';
import 'package:qlink_ui/window_manager.dart';

class FakeRemoteControlSession implements RemoteControlSession {
  @override
  final int textureId = -1;
  @override
  final String target = '192.168.1.10:21116';
  @override
  final ValueNotifier<Size> videoSize = ValueNotifier(const Size(2560, 1440));
  @override
  final ValueNotifier<LiveTelemetry?> telemetry = ValueNotifier(
    const LiveTelemetry(
      sessionId: 'test-1',
      rttMs: 2,
      actualFps: 60.0,
      targetFps: 60,
      width: 2560,
      height: 1440,
      quality: 90,
      lastFrameKb: 18,
      strategyLabel: '2K 超清',
      autoFps: false,
      autoClarity: false,
      autoQuality: false,
      policyFps: 60,
      policyWidth: 2560,
      policyQuality: 90,
      transportLabel: 'QUIC-TLS',
      targetsCount: 1,
      framesSent: 120,
    ),
  );
  @override
  final ValueNotifier<PeerMetadata?> peerMeta = ValueNotifier(null);
  @override
  final ValueNotifier<String> codecLabel = ValueNotifier('HEVC 硬解');
  @override
  final ValueNotifier<bool> connected = ValueNotifier(true);
  @override
  final ValueNotifier<String?> errorMessage = ValueNotifier(null);
  @override
  final ValueNotifier<String?> closeReason = ValueNotifier(null);
  @override
  final ValueNotifier<bool> closed = ValueNotifier(false);

  final List<String> events = [];

  @override
  void sendMouseMove(int x, int y, {bool relative = true}) {
    events.add('move:$x,$y,$relative');
  }

  @override
  void sendMouseButton(int button, bool pressed) {
    events.add('btn:$button,$pressed');
  }

  @override
  void sendMouseWheel(int dx, int dy) {
    events.add('wheel:$dx,$dy');
  }

  @override
  void sendKey(int scancode, bool pressed) {
    events.add('key:$scancode,$pressed');
  }

  @override
  void sendKeyTap(int scancode) {
    sendKey(scancode, true);
    sendKey(scancode, false);
  }

  @override
  void sendCombo(List<int> modifiers, int keyCode, {bool shift = false}) {
    for (final m in modifiers) {
      sendKey(m, true);
    }
    if (shift) sendKey(QlinkKeyCodes.shift, true);
    sendKeyTap(keyCode);
    if (shift) sendKey(QlinkKeyCodes.shift, false);
    for (final m in modifiers.reversed) {
      sendKey(m, false);
    }
  }

  @override
  void sendText(String text) {
    events.add('text:$text');
  }

  @override
  void releaseAllKeys() {
    events.add('release_all');
  }

  @override
  void sendPolicy({
    int? fps,
    int? maxWidth,
    int? quality,
    String? preset,
    String? codec,
  }) {
    events.add('policy:$fps,$maxWidth,$quality,$preset,$codec');
  }

  @override
  void setDecoderMode(String mode) {
    events.add('decoder:$mode');
  }

  @override
  void requestKeyframe() {
    events.add('keyframe');
  }

  @override
  Future<void> stop() async {
    events.add('stop');
  }
}

void main() {
  test('keyboard mapper covers letters, digits, F1-F12, and ASCII combos', () {
    expect(physicalKeyToJsKeyCode(PhysicalKeyboardKey.keyA), 65);
    expect(physicalKeyToJsKeyCode(PhysicalKeyboardKey.keyZ), 90);
    expect(physicalKeyToJsKeyCode(PhysicalKeyboardKey.digit0), 48);
    expect(physicalKeyToJsKeyCode(PhysicalKeyboardKey.f1), 112);
    expect(physicalKeyToJsKeyCode(PhysicalKeyboardKey.f12), 123);
    expect(physicalKeyToJsKeyCode(PhysicalKeyboardKey.escape), 27);
    expect(physicalKeyToJsKeyCode(PhysicalKeyboardKey.metaLeft), 91);

    final lowerC = asciiCharToKeyCombo('c');
    expect(lowerC, (keyCode: 67, needsShift: false));
    final upperA = asciiCharToKeyCombo('A');
    expect(upperA, (keyCode: 65, needsShift: true));
    final bang = asciiCharToKeyCombo('!');
    expect(bang, (keyCode: 49, needsShift: true));
  });

  testWidgets(
    'RemoteDesktopPage renders macOS shortcut labels, sticky modifiers, virtual keyboard, and IME text',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final fake = FakeRemoteControlSession();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildQlinkTheme(Brightness.light),
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: RemoteDesktopPage(
            session: fake,
            title: 'macmini',
            initialPeerOs: 'macos',
            desktopMode: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // macOS-specific modifier badges & copy/paste shortcuts
      expect(find.text('⌘Cmd'), findsOneWidget);
      expect(find.text('⌥Opt'), findsOneWidget);
      expect(find.text('⌘C'), findsOneWidget);

      // Tap sticky Cmd once -> tap Esc -> one-shot Cmd releases automatically
      await tester.tap(find.text('⌘Cmd'));
      await tester.pump();
      expect(fake.events.contains('key:91,true'), isTrue);

      await tester.tap(find.text('Esc'));
      await tester.pump();
      expect(fake.events.contains('key:27,true'), isTrue);
      expect(fake.events.contains('key:27,false'), isTrue);
      expect(fake.events.contains('key:91,false'), isTrue);

      // Open virtual PC keyboard and tap 'Q'
      await tester.tap(find.text('PC键'));
      await tester.pump();
      expect(find.text('Space'), findsOneWidget);
      await tester.tap(find.text('Q'));
      await tester.pump();
      expect(fake.events.contains('key:81,true'), isTrue);
      expect(fake.events.contains('key:81,false'), isTrue);

      // Dispose releases all keys & stops session cleanly
      await tester.pumpWidget(const SizedBox.shrink());
      expect(fake.events.contains('release_all'), isTrue);
      expect(fake.events.contains('stop'), isTrue);
    },
  );

  testWidgets(
    'RemoteDesktopPage shows capture error reason and clears when error resets',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final fake = FakeRemoteControlSession();
      fake.telemetry.value = null;
      fake.videoSize.value = const Size(1920, 1080);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildQlinkTheme(Brightness.light),
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: RemoteDesktopPage(
            session: fake,
            title: 'macmini',
            initialPeerOs: 'macos',
            desktopMode: false,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('正在等待远端视频流...'), findsOneWidget);

      fake.errorMessage.value =
          '被控端 macOS 录屏权限被系统拒绝（TCC）\n请在系统设置中重新勾选授权';
      await tester.pump();

      expect(find.text('无法获取远端画面'), findsOneWidget);
      expect(find.text('被控端 macOS 录屏权限被系统拒绝（TCC）'), findsOneWidget);
      expect(find.text('请在系统设置中重新勾选授权'), findsOneWidget);

      await tester.tap(find.text('刷新重试'));
      await tester.pump();
      expect(fake.events.contains('keyframe'), isTrue);

      fake.errorMessage.value = null;
      await tester.pump();
      expect(find.text('无法获取远端画面'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'RemoteDesktopPage desktop mode renders desktop HUD, forwards hover/click/wheel, and triggers onFirstFrame',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final fake = FakeRemoteControlSession();
      int firstFrameCalls = 0;
      int fullscreenCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildQlinkTheme(Brightness.light),
          locale: const Locale('zh'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: RemoteDesktopPage(
            session: fake,
            title: 'macmini',
            initialPeerOs: 'macos',
            desktopMode: true,
            onFirstFrame: () => firstFrameCalls++,
            onToggleFullscreen: () => fullscreenCalls++,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Desktop HUD items present; mobile controls absent.
      expect(firstFrameCalls, 1);
      expect(find.text('键鼠'), findsOneWidget);
      expect(find.text('1:1'), findsOneWidget);
      expect(find.text('调策略'), findsOneWidget);
      expect(find.text('全屏'), findsOneWidget);
      expect(find.text('触控板'), findsNothing);
      expect(find.text('PC键'), findsNothing);
      expect(find.text('⌘Cmd'), findsNothing);

      // Hover, click, and wheel events forward to remote session.
      final center = tester.getCenter(find.byType(RemoteDesktopPage));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: center);
      await tester.pump();
      await mouse.moveTo(center + const Offset(40, 20));
      await tester.pump();
      await mouse.down(center + const Offset(40, 20));
      await tester.pump();
      await mouse.up();
      await tester.pump();

      final box = tester.getRect(find.byType(RemoteDesktopPage));
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: box.center,
          scrollDelta: const Offset(0, -120),
        ),
      );
      await tester.pump();

      expect(fake.events.any((e) => e.startsWith('move:') && e.endsWith(',false')), isTrue);
      expect(fake.events.contains('btn:0,true'), isTrue);
      expect(fake.events.contains('btn:0,false'), isTrue);
      expect(fake.events.contains('wheel:0,120'), isTrue);

      // Toggling 1:1 -> 适应, 全屏 -> callback, and 键鼠 off -> release_all
      await tester.tap(find.text('1:1'));
      await tester.pump();
      expect(find.text('适应'), findsOneWidget);

      await tester.tap(find.text('全屏'));
      await tester.pump();
      expect(fullscreenCalls, 1);

      fake.events.clear();
      await tester.tap(find.text('键鼠'));
      await tester.pump();
      expect(fake.events.contains('release_all'), isTrue);

      // While input paused, clicks do not forward to remote session.
      await mouse.down(center);
      await mouse.up();
      await tester.pump();
      expect(fake.events.any((e) => e.startsWith('btn:')), isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'RemoteDesktopPage keeps window open with error/reconnect/log actions on unexpected close, and closes only on user_stopped',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final fake = FakeRemoteControlSession();
      fake.telemetry.value = null;
      int closeCalls = 0;
      int reconnectCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildQlinkTheme(Brightness.light),
          locale: const Locale('zh', 'CN'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: qlinkSupportedLocales,
          home: RemoteDesktopPage(
            session: fake,
            title: 'ubuntu-lab',
            initialPeerOs: 'linux',
            desktopMode: true,
            onCloseRequested: () => closeCalls++,
            onReconnect: () => reconnectCalls++,
          ),
        ),
      );
      await tester.pump();

      // Unexpected error + disconnect must keep window open so user sees cause.
      fake.errorMessage.value = '控制通道断开: peer closed stream';
      fake.closeReason.value = '控制通道断开: peer closed stream';
      fake.closed.value = true;
      await tester.pump();

      expect(closeCalls, 0);
      expect(find.text('无法获取远端画面'), findsOneWidget);
      expect(find.text('复制原因'), findsOneWidget);
      expect(find.text('查看日志'), findsOneWidget);
      expect(find.text('重新连接'), findsOneWidget);

      await tester.tap(find.text('重新连接'));
      await tester.pump();
      expect(reconnectCalls, 1);

      // Clean user-initiated stop with no error triggers onCloseRequested.
      fake.closed.value = false;
      fake.errorMessage.value = null;
      fake.closeReason.value = 'user_stopped';
      fake.closed.value = true;
      await tester.pump();
      expect(closeCalls, 1);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'RemoteDesktopPage keeps waiting overlay until decoder reports a decoded frame',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final fake = FakeRemoteControlSession();
      fake.codecLabel.value = '硬解准备中...';
      int firstFrameCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildQlinkTheme(Brightness.light),
          locale: const Locale('zh', 'CN'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: qlinkSupportedLocales,
          home: RemoteDesktopPage(
            session: fake,
            title: 'ubuntu-lab',
            initialPeerOs: 'linux',
            desktopMode: true,
            onFirstFrame: () => firstFrameCalls++,
          ),
        ),
      );
      await tester.pump();

      // Even though telemetry.framesSent == 120, decoder hasn't decoded a frame yet.
      expect(find.text('正在等待远端视频流...'), findsOneWidget);
      expect(firstFrameCalls, 0);

      // Once local decoder finishes a frame and sets codecLabel, overlay hides & fires onFirstFrame.
      fake.codecLabel.value = 'H.264 硬解';
      await tester.pump();

      expect(find.text('正在等待远端视频流...'), findsNothing);
      expect(firstFrameCalls, 1);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Desktop HUD shows route, concise quality (2K), fps, rtt, speed without duplicate device title, and window title includes route',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final fake = FakeRemoteControlSession();
      fake.peerMeta.value = const PeerMetadata(
        target: '192.168.1.10:21116',
        deviceId: '100-200-300',
        hostname: 'macmini',
        osType: 'macos',
        osArch: 'aarch64',
        certFingerprint: '',
        remoteAddr: '192.168.1.10:21116',
        linkType: LinkRouteType.lanDirect,
        plaintext: false,
        rttMs: 2.0,
      );
      fake.telemetry.value = const LiveTelemetry(
        sessionId: 'test-hud',
        rttMs: 2,
        actualFps: 60.0,
        targetFps: 60,
        width: 2560,
        height: 1440,
        quality: 90,
        lastFrameKb: 18,
        strategyLabel: '2K 超清',
        autoFps: false,
        autoClarity: false,
        autoQuality: false,
        policyFps: 60,
        policyWidth: 2560,
        policyQuality: 90,
        transportLabel: 'QUIC-TLS',
        targetsCount: 1,
        framesSent: 120,
        bytesPerSec: 3500000,
        frameDropPct: 2.5,
        framesDropped: 3,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildQlinkTheme(Brightness.light),
          locale: const Locale('zh', 'CN'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: qlinkSupportedLocales,
          home: RemoteDesktopPage(
            session: fake,
            title: 'macmini',
            initialPeerOs: 'macos',
            desktopMode: true,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('macmini'), findsNothing);
      expect(find.text('局域网直连'), findsOneWidget);
      expect(find.text('2K'), findsOneWidget);
      expect(find.text('60 fps'), findsOneWidget);
      expect(find.text('2 ms'), findsOneWidget);
      expect(find.text('丢帧 2.5%'), findsOneWidget);
      expect(find.text('3.3 MB/s'), findsOneWidget);
      expect(find.text('HEVC 硬解'), findsOneWidget);

      final parsed = LiveTelemetry.tryParse(
        '{"session_id":"s1","rtt_ms":3,"actual_fps":60,"target_fps":60,"width":1920,"height":1080,"quality":85,"last_frame_kb":12,"strategy_label":"1080P","auto_fps":false,"auto_clarity":false,"auto_quality":false,"policy_fps":60,"policy_width":1920,"policy_quality":85,"transport_label":"QUIC","targets_count":1,"frames_sent":100,"frame_drop_pct":1.8,"frames_dropped":4}',
      );
      expect(parsed, isNotNull);
      expect(parsed!.frameDropPct, 1.8);
      expect(parsed.framesDropped, 4);

      final payload = ToolWindowPayload(
        kind: ToolWindowKind.remoteDesktop,
        mainWindowId: 'main',
        instanceKey: 'remote_desktop:100-200-300',
        device: RemoteDevice(
          id: 'd1',
          deviceId: '100-200-300',
          hostname: 'macmini',
          address: '192.168.1.10:21116',
          linkType: LinkRouteType.lanDirect,
        ),
        certFingerprint: '',
        accessSecret: '',
        settings: SelfHostedSettings(),
        themeMode: ThemeMode.light,
        localeCode: 'zh_CN',
        title: '远程控制 · macmini',
        width: 1280,
        height: 820,
      );
      final zh = lookupAppLocalizations(const Locale('zh'));
      expect(payload.localizedTitle(zh), '远程桌面控制 · macmini · 局域网直连');
      expect(
        payload.localizedTitle(zh, linkType: LinkRouteType.p2pPunch),
        '远程桌面控制 · macmini · NAT 打洞',
      );
      expect(
        payload.localizedTitle(zh, linkType: LinkRouteType.relay),
        '远程桌面控制 · macmini · 公网中转',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Desktop mode hides local cursor over active video, restores on pause/error/unfocus, and docks HUD flush at top with zero gap',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final fake = FakeRemoteControlSession();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildQlinkTheme(Brightness.light),
          locale: const Locale('zh', 'CN'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: qlinkSupportedLocales,
          home: RemoteDesktopPage(
            session: fake,
            title: 'macmini',
            initialPeerOs: 'macos',
            desktopMode: true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Docked HUD is flush at top/left/right with zero outer gap and sits above video.
      final hudFinder = find.byKey(const ValueKey('desktop_docked_hud'));
      expect(hudFinder, findsOneWidget);
      final hudRect = tester.getRect(hudFinder);
      expect(hudRect.top, 0.0);
      expect(hudRect.left, 0.0);
      expect(hudRect.right, 1280.0);

      final videoRegionFinder = find.byKey(
        const ValueKey('desktop_video_mouse_region'),
      );
      expect(videoRegionFinder, findsOneWidget);
      final videoRect = tester.getRect(videoRegionFinder);
      expect(videoRect.top, greaterThanOrEqualTo(hudRect.bottom));

      // 2. Local cursor is hidden when stream is ready and desktop input is enabled.
      MouseRegion videoMouseRegion() =>
          tester.widget<MouseRegion>(videoRegionFinder);
      expect(videoMouseRegion().cursor, SystemMouseCursors.none);

      // 3. Disabling desktop input restores local cursor (grab for pan/zoom).
      await tester.tap(find.text('键鼠'));
      await tester.pump();
      expect(videoMouseRegion().cursor, SystemMouseCursors.grab);

      // Re-enable desktop input -> cursor hides again.
      await tester.tap(find.text('键鼠'));
      await tester.pump();
      expect(videoMouseRegion().cursor, SystemMouseCursors.none);

      // 4. Error state restores basic local cursor.
      fake.errorMessage.value = '连接中断';
      await tester.pump();
      expect(videoMouseRegion().cursor, SystemMouseCursors.basic);

      fake.errorMessage.value = null;
      await tester.pump();
      expect(videoMouseRegion().cursor, SystemMouseCursors.none);

      // 5. Window losing focus restores basic local cursor; resuming hides it again.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(videoMouseRegion().cursor, SystemMouseCursors.basic);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(videoMouseRegion().cursor, SystemMouseCursors.none);

      // 6. Hiding HUD shows a flush top=0 restore handle; tapping it restores HUD.
      await tester.tap(find.byIcon(Icons.visibility_off_outlined));
      await tester.pump();
      expect(hudFinder, findsNothing);

      final handleFinder = find.byKey(
        const ValueKey('desktop_hud_restore_handle'),
      );
      expect(handleFinder, findsOneWidget);
      expect(tester.getRect(handleFinder).top, 0.0);

      await tester.tap(handleFinder);
      await tester.pump();
      expect(hudFinder, findsOneWidget);

      // 7. Clicking HUD codec chip opens strategy sheet with codec & decoder selectors.
      await tester.tap(find.text('HEVC 硬解'));
      await tester.pumpAndSettle();
      expect(find.text('编解码方式'), findsOneWidget);
      expect(find.text('H.264'), findsOneWidget);
      expect(find.text('强制软解'), findsOneWidget);

      fake.events.clear();
      await tester.tap(find.text('H.264'));
      await tester.pump();
      expect(fake.events.contains('policy:null,null,null,null,h264'), isTrue);
      expect(fake.events.contains('keyframe'), isTrue);

      fake.events.clear();
      await tester.tap(find.text('强制软解'));
      await tester.pump();
      expect(fake.events.contains('decoder:software'), isTrue);
      expect(fake.events.contains('keyframe'), isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('ProbeResult.tryParse marks 100% packet loss as offline instead of online', () {
    final res = ProbeResult.tryParse(
      '{"online":true,"status":"online","target":"10.0.0.5:21116","loss_pct":100.0,"rtt_avg_ms":15.0}',
    );
    expect(res, isNotNull);
    expect(res!.online, isFalse);
    expect(res.status, ProbeStatus.offline);
    expect(res.lossPct, 100.0);
    expect(res.error, isNotNull);

    final ok = ProbeResult.tryParse(
      '{"online":true,"status":"online","target":"10.0.0.5:21116","loss_pct":0.0,"rtt_avg_ms":2.5}',
    );
    expect(ok, isNotNull);
    expect(ok!.online, isTrue);
    expect(ok.status, ProbeStatus.online);
  });

  testWidgets(
    'RemoteDesktopPage restores persisted codec, decoder mode, and 1:1 scale on open and reports changes',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final fake = FakeRemoteControlSession();
      String? savedCodec;
      String? savedDecoder;
      bool? savedNative;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildQlinkTheme(Brightness.light),
          locale: const Locale('zh', 'CN'),
          localizationsDelegates: qlinkLocalizationsDelegates,
          supportedLocales: qlinkSupportedLocales,
          home: RemoteDesktopPage(
            session: fake,
            title: 'macmini',
            initialPeerOs: 'macos',
            initialFps: 60,
            initialWidth: 2560,
            initialQuality: 90,
            initialCodec: 'h264',
            initialDecoderMode: 'software',
            initialNativePixelMode: true,
            desktopMode: true,
            onPreferencesChanged: ({
              fps,
              width,
              quality,
              codec,
              decoderMode,
              nativePixelMode,
            }) {
              if (codec != null) savedCodec = codec;
              if (decoderMode != null) savedDecoder = decoderMode;
              if (nativePixelMode != null) savedNative = nativePixelMode;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Restored initial preferences auto-applied on open
      expect(fake.events.contains('decoder:software'), isTrue);
      expect(fake.events.contains('policy:null,null,null,null,h264'), isTrue);
      expect(find.text('适应'), findsOneWidget); // nativePixelMode == true

      // Toggling 1:1 notifies parent to persist
      await tester.tap(find.text('适应'));
      await tester.pump();
      expect(savedNative, isFalse);

      // Opening strategy sheet & switching codec + decoder notifies parent
      await tester.tap(find.text('HEVC 硬解'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('JPEG'));
      await tester.pump();
      expect(savedCodec, 'jpeg');

      await tester.tap(find.text('硬解优先'));
      await tester.pump();
      expect(savedDecoder, 'auto');

      // RemoteDevice JSON roundtrip preserves all 6 HUD preference fields
      final dev = RemoteDevice(
        id: 'dev-1',
        deviceId: '100-200-300',
        address: '192.168.1.10:21116',
        preferredFps: 60,
        preferredWidth: 2560,
        preferredQuality: 90,
        preferredCodec: 'jpeg',
        preferredDecoderMode: 'software',
        preferredNativePixelMode: true,
      );
      final restored = RemoteDevice.fromJson(dev.toJson());
      expect(restored.preferredFps, 60);
      expect(restored.preferredWidth, 2560);
      expect(restored.preferredQuality, 90);
      expect(restored.preferredCodec, 'jpeg');
      expect(restored.preferredDecoderMode, 'software');
      expect(restored.preferredNativePixelMode, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
