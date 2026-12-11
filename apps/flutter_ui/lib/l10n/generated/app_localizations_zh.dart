// ignore_for_file: deprecated_member_use

// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Chinese (`zh`).
class AppLocalizationsZh extends AppLocalizations {
  AppLocalizationsZh([String locale = 'zh']) : super(locale);

  @override
  String get navHome => '主页';

  @override
  String get navDevices => '设备列表';

  @override
  String get navPresent => '屏幕演示';

  @override
  String get navSettings => '设置';

  @override
  String get fabAddDevice => '新增远程设备';

  @override
  String get devicesPageTitle => '设备列表';

  @override
  String get devicesPageSubtitle => '实时在线监测、一键远控、交互式 SSH 终端、文件传输与双向剪切板';

  @override
  String get homeHostTitle => '本机被控中心';

  @override
  String get homeHostSubtitle => '启动本机被控服务并生成限时或永久快速连接码，安全分享给主控端';

  @override
  String get appSubtitle => 'QUIC 远控 · 文件 · SSH';

  @override
  String get statusLanOnly => '仅局域网模式';

  @override
  String get statusPublicReady => '公网穿透已配置';

  @override
  String get statusPresenting => '演示中';

  @override
  String get themeDay => '白天';

  @override
  String get themeNight => '夜晚';

  @override
  String get themeSystem => '跟随系统';

  @override
  String get labelTarget => '目标设备 ID、IP 地址 或 ql:// 连接码';

  @override
  String get hintTarget => '例如 482-910-374、192.168.1.20:21116 或粘贴 ql://...';

  @override
  String get btnPasteQlUri => '粘贴 ql:// 连接码';

  @override
  String get qlParsedBanner => '✓ 已自动解析 ql:// 快速连接码（设备与 256-bit PIN 就绪）';

  @override
  String get qlInvalidToast => '剪贴板中未检测到有效的 ql:// 连接码';

  @override
  String get labelLanHint => '局域网直连地址（可选）';

  @override
  String get trustNewCertLabel => '信任并覆盖新证书（仅在对方重置证书后勾选）';

  @override
  String get labelPassword => '连接 PIN（64位SHA-256-密码）';

  @override
  String get hintConnectionPin => '粘贴被控端完整 PIN（64位SHA-256证书指纹-至少14位密码）';

  @override
  String get hintSecretOrPin => '输入最新 ≥14位准入密码，或粘贴完整连接 PIN';

  @override
  String get labelPinnedCert => '已钉选 256-bit 证书指纹 (SHA-256)';

  @override
  String get btnClearCertPin => '更换证书';

  @override
  String get dialogPromptPinTitle => '输入准入密码 / 连接 PIN';

  @override
  String get dialogPromptPinSubtitle =>
      '无白名单免密：每次连接均校验 256-bit 证书与当前有效准入密码（HMAC-SHA256 零明文）';

  @override
  String pinValidSummary(int secretLen) {
    return '✓ 256-bit 证书指纹 + $secretLen 位准入密码有效';
  }

  @override
  String get modeQuicEncrypted => 'QUIC 加密';

  @override
  String get modeQuicPlain => 'QUIC 无加密';

  @override
  String get plainWarning =>
      '无加密 QUIC（零加解密开销，保留 RFC 9221 Datagram 与拥塞控制），建议仅用于受信任内网。';

  @override
  String get btnStartControl => '远程桌面控制';

  @override
  String get btnStartingControl => '正在打开窗口...';

  @override
  String get btnStopControl => '停止远程控制';

  @override
  String get sectionLiveControl => '远程控制实时画质与策略';

  @override
  String get sectionLivePresent => '正在屏幕演示';

  @override
  String get btnExpandPanel => '展开面板';

  @override
  String get livePolicyTitle => '画质与帧率策略（运行中实时可调）';

  @override
  String get metricFps => '实时帧率';

  @override
  String get metricLatency => '网络延迟';

  @override
  String get metricQuality => '当前画质';

  @override
  String get metricSpeed => '实时网速';

  @override
  String get metricTraffic => '消耗流量';

  @override
  String get metricStrategy => '当前策略';

  @override
  String get presetAuto => '✨ 自动最佳';

  @override
  String get presetOriginal => '🎯 原画高清';

