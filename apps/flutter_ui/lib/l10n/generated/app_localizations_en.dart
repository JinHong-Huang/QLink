// ignore_for_file: deprecated_member_use

// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class AppLocalizationsEn extends AppLocalizations {
  AppLocalizationsEn([String locale = 'en']) : super(locale);

  @override
  String get navHome => 'Home';

  @override
  String get navDevices => 'Devices';

  @override
  String get navPresent => 'Present';

  @override
  String get navSettings => 'Settings';

  @override
  String get fabAddDevice => 'New Device';

  @override
  String get devicesPageTitle => 'Remote Devices';

  @override
  String get devicesPageSubtitle =>
      'Live status, one-click remote desktop, interactive SSH terminal, files & clipboard';

  @override
  String get homeHostTitle => 'Host Access Center';

  @override
  String get homeHostSubtitle =>
      'Start local host daemon and issue time-limited or permanent quick-connect codes';

  @override
  String get appSubtitle => 'QUIC Remote · File · SSH';

  @override
  String get statusLanOnly => 'LAN Direct Only';

  @override
  String get statusPublicReady => 'Public P2P Ready';

  @override
  String get statusPresenting => 'Presenting';

  @override
  String get themeDay => 'Day';

  @override
  String get themeNight => 'Night';

  @override
  String get themeSystem => 'System';

  @override
  String get labelTarget => 'Device ID, IP Address, or ql:// URI';

  @override
  String get hintTarget => 'e.g. 482-910-374, 192.168.1.20:21116, or ql://...';

  @override
  String get btnPasteQlUri => 'Paste ql:// Code';

  @override
  String get qlParsedBanner =>
      '✓ Parsed ql:// quick-link (target & 256-bit PIN ready)';

  @override
  String get qlInvalidToast => 'No valid ql:// quick-link found in clipboard';

  @override
  String get labelLanHint => 'LAN Direct Hint (Optional)';

  @override
  String get trustNewCertLabel =>
      'Trust & replace pinned cert (only if host reset cert)';

  @override
  String get labelPassword => 'Connection PIN (64-hex SHA-256-secret)';

  @override
  String get hintConnectionPin =>
      'Paste host Connection PIN (<64-hex SHA-256>-<secret >=14 chars>)';

  @override
  String get hintSecretOrPin =>
      'Enter new >=14-char secret or paste full Connection PIN';

  @override
  String get labelPinnedCert => 'Pinned 256-bit Cert Fingerprint (SHA-256)';

  @override
  String get btnClearCertPin => 'Change Cert';

  @override
  String get dialogPromptPinTitle => 'Enter Access Secret / PIN';

  @override
  String get dialogPromptPinSubtitle =>
      'Zero-whitelist auth: verifies 256-bit cert + active access secret via HMAC-SHA256';

  @override
  String pinValidSummary(int secretLen) {
    return '✓ 256-bit cert hash + $secretLen-char secret valid';
  }

  @override
  String get modeQuicEncrypted => 'QUIC TLS';

  @override
  String get modeQuicPlain => 'QUIC Plain';

  @override
  String get plainWarning =>
      'Plaintext QUIC (zero crypto overhead with RFC 9221 Datagrams & CC). Use on trusted LANs only.';

  @override
  String get btnStartControl => 'Remote Control';

  @override
  String get btnStartingControl => 'Opening...';

  @override
  String get btnStopControl => 'Stop Control';

  @override
  String get sectionLiveControl => 'Live Remote Control & Strategy';

  @override
  String get sectionLivePresent => 'Live Screen Presentation';

  @override
  String get btnExpandPanel => 'Open Panel';

  @override
  String get livePolicyTitle => 'Quality & FPS Strategy (Live Adjustable)';

  @override
  String get metricFps => 'Live FPS';

  @override
  String get metricLatency => 'Latency';

  @override
  String get metricQuality => 'Quality';

  @override
  String get metricSpeed => 'Speed';

  @override
  String get metricTraffic => 'Traffic';

  @override
  String get metricStrategy => 'Strategy';

  @override
  String get presetAuto => '✨ Auto Best';

  @override
  String get presetOriginal => '🎯 Original';

  @override
  String get presetHighFps => '⚡ 1080p 120Hz';

  @override
  String get presetEco => '🪶 480p Saver';

  @override
  String get qualityAuto => '✨ Auto Quality';

  @override
  String get btnFiles => 'Files';

  @override
  String get btnTerminal => 'SSH Shell';

  @override
  String get btnClipboard => 'Clipboard';

  @override
  String get btnScanLan => 'Scan LAN';

  @override
  String get sectionSavedDevices => 'Remote Devices';

  @override
  String get btnRefreshAll => 'Refresh Online Status';

  @override
  String get btnAddDevice => 'New Connection';

  @override
  String get menuSearchFilter => 'Search & Filter';

  @override
  String get menuViewLogs => 'Connection Logs';

  @override
  String get btnSaveOnly => 'Save Only';

  @override
  String get btnConnectNow => 'Connect Now';

  @override
  String get labelMoreOptions => 'Remark & Group (Optional)';

  @override
  String get btnTuneStrategy => 'Strategy';

  @override
  String get btnPin => 'Pin to Top';

  @override
  String get btnUnpin => 'Unpin';

  @override
  String get emptyDevicesTitle => 'No Remote Devices Yet';

  @override
  String get emptyDevicesSubtitle =>
      'Add a connection to remote control & save automatically, or scan your LAN';

  @override
  String onlineCount(int count) {
    return '$count online';
  }

  @override
  String permSummary(int on, int total) {
    return 'Permissions ($on/$total)';
  }

  @override
  String get filterAll => 'All';

  @override
  String get filterOnline => 'Online';

  @override
  String get filterLan => 'LAN Discovered';

  @override
  String get hintSearchDevice => 'Search remark, hostname, IP or ID...';

  @override
  String get statusOnline => 'Online';

  @override
  String get statusAuthFailed => 'Online · Auth Failed';

  @override
  String get statusOffline => 'Offline';

  @override
  String get statusChecking => 'Probing';

  @override
  String get errBadSecret => 'Wrong or expired access secret';

  @override
  String get errCertMismatch => '256-bit cert fingerprint mismatch';

  @override
  String get errMissingPin => 'Host online, Connection PIN required';

  @override
  String get btnUpdatePin => 'Update PIN / Secret';

  @override
  String get btnRetest => 'Retest';

  @override
  String get osMacos => 'macOS';

  @override
  String get osWindows => 'Windows';

  @override
  String get osLinux => 'Linux';

  @override
  String get osUnknown => 'Unknown OS';

  @override
  String get routeLan => 'LAN Direct';

  @override
  String get routePunch => 'NAT P2P';

  @override
  String get routeRelay => 'Cloud Relay';

  @override
  String get qualExcellent => 'Excellent';

  @override
  String get qualGood => 'Good';

  @override
  String get qualFair => 'Fair';

  @override
  String get qualPoor => 'Poor';

  @override
  String get qualUnknown => 'Not Tested';

  @override
  String get btnSpeedTest => 'Test';

  @override
  String get btnProbeTest => 'Test Connection';

  @override
  String get btnProbing => 'Probing...';

  @override
  String get offlineHint => 'Unreachable or offline';

  @override
  String get uncheckedHint => 'Not probed yet';

  @override
  String get dialogEditDevice => 'Edit Remote Device';

  @override
  String get labelRemark => 'Remark Alias (e.g. My Mac)';

  @override
  String get labelHostname => 'Hostname (e.g. macmini)';

  @override
  String get labelNotes => 'Notes';

  @override
  String get labelGroup => 'Group Tag (e.g. Lab, Office)';

  @override
  String get labelRememberPass =>
      'Remember Secret (HMAC verified every connect)';

  @override
  String get labelPinDevice => 'Pin Card to Top';

  @override
  String get labelTitlePreview => 'Card Title Preview';

  @override
  String get btnSave => 'Save';

  @override
  String get btnCancel => 'Cancel';

  @override
  String get btnDelete => 'Delete';

  @override
  String get btnSaveCard => 'Connect & Save';

  @override
  String get emptyLanDevices =>
      'No LAN peers found yet. Click Scan LAN or use the New Device button.';

  @override
  String get sectionLinkTrace => 'Link Trace & Output';

  @override
  String get sectionHost => 'This Device (Host Settings)';

  @override
  String get hostRunning => 'Host Active';

  @override
  String get hostStarting => 'Starting...';

  @override
  String get hostStopped => 'Host Stopped';

  @override
  String get btnStartHost => 'Start Host';

  @override
  String get btnStopHost => 'Stop Host';

  @override
  String get btnRetryFreePort => 'Start on Free Port';

  @override
  String get labelLocalDevice => 'This Device';

  @override
  String get labelPublicIp => 'Public IP';

  @override
  String get publicIpNone => 'None';

  @override
  String get labelLanIp => 'LAN IP';

  @override
  String get btnCopyQuickCode => 'Copy Quick-Connect Code';

  @override
  String get quickCodeHelper =>
      'Choose validity (1h / 1d / 1w / 1m / Permanent)';

  @override
  String get dialogQuickCodeTitle => 'Select Quick-Connect Validity';

  @override
  String get dialogQuickCodeSubtitle =>
      'Generates an independent high-entropy quick-connect link that expires automatically';

  @override
  String get ttl1h => '1 Hour';

  @override
  String get ttl1hDesc => 'Best for temporary support · expires in 1 hour';

  @override
  String get ttl1d => '1 Day';

  @override
  String get ttl1dDesc => 'Valid for 24 hours';

  @override
  String get ttl7d => '1 Week';

  @override
  String get ttl7dDesc => 'Valid for 7 days · ideal for short-term work';

  @override
  String get ttl30d => '1 Month';

  @override
  String get ttl30dDesc => 'Valid for 30 days';

  @override
  String get ttlPerm => 'Permanent';

  @override
  String get ttlPermDesc => 'Never expires until revoked or certificate reset';

  @override
  String quickInviteCopiedToast(String deviceName, String ttl) {
    return 'Copied invite for \"$deviceName\" (Valid: $ttl)';
  }

  @override
  String get quickCodeFailedToast => 'Failed to issue quick-connect code';

  @override
  String activeCodesHint(int count) {
    return '$count active quick-connect code(s)';
  }

  @override
  String get btnRevokeCodes => 'Revoke All Codes';

  @override
  String get revokeCodesTitle => 'Revoke All Issued Codes?';

  @override
  String get revokeCodesDesc =>
      'All previously copied quick-connect codes (including permanent ones) will stop working immediately. Continue?';

  @override
  String get revokeCodesDoneToast => 'All quick-connect codes revoked';

  @override
  String get btnResetCert => 'Reset Host Certificate';

  @override
  String get resetCertTitle => 'Reset Host Ed25519 Certificate?';

  @override
  String get resetCertDesc =>
      'A brand-new Ed25519 certificate & keypair will be generated. All previously saved 256-bit PINs for this host will immediately become invalid. Continue?';

  @override
  String get labelHostPort => 'UDP Listen Port';

  @override
  String get permInput => 'Remote Keyboard & Mouse';

  @override
  String get permClipboard => 'Bidirectional Clipboard';

  @override
  String get permFile => 'File Transfer';

  @override
  String get permTerminal => 'SSH / PTY Terminal & Tunnel';

  @override
  String get permPlaintext => 'Allow Plaintext QUIC';

  @override
  String get copiedToast => 'Copied to clipboard';

  @override
  String get presentTitle => 'Screen Presentation';

  @override
  String get presentSubtitle =>
      'Broadcast your screen to one or multiple student machines in windowed or locked fullscreen mode';

  @override
  String get presentStepMode => 'Student Viewer Mode';

  @override
  String get modeWindowedTitle => 'Windowed Mode';

  @override
  String get modeWindowedDesc =>
      'Resizable app window so students can follow along side by side';

  @override
  String get modeFullscreenTitle => 'Fullscreen Locked';

  @override
  String get modeFullscreenDesc =>
      'Top-most kiosk fullscreen overlay for focused classroom attention';

  @override
  String get presentStepSources => 'Capture Sources (Single / Multi-Stitch)';

  @override
  String get multiStitch => 'Multi-Stitch';

  @override
  String get presentStepTargets => 'Target Students';

  @override
  String get singleSelect => 'Single';

  @override
  String get multiSelect => 'Multi';

  @override
  String get selectAll => 'Select All';

  @override
  String get clearAll => 'Clear';

  @override
  String get hintAddTarget => 'Add student IP:Port or Device ID';

  @override
  String get btnAdd => 'Add';

  @override
  String get labelPresenterName => 'Presenter Name';

  @override
  String get optMulticast => 'LAN UDP Multicast (2+ targets)';

  @override
  String get optTeacherPreview => 'Open Local Preview';

  @override
  String get fpsAuto => '✨ Auto FPS';

  @override
  String get fpsUnlimited => 'Unlimited (Native Hz)';

  @override
  String get clarityAuto => '✨ Auto Quality';

  @override
  String get clarityOriginal => 'Original';

  @override
  String get clarity4k => '4K UHD';

  @override
  String get clarity2k => '2K QHD';

  @override
  String get clarity1080p => '1080p FHD';

  @override
  String get clarity720p => '720p HD';

  @override
  String get clarity480p => '480p SD';

  @override
  String get clarity360p => '360p Saver';

  @override
  String get autoAbrHint =>
      '✨ Auto-Optimize active: tunes 360p–Original & 15–120fps live with zero flicker';

  @override
  String get btnStartPresent => 'Start Presentation';

  @override
  String get btnStopPresent => 'Stop Presentation';

  @override
  String get presentLogs => 'Presentation Logs';

  @override
  String get labelRemoteDir => 'Remote Directory';

  @override
  String get btnBrowse => 'Browse';

  @override
  String get clipLocalTitle => 'Local Clipboard';

  @override
  String get clipRemoteTitle => 'Remote Clipboard';

  @override
  String get btnReadLocal => 'Read Local';

  @override
  String get btnPushToRemote => 'Push to Remote →';

  @override
  String get btnPullFromRemote => '← Pull from Remote';

  @override
  String get btnWriteLocal => 'Copy to Local';

  @override
  String get btnStartClipSync => 'Start Live Auto-Sync';

  @override
  String get btnStopClipSync => 'Stop Live Sync';

  @override
  String get termConnecting => 'Connecting QUIC PTY terminal...';

  @override
  String get termConnected => 'Connected';

  @override
  String get termDisconnected => 'Disconnected';

  @override
  String get termReconnect => 'Reconnect';

  @override
  String get termClear => 'Clear';

  @override
  String get termPaste => 'Paste';

  @override
  String get termCopySel => 'Copy';

  @override
  String get termFooterHint =>
      'Type directly · Tab completion / History / Ctrl+C / vim / top';

  @override
  String get filesParentDir => 'Up';

  @override
  String get filesUpload => 'Upload';

  @override
  String get filesDownload => 'Download';

  @override
  String get filesLocalPath => 'Local File Path';

  @override
  String get filesRemoteName => 'Remote Path';

  @override
  String get filesEmpty => 'Directory is empty';

  @override
  String get btnClose => 'Close';

  @override
  String get settingsTitle => 'Preferences & Network';

  @override
  String get settingsSubtitle =>
      'Customize theme, language, self-hosted NAT hole-punching server, and share codes';

  @override
  String get sectionAppearance => 'Appearance & Language';

  @override
  String get labelThemeMode => 'Theme Mode';

  @override
  String get labelLanguage => 'Display Language';

  @override
  String get langSystemTitle => 'System';

  @override
  String get langSystemDesc => 'Match OS language';

  @override
  String get sectionPublicServer =>
      'Self-Hosted Public Server (NAT Punch & Relay)';

  @override
  String get publicServerDesc =>
      'Leave empty for LAN-only mode. When configured, unreachable IPs or Device IDs automatically fall back to simultaneous NAT hole punching and E2EE relay.';

  @override
  String get labelRvAddr => 'Rendezvous Server (host:port)';

  @override
  String get labelRvKey => 'Server Access Key (Optional)';

  @override
  String get optAllowRelay => 'Allow Blind UDP Relay Fallback';

  @override
  String get optAllowRelayDesc =>
      'In QUIC-TLS mode, the relay forwards opaque ciphertext and cannot decrypt anything';

  @override
  String get btnSaveSettings => 'Save & Generate Share Code';

  @override
  String get sectionShareCode => 'One-Click Share Code (qlink://...)';

  @override
  String get btnImportCode => 'Import Code';

  @override
  String get btnCopy => 'Copy';

  @override
  String get sectionAbout => 'Core Engine Stack';

  @override
  String get btnSaveAndRetest => 'Save & Retest';

  @override
  String errMissingPinTargets(String targets) {
    return 'Missing valid 256-bit Connection PIN for: $targets';
  }

  @override
  String get invalidShareCodeToast => 'Invalid qlink:// share code';

  @override
  String get fpsMaxShort => 'Max';

  @override
  String get strategyManual => '🎛️ Manual';

  @override
  String presentTargetsCount(int count) {
    return '$count target(s)';
  }

  @override
  String get emptyFilteredDevices => 'No devices match the current filter';

  @override
  String get sourcePrimaryScreen => 'Primary Display (Screen 0)';

  @override
  String get sourceSecondaryScreen => 'Secondary Display (Screen 1)';

  @override
  String get sourceSyntheticPattern => 'Built-in Test Pattern (No Permission)';

  @override
  String metricLossPct(String pct) {
    return 'Loss $pct%';
  }

  @override
  String get menuCopyAddress => 'Copy Address';

  @override
  String menuCopyDeviceId(String deviceId) {
    return 'Copy ID ($deviceId)';
  }

  @override
  String menuCopyCertFp(String shortFp) {
    return 'Copy 256-bit Cert ($shortFp…)';
  }

  @override
  String get tooltipPastePinOrQl => 'Paste PIN / ql://';

  @override
  String get groupPresetLab => 'Lab';

  @override
  String get groupPresetOffice => 'Office';

  @override
  String get groupPresetPersonal => 'Personal';

  @override
  String get groupPresetServer => 'Server';

  @override
  String get labelSecretOrFullPin => 'Access Secret / Full PIN';

  @override
  String get labelSecretFullPinOrQl => 'Secret, Full PIN, or ql://';

  @override
  String get labelFullPinOrQl => 'Full PIN or ql:// URI';

  @override
  String get errSecretCtrlChars => 'Secret cannot contain control characters';

  @override
  String get errSecretOuterSpaces =>
      'Secret cannot have leading/trailing spaces';

  @override
  String errSecretTooShort(int minLen, int actualLen) {
    return 'Access secret must be at least $minLen chars ($actualLen now)';
  }

  @override
  String get errPinEmpty =>
      'Enter full Connection PIN (<64-hex SHA-256>-<secret >=14 chars>)';

  @override
  String get errPinCertMismatch =>
      'Security alert: 256-bit cert fingerprint does not match pinned cert!';

  @override
  String errPinInvalidFormat(int minLen) {
    return 'Invalid PIN: must be <64-hex SHA-256>-<secret >=$minLen chars>';
  }

  @override
  String shareValidWithExpiry(String ttlLabel, String expiryTime) {
    return '$ttlLabel (expires $expiryTime)';
  }

  @override
  String shareInviteMessage(String deviceName, String validLine, String qlUri) {
    return '[QLink Remote Access]\nDevice: $deviceName\nValid: $validLine\nCode: $qlUri\nPaste this entire message into QLink to connect and control!';
  }

  @override
  String get errQlMissingScheme => 'Quick-link URI must contain ql://';

  @override
  String get errQlMissingTarget =>
      'ql:// URI is missing target Device ID or address';

  @override
  String get errQlInvalidTargetEncoding =>
      'Invalid target encoding in ql:// URI';

  @override
  String get errQlInvalidParamEncoding =>
      'Invalid percent encoding in ql:// URI';

  @override
  String get errQlInvalidPinEncoding => 'Invalid PIN encoding in ql:// URI';

  @override
  String get errQlMissingPinParam => 'ql:// URI is missing pin parameter';

  @override
  String get dialogPlaintextWarningTitle => 'Unencrypted Connection Warning';

  @override
  String dialogPlaintextWarningBody(String deviceName) {
    return 'Device \"$deviceName\" is set to Unencrypted QUIC. Remote screen, input, files, and terminal data will be transmitted unencrypted over the network and may be captured or intercepted.';
  }

  @override
  String get dialogPlaintextWarningHint =>
      'Use this only on a trusted LAN, or switch to QUIC Encrypted in Edit Device. Are you sure you want to continue?';

  @override
  String get btnContinueConnect => 'Connect Anyway';

  @override
  String get dialogAntiFraudTitle => 'Beware of Scams';

  @override
  String get dialogAntiFraudBody =>
      'QLink does not partner with any organization or government agency. Scammers may trick you into handing over control of your device, leading to data or financial loss.';

  @override
  String get btnConfirmStartHost => 'I Understand, Start Host';

  @override
  String get permMacScreenTitle =>
      'macOS Screen Recording permission is required to share your screen';

  @override
  String get permMacAccessTitle =>
      'macOS Accessibility permission is required for remote keyboard and mouse control';

  @override
  String get permMacBothDetail =>
      'Enable Screen & System Audio Recording and Accessibility under System Settings -> Privacy & Security. If you just rebuilt the app, remove the stale qlink_ui entry, re-enable it, and restart.';

  @override
  String get permMacScreenDetail =>
      'Enable permission under System Settings -> Privacy & Security -> Screen & System Audio Recording. If you just rebuilt the app, remove the stale qlink_ui entry, re-enable it, and restart.';

  @override
  String get permMacAccessDetail =>
      'Allow qlink_ui under System Settings -> Privacy & Security -> Accessibility so the remote controller can send clicks and keystrokes.';

  @override
  String get btnOpenScreenPermission => 'Open Screen Recording Settings';

  @override
  String get btnOpenAccessPermission => 'Open Accessibility Settings';

  @override
  String get btnRecheckPermissions => 'Re-check';

  @override
  String get logDialogTitle => 'Runtime & Diagnostic Logs';

  @override
  String get logFilterErrorsOnly => 'Errors Only';

  @override
  String get logTooltipReload => 'Reload from local log file';

  @override
  String get logEmptyHint =>
      'No matching logs yet. Remote desktop connection failures or decoder warnings will appear here for easy copying.';

  @override
  String get btnClearLogs => 'Clear';

  @override
  String get btnCopyLogs => 'Copy Logs';

  @override
  String get toastLogsCopied => 'Diagnostic logs copied to clipboard';

  @override
  String get btnSidebarLogs => 'Logs';

  @override
  String btnSidebarLogsCount(int count) {
    return 'Logs ($count)';
  }

  @override
  String get btnSettingsViewLogs => 'View / Copy Diagnostic Logs';

  @override
  String btnSettingsViewLogsErrors(int count) {
    return 'View / Copy Diagnostic Logs ($count errors)';
  }

  @override
  String get btnViewCopyLogs => 'View / Copy Logs';

  @override
  String get tooltipViewCopyLogs => 'View / Copy Diagnostic Logs';

  @override
  String get remoteStartFailedTitle => 'Failed to Start Remote Session';

  @override
  String get remoteStartingWindow => 'Starting native remote control window...';

  @override
  String get btnCloseWindow => 'Close Window';

  @override
  String get btnRetry => 'Retry';

  @override
  String get remoteFrameErrorTitle => 'Unable to Receive Remote Video';

  @override
  String get remoteFrameErrorDefaultHint =>
      'Check host screen recording permission, display status, or network connection and retry.';

  @override
  String get btnCopyReason => 'Copy Reason';

  @override
  String get toastReasonCopied => 'Error reason and logs copied';

  @override
  String get btnViewLogs => 'View Logs';

  @override
  String get btnCloseReturn => 'Close & Return';

  @override
  String get btnReconnect => 'Reconnect';

  @override
  String get btnRefreshRetry => 'Refresh & Retry';

  @override
  String get hudInput => 'Input';

  @override
  String get hudFit => 'Fit';

  @override
  String get hudNativeScale => '1:1';

  @override
  String get hudStrategy => 'Strategy';

  @override
  String get hudFullscreen => 'Fullscreen';

  @override
  String get tooltipHideHud => 'Hide Control Bar';

  @override
  String get tooltipShowHud => 'Show Control Bar';

  @override
  String get remoteWaitTimeoutTitle => 'Connected, but no video frames yet';

  @override
  String get remoteWaitTimeoutHint =>
      'If the host is macOS, check System Settings -> Privacy & Security -> Screen & System Audio Recording and restart, or verify the host is not locked.';

  @override
  String get btnRequestFrameAgain => 'Request Frame Again';
}
