import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_logger.dart';
import '../bridge.dart';
import '../device_store.dart';
import '../keyboard_mapper.dart';
import '../l10n/l10n.dart';
import '../remote_native_bridge.dart';
import '../theme.dart';
import '../widgets.dart';

enum TouchControlMode { trackpad, direct }

enum ModifierLatch { off, oneshot, locked }

class RemoteDesktopPage extends StatefulWidget {
  final RemoteControlSession session;
  final String title;
  final String initialPeerOs;
  final int initialFps;
  final int initialWidth;
  final int initialQuality;
  final String initialCodec;
  final String initialDecoderMode;
  final bool initialNativePixelMode;
  final bool? desktopMode;
  final VoidCallback? onFirstFrame;
  final VoidCallback? onCloseRequested;
  final VoidCallback? onToggleFullscreen;
  final VoidCallback? onReconnect;
  final void Function({
    int? fps,
    int? width,
    int? quality,
    String? codec,
    String? decoderMode,
    bool? nativePixelMode,
  })? onPreferencesChanged;

  const RemoteDesktopPage({
    super.key,
    required this.session,
    required this.title,
    this.initialPeerOs = '',
    this.initialFps = 0,
    this.initialWidth = -1,
    this.initialQuality = 0,
    this.initialCodec = 'auto',
    this.initialDecoderMode = 'auto',
    this.initialNativePixelMode = false,
    this.desktopMode,
    this.onFirstFrame,
    this.onCloseRequested,
    this.onToggleFullscreen,
    this.onReconnect,
    this.onPreferencesChanged,
  });

  @override
  State<RemoteDesktopPage> createState() => _RemoteDesktopPageState();
}