  @override
  String get presetHighFps => '⚡ 1080p 高刷';

  @override
  String get presetEco => '🪶 480p 省流';

  @override
  String get qualityAuto => '✨ 自动画质';

  @override
  String get btnFiles => '文件传输';

  @override
  String get btnTerminal => 'SSH 终端';

  @override
  String get btnClipboard => '双向剪切板';

  @override
  String get btnScanLan => '扫描局域网';

  @override
  String get sectionSavedDevices => '我的远程设备';

  @override
  String get btnRefreshAll => '刷新在线状态';

  @override
  String get btnAddDevice => '新增连接设备';

  @override
  String get menuSearchFilter => '搜索与筛选';

  @override
  String get menuViewLogs => '查看连接日志';

  @override
  String get btnSaveOnly => '仅保存卡片';

  @override
  String get btnConnectNow => '立即远程控制';

  @override
  String get labelMoreOptions => '备注与分组（可选）';

  @override
  String get btnTuneStrategy => '调策略';

  @override
  String get btnPin => '置顶卡片';

  @override
  String get btnUnpin => '取消置顶';

  @override
  String get emptyDevicesTitle => '还没有远程设备';

  @override
  String get emptyDevicesSubtitle => '新增连接设备即可一键远控并自动保存为卡片，也可扫描同网段局域网主机';

  @override
  String onlineCount(int count) {
    return '$count 台在线';
  }

  @override
  String permSummary(int on, int total) {
    return '访问权限 ($on/$total)';
  }

  @override
  String get filterAll => '全部';

  @override
  String get filterOnline => '在线';

  @override
  String get filterLan => '局域网发现';

  @override
  String get hintSearchDevice => '搜索备注、主机名、IP 或设备 ID...';

  @override
  String get statusOnline => '在线';

  @override
  String get statusAuthFailed => '在线 · 验证未通过';

  @override
  String get statusOffline => '离线';

  @override
  String get statusChecking => '测速中';

  @override
  String get errBadSecret => '密码错误或已轮换过期';

  @override
  String get errCertMismatch => '256-bit 证书指纹不匹配';

  @override
  String get errMissingPin => '主机在线，请填写连接 PIN';

  @override
  String get btnUpdatePin => '更新 PIN / 密码';

  @override
  String get btnRetest => '重测';

  @override
  String get osMacos => 'macOS';

  @override
  String get osWindows => 'Windows';

  @override
  String get osLinux => 'Linux';

  @override
  String get osUnknown => '未知系统';

  @override
  String get routeLan => '局域网直连';

  @override
  String get routePunch => 'NAT 打洞';

  @override
  String get routeRelay => '公网中转';

  @override
  String get qualExcellent => '极佳';

  @override
  String get qualGood => '良好';

  @override
  String get qualFair => '一般';

  @override
  String get qualPoor => '较差';

  @override
  String get qualUnknown => '待测速';

  @override
  String get btnSpeedTest => '测速';

  @override
  String get btnProbeTest => '测试连接';

  @override
  String get btnProbing => '正在探测...';

  @override
  String get offlineHint => '连接不通或已离线';

  @override
  String get uncheckedHint => '尚未探测，点击测试连通性';

  @override
  String get dialogEditDevice => '编辑远程设备';

  @override
  String get labelRemark => '备注名称（如：我的苹果）';

  @override
  String get labelHostname => '主机名（如：macmini）';

  @override
  String get labelNotes => '详细备注';

  @override
  String get labelGroup => '分组标签（如：教室、办公室）';

  @override
  String get labelRememberPass => '记住准入密码（重连仍每次 HMAC 验证）';

  @override
  String get labelPinDevice => '置顶该设备卡片';

  @override
  String get labelTitlePreview => '卡片标题预览';

  @override
  String get btnSave => '保存';

  @override
  String get btnCancel => '取消';

  @override
  String get btnDelete => '删除设备';

  @override
  String get btnSaveCard => '直连并保存';

  @override
  String get emptyLanDevices => '暂未扫描到同网段设备，可点击「扫描局域网」或点击右下角按钮直接添加。';

  @override
  String get sectionLinkTrace => '连接链路与日志';

  @override
  String get sectionHost => '本机被控设置';

  @override
  String get hostRunning => '被控服务运行中';

