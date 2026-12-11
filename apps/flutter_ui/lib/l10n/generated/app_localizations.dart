// ignore_for_file: deprecated_member_use
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart' as intl;

import 'app_localizations_en.dart';
import 'app_localizations_zh.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of AppLocalizations
/// returned by `AppLocalizations.of(context)`.
///
/// Applications need to include `AppLocalizations.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'generated/app_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: AppLocalizations.localizationsDelegates,
///   supportedLocales: AppLocalizations.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the AppLocalizations.supportedLocales
/// property.
abstract class AppLocalizations {
  AppLocalizations(String locale)
    : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static AppLocalizations of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations)!;
  }

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegate, GlobalCupertinoLocalizations.delegate,
  /// and GlobalWidgetsLocalizations.delegate.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
        delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('zh'),
  ];

  /// No description provided for @navHome.
  ///
  /// In zh, this message translates to:
  /// **'主页'**
  String get navHome;

  /// No description provided for @navDevices.
  ///
  /// In zh, this message translates to:
  /// **'设备列表'**
  String get navDevices;

  /// No description provided for @navPresent.
  ///
  /// In zh, this message translates to:
  /// **'屏幕演示'**
  String get navPresent;

  /// No description provided for @navSettings.
  ///
  /// In zh, this message translates to:
  /// **'设置'**
  String get navSettings;

  /// No description provided for @fabAddDevice.
  ///
  /// In zh, this message translates to:
  /// **'新增远程设备'**
  String get fabAddDevice;

  /// No description provided for @devicesPageTitle.
  ///
  /// In zh, this message translates to:
  /// **'设备列表'**
  String get devicesPageTitle;

  /// No description provided for @devicesPageSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'实时在线监测、一键远控、交互式 SSH 终端、文件传输与双向剪切板'**
  String get devicesPageSubtitle;

  /// No description provided for @homeHostTitle.
  ///
  /// In zh, this message translates to:
  /// **'本机被控中心'**
  String get homeHostTitle;

  /// No description provided for @homeHostSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'启动本机被控服务并生成限时或永久快速连接码，安全分享给主控端'**
  String get homeHostSubtitle;

  /// No description provided for @appSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'QUIC 远控 · 文件 · SSH'**
  String get appSubtitle;

  /// No description provided for @statusLanOnly.
  ///
  /// In zh, this message translates to:
  /// **'仅局域网模式'**
  String get statusLanOnly;

  /// No description provided for @statusPublicReady.
  ///
  /// In zh, this message translates to:
  /// **'公网穿透已配置'**
  String get statusPublicReady;

  /// No description provided for @statusPresenting.
  ///
  /// In zh, this message translates to:
  /// **'演示中'**
  String get statusPresenting;

  /// No description provided for @themeDay.
  ///
  /// In zh, this message translates to:
  /// **'白天'**
  String get themeDay;

  /// No description provided for @themeNight.
  ///
  /// In zh, this message translates to:
  /// **'夜晚'**
  String get themeNight;

  /// No description provided for @themeSystem.
  ///
  /// In zh, this message translates to:
  /// **'跟随系统'**
  String get themeSystem;

  /// No description provided for @labelTarget.
  ///
  /// In zh, this message translates to:
  /// **'目标设备 ID、IP 地址 或 ql:// 连接码'**
  String get labelTarget;

  /// No description provided for @hintTarget.
  ///
  /// In zh, this message translates to:
  /// **'例如 482-910-374、192.168.1.20:21116 或粘贴 ql://...'**
  String get hintTarget;

  /// No description provided for @btnPasteQlUri.
  ///
  /// In zh, this message translates to:
  /// **'粘贴 ql:// 连接码'**
  String get btnPasteQlUri;

  /// No description provided for @qlParsedBanner.
  ///
  /// In zh, this message translates to:
  /// **'✓ 已自动解析 ql:// 快速连接码（设备与 256-bit PIN 就绪）'**
  String get qlParsedBanner;

  /// No description provided for @qlInvalidToast.
  ///
  /// In zh, this message translates to:
  /// **'剪贴板中未检测到有效的 ql:// 连接码'**
  String get qlInvalidToast;

  /// No description provided for @labelLanHint.
  ///
  /// In zh, this message translates to:
  /// **'局域网直连地址（可选）'**
  String get labelLanHint;

  /// No description provided for @trustNewCertLabel.
  ///
  /// In zh, this message translates to:
  /// **'信任并覆盖新证书（仅在对方重置证书后勾选）'**
  String get trustNewCertLabel;

  /// No description provided for @labelPassword.
  ///
  /// In zh, this message translates to:
  /// **'连接 PIN（64位SHA-256-密码）'**
  String get labelPassword;

  /// No description provided for @hintConnectionPin.
  ///
  /// In zh, this message translates to:
  /// **'粘贴被控端完整 PIN（64位SHA-256证书指纹-至少14位密码）'**
  String get hintConnectionPin;

  /// No description provided for @hintSecretOrPin.
  ///
  /// In zh, this message translates to:
  /// **'输入最新 ≥14位准入密码，或粘贴完整连接 PIN'**
  String get hintSecretOrPin;

  /// No description provided for @labelPinnedCert.
  ///
  /// In zh, this message translates to:
  /// **'已钉选 256-bit 证书指纹 (SHA-256)'**
  String get labelPinnedCert;

  /// No description provided for @btnClearCertPin.
  ///
  /// In zh, this message translates to:
  /// **'更换证书'**
  String get btnClearCertPin;

  /// No description provided for @dialogPromptPinTitle.
  ///
  /// In zh, this message translates to:
  /// **'输入准入密码 / 连接 PIN'**
  String get dialogPromptPinTitle;

  /// No description provided for @dialogPromptPinSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'无白名单免密：每次连接均校验 256-bit 证书与当前有效准入密码（HMAC-SHA256 零明文）'**
  String get dialogPromptPinSubtitle;

  /// No description provided for @pinValidSummary.
  ///
  /// In zh, this message translates to:
  /// **'✓ 256-bit 证书指纹 + {secretLen} 位准入密码有效'**
  String pinValidSummary(int secretLen);

  /// No description provided for @modeQuicEncrypted.
  ///
  /// In zh, this message translates to:
  /// **'QUIC 加密'**
  String get modeQuicEncrypted;

  /// No description provided for @modeQuicPlain.
  ///
  /// In zh, this message translates to:
  /// **'QUIC 无加密'**
  String get modeQuicPlain;

  /// No description provided for @plainWarning.
  ///
  /// In zh, this message translates to:
  /// **'无加密 QUIC（零加解密开销，保留 RFC 9221 Datagram 与拥塞控制），建议仅用于受信任内网。'**
  String get plainWarning;

  /// No description provided for @btnStartControl.
  ///
  /// In zh, this message translates to:
  /// **'远程桌面控制'**
  String get btnStartControl;

  /// No description provided for @btnStartingControl.
  ///
  /// In zh, this message translates to:
  /// **'正在打开窗口...'**
  String get btnStartingControl;

  /// No description provided for @btnStopControl.
  ///
  /// In zh, this message translates to:
  /// **'停止远程控制'**
  String get btnStopControl;

  /// No description provided for @sectionLiveControl.
  ///
  /// In zh, this message translates to:
  /// **'远程控制实时画质与策略'**
  String get sectionLiveControl;

  /// No description provided for @sectionLivePresent.
  ///
  /// In zh, this message translates to:
  /// **'正在屏幕演示'**
  String get sectionLivePresent;

  /// No description provided for @btnExpandPanel.
  ///
  /// In zh, this message translates to:
  /// **'展开面板'**
  String get btnExpandPanel;

  /// No description provided for @livePolicyTitle.
  ///
  /// In zh, this message translates to:
  /// **'画质与帧率策略（运行中实时可调）'**
  String get livePolicyTitle;

  /// No description provided for @metricFps.
  ///
  /// In zh, this message translates to:
  /// **'实时帧率'**
  String get metricFps;

  /// No description provided for @metricLatency.
  ///
  /// In zh, this message translates to:
  /// **'网络延迟'**
  String get metricLatency;

  /// No description provided for @metricQuality.
  ///
  /// In zh, this message translates to:
  /// **'当前画质'**
  String get metricQuality;

  /// No description provided for @metricSpeed.
  ///
  /// In zh, this message translates to:
  /// **'实时网速'**
  String get metricSpeed;

  /// No description provided for @metricTraffic.
  ///
  /// In zh, this message translates to:
  /// **'消耗流量'**
  String get metricTraffic;

  /// No description provided for @metricStrategy.
  ///
  /// In zh, this message translates to:
  /// **'当前策略'**
  String get metricStrategy;

  /// No description provided for @presetAuto.
  ///
  /// In zh, this message translates to:
  /// **'✨ 自动最佳'**
  String get presetAuto;

  /// No description provided for @presetOriginal.
  ///
  /// In zh, this message translates to:
  /// **'🎯 原画高清'**
  String get presetOriginal;

  /// No description provided for @presetHighFps.
  ///
  /// In zh, this message translates to:
  /// **'⚡ 1080p 高刷'**
  String get presetHighFps;

  /// No description provided for @presetEco.
  ///
  /// In zh, this message translates to:
  /// **'🪶 480p 省流'**
  String get presetEco;

  /// No description provided for @qualityAuto.
  ///
  /// In zh, this message translates to:
  /// **'✨ 自动画质'**
  String get qualityAuto;

  /// No description provided for @btnFiles.
  ///
  /// In zh, this message translates to:
  /// **'文件传输'**
  String get btnFiles;

  /// No description provided for @btnTerminal.
  ///
  /// In zh, this message translates to:
  /// **'SSH 终端'**
  String get btnTerminal;

  /// No description provided for @btnClipboard.
  ///
  /// In zh, this message translates to:
  /// **'双向剪切板'**
  String get btnClipboard;

  /// No description provided for @btnScanLan.
  ///
  /// In zh, this message translates to:
  /// **'扫描局域网'**
  String get btnScanLan;

  /// No description provided for @sectionSavedDevices.
  ///
  /// In zh, this message translates to:
  /// **'我的远程设备'**
  String get sectionSavedDevices;

  /// No description provided for @btnRefreshAll.
  ///
  /// In zh, this message translates to:
  /// **'刷新在线状态'**
  String get btnRefreshAll;

  /// No description provided for @btnAddDevice.
  ///
  /// In zh, this message translates to:
  /// **'新增连接设备'**
  String get btnAddDevice;

  /// No description provided for @menuSearchFilter.
  ///
  /// In zh, this message translates to:
  /// **'搜索与筛选'**
  String get menuSearchFilter;

  /// No description provided for @menuViewLogs.
  ///
  /// In zh, this message translates to:
  /// **'查看连接日志'**
  String get menuViewLogs;

  /// No description provided for @btnSaveOnly.
  ///
  /// In zh, this message translates to:
  /// **'仅保存卡片'**
  String get btnSaveOnly;

  /// No description provided for @btnConnectNow.
  ///
  /// In zh, this message translates to:
  /// **'立即远程控制'**
  String get btnConnectNow;

  /// No description provided for @labelMoreOptions.
  ///
  /// In zh, this message translates to:
  /// **'备注与分组（可选）'**
  String get labelMoreOptions;

  /// No description provided for @btnTuneStrategy.
  ///
  /// In zh, this message translates to:
  /// **'调策略'**
  String get btnTuneStrategy;

  /// No description provided for @btnPin.
  ///
  /// In zh, this message translates to:
  /// **'置顶卡片'**
  String get btnPin;

  /// No description provided for @btnUnpin.
  ///
  /// In zh, this message translates to:
  /// **'取消置顶'**
  String get btnUnpin;

  /// No description provided for @emptyDevicesTitle.
  ///
  /// In zh, this message translates to:
  /// **'还没有远程设备'**
  String get emptyDevicesTitle;

  /// No description provided for @emptyDevicesSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'新增连接设备即可一键远控并自动保存为卡片，也可扫描同网段局域网主机'**
  String get emptyDevicesSubtitle;

  /// No description provided for @onlineCount.
  ///
  /// In zh, this message translates to:
  /// **'{count} 台在线'**
  String onlineCount(int count);

  /// No description provided for @permSummary.
  ///
  /// In zh, this message translates to:
  /// **'访问权限 ({on}/{total})'**
  String permSummary(int on, int total);

  /// No description provided for @filterAll.
  ///
  /// In zh, this message translates to:
  /// **'全部'**
  String get filterAll;

  /// No description provided for @filterOnline.
  ///
  /// In zh, this message translates to:
  /// **'在线'**
  String get filterOnline;

  /// No description provided for @filterLan.
  ///
  /// In zh, this message translates to:
  /// **'局域网发现'**
  String get filterLan;

  /// No description provided for @hintSearchDevice.
  ///
  /// In zh, this message translates to:
  /// **'搜索备注、主机名、IP 或设备 ID...'**
  String get hintSearchDevice;

  /// No description provided for @statusOnline.
  ///
  /// In zh, this message translates to:
  /// **'在线'**
  String get statusOnline;

  /// No description provided for @statusAuthFailed.
  ///
  /// In zh, this message translates to:
  /// **'在线 · 验证未通过'**
  String get statusAuthFailed;

  /// No description provided for @statusOffline.
  ///
  /// In zh, this message translates to:
  /// **'离线'**
  String get statusOffline;

  /// No description provided for @statusChecking.
  ///
  /// In zh, this message translates to:
  /// **'测速中'**
  String get statusChecking;

  /// No description provided for @errBadSecret.
  ///
  /// In zh, this message translates to:
  /// **'密码错误或已轮换过期'**
  String get errBadSecret;

  /// No description provided for @errCertMismatch.
  ///
  /// In zh, this message translates to:
  /// **'256-bit 证书指纹不匹配'**
  String get errCertMismatch;

  /// No description provided for @errMissingPin.
  ///
  /// In zh, this message translates to:
  /// **'主机在线，请填写连接 PIN'**
  String get errMissingPin;

  /// No description provided for @btnUpdatePin.
  ///
  /// In zh, this message translates to:
  /// **'更新 PIN / 密码'**
  String get btnUpdatePin;

  /// No description provided for @btnRetest.
  ///
  /// In zh, this message translates to:
  /// **'重测'**
  String get btnRetest;

  /// No description provided for @osMacos.
  ///
  /// In zh, this message translates to:
  /// **'macOS'**
  String get osMacos;

  /// No description provided for @osWindows.
  ///
  /// In zh, this message translates to:
  /// **'Windows'**
  String get osWindows;

  /// No description provided for @osLinux.
  ///
  /// In zh, this message translates to:
  /// **'Linux'**
  String get osLinux;

  /// No description provided for @osUnknown.
  ///
  /// In zh, this message translates to:
  /// **'未知系统'**
  String get osUnknown;

  /// No description provided for @routeLan.
  ///
  /// In zh, this message translates to:
  /// **'局域网直连'**
  String get routeLan;

  /// No description provided for @routePunch.
  ///
  /// In zh, this message translates to:
  /// **'NAT 打洞'**
  String get routePunch;

  /// No description provided for @routeRelay.
  ///
  /// In zh, this message translates to:
  /// **'公网中转'**
  String get routeRelay;

  /// No description provided for @qualExcellent.
  ///
  /// In zh, this message translates to:
  /// **'极佳'**
  String get qualExcellent;

  /// No description provided for @qualGood.
  ///
  /// In zh, this message translates to:
  /// **'良好'**
  String get qualGood;

  /// No description provided for @qualFair.
  ///
  /// In zh, this message translates to:
  /// **'一般'**
  String get qualFair;

  /// No description provided for @qualPoor.
  ///
  /// In zh, this message translates to:
  /// **'较差'**
  String get qualPoor;

  /// No description provided for @qualUnknown.
  ///
  /// In zh, this message translates to:
  /// **'待测速'**
  String get qualUnknown;

  /// No description provided for @btnSpeedTest.
  ///
  /// In zh, this message translates to:
  /// **'测速'**
  String get btnSpeedTest;

  /// No description provided for @btnProbeTest.
  ///
  /// In zh, this message translates to:
  /// **'测试连接'**
  String get btnProbeTest;

  /// No description provided for @btnProbing.
  ///
  /// In zh, this message translates to:
  /// **'正在探测...'**
  String get btnProbing;

  /// No description provided for @offlineHint.
  ///
  /// In zh, this message translates to:
  /// **'连接不通或已离线'**
  String get offlineHint;

  /// No description provided for @uncheckedHint.
  ///
  /// In zh, this message translates to:
  /// **'尚未探测，点击测试连通性'**
  String get uncheckedHint;

  /// No description provided for @dialogEditDevice.
  ///
  /// In zh, this message translates to:
  /// **'编辑远程设备'**
  String get dialogEditDevice;

  /// No description provided for @labelRemark.
  ///
  /// In zh, this message translates to:
  /// **'备注名称（如：我的苹果）'**
  String get labelRemark;

  /// No description provided for @labelHostname.
  ///
  /// In zh, this message translates to:
  /// **'主机名（如：macmini）'**
  String get labelHostname;

  /// No description provided for @labelNotes.
  ///
  /// In zh, this message translates to:
  /// **'详细备注'**
  String get labelNotes;

  /// No description provided for @labelGroup.
  ///
  /// In zh, this message translates to:
  /// **'分组标签（如：教室、办公室）'**
  String get labelGroup;

  /// No description provided for @labelRememberPass.
  ///
  /// In zh, this message translates to:
  /// **'记住准入密码（重连仍每次 HMAC 验证）'**
  String get labelRememberPass;

  /// No description provided for @labelPinDevice.
  ///
  /// In zh, this message translates to:
  /// **'置顶该设备卡片'**
  String get labelPinDevice;

  /// No description provided for @labelTitlePreview.
  ///
  /// In zh, this message translates to:
  /// **'卡片标题预览'**
  String get labelTitlePreview;

  /// No description provided for @btnSave.
  ///
  /// In zh, this message translates to:
  /// **'保存'**
  String get btnSave;

  /// No description provided for @btnCancel.
  ///
  /// In zh, this message translates to:
  /// **'取消'**
  String get btnCancel;

  /// No description provided for @btnDelete.
  ///
  /// In zh, this message translates to:
  /// **'删除设备'**
  String get btnDelete;

  /// No description provided for @btnSaveCard.
  ///
  /// In zh, this message translates to:
  /// **'直连并保存'**
  String get btnSaveCard;

  /// No description provided for @emptyLanDevices.
  ///
  /// In zh, this message translates to:
  /// **'暂未扫描到同网段设备，可点击「扫描局域网」或点击右下角按钮直接添加。'**
  String get emptyLanDevices;

  /// No description provided for @sectionLinkTrace.
  ///
  /// In zh, this message translates to:
  /// **'连接链路与日志'**
  String get sectionLinkTrace;

  /// No description provided for @sectionHost.
  ///
  /// In zh, this message translates to:
  /// **'本机被控设置'**
  String get sectionHost;

  /// No description provided for @hostRunning.
  ///
  /// In zh, this message translates to:
  /// **'被控服务运行中'**
  String get hostRunning;

  /// No description provided for @hostStarting.
  ///
  /// In zh, this message translates to:
  /// **'正在启动...'**
  String get hostStarting;

  /// No description provided for @hostStopped.
  ///
  /// In zh, this message translates to:
  /// **'被控服务未启动'**
  String get hostStopped;

  /// No description provided for @btnStartHost.
  ///
  /// In zh, this message translates to:
  /// **'启动本机被控'**
  String get btnStartHost;

  /// No description provided for @btnStopHost.
  ///
  /// In zh, this message translates to:
  /// **'停止被控服务'**
  String get btnStopHost;

  /// No description provided for @btnRetryFreePort.
  ///
  /// In zh, this message translates to:
  /// **'换空闲端口启动'**
  String get btnRetryFreePort;

  /// No description provided for @labelLocalDevice.
  ///
  /// In zh, this message translates to:
  /// **'本机设备'**
  String get labelLocalDevice;

  /// No description provided for @labelPublicIp.
  ///
  /// In zh, this message translates to:
  /// **'公网 IP'**
  String get labelPublicIp;

  /// No description provided for @publicIpNone.
  ///
  /// In zh, this message translates to:
  /// **'没有'**
  String get publicIpNone;

  /// No description provided for @labelLanIp.
  ///
  /// In zh, this message translates to:
  /// **'局域网 IP'**
  String get labelLanIp;

  /// No description provided for @btnCopyQuickCode.
  ///
  /// In zh, this message translates to:
  /// **'复制快速连接码'**
  String get btnCopyQuickCode;

  /// No description provided for @quickCodeHelper.
  ///
  /// In zh, this message translates to:
  /// **'点击选择有效期（1小时 / 1天 / 1周 / 1个月 / 永久）'**
  String get quickCodeHelper;

  /// No description provided for @dialogQuickCodeTitle.
  ///
  /// In zh, this message translates to:
  /// **'选择快速连接码有效期'**
  String get dialogQuickCodeTitle;

  /// No description provided for @dialogQuickCodeSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'每次生成独立高熵快速连接码，到期自动失效，不暴露原始密码与 PIN'**
  String get dialogQuickCodeSubtitle;

  /// No description provided for @ttl1h.
  ///
  /// In zh, this message translates to:
  /// **'1 小时'**
  String get ttl1h;

  /// No description provided for @ttl1hDesc.
  ///
  /// In zh, this message translates to:
  /// **'临时协助推荐 · 1 小时后自动失效'**
  String get ttl1hDesc;

  /// No description provided for @ttl1d.
  ///
  /// In zh, this message translates to:
  /// **'1 天'**
  String get ttl1d;

  /// No description provided for @ttl1dDesc.
  ///
  /// In zh, this message translates to:
  /// **'24 小时内有效'**
  String get ttl1dDesc;

  /// No description provided for @ttl7d.
  ///
  /// In zh, this message translates to:
  /// **'1 周'**
  String get ttl7d;

  /// No description provided for @ttl7dDesc.
  ///
  /// In zh, this message translates to:
  /// **'7 天内有效 · 适合短期协作与课程'**
  String get ttl7dDesc;

  /// No description provided for @ttl30d.
  ///
  /// In zh, this message translates to:
  /// **'1 个月'**
  String get ttl30d;

  /// No description provided for @ttl30dDesc.
  ///
  /// In zh, this message translates to:
  /// **'30 天内有效 · 适合月度常用设备'**
  String get ttl30dDesc;

  /// No description provided for @ttlPerm.
  ///
  /// In zh, this message translates to:
  /// **'永久有效'**
  String get ttlPerm;

  /// No description provided for @ttlPermDesc.
  ///
  /// In zh, this message translates to:
  /// **'适合本人常用设备 · 吊销或重置证书前一直有效'**
  String get ttlPermDesc;

  /// No description provided for @quickInviteCopiedToast.
  ///
  /// In zh, this message translates to:
  /// **'已复制「{deviceName}」的连接邀请（有效期：{ttl}）'**
  String quickInviteCopiedToast(String deviceName, String ttl);

  /// No description provided for @quickCodeFailedToast.
  ///
  /// In zh, this message translates to:
  /// **'生成快速连接码失败，请重试'**
  String get quickCodeFailedToast;

  /// No description provided for @activeCodesHint.
  ///
  /// In zh, this message translates to:
  /// **'已签发 {count} 个有效连接码'**
  String activeCodesHint(int count);

  /// No description provided for @btnRevokeCodes.
  ///
  /// In zh, this message translates to:
  /// **'吊销全部连接码'**
  String get btnRevokeCodes;

  /// No description provided for @revokeCodesTitle.
  ///
  /// In zh, this message translates to:
  /// **'确认吊销全部已签发连接码？'**
  String get revokeCodesTitle;

  /// No description provided for @revokeCodesDesc.
  ///
  /// In zh, this message translates to:
  /// **'此前复制的所有有效期（含永久）快速连接码将立即失效，已保存的远端设备需重新获取连接码。确认继续？'**
  String get revokeCodesDesc;

  /// No description provided for @revokeCodesDoneToast.
  ///
  /// In zh, this message translates to:
  /// **'已吊销全部快速连接码'**
  String get revokeCodesDoneToast;

  /// No description provided for @btnResetCert.
  ///
  /// In zh, this message translates to:
  /// **'重置本机证书'**
  String get btnResetCert;

  /// No description provided for @resetCertTitle.
  ///
  /// In zh, this message translates to:
  /// **'确认重置本机 Ed25519 证书？'**
  String get resetCertTitle;

  /// No description provided for @resetCertDesc.
  ///
  /// In zh, this message translates to:
  /// **'将重新生成本机 256-bit 证书与私钥，所有设备此前保存的旧连接 PIN 将立即失效。确认继续？'**
  String get resetCertDesc;

  /// No description provided for @labelHostPort.
  ///
  /// In zh, this message translates to:
  /// **'UDP 监听端口'**
  String get labelHostPort;

  /// No description provided for @permInput.
  ///
  /// In zh, this message translates to:
  /// **'允许远程键鼠控制'**
  String get permInput;

  /// No description provided for @permClipboard.
  ///
  /// In zh, this message translates to:
  /// **'允许双向剪切板同步'**
  String get permClipboard;

  /// No description provided for @permFile.
  ///
  /// In zh, this message translates to:
  /// **'允许文件上传与下载'**
  String get permFile;

  /// No description provided for @permTerminal.
  ///
  /// In zh, this message translates to:
  /// **'允许 SSH / PTY 终端与穿透'**
  String get permTerminal;

  /// No description provided for @permPlaintext.
  ///
  /// In zh, this message translates to:
  /// **'允许无加密 QUIC 直连'**
  String get permPlaintext;

  /// No description provided for @copiedToast.
  ///
  /// In zh, this message translates to:
  /// **'已复制到剪贴板'**
  String get copiedToast;

  /// No description provided for @presentTitle.
  ///
  /// In zh, this message translates to:
  /// **'屏幕演示（教师 → 学生）'**
  String get presentTitle;

  /// No description provided for @presentSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'打开窗口演示本机屏幕给单台或多台学生机，支持窗口模式与全屏强制模式'**
  String get presentSubtitle;

  /// No description provided for @presentStepMode.
  ///
  /// In zh, this message translates to:
  /// **'学生端展示模式'**
  String get presentStepMode;

  /// No description provided for @modeWindowedTitle.
  ///
  /// In zh, this message translates to:
  /// **'窗口模式'**
  String get modeWindowedTitle;

  /// No description provided for @modeWindowedDesc.
  ///
  /// In zh, this message translates to:
  /// **'学生端以可缩放普通窗口打开，方便边看边跟着实操'**
  String get modeWindowedDesc;

  /// No description provided for @modeFullscreenTitle.
  ///
  /// In zh, this message translates to:
  /// **'全屏强制模式'**
  String get modeFullscreenTitle;

  /// No description provided for @modeFullscreenDesc.
  ///
  /// In zh, this message translates to:
  /// **'学生端置顶全屏锁屏展示，专注观看教师演示'**
  String get modeFullscreenDesc;

  /// No description provided for @presentStepSources.
  ///
  /// In zh, this message translates to:
  /// **'演示源（单选 / 多选拼接）'**
  String get presentStepSources;

  /// No description provided for @multiStitch.
  ///
  /// In zh, this message translates to:
  /// **'多源拼接'**
  String get multiStitch;

  /// No description provided for @presentStepTargets.
  ///
  /// In zh, this message translates to:
  /// **'目标学生'**
  String get presentStepTargets;

  /// No description provided for @singleSelect.
  ///
  /// In zh, this message translates to:
  /// **'单选'**
  String get singleSelect;

  /// No description provided for @multiSelect.
  ///
  /// In zh, this message translates to:
  /// **'多选'**
  String get multiSelect;

  /// No description provided for @selectAll.
  ///
  /// In zh, this message translates to:
  /// **'全选'**
  String get selectAll;

  /// No description provided for @clearAll.
  ///
  /// In zh, this message translates to:
  /// **'取消全选'**
  String get clearAll;

  /// No description provided for @hintAddTarget.
  ///
  /// In zh, this message translates to:
  /// **'添加学生 IP:Port 或设备 ID'**
  String get hintAddTarget;

  /// No description provided for @btnAdd.
  ///
  /// In zh, this message translates to:
  /// **'添加'**
  String get btnAdd;

  /// No description provided for @labelPresenterName.
  ///
  /// In zh, this message translates to:
  /// **'演示者名称'**
  String get labelPresenterName;

  /// No description provided for @optMulticast.
  ///
  /// In zh, this message translates to:
  /// **'多台同网段用 UDP 组播'**
  String get optMulticast;

  /// No description provided for @optTeacherPreview.
  ///
  /// In zh, this message translates to:
  /// **'打开本机预览窗'**
  String get optTeacherPreview;

  /// No description provided for @fpsAuto.
  ///
  /// In zh, this message translates to:
  /// **'✨ 自动帧率'**
  String get fpsAuto;

  /// No description provided for @fpsUnlimited.
  ///
  /// In zh, this message translates to:
  /// **'不限帧率 (原生高刷)'**
  String get fpsUnlimited;

  /// No description provided for @clarityAuto.
  ///
  /// In zh, this message translates to:
  /// **'✨ 自动画质'**
  String get clarityAuto;

  /// No description provided for @clarityOriginal.
  ///
  /// In zh, this message translates to:
  /// **'原画'**
  String get clarityOriginal;

  /// No description provided for @clarity4k.
  ///
  /// In zh, this message translates to:
  /// **'4K 极清'**
  String get clarity4k;

  /// No description provided for @clarity2k.
  ///
  /// In zh, this message translates to:
  /// **'2K 超清'**
  String get clarity2k;

  /// No description provided for @clarity1080p.
  ///
  /// In zh, this message translates to:
  /// **'1080p 高清'**
  String get clarity1080p;

  /// No description provided for @clarity720p.
  ///
  /// In zh, this message translates to:
  /// **'720p 准清'**
  String get clarity720p;

  /// No description provided for @clarity480p.
  ///
  /// In zh, this message translates to:
  /// **'480p 标清'**
  String get clarity480p;

  /// No description provided for @clarity360p.
  ///
  /// In zh, this message translates to:
  /// **'360p 极省流'**
  String get clarity360p;

  /// No description provided for @autoAbrHint.
  ///
  /// In zh, this message translates to:
  /// **'✨ 智能自适应已启用：实时监测延迟与吞吐，在 360p 极省流 ~ 原画、15 ~ 120fps 间无闪烁切换最佳档位'**
  String get autoAbrHint;

  /// No description provided for @btnStartPresent.
  ///
  /// In zh, this message translates to:
  /// **'开始屏幕演示'**
  String get btnStartPresent;

  /// No description provided for @btnStopPresent.
  ///
  /// In zh, this message translates to:
  /// **'停止屏幕演示'**
  String get btnStopPresent;

  /// No description provided for @presentLogs.
  ///
  /// In zh, this message translates to:
  /// **'演示运行日志'**
  String get presentLogs;

  /// No description provided for @labelRemoteDir.
  ///
  /// In zh, this message translates to:
  /// **'远端目录路径'**
  String get labelRemoteDir;

  /// No description provided for @btnBrowse.
  ///
  /// In zh, this message translates to:
  /// **'浏览'**
  String get btnBrowse;

  /// No description provided for @clipLocalTitle.
  ///
  /// In zh, this message translates to:
  /// **'本机剪切板'**
  String get clipLocalTitle;

  /// No description provided for @clipRemoteTitle.
  ///
  /// In zh, this message translates to:
  /// **'远端剪切板'**
  String get clipRemoteTitle;

  /// No description provided for @btnReadLocal.
  ///
  /// In zh, this message translates to:
  /// **'读取本机'**
  String get btnReadLocal;

  /// No description provided for @btnPushToRemote.
  ///
  /// In zh, this message translates to:
  /// **'推送到远端 →'**
  String get btnPushToRemote;

  /// No description provided for @btnPullFromRemote.
  ///
  /// In zh, this message translates to:
  /// **'← 从远端拉取'**
  String get btnPullFromRemote;

  /// No description provided for @btnWriteLocal.
  ///
  /// In zh, this message translates to:
  /// **'写入本机'**
  String get btnWriteLocal;

  /// No description provided for @btnStartClipSync.
  ///
  /// In zh, this message translates to:
  /// **'开启实时双向同步'**
  String get btnStartClipSync;

  /// No description provided for @btnStopClipSync.
  ///
  /// In zh, this message translates to:
  /// **'停止实时同步'**
  String get btnStopClipSync;

  /// No description provided for @termConnecting.
  ///
  /// In zh, this message translates to:
  /// **'正在建立 QUIC PTY 交互式终端...'**
  String get termConnecting;

  /// No description provided for @termConnected.
  ///
  /// In zh, this message translates to:
  /// **'已连接'**
  String get termConnected;

  /// No description provided for @termDisconnected.
  ///
  /// In zh, this message translates to:
  /// **'已断开'**
  String get termDisconnected;

  /// No description provided for @termReconnect.
  ///
  /// In zh, this message translates to:
  /// **'重连'**
  String get termReconnect;

  /// No description provided for @termClear.
  ///
  /// In zh, this message translates to:
  /// **'清屏'**
  String get termClear;

  /// No description provided for @termPaste.
  ///
  /// In zh, this message translates to:
  /// **'粘贴'**
  String get termPaste;

  /// No description provided for @termCopySel.
  ///
  /// In zh, this message translates to:
  /// **'复制选中'**
  String get termCopySel;

  /// No description provided for @termFooterHint.
  ///
  /// In zh, this message translates to:
  /// **'直接键入命令 · 支持 Tab 补全 / ↑↓ 历史 / Ctrl+C / vim / top'**
  String get termFooterHint;

  /// No description provided for @filesParentDir.
  ///
  /// In zh, this message translates to:
  /// **'上级目录'**
  String get filesParentDir;

  /// No description provided for @filesUpload.
  ///
  /// In zh, this message translates to:
  /// **'上传文件'**
  String get filesUpload;

  /// No description provided for @filesDownload.
  ///
  /// In zh, this message translates to:
  /// **'下载'**
  String get filesDownload;

  /// No description provided for @filesLocalPath.
  ///
  /// In zh, this message translates to:
  /// **'本机文件路径'**
  String get filesLocalPath;

  /// No description provided for @filesRemoteName.
  ///
  /// In zh, this message translates to:
  /// **'远端保存路径'**
  String get filesRemoteName;

  /// No description provided for @filesEmpty.
  ///
  /// In zh, this message translates to:
  /// **'该目录为空'**
  String get filesEmpty;

  /// No description provided for @btnClose.
  ///
  /// In zh, this message translates to:
  /// **'关闭'**
  String get btnClose;

  /// No description provided for @settingsTitle.
  ///
  /// In zh, this message translates to:
  /// **'系统与网络设置'**
  String get settingsTitle;

  /// No description provided for @settingsSubtitle.
  ///
  /// In zh, this message translates to:
  /// **'自定义外观主题、多语言、自建公网打洞/中继服务器与一键分享码'**
  String get settingsSubtitle;

  /// No description provided for @sectionAppearance.
  ///
  /// In zh, this message translates to:
  /// **'外观与语言'**
  String get sectionAppearance;

  /// No description provided for @labelThemeMode.
  ///
  /// In zh, this message translates to:
  /// **'界面主题'**
  String get labelThemeMode;

  /// No description provided for @labelLanguage.
  ///
  /// In zh, this message translates to:
  /// **'显示语言'**
  String get labelLanguage;

  /// No description provided for @langSystemTitle.
  ///
  /// In zh, this message translates to:
  /// **'跟随系统'**
  String get langSystemTitle;

  /// No description provided for @langSystemDesc.
  ///
  /// In zh, this message translates to:
  /// **'自动匹配系统语言'**
  String get langSystemDesc;

  /// No description provided for @sectionPublicServer.
  ///
  /// In zh, this message translates to:
  /// **'自建公网 Server（NAT 打洞与盲中继）'**
  String get sectionPublicServer;

  /// No description provided for @publicServerDesc.
  ///
  /// In zh, this message translates to:
  /// **'不填时仅走局域网直连；填写后，当直连 IP 超时或用设备 ID 连接时，自动通过此服务器双向打洞，打洞失败可回退至端到端加密中继。'**
  String get publicServerDesc;

  /// No description provided for @labelRvAddr.
  ///
  /// In zh, this message translates to:
  /// **'公网 Server 地址 (host:port)'**
  String get labelRvAddr;

  /// No description provided for @labelRvKey.
  ///
  /// In zh, this message translates to:
  /// **'服务器访问 Key（可选）'**
  String get labelRvKey;

  /// No description provided for @optAllowRelay.
  ///
  /// In zh, this message translates to:
  /// **'打洞失败时允许回退公网盲中继'**
  String get optAllowRelay;

  /// No description provided for @optAllowRelayDesc.
  ///
  /// In zh, this message translates to:
  /// **'QUIC 加密模式下中继仅转发密文，无法窥探画面、文件或 SSH'**
  String get optAllowRelayDesc;

  /// No description provided for @btnSaveSettings.
  ///
  /// In zh, this message translates to:
  /// **'保存配置并生成分享码'**
  String get btnSaveSettings;

  /// No description provided for @sectionShareCode.
  ///
  /// In zh, this message translates to:
  /// **'一键分享 / 导入配置码 (qlink://...)'**
  String get sectionShareCode;

  /// No description provided for @btnImportCode.
  ///
  /// In zh, this message translates to:
  /// **'导入配置码'**
  String get btnImportCode;

  /// No description provided for @btnCopy.
  ///
  /// In zh, this message translates to:
  /// **'复制'**
  String get btnCopy;

  /// No description provided for @sectionAbout.
  ///
  /// In zh, this message translates to:
  /// **'底层内核架构'**
  String get sectionAbout;

  /// No description provided for @btnSaveAndRetest.
  ///
  /// In zh, this message translates to:
  /// **'保存并重测'**
  String get btnSaveAndRetest;

  /// No description provided for @errMissingPinTargets.
  ///
  /// In zh, this message translates to:
  /// **'以下目标缺少有效的 256-bit 连接 PIN，请先在设备卡片中添加/更新：{targets}'**
  String errMissingPinTargets(String targets);

  /// No description provided for @invalidShareCodeToast.
  ///
  /// In zh, this message translates to:
  /// **'无效的 qlink:// 配置分享码'**
  String get invalidShareCodeToast;

  /// No description provided for @fpsMaxShort.
  ///
  /// In zh, this message translates to:
  /// **'不限'**
  String get fpsMaxShort;

  /// No description provided for @strategyManual.
  ///
  /// In zh, this message translates to:
  /// **'🎛️ 手动策略'**
  String get strategyManual;

  /// No description provided for @presentTargetsCount.
  ///
  /// In zh, this message translates to:
  /// **'{count} 台目标'**
  String presentTargetsCount(int count);

  /// No description provided for @emptyFilteredDevices.
  ///
  /// In zh, this message translates to:
  /// **'没有符合筛选条件的设备'**
  String get emptyFilteredDevices;

  /// No description provided for @sourcePrimaryScreen.
  ///
  /// In zh, this message translates to:
  /// **'主屏幕 (Screen 0)'**
  String get sourcePrimaryScreen;

  /// No description provided for @sourceSecondaryScreen.
  ///
  /// In zh, this message translates to:
  /// **'副屏幕 (Screen 1)'**
  String get sourceSecondaryScreen;

  /// No description provided for @sourceSyntheticPattern.
  ///
  /// In zh, this message translates to:
  /// **'内置演示测试画面 (免权限)'**
  String get sourceSyntheticPattern;

  /// No description provided for @metricLossPct.
  ///
  /// In zh, this message translates to:
  /// **'丢包 {pct}%'**
  String metricLossPct(String pct);

  /// No description provided for @menuCopyAddress.
  ///
  /// In zh, this message translates to:
  /// **'复制地址'**
  String get menuCopyAddress;

  /// No description provided for @menuCopyDeviceId.
  ///
  /// In zh, this message translates to:
  /// **'复制设备 ID ({deviceId})'**
  String menuCopyDeviceId(String deviceId);

  /// No description provided for @menuCopyCertFp.
  ///
  /// In zh, this message translates to:
  /// **'复制 256-bit 证书指纹 ({shortFp}…)'**
  String menuCopyCertFp(String shortFp);

  /// No description provided for @tooltipPastePinOrQl.
  ///
  /// In zh, this message translates to:
  /// **'粘贴 PIN / ql://'**
  String get tooltipPastePinOrQl;

  /// No description provided for @groupPresetLab.
  ///
  /// In zh, this message translates to:
  /// **'教室'**
  String get groupPresetLab;

  /// No description provided for @groupPresetOffice.
  ///
  /// In zh, this message translates to:
  /// **'办公室'**
  String get groupPresetOffice;

  /// No description provided for @groupPresetPersonal.
  ///
  /// In zh, this message translates to:
  /// **'个人'**
  String get groupPresetPersonal;

  /// No description provided for @groupPresetServer.
  ///
  /// In zh, this message translates to:
  /// **'服务器'**
  String get groupPresetServer;

  /// No description provided for @labelSecretOrFullPin.
  ///
  /// In zh, this message translates to:
  /// **'最新准入密码 / 完整 PIN'**
  String get labelSecretOrFullPin;

  /// No description provided for @labelSecretFullPinOrQl.
  ///
  /// In zh, this message translates to:
  /// **'最新准入密码 / 完整 PIN / ql://'**
  String get labelSecretFullPinOrQl;

  /// No description provided for @labelFullPinOrQl.
  ///
  /// In zh, this message translates to:
  /// **'完整 PIN 或 ql:// 连接码'**
  String get labelFullPinOrQl;

  /// No description provided for @errSecretCtrlChars.
  ///
  /// In zh, this message translates to:
  /// **'准入密码不能包含控制字符或换行符'**
  String get errSecretCtrlChars;

  /// No description provided for @errSecretOuterSpaces.
  ///
  /// In zh, this message translates to:
  /// **'准入密码首尾不能包含空白字符'**
  String get errSecretOuterSpaces;

  /// No description provided for @errSecretTooShort.
  ///
  /// In zh, this message translates to:
  /// **'准入密码至少需要 {minLen} 个字符（当前 {actualLen} 位）'**
  String errSecretTooShort(int minLen, int actualLen);

  /// No description provided for @errPinEmpty.
  ///
  /// In zh, this message translates to:
  /// **'请输入完整连接 PIN（64位SHA-256证书指纹-至少14位密码）'**
  String get errPinEmpty;

  /// No description provided for @errPinCertMismatch.
  ///
  /// In zh, this message translates to:
  /// **'安全告警：256-bit 证书指纹与该设备已钉选的证书不匹配！'**
  String get errPinCertMismatch;

  /// No description provided for @errPinInvalidFormat.
  ///
  /// In zh, this message translates to:
  /// **'连接 PIN 格式无效：需为 <完整64位SHA-256指纹>-<至少{minLen}位密码>'**
  String errPinInvalidFormat(int minLen);

  /// No description provided for @shareValidWithExpiry.
  ///
  /// In zh, this message translates to:
  /// **'{ttlLabel}（至 {expiryTime} 失效）'**
  String shareValidWithExpiry(String ttlLabel, String expiryTime);

  /// No description provided for @shareInviteMessage.
  ///
  /// In zh, this message translates to:
  /// **'【QLink 远程连接】\n设备：{deviceName}\n有效期：{validLine}\n连接码：{qlUri}\n将本消息直接粘贴到 QLink 即可远程控制我啦！'**
  String shareInviteMessage(String deviceName, String validLine, String qlUri);

  /// No description provided for @errQlMissingScheme.
  ///
  /// In zh, this message translates to:
  /// **'快速连接码必须包含 ql:// 链接'**
  String get errQlMissingScheme;

  /// No description provided for @errQlMissingTarget.
  ///
  /// In zh, this message translates to:
  /// **'ql:// 连接码缺少目标设备 ID 或地址'**
  String get errQlMissingTarget;

  /// No description provided for @errQlInvalidTargetEncoding.
  ///
  /// In zh, this message translates to:
  /// **'ql:// 目标地址编码无效'**
  String get errQlInvalidTargetEncoding;

  /// No description provided for @errQlInvalidParamEncoding.
  ///
  /// In zh, this message translates to:
  /// **'ql:// 参数编码无效'**
  String get errQlInvalidParamEncoding;

  /// No description provided for @errQlInvalidPinEncoding.
  ///
  /// In zh, this message translates to:
  /// **'ql:// PIN 编码无效'**
  String get errQlInvalidPinEncoding;

  /// No description provided for @errQlMissingPinParam.
  ///
  /// In zh, this message translates to:
  /// **'ql:// 连接码缺少 pin 参数'**
  String get errQlMissingPinParam;

  /// No description provided for @dialogPlaintextWarningTitle.
  ///
  /// In zh, this message translates to:
  /// **'未加密连接安全警告'**
  String get dialogPlaintextWarningTitle;

  /// No description provided for @dialogPlaintextWarningBody.
  ///
  /// In zh, this message translates to:
  /// **'设备「{deviceName}」当前启用了 QUIC 无加密模式。远程画面、键鼠操作、文件与终端等数据将在网络中以明文传输，可能会被抓取或窃听。'**
  String dialogPlaintextWarningBody(String deviceName);

  /// No description provided for @dialogPlaintextWarningHint.
  ///
  /// In zh, this message translates to:
  /// **'建议仅在完全受信任的局域网内使用，或前往「编辑设备」切换为 QUIC 加密模式。确定要继续连接吗？'**
  String get dialogPlaintextWarningHint;

  /// No description provided for @btnContinueConnect.
  ///
  /// In zh, this message translates to:
  /// **'仍然连接'**
  String get btnContinueConnect;

  /// No description provided for @dialogAntiFraudTitle.
  ///
  /// In zh, this message translates to:
  /// **'谨防诈骗'**
  String get dialogAntiFraudTitle;

  /// No description provided for @dialogAntiFraudBody.
  ///
  /// In zh, this message translates to:
  /// **'QLink 没有跟任何机构、政府等合作，骗子会引导你交出设备的控制权，从而导致数据、财产等损失。'**
  String get dialogAntiFraudBody;

  /// No description provided for @btnConfirmStartHost.
  ///
  /// In zh, this message translates to:
  /// **'已知晓，继续启动'**
  String get btnConfirmStartHost;

  /// No description provided for @permMacScreenTitle.
  ///
  /// In zh, this message translates to:
  /// **'需要开启 macOS 屏幕录制权限才能被远程观看'**
  String get permMacScreenTitle;

  /// No description provided for @permMacAccessTitle.
  ///
  /// In zh, this message translates to:
  /// **'需要开启 macOS 辅助功能权限以支持远程键鼠控制'**
  String get permMacAccessTitle;

  /// No description provided for @permMacBothDetail.
  ///
  /// In zh, this message translates to:
  /// **'请在「系统设置 → 隐私与安全性」中开启「录屏与系统录音」和「辅助功能」；若刚刚重新编译过应用，请先删掉旧的 qlink_ui 条目再重新勾选并重启。'**
  String get permMacBothDetail;

  /// No description provided for @permMacScreenDetail.
  ///
  /// In zh, this message translates to:
  /// **'请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中开启授权；若刚刚重新编译过应用，请先删掉旧的 qlink_ui 条目再重新勾选并重启。'**
  String get permMacScreenDetail;

  /// No description provided for @permMacAccessDetail.
  ///
  /// In zh, this message translates to:
  /// **'请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 qlink_ui 控制电脑，否则远端无法点击或输入按键。'**
  String get permMacAccessDetail;

  /// No description provided for @btnOpenScreenPermission.
  ///
  /// In zh, this message translates to:
  /// **'前往开启录屏权限'**
  String get btnOpenScreenPermission;

  /// No description provided for @btnOpenAccessPermission.
  ///
  /// In zh, this message translates to:
  /// **'前往开启辅助功能'**
  String get btnOpenAccessPermission;

  /// No description provided for @btnRecheckPermissions.
  ///
  /// In zh, this message translates to:
  /// **'重新检测'**
  String get btnRecheckPermissions;

  /// No description provided for @logDialogTitle.
  ///
  /// In zh, this message translates to:
  /// **'运行与诊断日志'**
  String get logDialogTitle;

  /// No description provided for @logFilterErrorsOnly.
  ///
  /// In zh, this message translates to:
  /// **'仅看错误'**
  String get logFilterErrorsOnly;

  /// No description provided for @logTooltipReload.
  ///
  /// In zh, this message translates to:
  /// **'从本地日志刷新'**
  String get logTooltipReload;

  /// No description provided for @logEmptyHint.
  ///
  /// In zh, this message translates to:
  /// **'暂无匹配日志。若远程桌面发生连接失败或解码异常，将在此保留完整原因供复制排查。'**
  String get logEmptyHint;

  /// No description provided for @btnClearLogs.
  ///
  /// In zh, this message translates to:
  /// **'清空'**
  String get btnClearLogs;

  /// No description provided for @btnCopyLogs.
  ///
  /// In zh, this message translates to:
  /// **'复制日志'**
  String get btnCopyLogs;

  /// No description provided for @toastLogsCopied.
  ///
  /// In zh, this message translates to:
  /// **'已复制诊断日志到剪贴板'**
  String get toastLogsCopied;

  /// No description provided for @btnSidebarLogs.
  ///
  /// In zh, this message translates to:
  /// **'运行日志'**
  String get btnSidebarLogs;

  /// No description provided for @btnSidebarLogsCount.
  ///
  /// In zh, this message translates to:
  /// **'运行日志 ({count})'**
  String btnSidebarLogsCount(int count);

  /// No description provided for @btnSettingsViewLogs.
  ///
  /// In zh, this message translates to:
  /// **'查看 / 复制诊断日志'**
  String get btnSettingsViewLogs;

  /// No description provided for @btnSettingsViewLogsErrors.
  ///
  /// In zh, this message translates to:
  /// **'查看 / 复制诊断日志（{count} 条错误）'**
  String btnSettingsViewLogsErrors(int count);

  /// No description provided for @btnViewCopyLogs.
  ///
  /// In zh, this message translates to:
  /// **'查看/复制日志'**
  String get btnViewCopyLogs;

  /// No description provided for @tooltipViewCopyLogs.
  ///
  /// In zh, this message translates to:
  /// **'查看/复制诊断日志'**
  String get tooltipViewCopyLogs;

  /// No description provided for @remoteStartFailedTitle.
  ///
  /// In zh, this message translates to:
  /// **'无法启动远程控制会话'**
  String get remoteStartFailedTitle;

  /// No description provided for @remoteStartingWindow.
  ///
  /// In zh, this message translates to:
  /// **'正在启动自绘远程控制窗口...'**
  String get remoteStartingWindow;

  /// No description provided for @btnCloseWindow.
  ///
  /// In zh, this message translates to:
  /// **'关闭窗口'**
  String get btnCloseWindow;

  /// No description provided for @btnRetry.
  ///
  /// In zh, this message translates to:
  /// **'重试'**
  String get btnRetry;

  /// No description provided for @remoteFrameErrorTitle.
  ///
  /// In zh, this message translates to:
  /// **'无法获取远端画面'**
  String get remoteFrameErrorTitle;

  /// No description provided for @remoteFrameErrorDefaultHint.
  ///
  /// In zh, this message translates to:
  /// **'请检查被控端录屏权限、显示器状态或网络连接后重试。'**
  String get remoteFrameErrorDefaultHint;

  /// No description provided for @btnCopyReason.
  ///
  /// In zh, this message translates to:
  /// **'复制原因'**
  String get btnCopyReason;

  /// No description provided for @toastReasonCopied.
  ///
  /// In zh, this message translates to:
  /// **'已复制错误原因与日志'**
  String get toastReasonCopied;

  /// No description provided for @btnViewLogs.
  ///
  /// In zh, this message translates to:
  /// **'查看日志'**
  String get btnViewLogs;

  /// No description provided for @btnCloseReturn.
  ///
  /// In zh, this message translates to:
  /// **'关闭返回'**
  String get btnCloseReturn;

  /// No description provided for @btnReconnect.
  ///
  /// In zh, this message translates to:
  /// **'重新连接'**
  String get btnReconnect;

  /// No description provided for @btnRefreshRetry.
  ///
  /// In zh, this message translates to:
  /// **'刷新重试'**
  String get btnRefreshRetry;

  /// No description provided for @hudInput.
  ///
  /// In zh, this message translates to:
  /// **'键鼠'**
  String get hudInput;

  /// No description provided for @hudFit.
  ///
  /// In zh, this message translates to:
  /// **'适应'**
  String get hudFit;

  /// No description provided for @hudNativeScale.
  ///
  /// In zh, this message translates to:
  /// **'1:1'**
  String get hudNativeScale;

  /// No description provided for @hudStrategy.
  ///
  /// In zh, this message translates to:
  /// **'调策略'**
  String get hudStrategy;

  /// No description provided for @hudFullscreen.
  ///
  /// In zh, this message translates to:
  /// **'全屏'**
  String get hudFullscreen;

  /// No description provided for @tooltipHideHud.
  ///
  /// In zh, this message translates to:
  /// **'收起控制栏'**
  String get tooltipHideHud;

  /// No description provided for @tooltipShowHud.
  ///
  /// In zh, this message translates to:
  /// **'显示控制栏'**
  String get tooltipShowHud;

  /// No description provided for @remoteWaitTimeoutTitle.
  ///
  /// In zh, this message translates to:
  /// **'已连接，但尚未收到视频画面'**
  String get remoteWaitTimeoutTitle;

  /// No description provided for @remoteWaitTimeoutHint.
  ///
  /// In zh, this message translates to:
  /// **'若被控端为 macOS，请检查其「系统设置 → 隐私与安全性 → 录屏与系统录音」是否已授权并重启；或确认被控端未处于锁屏状态。'**
  String get remoteWaitTimeoutHint;

  /// No description provided for @btnRequestFrameAgain.
  ///
  /// In zh, this message translates to:
  /// **'重新请求画面'**
  String get btnRequestFrameAgain;
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  Future<AppLocalizations> load(Locale locale) {
    return SynchronousFuture<AppLocalizations>(lookupAppLocalizations(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['en', 'zh'].contains(locale.languageCode);

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}

AppLocalizations lookupAppLocalizations(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return AppLocalizationsEn();
    case 'zh':
      return AppLocalizationsZh();
  }

  throw FlutterError(
    'AppLocalizations.delegate failed to load unsupported locale "$locale". This is likely '
    'an issue with the localizations generation tool. Please file an issue '
    'on GitHub with a reproducible sample app and the gen-l10n configuration '
    'that was used.',
  );
}