class _RemoteDesktopPageState extends State<RemoteDesktopPage>
    with TextInputClient, DeltaTextInputClient, WidgetsBindingObserver {
  static const String _sentinel = '\u200B';
  static const TextEditingValue _resetEditingValue = TextEditingValue(
    text: _sentinel,
    selection: TextSelection.collapsed(offset: 1),
  );

  final GlobalKey _textureKey = GlobalKey();
  final TransformationController _transformCtrl = TransformationController();

  TouchControlMode _touchMode = TouchControlMode.trackpad;
  double _trackpadSensitivity = 1.6;
  bool _hudVisible = true;
  bool _shortcutBarPinned = true;
  bool _imeOpen = false;
  bool _virtualKeyboardOpen = false;
  bool _showFnRow = false;
  bool _landscapeLocked = false;

  late int _fps;
  late int _width;
  late String _codecChoice;
  late String _decoderMode;
  bool _appliedInitialCodec = false;

  // Sticky modifier latches
  ModifierLatch _ctrlLatch = ModifierLatch.off;
  ModifierLatch _altLatch = ModifierLatch.off;
  ModifierLatch _shiftLatch = ModifierLatch.off;
  ModifierLatch _metaLatch = ModifierLatch.off;

  // IME delta client state
  TextInputConnection? _textConn;
  TextEditingValue _editingValue = _resetEditingValue;

  // Trackpad pointer state
  final Map<int, Offset> _pointers = {};
  final Map<int, Offset> _downPos = {};
  final Map<int, int> _downMs = {};
  double _moveAccX = 0;
  double _moveAccY = 0;
  double _wheelAccX = 0;
  double _wheelAccY = 0;
  bool _doubleTapDragging = false;
  int _lastTapUpMs = 0;
  Offset _lastTapUpPos = Offset.zero;
  bool _twoFingerActive = false;
  int _twoFingerStartMs = 0;
  double _twoFingerMaxDist = 0;
  bool _didShowError = false;
  Timer? _waitHintTimer;
  bool _waitTimedOut = false;

  // Desktop mode state
  bool _desktopInputEnabled = true;
  bool _nativePixelMode = false;
  bool _desktopFullscreen = false;
  bool _didNotifyFirstFrame = false;
  bool _appFocused = true;
  int _pressedDesktopButtons = 0;
  int _lastDesktopMoveSentUs = 0;
  (int, int)? _lastDesktopMovePt;

  bool get _isDesktop =>
      widget.desktopMode ??
      (Platform.isMacOS || Platform.isLinux || Platform.isWindows);

  bool get _isVideoStreamReady {
    final errMsg = widget.session.errorMessage.value;
    final hasError = errMsg != null && errMsg.trim().isNotEmpty;
    if (hasError || !widget.session.connected.value) return false;
    final hasDecodedFrame = widget.session.codecLabel.value != '硬解准备中...';
    if (!hasDecodedFrame) return false;
    final hasFrames = (widget.session.telemetry.value?.framesSent ?? 0) > 0;
    final sizeChanged = widget.session.videoSize.value != const Size(1920, 1080);
    return hasFrames || sizeChanged;
  }

  bool get _shouldHideLocalCursor =>
      _isDesktop &&
      _desktopInputEnabled &&
      _appFocused &&
      _isVideoStreamReady;

  @override
  void initState() {
    super.initState();
    _fps = widget.initialFps;
    _width = widget.initialWidth;
    _codecChoice = widget.initialCodec.trim().isEmpty
        ? 'auto'
        : widget.initialCodec.trim();
    _decoderMode = widget.initialDecoderMode.trim().isEmpty
        ? 'auto'
        : widget.initialDecoderMode.trim();
    _nativePixelMode = widget.initialNativePixelMode;
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
    widget.session.errorMessage.addListener(_onSessionError);
    widget.session.closed.addListener(_onSessionClosed);
    widget.session.telemetry.addListener(_checkFirstFrameReady);
    widget.session.videoSize.addListener(_checkFirstFrameReady);
    widget.session.connected.addListener(_checkFirstFrameReady);
    widget.session.connected.addListener(_applyInitialCodecIfConnected);
    widget.session.codecLabel.addListener(_checkFirstFrameReady);
    if (_decoderMode != 'auto') {
      widget.session.setDecoderMode(_decoderMode);
    }
    _applyInitialCodecIfConnected();
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkFirstFrameReady());
    _waitHintTimer = Timer(const Duration(seconds: 6), () {
      if (mounted && !_waitTimedOut) {
        setState(() => _waitTimedOut = true);
      }
    });
  }

  void _applyInitialCodecIfConnected() {
    if (_appliedInitialCodec || _codecChoice == 'auto') return;
    if (!widget.session.connected.value) return;
    _appliedInitialCodec = true;
    widget.session.sendPolicy(codec: _codecChoice);
    widget.session.requestKeyframe();
  }

  @override
  void dispose() {
    _waitHintTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    widget.session.errorMessage.removeListener(_onSessionError);
    widget.session.closed.removeListener(_onSessionClosed);
    widget.session.telemetry.removeListener(_checkFirstFrameReady);
    widget.session.videoSize.removeListener(_checkFirstFrameReady);
    widget.session.connected.removeListener(_checkFirstFrameReady);
    widget.session.connected.removeListener(_applyInitialCodecIfConnected);
    widget.session.codecLabel.removeListener(_checkFirstFrameReady);
    _closeIme();
    if (_landscapeLocked) {
      SystemChrome.setPreferredOrientations(const []);
    }
    _transformCtrl.dispose();
    _releaseDesktopPressedButtons();
    widget.session.releaseAllKeys();
    widget.session.stop();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) {
      if (_appFocused && mounted) {
        setState(() => _appFocused = false);
      } else {
        _appFocused = false;
      }
      _clearAllStickyModifiers();
      _releaseDesktopPressedButtons();
      widget.session.releaseAllKeys();
    } else if (state == AppLifecycleState.resumed) {
      if (!_appFocused && mounted) {
        setState(() => _appFocused = true);
      } else {
        _appFocused = true;
      }
      widget.session.requestKeyframe();
    }
  }

  void _checkFirstFrameReady() {
    if (_didNotifyFirstFrame || !mounted) return;
    final errMsg = widget.session.errorMessage.value;
    final hasError = errMsg != null && errMsg.trim().isNotEmpty;
    final hasDecodedFrame = widget.session.codecLabel.value != '硬解准备中...';
    final hasFrames = (widget.session.telemetry.value?.framesSent ?? 0) > 0;
    final sizeChanged = widget.session.connected.value &&
        widget.session.videoSize.value != const Size(1920, 1080);
    if (hasError || (hasDecodedFrame && (hasFrames || sizeChanged))) {
      _didNotifyFirstFrame = true;
      widget.onFirstFrame?.call();
    }
  }

  void _requestClose() {
    if (widget.onCloseRequested != null) {
      widget.onCloseRequested!();
    } else {
      Navigator.of(context).maybePop();
    }
  }

  void _onSessionError() {
    final msg = widget.session.errorMessage.value;
    if (msg == null || msg.isEmpty) {
      _didShowError = false;
      return;
    }
    _checkFirstFrameReady();
    if (!_didShowError && mounted) {
      _didShowError = true;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  void _onSessionClosed() {
    if (!widget.session.closed.value || !mounted) return;
    final reason = widget.session.closeReason.value?.trim() ?? '';
    final errMsg = widget.session.errorMessage.value?.trim() ?? '';
    // Keep window open if session terminated unexpectedly or with an error so the
    // user can inspect/copy diagnostics instead of experiencing an instant close.
    if (reason == 'user_stopped' && errMsg.isEmpty) {
      _requestClose();
    }
  }

  String get _peerOs {
    final os = widget.session.peerMeta.value?.osType ?? widget.initialPeerOs;
    return os.trim().toLowerCase();
  }

  bool get _isRemoteMac => _peerOs == 'macos' || _peerOs == 'darwin';

  bool get _hasAnyStickyModifier =>
      _ctrlLatch != ModifierLatch.off ||
      _altLatch != ModifierLatch.off ||
      _shiftLatch != ModifierLatch.off ||
      _metaLatch != ModifierLatch.off;

  void _consumeOneShotModifiers() {
    bool changed = false;
    void releaseIfOneShot(ModifierLatch latch, int vk, void Function() clear) {
      if (latch == ModifierLatch.oneshot) {
        widget.session.sendKey(vk, false);
        clear();
        changed = true;
      }
    }

    releaseIfOneShot(_ctrlLatch, QlinkKeyCodes.ctrl, () => _ctrlLatch = ModifierLatch.off);
    releaseIfOneShot(_altLatch, QlinkKeyCodes.alt, () => _altLatch = ModifierLatch.off);
    releaseIfOneShot(_shiftLatch, QlinkKeyCodes.shift, () => _shiftLatch = ModifierLatch.off);
    releaseIfOneShot(_metaLatch, QlinkKeyCodes.metaLeft, () => _metaLatch = ModifierLatch.off);
    if (changed && mounted) {
      setState(() {});
    }
  }

  void _clearAllStickyModifiers() {
    if (!_hasAnyStickyModifier) return;
    if (_ctrlLatch != ModifierLatch.off) widget.session.sendKey(QlinkKeyCodes.ctrl, false);
    if (_altLatch != ModifierLatch.off) widget.session.sendKey(QlinkKeyCodes.alt, false);
    if (_shiftLatch != ModifierLatch.off) widget.session.sendKey(QlinkKeyCodes.shift, false);
    if (_metaLatch != ModifierLatch.off) widget.session.sendKey(QlinkKeyCodes.metaLeft, false);
    if (mounted) {
      setState(() {
        _ctrlLatch = ModifierLatch.off;
        _altLatch = ModifierLatch.off;
        _shiftLatch = ModifierLatch.off;
        _metaLatch = ModifierLatch.off;
      });
    }
  }

  void _cycleModifierLatch(
    ModifierLatch current,
    int vk,
    ValueChanged<ModifierLatch> assign, {
    bool forceLock = false,
  }) {
    final ModifierLatch next;
    if (forceLock) {
      next = current == ModifierLatch.locked
          ? ModifierLatch.off
          : ModifierLatch.locked;
    } else {
      next = switch (current) {
        ModifierLatch.off => ModifierLatch.oneshot,
        ModifierLatch.oneshot => ModifierLatch.off,
        ModifierLatch.locked => ModifierLatch.off,
      };
    }
    if (next == ModifierLatch.off && current != ModifierLatch.off) {
      widget.session.sendKey(vk, false);
    } else if (next != ModifierLatch.off && current == ModifierLatch.off) {
      widget.session.sendKey(vk, true);
    }
    setState(() => assign(next));
  }

  void _sendKeyWithStickyModifiers(int keyCode, {bool shift = false}) {
    if (shift && _shiftLatch == ModifierLatch.off) {
      widget.session.sendKey(QlinkKeyCodes.shift, true);
    }
    widget.session.sendKeyTap(keyCode);
    if (shift && _shiftLatch == ModifierLatch.off) {
      widget.session.sendKey(QlinkKeyCodes.shift, false);
    }
    _consumeOneShotModifiers();
  }

  // --- Physical Hardware Keyboard Handler ---
  bool _onHardwareKey(KeyEvent event) {
    if (!mounted) return false;
    if (_isDesktop && !_desktopInputEnabled) return false;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;
    final vk = physicalKeyToJsKeyCode(event.physicalKey);
    if (vk == null) return false;
    if (event is KeyDownEvent || event is KeyRepeatEvent) {
      widget.session.sendKey(vk, true);
      return true;
    }
    if (event is KeyUpEvent) {
      widget.session.sendKey(vk, false);
      return true;
    }
    return false;
  }

  // --- System Soft Keyboard (DeltaTextInputClient) ---
  void _openIme() {
    _textConn?.close();
    _editingValue = _resetEditingValue;
    final conn = TextInput.attach(
      this,
      const TextInputConfiguration(
        inputType: TextInputType.multiline,
        inputAction: TextInputAction.newline,
        enableDeltaModel: true,
        autocorrect: false,
        enableSuggestions: true,
      ),
    );
    conn.setEditingState(_editingValue);
    conn.show();
    setState(() {
      _textConn = conn;
      _imeOpen = true;
      _shortcutBarPinned = true;
    });
  }

  void _closeIme() {
    _textConn?.close();
    _textConn = null;
    if (_imeOpen && mounted) {
      setState(() => _imeOpen = false);
    } else {
      _imeOpen = false;
    }
  }

  void _toggleIme() {
    if (_imeOpen) {
      _closeIme();
    } else {
      setState(() => _virtualKeyboardOpen = false);
      _openIme();
    }
  }

  void _resetImeBuffer() {
    _editingValue = _resetEditingValue;
    _textConn?.setEditingState(_resetEditingValue);
  }

  @override
  TextEditingValue? get currentTextEditingValue => _editingValue;

  @override
  AutofillScope? get currentAutofillScope => null;

  @override
  void updateEditingValue(TextEditingValue value) {
    _editingValue = value;
  }

  @override
  void updateEditingValueWithDeltas(List<TextEditingDelta> textEditingDeltas) {
    var next = _editingValue;
    bool shouldReset = false;

    for (final delta in textEditingDeltas) {
      next = delta.apply(next);
      if (delta is TextEditingDeltaInsertion) {
        if (delta.composing.isCollapsed) {
          final committed = delta.textInserted.replaceAll(_sentinel, '');
          _commitInsertedText(committed);
          shouldReset = true;
        }
      } else if (delta is TextEditingDeltaDeletion) {
        if (delta.composing.isCollapsed && delta.textDeleted.isNotEmpty) {
          _sendKeyWithStickyModifiers(QlinkKeyCodes.backspace);
          shouldReset = true;
        }
      } else if (delta is TextEditingDeltaReplacement) {
        if (delta.composing.isCollapsed) {
          final rep = delta.replacementText.replaceAll(_sentinel, '');
          if (rep.isNotEmpty) {
            _commitInsertedText(rep);
          } else if (delta.textReplaced.isNotEmpty) {
            _sendKeyWithStickyModifiers(QlinkKeyCodes.backspace);
          }
          shouldReset = true;
        }
      } else if (delta is TextEditingDeltaNonTextUpdate) {
        if (next.composing.isCollapsed && next.text != _sentinel) {
          shouldReset = true;
        }
      }
    }

    _editingValue = next;
    if (shouldReset) {
      _resetImeBuffer();
    }
  }

  void _commitInsertedText(String text) {
    if (text.isEmpty) return;
    if (text == '\n' || text == '\r') {
      _sendKeyWithStickyModifiers(QlinkKeyCodes.enter);
      return;
    }
    if (text.length == 1 && _hasAnyStickyModifier) {
      final combo = asciiCharToKeyCombo(text);
      if (combo != null) {
        _sendKeyWithStickyModifiers(combo.keyCode, shift: combo.needsShift);
        return;
      }
    }
    widget.session.sendText(text);
  }

  @override
  void performAction(TextInputAction action) {
    if (action == TextInputAction.newline ||
        action == TextInputAction.done ||
        action == TextInputAction.send) {
      _sendKeyWithStickyModifiers(QlinkKeyCodes.enter);
      _resetImeBuffer();
    }
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void connectionClosed() {
    _textConn = null;
    if (mounted) {
      setState(() => _imeOpen = false);
    }
  }

  // --- Pointer / Trackpad / Direct Touch Handlers ---
  void _handlePointerDown(PointerDownEvent ev) {
    if (_touchMode != TouchControlMode.trackpad) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _pointers[ev.pointer] = ev.localPosition;
    _downPos[ev.pointer] = ev.localPosition;
    _downMs[ev.pointer] = now;

    if (_pointers.length == 1) {
      _twoFingerActive = false;
      if (now - _lastTapUpMs <= 260 &&
          (ev.localPosition - _lastTapUpPos).distance <= 40) {
        _doubleTapDragging = true;
        widget.session.sendMouseButton(0, true);
      }
    } else if (_pointers.length == 2) {
      if (_doubleTapDragging) {
        _doubleTapDragging = false;
        widget.session.sendMouseButton(0, false);
      }
      _twoFingerActive = true;
      _twoFingerStartMs = now;
      _twoFingerMaxDist = 0;
    }
  }

  void _handlePointerMove(PointerMoveEvent ev) {
    if (_touchMode != TouchControlMode.trackpad) return;
    _pointers[ev.pointer] = ev.localPosition;
    final down = _downPos[ev.pointer];
    if (down != null) {
      _twoFingerMaxDist = math.max(
        _twoFingerMaxDist,
        (ev.localPosition - down).distance,
      );
    }

    if (_pointers.length == 1 && !_twoFingerActive) {
      _moveAccX += ev.localDelta.dx * _trackpadSensitivity;
      _moveAccY += ev.localDelta.dy * _trackpadSensitivity;
      final ix = _moveAccX.truncate();
      final iy = _moveAccY.truncate();
      if (ix != 0 || iy != 0) {
        _moveAccX -= ix;
        _moveAccY -= iy;
        widget.session.sendMouseMove(ix, iy, relative: true);
      }
    } else if (_pointers.length == 2) {
      _wheelAccX += ev.localDelta.dx * 0.65;
      _wheelAccY += ev.localDelta.dy * 0.65;
      final wx = _wheelAccX.truncate();
      final wy = _wheelAccY.truncate();
      if (wx != 0 || wy != 0) {
        _wheelAccX -= wx;
        _wheelAccY -= wy;
        widget.session.sendMouseWheel(-wx, -wy);
      }
    }
  }

  void _handlePointerUpOrCancel(PointerEvent ev) {
    if (_touchMode != TouchControlMode.trackpad) {
      _pointers.remove(ev.pointer);
      _downPos.remove(ev.pointer);
      _downMs.remove(ev.pointer);
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final downP = _downPos[ev.pointer] ?? ev.localPosition;
    final downT = _downMs[ev.pointer] ?? now;

    if (_pointers.length == 1) {
      if (_doubleTapDragging) {
        _doubleTapDragging = false;
        widget.session.sendMouseButton(0, false);
      } else if (!_twoFingerActive &&
          (ev.localPosition - downP).distance < 10 &&
          (now - downT) < 260) {
        widget.session.sendMouseButton(0, true);
        widget.session.sendMouseButton(0, false);
        _lastTapUpMs = now;
        _lastTapUpPos = ev.localPosition;
      }
    } else if (_pointers.length == 2 && _twoFingerActive) {
      if (_twoFingerMaxDist < 14 && (now - _twoFingerStartMs) < 280) {
        widget.session.sendMouseButton(2, true);
        widget.session.sendMouseButton(2, false);
      }
    }

    _pointers.remove(ev.pointer);
    _downPos.remove(ev.pointer);
    _downMs.remove(ev.pointer);
    if (_pointers.isEmpty) {
      _twoFingerActive = false;
      _moveAccX = 0;
      _moveAccY = 0;
      _wheelAccX = 0;
      _wheelAccY = 0;
    }
  }

  (int, int)? _mapDirectToVideo(Offset localPos) {
    final ctx = _textureKey.currentContext;
    if (ctx == null) return null;
    final box = ctx.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    final sz = box.size;
    final v = widget.session.videoSize.value;
    if (sz.width <= 0 || sz.height <= 0 || v.width <= 0 || v.height <= 0) {
      return null;
    }
    final vx = ((localPos.dx / sz.width) * v.width)
        .round()
        .clamp(0, v.width.round());
    final vy = ((localPos.dy / sz.height) * v.height)
        .round()
        .clamp(0, v.height.round());
    return (vx, vy);
  }

  (int, int)? _mapGlobalToVideo(Offset globalPos) {
    final ctx = _textureKey.currentContext;
    if (ctx == null) return null;
    final box = ctx.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    return _mapDirectToVideo(box.globalToLocal(globalPos));
  }

  void _syncDesktopMouseButtons(int newButtons) {
    final prev = _pressedDesktopButtons;
    if (prev == newButtons) return;
    const mapping = [
      (kPrimaryMouseButton, 0),
      (kMiddleMouseButton, 1),
      (kSecondaryMouseButton, 2),
    ];
    for (final (mask, btnId) in mapping) {
      final wasDown = (prev & mask) != 0;
      final isDown = (newButtons & mask) != 0;
      if (!wasDown && isDown) {
        widget.session.sendMouseButton(btnId, true);
      } else if (wasDown && !isDown) {
        widget.session.sendMouseButton(btnId, false);
      }
    }
    _pressedDesktopButtons = newButtons;
  }

  void _releaseDesktopPressedButtons() {
    if (_pressedDesktopButtons != 0) {
      _syncDesktopMouseButtons(0);
    }
  }

  void _sendDesktopMouseMove(int x, int y, {bool force = false}) {
    final pt = (x, y);
    if (_lastDesktopMovePt == pt) return;
    final nowUs = DateTime.now().microsecondsSinceEpoch;
    if (!force && (nowUs - _lastDesktopMoveSentUs) < 8000) return;
    _lastDesktopMoveSentUs = nowUs;
    _lastDesktopMovePt = pt;
    widget.session.sendMouseMove(x, y, relative: false);
  }

  void _handleDesktopHover(PointerHoverEvent ev) {
    if (!_desktopInputEnabled) return;
    final pt = _mapGlobalToVideo(ev.position);
    if (pt != null) {
      _sendDesktopMouseMove(pt.$1, pt.$2);
    }
  }

  void _handleDesktopPointerDown(PointerDownEvent ev) {
    if (!_desktopInputEnabled) return;
    final pt = _mapGlobalToVideo(ev.position);
    if (pt != null) {
      _sendDesktopMouseMove(pt.$1, pt.$2, force: true);
    }
    _syncDesktopMouseButtons(ev.buttons);
  }

  void _handleDesktopPointerMove(PointerMoveEvent ev) {
    if (!_desktopInputEnabled) return;
    final pt = _mapGlobalToVideo(ev.position);
    if (pt != null) {
      _sendDesktopMouseMove(pt.$1, pt.$2);
    }
    _syncDesktopMouseButtons(ev.buttons);
  }

  void _handleDesktopPointerUpOrCancel(PointerEvent ev) {
    if (ev is PointerCancelEvent) {
      _releaseDesktopPressedButtons();
    } else {
      _syncDesktopMouseButtons(ev.buttons);
    }
  }

  void _handleDesktopPointerSignal(PointerSignalEvent ev) {
    if (!_desktopInputEnabled) return;
    if (ev is PointerScrollEvent) {
      final dx = -ev.scrollDelta.dx.round();
      final dy = -ev.scrollDelta.dy.round();
      if (dx != 0 || dy != 0) {
        widget.session.sendMouseWheel(dx, dy);
      }
    }
  }

  // --- Policy & Orientation Helpers ---
  void _toggleOrientation() {
    final next = !_landscapeLocked;
    setState(() => _landscapeLocked = next);
    if (next) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations(const []);
    }
  }

  void _applyPolicy({
    int? fps,
    int? maxWidth,
    int? quality,
    String? preset,
  }) {
    setState(() {
      if (preset != null) {
        switch (preset) {
          case 'original':
            _fps = 60;
            _width = 0;
          case 'high_fps':
            _fps = 120;
            _width = 1920;
          case 'eco':
            _fps = 30;
            _width = 854;
          default:
            _fps = 0;
            _width = -1;
        }
      }
      if (fps != null) _fps = fps;
      if (maxWidth != null) _width = maxWidth;
    });
    widget.session.sendPolicy(
      fps: fps,
      maxWidth: maxWidth,
      quality: quality,
      preset: preset,
    );
    widget.onPreferencesChanged?.call(
      fps: _fps,
      width: _width,
      quality: quality ?? _defaultQualityForWidth(_width),
    );
  }

  void _applyCodecChoice(String codec) {
    _appliedInitialCodec = true;
    setState(() => _codecChoice = codec);
    widget.session.sendPolicy(codec: codec);
    widget.session.requestKeyframe();
    widget.onPreferencesChanged?.call(codec: codec);
  }

  void _applyDecoderMode(String mode) {
    setState(() => _decoderMode = mode);
    widget.session.setDecoderMode(mode);
    widget.session.requestKeyframe();
    widget.onPreferencesChanged?.call(decoderMode: mode);
  }

  Future<void> _openStrategySheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: QlinkPalette.of(context).surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        final isZh = Localizations.localeOf(ctx).languageCode == 'zh';
        final pal = QlinkPalette.of(ctx);
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 20),
                child: ValueListenableBuilder<LiveTelemetry?>(
                  valueListenable: widget.session.telemetry,
                  builder: (_, tel, _) {
                    return SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                isZh ? '实时画质与解码策略' : 'Video & Decoder Strategy',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                  color: pal.inkPrimary,
                                ),
                              ),
                              const Spacer(),
                              TextButton.icon(
                                onPressed: () => widget.session.requestKeyframe(),
                                icon: const Icon(Icons.refresh_rounded, size: 16),
                                label: Text(isZh ? '刷新关键帧' : 'Keyframe'),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          QLiveStrategyPanel(
                            active: true,
                            telemetry: tel,
                            fps: _fps,
                            width: _width,
                            onPreset: (p) {
                              _applyPolicy(preset: p);
                              setSheetState(() {});
                            },
                            onFpsChanged: (v) {
                              _applyPolicy(fps: v);
                              setSheetState(() {});
                            },
                            onWidthChanged: (v) {
                              _applyPolicy(
                                maxWidth: v,
                                quality: _defaultQualityForWidth(v),
                              );
                              setSheetState(() {});
                            },
                          ),
                          const SizedBox(height: 14),
                          Divider(height: 1, color: pal.border),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              Icon(Icons.memory_rounded, size: 15, color: pal.brand),
                              const SizedBox(width: 6),
                              Text(
                                isZh ? '编解码方式' : 'Codec & Decoder',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: pal.inkPrimary,
                                ),
                              ),
                              const Spacer(),
                              ValueListenableBuilder<String>(
                                valueListenable: widget.session.codecLabel,
                                builder: (_, lbl, _) => Text(
                                  isZh ? '当前：$lbl' : 'Active: $lbl',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: pal.inkSecondary,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final opt in [
                                ('auto', isZh ? '自动' : 'Auto'),
                                ('hevc', 'HEVC'),
                                ('h264', 'H.264'),
                                ('jpeg', 'JPEG'),
                              ])
                                ChoiceChip(
                                  label: Text(opt.$2),
                                  selected: _codecChoice == opt.$1,
                                  onSelected: (selected) {
                                    if (!selected) return;
                                    _applyCodecChoice(opt.$1);
                                    setSheetState(() {});
                                  },
                                ),
                            ],
                          ),
                          if (_isDesktop) ...[
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Text(
                                  isZh ? '解码引擎' : 'Decoder',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: pal.inkSecondary,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    for (final opt in [
                                      ('auto', isZh ? '硬解优先' : 'Hardware'),
                                      ('software', isZh ? '强制软解' : 'Software'),
                                    ])
                                      ChoiceChip(
                                        label: Text(opt.$2),
                                        selected: _decoderMode == opt.$1,
                                        onSelected: (selected) {
                                          if (!selected) return;
                                          _applyDecoderMode(opt.$1);
                                          setSheetState(() {});
                                        },
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ],
                          if (!_isDesktop) ...[
                            const SizedBox(height: 14),
                            Row(
                              children: [
                                const Text('触控板灵敏度', style: TextStyle(fontSize: 13)),
                                Expanded(
                                  child: Slider(
                                    value: _trackpadSensitivity,
                                    min: 0.6,
                                    max: 3.2,
                                    divisions: 13,
                                    label:
                                        '${_trackpadSensitivity.toStringAsFixed(1)}x',
                                    onChanged: (v) {
                                      setState(() => _trackpadSensitivity = v);
                                      setSheetState(() {});
                                    },
                                  ),
                                ),
                                Text('${_trackpadSensitivity.toStringAsFixed(1)}x'),
                              ],
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
              ),
            );
          },
        );
      },
    );
  }

  int _defaultQualityForWidth(int w) {
    if (w < 0) return 0;
    if (w == 0) return 96;
    if (w <= 720) return 62;
    if (w <= 1024) return 68;
    if (w <= 1500) return 76;
    if (w <= 2100) return 84;
    if (w <= 2800) return 90;
    return 93;
  }

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final p = QlinkPalette.of(context);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    final videoCanvas = Positioned.fill(
      child: _isDesktop
          ? Listener(
              behavior: HitTestBehavior.opaque,
              onPointerHover: _handleDesktopHover,
              onPointerDown: _handleDesktopPointerDown,
              onPointerMove: _handleDesktopPointerMove,
              onPointerUp: _handleDesktopPointerUpOrCancel,
              onPointerCancel: _handleDesktopPointerUpOrCancel,
              onPointerSignal: _handleDesktopPointerSignal,
              child: InteractiveViewer(
                transformationController: _transformCtrl,
                constrained: !_nativePixelMode,
                minScale: _nativePixelMode ? 0.25 : 1.0,
                maxScale: 5.0,
                panEnabled: !_desktopInputEnabled || _nativePixelMode,
                scaleEnabled: true,
                child: Center(
                  child: ValueListenableBuilder<Size>(
                    valueListenable: widget.session.videoSize,
                    builder: (_, sz, _) {
                      final aspect = (sz.width > 0 && sz.height > 0)
                          ? (sz.width / sz.height)
                          : (16.0 / 9.0);
                      final dpr = MediaQuery.devicePixelRatioOf(context);
                      final rawVideo = widget.session.textureId >= 0
                          ? Texture(
                              textureId: widget.session.textureId,
                              filterQuality: _nativePixelMode
                                  ? FilterQuality.none
                                  : FilterQuality.medium,
                            )
                          : const ColoredBox(color: Color(0xFF0F172A));
                      final videoWithCursor = ListenableBuilder(
                        listenable: Listenable.merge([
                          widget.session.connected,
                          widget.session.errorMessage,
                          widget.session.codecLabel,
                          widget.session.telemetry,
                        ]),
                        builder: (_, child) {
                          final cursor = _shouldHideLocalCursor
                              ? SystemMouseCursors.none
                              : (_desktopInputEnabled
                                  ? SystemMouseCursors.basic
                                  : SystemMouseCursors.grab);
                          return MouseRegion(
                            key: const ValueKey('desktop_video_mouse_region'),
                            cursor: cursor,
                            child: child,
                          );
                        },
                        child: rawVideo,
                      );
                      if (_nativePixelMode &&
                          sz.width > 0 &&
                          sz.height > 0 &&
                          dpr > 0) {
                        return SizedBox(
                          key: _textureKey,
                          width: sz.width / dpr,
                          height: sz.height / dpr,
                          child: videoWithCursor,
                        );
                      }
                      return AspectRatio(
                        key: _textureKey,
                        aspectRatio: aspect,
                        child: videoWithCursor,
                      );
                    },
                  ),
                ),
              ),
            )
          : Listener(
              onPointerDown: _handlePointerDown,
              onPointerMove: _handlePointerMove,
              onPointerUp: _handlePointerUpOrCancel,
              onPointerCancel: _handlePointerUpOrCancel,
              child: InteractiveViewer(
                transformationController: _transformCtrl,
                minScale: 1.0,
                maxScale: 5.0,
                panEnabled: _touchMode == TouchControlMode.direct,
                scaleEnabled: _touchMode == TouchControlMode.direct,
                child: Center(
                  child: ValueListenableBuilder<Size>(
                    valueListenable: widget.session.videoSize,
                    builder: (_, sz, _) {
                      final aspect = (sz.width > 0 && sz.height > 0)
                          ? (sz.width / sz.height)
                          : (16.0 / 9.0);
                      Widget videoWidget = AspectRatio(
                        key: _textureKey,
                        aspectRatio: aspect,
                        child: widget.session.textureId >= 0
                            ? Texture(
                                textureId: widget.session.textureId,
                                filterQuality: FilterQuality.low,
                              )
                            : const ColoredBox(color: Color(0xFF0F172A)),
                      );

                      if (_touchMode == TouchControlMode.direct) {
                        videoWidget = GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapUp: (details) {
                            final pt = _mapDirectToVideo(details.localPosition);
                            if (pt != null) {
                              widget.session.sendMouseMove(
                                pt.$1,
                                pt.$2,
                                relative: false,
                              );
                              widget.session.sendMouseButton(0, true);
                              widget.session.sendMouseButton(0, false);
                            }
                          },
                          onLongPressStart: (details) {
                            final pt = _mapDirectToVideo(details.localPosition);
                            if (pt != null) {
                              widget.session.sendMouseMove(
                                pt.$1,
                                pt.$2,
                                relative: false,
                              );
                              widget.session.sendMouseButton(2, true);
                              widget.session.sendMouseButton(2, false);
                            }
                          },
                          child: videoWidget,
                        );
                      }
                      return videoWidget;
                    },
                  ),
                ),
              ),
            ),
    );

    // 2. Waiting / Connecting / Diagnostic Error Overlay before first video frame
    final statusOverlay = ValueListenableBuilder<String?>(
              valueListenable: widget.session.errorMessage,
              builder: (_, errMsg, _) {
                return ValueListenableBuilder<bool>(
                  valueListenable: widget.session.connected,
                  builder: (_, isConn, _) {
                    return ValueListenableBuilder<LiveTelemetry?>(
                      valueListenable: widget.session.telemetry,
                      builder: (_, tel, _) {
                        return ValueListenableBuilder<String>(
                          valueListenable: widget.session.codecLabel,
                          builder: (_, codecLbl, _) {
                        final hasDecodedFrame = codecLbl != '硬解准备中...';
                        final hasFrames = (tel?.framesSent ?? 0) > 0;
                        final hasError = errMsg != null && errMsg.trim().isNotEmpty;
                        if (isConn &&
                            hasDecodedFrame &&
                            hasFrames &&
                            !hasError) {
                          return const SizedBox.shrink();
                        }
                        if (isConn &&
                            hasDecodedFrame &&
                            !hasError &&
                            widget.session.videoSize.value !=
                                const Size(1920, 1080)) {
                          return const SizedBox.shrink();
                        }
                        if (hasError) {
                          final parts = errMsg.trim().split('\n');
                          final titleLine = parts.first;
                          final detailHint = parts.length > 1
                              ? parts.sublist(1).join('\n')
                              : s.remoteFrameErrorDefaultHint;
                          return Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 440),
                              child: QAlertBanner(
                                tone: QAlertTone.danger,
                                darkSurface: true,
                                icon: Icons.warning_amber_rounded,
                                title: s.remoteFrameErrorTitle,
                                margin: const EdgeInsets.symmetric(
                                  horizontal: 20,
                                ),
                                padding: const EdgeInsets.all(18),
                                borderRadius: 16,
                                body: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    SelectableText(
                                      titleLine,
                                      style: const TextStyle(
                                        color: Color(0xFFFCA5A5),
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    SelectableText(
                                      detailHint,
                                      style: TextStyle(
                                        color: Colors.white.withValues(
                                          alpha: 0.82,
                                        ),
                                        fontSize: 12.5,
                                        height: 1.45,
                                      ),
                                    ),
                                    const SizedBox(height: 14),
                                    ValueListenableBuilder<bool>(
                                      valueListenable: widget.session.closed,
                                      builder: (_, isClosed, _) {
                                        final canReconnect =
                                            isClosed && widget.onReconnect != null;
                                        return Wrap(
                                          spacing: 8,
                                          runSpacing: 8,
                                          alignment: WrapAlignment.end,
                                          children: [
                                            TextButton.icon(
                                              onPressed: () async {
                                                final messenger =
                                                    ScaffoldMessenger.of(context);
                                                final toast = s.toastReasonCopied;
                                                final txt =
                                                    '${errMsg.trim()}\n\n${AppLogStore.instance.exportText()}';
                                                await Clipboard.setData(
                                                  ClipboardData(text: txt),
                                                );
                                                if (!mounted) return;
                                                messenger.showSnackBar(
                                                  SnackBar(content: Text(toast)),
                                                );
                                              },
                                              icon: const Icon(
                                                Icons.copy_rounded,
                                                size: 15,
                                              ),
                                              label: Text(s.btnCopyReason),
                                            ),
                                            TextButton.icon(
                                              onPressed: () =>
                                                  showAppLogDialog(context),
                                              icon: const Icon(
                                                Icons.article_outlined,
                                                size: 15,
                                              ),
                                              label: Text(s.btnViewLogs),
                                            ),
                                            TextButton(
                                              onPressed: _requestClose,
                                              child: Text(s.btnCloseReturn),
                                            ),
                                            FilledButton.icon(
                                              onPressed: canReconnect
                                                  ? widget.onReconnect
                                                  : () => widget.session
                                                      .requestKeyframe(),
                                              icon: const Icon(
                                                Icons.refresh_rounded,
                                                size: 16,
                                              ),
                                              label: Text(
                                                canReconnect
                                                    ? s.btnReconnect
                                                    : s.btnRefreshRetry,
                                              ),
                                            ),
                                          ],
                                        );
                                      },
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        }
                        if (isConn && _waitTimedOut) {
                          return Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 420),
                              child: QAlertBanner(
                                tone: QAlertTone.warning,
                                darkSurface: true,
                                icon: Icons.hourglass_bottom_rounded,
                                title: s.remoteWaitTimeoutTitle,
                                message: s.remoteWaitTimeoutHint,
                                margin: const EdgeInsets.symmetric(
                                  horizontal: 20,
                                ),
                                padding: const EdgeInsets.all(16),
                                borderRadius: 14,
                                actionsAlignment: WrapAlignment.end,
                                actions: [
                                  FilledButton.tonalIcon(
                                    onPressed: () =>
                                        widget.session.requestKeyframe(),
                                    icon: const Icon(
                                      Icons.refresh_rounded,
                                      size: 16,
                                    ),
                                    label: Text(s.btnRequestFrameAgain),
                                  ),
                                ],
                              ),
                            ),
                          );
                        }
                        return IgnorePointer(
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 18,
                                vertical: 12,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.72),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.16),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  ),
                                  const SizedBox(width: 10),
                                  Text(
                                    isConn ? '正在等待远端视频流...' : '正在建立 QUIC 加密连接...',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                          },
                        );
                      },
                    );
                  },
                );
              },
            );

    if (_isDesktop) {
      return Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: false,
        body: Column(
          children: [
            if (_hudVisible) _buildTopHud(s, p),
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  videoCanvas,
                  statusOverlay,
                  if (!_hudVisible)
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: _buildDesktopHudRestoreHandle(s),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      resizeToAvoidBottomInset: false,
      body: SafeArea(
        child: Stack(
          fit: StackFit.expand,
          children: [
            videoCanvas,
            statusOverlay,

            // 3. Top Floating HUD Bar (Mobile)
            if (_hudVisible)
              Positioned(
                top: 8,
                left: 10,
                right: 10,
                child: _buildTopHud(s, p),
              )
            else
              Positioned(
                top: 10,
                right: 12,
                child: IconButton.filledTonal(
                  onPressed: () => setState(() => _hudVisible = true),
                  icon: const Icon(Icons.tune_rounded, size: 18),
                  tooltip: s.tooltipShowHud,
                ),
              ),

            // 4. Docked PC Shortcut Toolbar + Optional Full Virtual Keyboard (Mobile only)
            Positioned(
              left: 0,
              right: 0,
              bottom: bottomInset,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_shortcutBarPinned || _imeOpen) _buildShortcutToolbar(p),
                  if (_virtualKeyboardOpen) _buildVirtualPcKeyboard(p),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDesktopHudRestoreHandle(AppLocalizations s) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      child: Tooltip(
        message: s.tooltipShowHud,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            key: const ValueKey('desktop_hud_restore_handle'),
            onTap: () => setState(() => _hudVisible = true),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
              decoration: BoxDecoration(
                color: const Color(0xCC0F172A),
                borderRadius: const BorderRadius.vertical(
                  bottom: Radius.circular(8),
                ),
                border: Border(
                  left: BorderSide(color: Colors.white.withValues(alpha: 0.16)),
                  right: BorderSide(color: Colors.white.withValues(alpha: 0.16)),
                  bottom: BorderSide(color: Colors.white.withValues(alpha: 0.16)),
                ),
              ),
              child: const Icon(
                Icons.keyboard_arrow_down_rounded,
                color: Colors.white70,
                size: 16,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopHud(AppLocalizations s, QlinkPalette p) {
    final desktopIconConstraints = _isDesktop
        ? const BoxConstraints(minWidth: 28, minHeight: 28)
        : null;
    final desktopIconPadding = _isDesktop ? EdgeInsets.zero : null;

    return Listener(
      behavior: HitTestBehavior.opaque,
      child: Container(
        key: _isDesktop ? const ValueKey('desktop_docked_hud') : null,
        width: _isDesktop ? double.infinity : null,
        padding: _isDesktop
            ? const EdgeInsets.symmetric(horizontal: 8, vertical: 4)
            : const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: _isDesktop
            ? BoxDecoration(
                color: const Color(0xFF0F172A),
                border: Border(
                  bottom: BorderSide(
                    color: Colors.white.withValues(alpha: 0.10),
                  ),
                ),
              )
            : BoxDecoration(
                color: const Color(0xCC0F172A),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
              ),
        child: Row(
          children: [
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: desktopIconConstraints,
              padding: desktopIconPadding,
              onPressed: _requestClose,
              icon: const Icon(Icons.close_rounded, color: Colors.white, size: 18),
              tooltip: s.btnStopControl,
            ),
            if (_isDesktop) const SizedBox(width: 4),
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    if (!_isDesktop) ...[
                      Text(
                        widget.title,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    ValueListenableBuilder<PeerMetadata?>(
                      valueListenable: widget.session.peerMeta,
                      builder: (_, meta, _) {
                        final linkType = meta?.linkType ?? LinkRouteType.unknown;
                        final (routeLabel, routeIcon, _) =
                            resolveLinkRouteBadge(s, p, linkType);
                        if (routeLabel == null) {
                          return const SizedBox.shrink();
                        }
                        final hudRouteColor = switch (linkType) {
                          LinkRouteType.lanDirect => const Color(0xFF34D399),
                          LinkRouteType.p2pPunch => const Color(0xFF60A5FA),
                          LinkRouteType.relay => const Color(0xFFFBBF24),
                          LinkRouteType.unknown => const Color(0xFF94A3B8),
                        };
                        return Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: _hudChip(
                            routeLabel,
                            icon: routeIcon,
                            color: hudRouteColor,
                          ),
                        );
                      },
                    ),
                    ValueListenableBuilder<LiveTelemetry?>(
                      valueListenable: widget.session.telemetry,
                      builder: (_, tel, _) {
                        return ValueListenableBuilder<Size>(
                          valueListenable: widget.session.videoSize,
                          builder: (_, sz, _) {
                            final fps = tel?.actualFps ?? 0.0;
                            final rtt = tel?.rttMs ?? 0;
                            final bps = tel?.bytesPerSec ?? 0;
                            final dropPct = tel?.frameDropPct ?? 0.0;
                            final droppedTotal = tel?.framesDropped ?? 0;
                            final effW = (tel != null && tel.width > 0)
                                ? tel.width
                                : sz.width.round();
                            final effH = (tel != null && tel.height > 0)
                                ? tel.height
                                : sz.height.round();
                            final qualityLabel =
                                formatShortVideoQualityLabel(s, effW);

                            final fpsColor = fps >= 45
                                ? const Color(0xFF34D399)
                                : (fps >= 20
                                    ? const Color(0xFFFBBF24)
                                    : const Color(0xFFF87171));
                            final rttColor = rtt <= 25
                                ? const Color(0xFF34D399)
                                : (rtt <= 80
                                    ? const Color(0xFFFBBF24)
                                    : const Color(0xFFF87171));
                            final dropColor = dropPct <= 1.0
                                ? const Color(0xFF34D399)
                                : (dropPct <= 5.0
                                    ? const Color(0xFFFBBF24)
                                    : const Color(0xFFF87171));
                            final isZh =
                                Localizations.localeOf(context).languageCode ==
                                    'zh';
                            final dropText = isZh
                                ? '丢帧 ${dropPct.toStringAsFixed(1)}%'
                                : 'Drop ${dropPct.toStringAsFixed(1)}%';
                            final dropTooltip = isZh
                                ? '近 5 秒丢帧率 ${dropPct.toStringAsFixed(1)}% · 累计丢帧 $droppedTotal'
                                : '5s frame drop ${dropPct.toStringAsFixed(1)}% · total $droppedTotal';

                            return Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Tooltip(
                                  message: effW > 0 && effH > 0
                                      ? '$effW×$effH'
                                      : qualityLabel,
                                  child: _hudChip(
                                    qualityLabel,
                                    color: const Color(0xFFC084FC),
                                    onTap: _openStrategySheet,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                _hudChip(
                                  '${fps.toStringAsFixed(0)} fps',
                                  color: fpsColor,
                                ),
                                const SizedBox(width: 6),
                                _hudChip(
                                  '$rtt ms',
                                  color: rttColor,
                                ),
                                const SizedBox(width: 6),
                                Tooltip(
                                  message: dropTooltip,
                                  child: _hudChip(
                                    dropText,
                                    color: dropColor,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                _hudChip(
                                  formatByteRate(bps),
                                  color: const Color(0xFF38BDF8),
                                ),
                              ],
                            );
                          },
                        );
                      },
                    ),
                    const SizedBox(width: 6),
                    ValueListenableBuilder<String>(
                      valueListenable: widget.session.codecLabel,
                      builder: (_, lbl, _) {
                        final isZh =
                            Localizations.localeOf(context).languageCode ==
                                'zh';
                        return Tooltip(
                          message: isZh ? '点击切换编解码方式' : 'Switch codec & decoder',
                          child: _hudChip(
                            lbl,
                            onTap: _openStrategySheet,
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 6),
            if (_isDesktop) ...[
              _hudAction(
                icon: Icons.mouse_rounded,
                label: s.hudInput,
                active: _desktopInputEnabled,
                onTap: () {
                  final next = !_desktopInputEnabled;
                  if (!next) {
                    _releaseDesktopPressedButtons();
                    widget.session.releaseAllKeys();
                  }
                  setState(() => _desktopInputEnabled = next);
                },
              ),
              const SizedBox(width: 4),
              _hudAction(
                icon: _nativePixelMode
                    ? Icons.fit_screen_rounded
                    : Icons.aspect_ratio_rounded,
                label: _nativePixelMode ? s.hudFit : s.hudNativeScale,
                active: _nativePixelMode,
                onTap: () {
                  setState(() {
                    _nativePixelMode = !_nativePixelMode;
                    _transformCtrl.value = Matrix4.identity();
                  });
                  widget.onPreferencesChanged?.call(
                    nativePixelMode: _nativePixelMode,
                  );
                },
              ),
              const SizedBox(width: 4),
              _hudAction(
                icon: Icons.tune_rounded,
                label: s.hudStrategy,
                active: false,
                onTap: _openStrategySheet,
              ),
              const SizedBox(width: 4),
              _hudAction(
                icon: _desktopFullscreen
                    ? Icons.fullscreen_exit_rounded
                    : Icons.fullscreen_rounded,
                label: s.hudFullscreen,
                active: _desktopFullscreen,
                onTap: () {
                  setState(() => _desktopFullscreen = !_desktopFullscreen);
                  widget.onToggleFullscreen?.call();
                },
              ),
            ] else ...[
              _hudAction(
                icon: _touchMode == TouchControlMode.trackpad
                    ? Icons.touch_app_rounded
                    : Icons.ads_click_rounded,
                label: _touchMode == TouchControlMode.trackpad ? '触控板' : '直触',
                active: _touchMode == TouchControlMode.direct,
                onTap: () {
                  setState(() {
                    _touchMode = _touchMode == TouchControlMode.trackpad
                        ? TouchControlMode.direct
                        : TouchControlMode.trackpad;
                    if (_touchMode == TouchControlMode.trackpad) {
                      _transformCtrl.value = Matrix4.identity();
                    }
                  });
                },
              ),
              const SizedBox(width: 4),
              _hudAction(
                icon: Icons.keyboard_rounded,
                label: '输入',
                active: _imeOpen,
                onTap: _toggleIme,
              ),
              const SizedBox(width: 4),
              _hudAction(
                icon: Icons.keyboard_alt_outlined,
                label: 'PC键',
                active: _virtualKeyboardOpen,
                onTap: () {
                  if (_imeOpen) _closeIme();
                  setState(() => _virtualKeyboardOpen = !_virtualKeyboardOpen);
                },
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                onPressed: _toggleOrientation,
                icon: Icon(
                  _landscapeLocked
                      ? Icons.screen_lock_landscape_rounded
                      : Icons.screen_rotation_rounded,
                  color: Colors.white,
                  size: 18,
                ),
                tooltip: '横竖屏切换',
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                onPressed: _openStrategySheet,
                icon: const Icon(Icons.tune_rounded, color: Colors.white, size: 18),
                tooltip: '画质与帧率策略',
              ),
            ],
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: desktopIconConstraints,
              padding: desktopIconPadding,
              onPressed: () => showAppLogDialog(context),
              icon: const Icon(
                Icons.article_outlined,
                color: Colors.white70,
                size: 18,
              ),
              tooltip: s.tooltipViewCopyLogs,
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: desktopIconConstraints,
              padding: desktopIconPadding,
              onPressed: () => setState(() => _hudVisible = false),
              icon: const Icon(
                Icons.visibility_off_outlined,
                color: Colors.white70,
                size: 18,
              ),
              tooltip: s.tooltipHideHud,
            ),
          ],
        ),
      ),
    );
  }

  Widget _hudChip(
    String text, {
    IconData? icon,
    Color color = const Color(0xFF93C5FD),
    VoidCallback? onTap,
  }) {
    final chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12, color: color),
            const SizedBox(width: 4),
          ],
          Text(
            text,
            style: TextStyle(
              color: color,
              fontSize: 11,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return chip;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: chip,
    );
  }

  Widget _hudAction({
    required IconData icon,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: active
              ? const Color(0xFF2563EB)
              : Colors.white.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white, size: 15),
            const SizedBox(width: 4),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildShortcutToolbar(QlinkPalette p) {
    final isMac = _isRemoteMac;
    final primaryModCode = isMac ? QlinkKeyCodes.metaLeft : QlinkKeyCodes.ctrl;

    return Container(
      color: const Color(0xE60B1220),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_showFnRow)
            Padding(
              padding: const EdgeInsets.only(bottom: 5),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (int f = 1; f <= 12; f++)
                      Padding(
                        padding: const EdgeInsets.only(right: 5),
                        child: _keyChip(
                          'F$f',
                          onTap: () => _sendKeyWithStickyModifiers(111 + f),
                        ),
                      ),
                    _keyChip(
                      'Home',
                      onTap: () => _sendKeyWithStickyModifiers(QlinkKeyCodes.home),
                    ),
                    const SizedBox(width: 5),
                    _keyChip(
                      'End',
                      onTap: () => _sendKeyWithStickyModifiers(QlinkKeyCodes.end),
                    ),
                    const SizedBox(width: 5),
                    _keyChip(
                      'PgUp',
                      onTap: () => _sendKeyWithStickyModifiers(QlinkKeyCodes.pageUp),
                    ),
                    const SizedBox(width: 5),
                    _keyChip(
                      'PgDn',
                      onTap: () => _sendKeyWithStickyModifiers(QlinkKeyCodes.pageDown),
                    ),
                  ],
                ),
              ),
            ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _modChip(
                  label: isMac ? '⌃Ctrl' : 'Ctrl',
                  latch: _ctrlLatch,
                  onTap: () => _cycleModifierLatch(
                    _ctrlLatch,
                    QlinkKeyCodes.ctrl,
                    (v) => _ctrlLatch = v,
                  ),
                  onLongPress: () => _cycleModifierLatch(
                    _ctrlLatch,
                    QlinkKeyCodes.ctrl,
                    (v) => _ctrlLatch = v,
                    forceLock: true,
                  ),
                ),
                const SizedBox(width: 5),
                _modChip(
                  label: isMac ? '⌥Opt' : 'Alt',
                  latch: _altLatch,
                  onTap: () => _cycleModifierLatch(
                    _altLatch,
                    QlinkKeyCodes.alt,
                    (v) => _altLatch = v,
                  ),
                  onLongPress: () => _cycleModifierLatch(
                    _altLatch,
                    QlinkKeyCodes.alt,
                    (v) => _altLatch = v,
                    forceLock: true,
                  ),
                ),
                const SizedBox(width: 5),
                _modChip(
                  label: '⇧Shift',
                  latch: _shiftLatch,
                  onTap: () => _cycleModifierLatch(
                    _shiftLatch,
                    QlinkKeyCodes.shift,
                    (v) => _shiftLatch = v,
                  ),
                  onLongPress: () => _cycleModifierLatch(
                    _shiftLatch,
                    QlinkKeyCodes.shift,
                    (v) => _shiftLatch = v,
                    forceLock: true,
                  ),
                ),
                const SizedBox(width: 5),
                _modChip(
                  label: isMac ? '⌘Cmd' : 'Win',
                  latch: _metaLatch,
                  onTap: () => _cycleModifierLatch(
                    _metaLatch,
                    QlinkKeyCodes.metaLeft,
                    (v) => _metaLatch = v,
                  ),
                  onLongPress: () => _cycleModifierLatch(
                    _metaLatch,
                    QlinkKeyCodes.metaLeft,
                    (v) => _metaLatch = v,
                    forceLock: true,
                  ),
                ),
                const SizedBox(width: 8),
                _keyChip(
                  'Esc',
                  onTap: () => _sendKeyWithStickyModifiers(QlinkKeyCodes.escape),
                ),
                const SizedBox(width: 5),
                _keyChip(
                  'Tab',
                  onTap: () => _sendKeyWithStickyModifiers(QlinkKeyCodes.tab),
                ),
                const SizedBox(width: 5),
                _keyChip(
                  'Del',
                  onTap: () => _sendKeyWithStickyModifiers(QlinkKeyCodes.delete),
                ),
                const SizedBox(width: 5),
                _keyChip(
                  '←',
                  onTap: () => _sendKeyWithStickyModifiers(QlinkKeyCodes.arrowLeft),
                ),
                const SizedBox(width: 4),
                _keyChip(
                  '↑',
                  onTap: () => _sendKeyWithStickyModifiers(QlinkKeyCodes.arrowUp),
                ),
                const SizedBox(width: 4),
                _keyChip(
                  '↓',
                  onTap: () => _sendKeyWithStickyModifiers(QlinkKeyCodes.arrowDown),
                ),
                const SizedBox(width: 4),
                _keyChip(
                  '→',
                  onTap: () => _sendKeyWithStickyModifiers(QlinkKeyCodes.arrowRight),
                ),
                const SizedBox(width: 8),
                _keyChip(
                  isMac ? '⌘C' : 'Ctrl+C',
                  onTap: () => widget.session.sendCombo([primaryModCode], 67),
                ),
                const SizedBox(width: 5),
                _keyChip(
                  isMac ? '⌘V' : 'Ctrl+V',
                  onTap: () => widget.session.sendCombo([primaryModCode], 86),
                ),
                const SizedBox(width: 5),
                _keyChip(
                  isMac ? '⌘A' : 'Ctrl+A',
                  onTap: () => widget.session.sendCombo([primaryModCode], 65),
                ),
                const SizedBox(width: 5),
                _keyChip(
                  'Fn',
                  active: _showFnRow,
                  onTap: () => setState(() => _showFnRow = !_showFnRow),
                ),
                if (_imeOpen) ...[
                  const SizedBox(width: 5),
                  _keyChip('收起键盘', onTap: _closeIme),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _modChip({
    required String label,
    required ModifierLatch latch,
    required VoidCallback onTap,
    required VoidCallback onLongPress,
  }) {
    final Color bg;
    final Color border;
    final Color fg;
    switch (latch) {
      case ModifierLatch.off:
        bg = const Color(0xFF1E293B);
        border = const Color(0xFF334155);
        fg = Colors.white;
      case ModifierLatch.oneshot:
        bg = const Color(0xFF2563EB);
        border = const Color(0xFF60A5FA);
        fg = Colors.white;
      case ModifierLatch.locked:
        bg = const Color(0xFFD97706);
        border = const Color(0xFFFBBF24);
        fg = Colors.white;
    }

    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (latch == ModifierLatch.locked) ...[
              const Icon(Icons.lock_rounded, size: 12, color: Colors.white),
              const SizedBox(width: 3),
            ],
            Text(
              label,
              style: TextStyle(
                color: fg,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _keyChip(
    String label, {
    required VoidCallback onTap,
    bool active = false,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: active ? const Color(0xFF2563EB) : const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active ? const Color(0xFF60A5FA) : const Color(0xFF334155),
          ),
        ),
        child: Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  Widget _buildVirtualPcKeyboard(QlinkPalette p) {
    const row1 = ['1', '2', '3', '4', '5', '6', '7', '8', '9', '0', '-', '='];
    const row2 = ['Q', 'W', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P', '[', ']'];
    const row3 = ['A', 'S', 'D', 'F', 'G', 'H', 'J', 'K', 'L', ';', "'"];
    const row4 = ['Z', 'X', 'C', 'V', 'B', 'N', 'M', ',', '.', '/'];

    Widget buildCharRow(List<String> keys) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 5),
        child: Row(
          children: [
            for (final k in keys)
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: _vKey(
                    k,
                    onTap: () {
                      final combo = asciiCharToKeyCombo(k.toLowerCase());
                      if (combo != null) {
                        _sendKeyWithStickyModifiers(
                          combo.keyCode,
                          shift: combo.needsShift,
                        );
                      }
                    },
                  ),
                ),
              ),
          ],
        ),
      );
    }

    return Container(
      color: const Color(0xF0090D16),
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          buildCharRow(row1),
          buildCharRow(row2),
          buildCharRow(row3),
          Padding(
            padding: const EdgeInsets.only(bottom: 5),
            child: Row(
              children: [
                for (final k in row4)
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: _vKey(
                        k,
                        onTap: () {
                          final combo = asciiCharToKeyCombo(k.toLowerCase());
                          if (combo != null) {
                            _sendKeyWithStickyModifiers(
                              combo.keyCode,
                              shift: combo.needsShift,
                            );
                          }
                        },
                      ),
                    ),
                  ),
                Expanded(
                  flex: 2,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: _vKey(
                      '⌫',
                      bg: const Color(0xFF334155),
                      onTap: () =>
                          _sendKeyWithStickyModifiers(QlinkKeyCodes.backspace),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Row(
            children: [
              Expanded(
                flex: 2,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: _vKey(
                    '` ~',
                    onTap: () => _sendKeyWithStickyModifiers(192),
                  ),
                ),
              ),
              Expanded(
                flex: 2,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: _vKey(
                    '\\ |',
                    onTap: () => _sendKeyWithStickyModifiers(220),
                  ),
                ),
              ),
              Expanded(
                flex: 5,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: _vKey(
                    'Space',
                    onTap: () =>
                        _sendKeyWithStickyModifiers(QlinkKeyCodes.space),
                  ),
                ),
              ),
              Expanded(
                flex: 2,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: _vKey(
                    'Enter',
                    bg: const Color(0xFF2563EB),
                    onTap: () =>
                        _sendKeyWithStickyModifiers(QlinkKeyCodes.enter),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _vKey(
    String label, {
    required VoidCallback onTap,
    Color bg = const Color(0xFF1E293B),
  }) {
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(6),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: Container(
          height: 36,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: const Color(0xFF334155)),
          ),
          child: Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}