  @override
  String get hostStarting => '正在启动...';

  @override
  String get hostStopped => '被控服务未启动';

  @override
  String get btnStartHost => '启动本机被控';

  @override
  String get btnStopHost => '停止被控服务';

  @override
  String get btnRetryFreePort => '换空闲端口启动';

  @override
  String get labelLocalDevice => '本机设备';

  @override
  String get labelPublicIp => '公网 IP';

  @override
  String get publicIpNone => '没有';

  @override
  String get labelLanIp => '局域网 IP';

  @override
  String get btnCopyQuickCode => '复制快速连接码';

  @override
  String get quickCodeHelper => '点击选择有效期（1小时 / 1天 / 1周 / 1个月 / 永久）';

  @override
  String get dialogQuickCodeTitle => '选择快速连接码有效期';

  @override
  String get dialogQuickCodeSubtitle => '每次生成独立高熵快速连接码，到期自动失效，不暴露原始密码与 PIN';

  @override
  String get ttl1h => '1 小时';

  @override
  String get ttl1hDesc => '临时协助推荐 · 1 小时后自动失效';

  @override
  String get ttl1d => '1 天';

  @override
  String get ttl1dDesc => '24 小时内有效';

  @override
  String get ttl7d => '1 周';

  @override
  String get ttl7dDesc => '7 天内有效 · 适合短期协作与课程';

  @override
  String get ttl30d => '1 个月';

  @override
  String get ttl30dDesc => '30 天内有效 · 适合月度常用设备';

  @override
  String get ttlPerm => '永久有效';

  @override
  String get ttlPermDesc => '适合本人常用设备 · 吊销或重置证书前一直有效';

  @override
  String quickInviteCopiedToast(String deviceName, String ttl) {
    return '已复制「$deviceName」的连接邀请（有效期：$ttl）';
  }

  @override
  String get quickCodeFailedToast => '生成快速连接码失败，请重试';

  @override
  String activeCodesHint(int count) {
    return '已签发 $count 个有效连接码';
  }

  @override
  String get btnRevokeCodes => '吊销全部连接码';

  @override
  String get revokeCodesTitle => '确认吊销全部已签发连接码？';

  @override
  String get revokeCodesDesc =>
      '此前复制的所有有效期（含永久）快速连接码将立即失效，已保存的远端设备需重新获取连接码。确认继续？';

  @override
  String get revokeCodesDoneToast => '已吊销全部快速连接码';

  @override
  String get btnResetCert => '重置本机证书';

  @override
  String get resetCertTitle => '确认重置本机 Ed25519 证书？';

  @override
  String get resetCertDesc =>
      '将重新生成本机 256-bit 证书与私钥，所有设备此前保存的旧连接 PIN 将立即失效。确认继续？';

  @override
  String get labelHostPort => 'UDP 监听端口';

  @override
  String get permInput => '允许远程键鼠控制';

  @override
  String get permClipboard => '允许双向剪切板同步';

  @override
  String get permFile => '允许文件上传与下载';

  @override
  String get permTerminal => '允许 SSH / PTY 终端与穿透';

  @override
  String get permPlaintext => '允许无加密 QUIC 直连';

  @override
  String get copiedToast => '已复制到剪贴板';

  @override
  String get presentTitle => '屏幕演示（教师 → 学生）';

  @override
  String get presentSubtitle => '打开窗口演示本机屏幕给单台或多台学生机，支持窗口模式与全屏强制模式';

  @override
  String get presentStepMode => '学生端展示模式';

  @override
  String get modeWindowedTitle => '窗口模式';

  @override
  String get modeWindowedDesc => '学生端以可缩放普通窗口打开，方便边看边跟着实操';

  @override
  String get modeFullscreenTitle => '全屏强制模式';

  @override
  String get modeFullscreenDesc => '学生端置顶全屏锁屏展示，专注观看教师演示';

  @override
  String get presentStepSources => '演示源（单选 / 多选拼接）';

  @override
  String get multiStitch => '多源拼接';

  @override
  String get presentStepTargets => '目标学生';

  @override
  String get singleSelect => '单选';

  @override
  String get multiSelect => '多选';

  @override
  String get selectAll => '全选';

  @override
  String get clearAll => '取消全选';

  @override
  String get hintAddTarget => '添加学生 IP:Port 或设备 ID';

  @override
  String get btnAdd => '添加';

  @override
  String get labelPresenterName => '演示者名称';

  @override
  String get optMulticast => '多台同网段用 UDP 组播';

  @override
  String get optTeacherPreview => '打开本机预览窗';

  @override
  String get fpsAuto => '✨ 自动帧率';

  @override
  String get fpsUnlimited => '不限帧率 (原生高刷)';

  @override
  String get clarityAuto => '✨ 自动画质';

  @override
  String get clarityOriginal => '原画';

  @override
  String get clarity4k => '4K 极清';

  @override
  String get clarity2k => '2K 超清';

  @override
  String get clarity1080p => '1080p 高清';

  @override
  String get clarity720p => '720p 准清';

  @override
  String get clarity480p => '480p 标清';

  @override
  String get clarity360p => '360p 极省流';

  @override
  String get autoAbrHint =>
      '✨ 智能自适应已启用：实时监测延迟与吞吐，在 360p 极省流 ~ 原画、15 ~ 120fps 间无闪烁切换最佳档位';

  @override
  String get btnStartPresent => '开始屏幕演示';

  @override
  String get btnStopPresent => '停止屏幕演示';

  @override
  String get presentLogs => '演示运行日志';

  @override
  String get labelRemoteDir => '远端目录路径';

  @override
  String get btnBrowse => '浏览';

  @override
  String get clipLocalTitle => '本机剪切板';

  @override
  String get clipRemoteTitle => '远端剪切板';

  @override
  String get btnReadLocal => '读取本机';

  @override
  String get btnPushToRemote => '推送到远端 →';

  @override
  String get btnPullFromRemote => '← 从远端拉取';

  @override
  String get btnWriteLocal => '写入本机';

  @override
  String get btnStartClipSync => '开启实时双向同步';

  @override
  String get btnStopClipSync => '停止实时同步';

  @override
  String get termConnecting => '正在建立 QUIC PTY 交互式终端...';

  @override
  String get termConnected => '已连接';

  @override
  String get termDisconnected => '已断开';

  @override
  String get termReconnect => '重连';

  @override
  String get termClear => '清屏';

  @override
  String get termPaste => '粘贴';

  @override
  String get termCopySel => '复制选中';

  @override
  String get termFooterHint =>
      '直接键入命令 · 支持 Tab 补全 / ↑↓ 历史 / Ctrl+C / vim / top';

  @override
  String get filesParentDir => '上级目录';

  @override
  String get filesUpload => '上传文件';

  @override
  String get filesDownload => '下载';

  @override
  String get filesLocalPath => '本机文件路径';

  @override
  String get filesRemoteName => '远端保存路径';

  @override
  String get filesEmpty => '该目录为空';

  @override
  String get btnClose => '关闭';

  @override
  String get settingsTitle => '系统与网络设置';

  @override
  String get settingsSubtitle => '自定义外观主题、多语言、自建公网打洞/中继服务器与一键分享码';

  @override
  String get sectionAppearance => '外观与语言';

  @override
  String get labelThemeMode => '界面主题';

  @override
  String get labelLanguage => '显示语言';

  @override
  String get langSystemTitle => '跟随系统';

  @override
  String get langSystemDesc => '自动匹配系统语言';

  @override
  String get sectionPublicServer => '自建公网 Server（NAT 打洞与盲中继）';

  @override
  String get publicServerDesc =>
      '不填时仅走局域网直连；填写后，当直连 IP 超时或用设备 ID 连接时，自动通过此服务器双向打洞，打洞失败可回退至端到端加密中继。';

  @override
  String get labelRvAddr => '公网 Server 地址 (host:port)';

  @override
  String get labelRvKey => '服务器访问 Key（可选）';

  @override
  String get optAllowRelay => '打洞失败时允许回退公网盲中继';

  @override
  String get optAllowRelayDesc => 'QUIC 加密模式下中继仅转发密文，无法窥探画面、文件或 SSH';

  @override
  String get btnSaveSettings => '保存配置并生成分享码';

  @override
  String get sectionShareCode => '一键分享 / 导入配置码 (qlink://...)';

  @override
  String get btnImportCode => '导入配置码';

  @override
  String get btnCopy => '复制';

  @override
  String get sectionAbout => '底层内核架构';

  @override
  String get btnSaveAndRetest => '保存并重测';

  @override
  String errMissingPinTargets(String targets) {
    return '以下目标缺少有效的 256-bit 连接 PIN，请先在设备卡片中添加/更新：$targets';
  }

  @override
  String get invalidShareCodeToast => '无效的 qlink:// 配置分享码';

  @override
  String get fpsMaxShort => '不限';

  @override
  String get strategyManual => '🎛️ 手动策略';

  @override
  String presentTargetsCount(int count) {
    return '$count 台目标';
  }

  @override
  String get emptyFilteredDevices => '没有符合筛选条件的设备';

  @override
  String get sourcePrimaryScreen => '主屏幕 (Screen 0)';

  @override
  String get sourceSecondaryScreen => '副屏幕 (Screen 1)';

  @override
  String get sourceSyntheticPattern => '内置演示测试画面 (免权限)';

  @override
  String metricLossPct(String pct) {
    return '丢包 $pct%';
  }

  @override
  String get menuCopyAddress => '复制地址';

  @override
  String menuCopyDeviceId(String deviceId) {
    return '复制设备 ID ($deviceId)';
  }

  @override
  String menuCopyCertFp(String shortFp) {
    return '复制 256-bit 证书指纹 ($shortFp…)';
  }

  @override
  String get tooltipPastePinOrQl => '粘贴 PIN / ql://';

  @override
  String get groupPresetLab => '教室';

  @override
  String get groupPresetOffice => '办公室';

  @override
  String get groupPresetPersonal => '个人';

  @override
  String get groupPresetServer => '服务器';

  @override
  String get labelSecretOrFullPin => '最新准入密码 / 完整 PIN';

  @override
  String get labelSecretFullPinOrQl => '最新准入密码 / 完整 PIN / ql://';

  @override
  String get labelFullPinOrQl => '完整 PIN 或 ql:// 连接码';

  @override
  String get errSecretCtrlChars => '准入密码不能包含控制字符或换行符';

  @override
  String get errSecretOuterSpaces => '准入密码首尾不能包含空白字符';

  @override
  String errSecretTooShort(int minLen, int actualLen) {
    return '准入密码至少需要 $minLen 个字符（当前 $actualLen 位）';
  }

  @override
  String get errPinEmpty => '请输入完整连接 PIN（64位SHA-256证书指纹-至少14位密码）';

  @override
  String get errPinCertMismatch => '安全告警：256-bit 证书指纹与该设备已钉选的证书不匹配！';

  @override
  String errPinInvalidFormat(int minLen) {
    return '连接 PIN 格式无效：需为 <完整64位SHA-256指纹>-<至少$minLen位密码>';
  }

  @override
  String shareValidWithExpiry(String ttlLabel, String expiryTime) {
    return '$ttlLabel（至 $expiryTime 失效）';
  }

  @override
  String shareInviteMessage(String deviceName, String validLine, String qlUri) {
    return '【QLink 远程连接】\n设备：$deviceName\n有效期：$validLine\n连接码：$qlUri\n将本消息直接粘贴到 QLink 即可远程控制我啦！';
  }

  @override
  String get errQlMissingScheme => '快速连接码必须包含 ql:// 链接';

  @override
  String get errQlMissingTarget => 'ql:// 连接码缺少目标设备 ID 或地址';

  @override
  String get errQlInvalidTargetEncoding => 'ql:// 目标地址编码无效';

  @override
  String get errQlInvalidParamEncoding => 'ql:// 参数编码无效';

  @override
  String get errQlInvalidPinEncoding => 'ql:// PIN 编码无效';

  @override
  String get errQlMissingPinParam => 'ql:// 连接码缺少 pin 参数';

  @override
  String get dialogPlaintextWarningTitle => '未加密连接安全警告';

  @override
  String dialogPlaintextWarningBody(String deviceName) {
    return '设备「$deviceName」当前启用了 QUIC 无加密模式。远程画面、键鼠操作、文件与终端等数据将在网络中以明文传输，可能会被抓取或窃听。';
  }

  @override
  String get dialogPlaintextWarningHint =>
      '建议仅在完全受信任的局域网内使用，或前往「编辑设备」切换为 QUIC 加密模式。确定要继续连接吗？';

  @override
  String get btnContinueConnect => '仍然连接';

  @override
  String get dialogAntiFraudTitle => '谨防诈骗';

  @override
  String get dialogAntiFraudBody =>
      'QLink 没有跟任何机构、政府等合作，骗子会引导你交出设备的控制权，从而导致数据、财产等损失。';

  @override
  String get btnConfirmStartHost => '已知晓，继续启动';

  @override
  String get permMacScreenTitle => '需要开启 macOS 屏幕录制权限才能被远程观看';

  @override
  String get permMacAccessTitle => '需要开启 macOS 辅助功能权限以支持远程键鼠控制';

  @override
  String get permMacBothDetail =>
      '请在「系统设置 → 隐私与安全性」中开启「录屏与系统录音」和「辅助功能」；若刚刚重新编译过应用，请先删掉旧的 qlink_ui 条目再重新勾选并重启。';

  @override
  String get permMacScreenDetail =>
      '请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中开启授权；若刚刚重新编译过应用，请先删掉旧的 qlink_ui 条目再重新勾选并重启。';

  @override
  String get permMacAccessDetail =>
      '请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 qlink_ui 控制电脑，否则远端无法点击或输入按键。';

  @override
  String get btnOpenScreenPermission => '前往开启录屏权限';

  @override
  String get btnOpenAccessPermission => '前往开启辅助功能';

  @override
  String get btnRecheckPermissions => '重新检测';

  @override
  String get logDialogTitle => '运行与诊断日志';

  @override
  String get logFilterErrorsOnly => '仅看错误';

  @override
  String get logTooltipReload => '从本地日志刷新';

  @override
  String get logEmptyHint => '暂无匹配日志。若远程桌面发生连接失败或解码异常，将在此保留完整原因供复制排查。';

  @override
  String get btnClearLogs => '清空';

  @override
  String get btnCopyLogs => '复制日志';

  @override
  String get toastLogsCopied => '已复制诊断日志到剪贴板';

  @override
  String get btnSidebarLogs => '运行日志';

  @override
  String btnSidebarLogsCount(int count) {
    return '运行日志 ($count)';
  }

  @override
  String get btnSettingsViewLogs => '查看 / 复制诊断日志';

  @override
  String btnSettingsViewLogsErrors(int count) {
    return '查看 / 复制诊断日志（$count 条错误）';
  }

  @override
  String get btnViewCopyLogs => '查看/复制日志';

  @override
  String get tooltipViewCopyLogs => '查看/复制诊断日志';

  @override
  String get remoteStartFailedTitle => '无法启动远程控制会话';

  @override
  String get remoteStartingWindow => '正在启动自绘远程控制窗口...';

  @override
  String get btnCloseWindow => '关闭窗口';

  @override
  String get btnRetry => '重试';

  @override
  String get remoteFrameErrorTitle => '无法获取远端画面';

  @override
  String get remoteFrameErrorDefaultHint => '请检查被控端录屏权限、显示器状态或网络连接后重试。';

  @override
  String get btnCopyReason => '复制原因';

  @override
  String get toastReasonCopied => '已复制错误原因与日志';

  @override
  String get btnViewLogs => '查看日志';

  @override
  String get btnCloseReturn => '关闭返回';

  @override
  String get btnReconnect => '重新连接';

  @override
  String get btnRefreshRetry => '刷新重试';

  @override
  String get hudInput => '键鼠';

  @override
  String get hudFit => '适应';

  @override
  String get hudNativeScale => '1:1';

  @override
  String get hudStrategy => '调策略';

  @override
  String get hudFullscreen => '全屏';

  @override
  String get tooltipHideHud => '收起控制栏';

  @override
  String get tooltipShowHud => '显示控制栏';

  @override
  String get remoteWaitTimeoutTitle => '已连接，但尚未收到视频画面';

  @override
  String get remoteWaitTimeoutHint =>
      '若被控端为 macOS，请检查其「系统设置 → 隐私与安全性 → 录屏与系统录音」是否已授权并重启；或确认被控端未处于锁屏状态。';

  @override
  String get btnRequestFrameAgain => '重新请求画面';
}
