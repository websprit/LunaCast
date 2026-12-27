// Bilingual i18n dictionary and DOM helpers (Simplified Chinese + English)
// for the Zero-Server LunaCast Wasm-GC MOQT Playground.

export const SUPPORTED_LANGS = ["en", "zh-CN"];
const STORAGE_KEY = "lunacast.playground.lang";

export function normalizeLang(raw) {
  if (!raw || typeof raw !== "string") return null;
  const lower = raw.trim().toLowerCase();
  if (lower === "zh" || lower.startsWith("zh-")) return "zh-CN";
  if (lower === "en" || lower.startsWith("en-")) return "en";
  return null;
}

export function detectInitialLang({ search = "", stored = null, browserLang = "" } = {}) {
  if (search) {
    try {
      const params = new URLSearchParams(search);
      const fromQuery = normalizeLang(params.get("lang"));
      if (fromQuery) return fromQuery;
    } catch {
      // ignore malformed query strings
    }
  }
  const fromStorage = normalizeLang(stored);
  if (fromStorage) return fromStorage;
  const fromBrowser = normalizeLang(browserLang);
  if (fromBrowser) return fromBrowser;
  return "en";
}

export function readStoredLang() {
  try {
    return window.localStorage.getItem(STORAGE_KEY);
  } catch {
    return null;
  }
}

export function saveStoredLang(lang) {
  try {
    window.localStorage.setItem(STORAGE_KEY, lang);
  } catch {
    // ignore private browsing / storage restrictions
  }
}

export function syncLangQueryParam(lang) {
  try {
    const url = new URL(window.location.href);
    url.searchParams.set("lang", lang);
    window.history.replaceState(null, "", url);
  } catch {
    // ignore non-HTTP / sandboxed history restrictions
  }
}

/**
 * Safely renders static structured text/code/strong/link segments into an element
 * without using innerHTML.
 */
export function renderRichSegments(el, segments) {
  if (!el) return;
  if (typeof segments === "string") {
    el.textContent = segments;
    return;
  }
  const frag = document.createDocumentFragment();
  for (const part of segments) {
    if (typeof part === "string") {
      frag.appendChild(document.createTextNode(part));
    } else if (part && typeof part === "object") {
      if ("code" in part) {
        const node = document.createElement("code");
        node.textContent = part.code;
        frag.appendChild(node);
      } else if ("strong" in part) {
        const node = document.createElement("strong");
        node.textContent = part.strong;
        frag.appendChild(node);
      } else if ("link" in part) {
        const node = document.createElement("a");
        node.href = part.href;
        node.textContent = part.link;
        if (part.external) {
          node.target = "_blank";
          node.rel = "noopener";
        }
        frag.appendChild(node);
      }
    }
  }
  el.replaceChildren(frag);
}

export const DICT = {
  en: {
    pageTitle: "Interactive Wasm-GC Playground | LunaCast MOQT draft-23",
    skipToMain: "Skip to playground",
    navPrimaryLabel: "Primary",
    langGroupLabel: "Language",
    navArchitecture: "Architecture",
    navArchitectureHref: "https://github.com/websprit/LunaCast/blob/main/docs/architecture.md",
    navMeetingGuide: "Meeting Guide",
    navMeetingGuideHref: "https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.md",

    wasmLoading: "Loading lunacast_wasm.wasm...",
    wasmReady: ({ ms }) => `Wasm-GC Ready (${ms} ms)`,
    wasmFailed: "Wasm-GC Failed",
    e2eeOff: "E2EE: Off",
    e2eeOn: ({ epoch, fp }) => `E2EE: Epoch ${epoch} (${fp})`,

    heroTitle: "Zero-Server MoonBit Wasm-GC MOQT Playground",
    heroDesc: [
      "Two live ",
      { code: "WasmLunaClient" },
      " instances compiled from pure MoonBit (",
      { code: "moqt/wire" },
      " + ",
      { code: "moqt/session" },
      " + ",
      { code: "loc" },
      " + ",
      { code: "msf" },
      " + ",
      { code: "SlewClock" },
      ") exchange real ",
      { strong: "IETF MOQT draft-23" },
      " wire frames directly inside your browser — paired with ",
      { strong: "RFC 9605 SFrame" },
      " WebCrypto E2EE and zero backend servers.",
    ],
    badgeZeroImports: "MoonBit wasm-gc (0 host imports)",
    pipelineCanvasAria:
      "Live data flow animation from MoonBit Wasm Publisher through zero-knowledge MOQT Relay to MoonBit Wasm Subscriber",
    canvasCaption: "Publisher Wasm-GC -> Loopback MOQT Relay (alias remapping) -> Subscriber Wasm-GC",
    canvasPublisher: "Publisher",
    canvasSubscriber: "Subscriber",
    canvasRelay: "MOQT Relay",
    canvasWasmClient: "Wasm-GC Client",
    canvasZeroKnowledge: "Zero-Knowledge",
    canvasAliasRemap: "Alias Remap",
    canvasBanner: ({ bytes, e2eeEnabled, epoch }) =>
      `MOQT draft-23 · Relayed: ${bytes} B · E2EE: ${e2eeEnabled ? `ON (epoch ${epoch})` : "OFF"}`,

    metricsSectionAria: "Live telemetry counters",
    metricHandshake: "MOQT Handshake",
    metricVideo: "Video TX / RX",
    metricAudio: "Audio TX / RX",
    metricE2ee: "E2EE Decrypted / Blocked",
    metricClock: "SlewClock Offset",
    metricAborts: "Barge-In Resets",
    handshakeStarting: "Starting...",
    handshakeConnecting: "Connecting",
    handshakeEstablished: "Established",

    videoStageTitle: "Live Video Stage (Real WebCodecs -> MoonBit Wasm-GC MOQT -> VideoDecoder)",
    videoDetecting: "Detecting WebCodecs...",
    videoCodecStatus: ({ codec, running }) => (running ? `${codec} · Live` : `${codec} · Paused`),
    videoBlobFallbackLabel: "WebP/JPEG Frame Fallback",
    btnVideoStart: "Start Live Video (15 fps)",
    btnVideoPause: "Pause Live Video",
    btnWebcamUse: "Use Webcam",
    btnWebcamBack: "Use Synthetic Test Card",
    btnVideoForceIdr: "Force IDR Keyframe",
    videoTelemetryInit:
      "Encoded frames traverse real MOQT draft-23 Subgroup + LOC-05 inside lunacast_wasm.wasm",
    videoTelemetryActive: ({ frames, codec, e2eeEnabled }) =>
      `Decoded ${frames} real frames via ${codec} -> MoonBit Wasm-GC MOQT${e2eeEnabled ? " + RFC 9605 SFrame" : ""}`,
    pubCanvasAria: "Publisher live video input fed into WebCodecs VideoEncoder",
    subCanvasAria: "Subscriber decoded live video output after MoonBit Wasm-GC MOQT and SFrame E2EE",
    pubCaptionTitle: "Publisher Input",
    pubCaptionOpenParen: " (",
    pubCaptionSuffix: [" -> WebCodecs ", { code: "VideoEncoder" }, ")"],
    subCaptionRich: [
      { strong: "Subscriber Decoded Output" },
      " (Wasm-GC MOQT/LOC -> SFrame -> ",
      { code: "VideoDecoder" },
      ")",
    ],
    sourceSynthetic: "Synthetic Test Card",
    sourceWebcam: "Live Webcam",
    videoIdleReady: "Ready — starting live MOQT video...",
    videoBannerCongestion: "CONGESTION: SHEDDING P-FRAMES (HOLDING IDR)",
    videoBannerTamper: "SFRAME E2EE BLOCKED CORRUPTED FRAME",
    videoOverlayCleartext: "CLEARTEXT",
    webcamUnavailableErr: "Webcam API (getUserMedia) is unavailable in this browser context",

    labsHeading: "Interactive Protocol Labs",
    tablistAria: "Protocol labs",
    tabMedia: "Media & LOC-05",
    tabE2ee: "RFC 9605 SFrame E2EE",
    tabAgent: "AI Events & Barge-In",
    tabCatalog: "MSF draft-02 Catalog",

    mediaIntro: [
      "Every click encodes a real MOQT ",
      { code: "SUBGROUP_HEADER" },
      " + ",
      { strong: "LOC-05" },
      " object inside the Publisher Wasm instance, remaps the ",
      { code: "TrackAlias" },
      " in the relay, and decodes + schedules it via the Subscriber Wasm ",
      { code: "SlewClock" },
      ".",
    ],
    btnSendKeyframe: "Send Video Keyframe (IDR)",
    btnSendDelta: "Send Video Delta (P-Frame)",
    btnAutoStart: "Start Auto-Stream (2 fps)",
    btnAutoStop: "Stop Auto-Stream",
    chkCongestionLabel:
      "Simulate Relay Congestion (shed non-keyframe delta frames, preserve keyframes)",
    audioDbovPrefix: "Audio Frame Level (RFC 6464 dBov: ",
    audioDbovSuffix: " dBov)",
    audioDbovHint:
      "Lower dBov means louder speech. When SFrame E2EE is enabled, LunaCast omits cleartext LOC audio levels for metadata privacy.",
    btnSendAudio: "Send Opus Audio Frame",

    e2eeIntro: [
      "Executes real ",
      { strong: "RFC 9605 SFrame" },
      " (",
      { code: "AES_128_GCM_SHA256_128" },
      ") via WebCrypto. The room passphrase stays strictly in local memory — the relay forwards opaque ciphertext only.",
    ],
    e2eePassLabel: "Local Room Passphrase (PBKDF2 100k -> HKDF Room Keyring)",
    e2eePassHint:
      "Never transmitted over MOQT or to any server. Changing it derives a new 8-hex-digit public fingerprint.",
    btnE2eeEnable: "Enable SFrame E2EE",
    btnE2eeDisable: "Disable SFrame E2EE",
    btnApplyPassphrase: "Apply New Passphrase",
    btnRotateEpoch: "Rotate Epoch (HKDF Ratchet)",
    btnTamper: "Inject 1-Bit Ciphertext Tamper",
    btnReplay: "Simulate Replay Attack",
    e2eeTableCaption: "Active RFC 9605 SFrame Keyring State",
    thCipherSuite: "Cipher Suite",
    thEpoch: "Epoch",
    thFingerprint: "Fingerprint",
    thKidCtr: "Last KID / CTR",
    thBlocked: "Tamper / Replay Blocked",
    e2eeSuiteNone: "none",
    e2eeFpDisabled: "disabled",

    agentIntro: [
      "Test real ",
      { strong: "MSF draft-02 " },
      { code: "eventtimeline" },
      " JSON publishing and low-latency ",
      { strong: "AI Voice Agent Barge-In" },
      " via QUIC ",
      { code: "RESET_STREAM (0x10)" },
      ", firing Wasm's ",
      { code: "SubgroupAborted" },
      " event immediately.",
    ],
    agentTextLabel: ["AI Agent Event Payload (", { code: "agent-events" }, " track)"],
    agentDefaultText: "Assistant speaking: Welcome to LunaCast MOQT draft-23!",
    agentFallbackText: "Hello from LunaCast AI Agent",
    btnSendEvent: "Publish EventTimeline Record",
    btnBargeIn: "Trigger Barge-In RESET_STREAM (0x10)",

    catalogIntro: [
      "Exercise real ",
      { strong: "MSF draft-02" },
      " ",
      { code: "deltaUpdate" },
      " add/remove operations, ",
      { strong: "GZIP (" },
      { code: "0x78=1" },
      { strong: ")" },
      " compressed snapshots decoded by MoonBit ",
      { code: "moonzip" },
      ", and strict schema validation inside ",
      { code: "lunacast_wasm.wasm" },
      ".",
    ],
    btnCatalogAdd1080p: "Delta Add: video-1080p (altGroup 1)",
    btnCatalogRemove1080p: "Delta Remove: video-1080p",
    btnCatalogGzip: "Push GZIP Snapshot (0x78 = 1)",
    btnCatalogInvalid: "Test Validator Reject (Invalid SFrame)",
    catalogGzipUntested: "not tested yet",
    catalogStatusNote: ({ deltas, rejects, gzText }) =>
      `Deltas applied: ${deltas} · Validator rejects: ${rejects} · GZIP: ${gzText}`,
    catalogTableCaption: "Subscriber Wasm-GC Decoded MSF Room Tracks",
    thTrack: "Track",
    thPackaging: "Packaging",
    thRole: "Role",
    thCodecEvent: "Codec / Event",
    thEncryption: "Encryption",
    catalogWaiting: "Waiting for MSF Catalog...",
    catalogCleartext: "cleartext",
    catalogJsonAria: "Decoded MSF Catalog JSON",

    inspectorHeading: "Live Wire Hex & Wasm Event Log",
    btnClearLogs: "Clear Logs",
    eventLogHeading: "Decoded Subscriber Wasm-GC Events",
    wireLogHeading: "MOQT draft-23 Wire Frames (Hex)",
    eventLogInit: "Initializing Wasm-GC runtime...",
    wireLogInit: "Waiting for SETUP (0x2F00)...",
    logsCleared: "Logs cleared.",

    footerLeft: [
      "LunaCast · Pure MoonBit Media over QUIC (",
      { code: "draft-ietf-moq-transport-23" },
      ") · Apache-2.0",
    ],
    footerRight: [
      "100% client-side execution via ",
      { link: "lunacast_wasm.wasm", href: "./lunacast_wasm.wasm" },
      " + WebCrypto",
    ],

    // Screen-reader announcements & event log lines
    announceLangSwitched: "Interface language switched to English",
    announceVideoPaused: "Live video paused",
    announceVideoStarted: "Live video started at 15 fps over MoonBit Wasm-GC MOQT",
    announceWebcamBack: "Switched back to synthetic test card video source",
    announceWebcamLive: "Live webcam streaming through MoonBit Wasm-GC MOQT",
    announceWebcamUnavailable: "Webcam unavailable; staying on synthetic test card",
    announceForceIdr: "Requested immediate WebCodecs IDR keyframe",
    announceSentKeyframe: ({ groupId }) => `Sent video keyframe group ${groupId}`,
    announceRelayShed: "Relay shed delta frame under congestion",
    announceSentDelta: ({ objectId }) => `Sent video delta object ${objectId}`,
    announceAutoStopped: "Auto-stream stopped",
    announceAutoStarted: "Auto-stream started",
    announceSentAudio: "Sent Opus audio frame",
    announceE2eeEnabled: ({ epoch, fp }) =>
      `RFC 9605 SFrame E2EE enabled at epoch ${epoch}, fingerprint ${fp}`,
    announceE2eeDisabled: "SFrame E2EE disabled",
    announcePassApplied: ({ epoch, fp }) =>
      `Applied new passphrase at epoch ${epoch}, fingerprint ${fp}`,
    announceEpochRotated: ({ epoch, fp }) =>
      `Rotated SFrame keyring to epoch ${epoch}, fingerprint ${fp}`,
    announceTamperBlocked: "Tampered ciphertext rejected by WebCrypto AES-GCM authentication",
    announceReplayBlocked: "Replayed SFrame packet rejected by 128-frame anti-replay window",
    announceEventPublished: "Published MSF EventTimeline record",
    announceBargeIn: "Triggered AI Barge-In RESET_STREAM; Wasm emitted SubgroupAborted",
    announceCatalogAdded: ({ count }) => `Applied MSF deltaUpdate add: now ${count} tracks`,
    announceCatalogAlreadyAdded: "Track already present",
    announceCatalogRemoved: ({ count }) => `Applied MSF deltaUpdate remove: now ${count} tracks`,
    announceCatalogAlreadyRemoved: "Track already removed",
    announceCatalogGzip: ({ rawBytes, gzipBytes }) =>
      `Wasm decompressed GZIP MSF catalog (${rawBytes} B to ${gzipBytes} B)`,
    announceCatalogRejected: ({ count }) =>
      `Strict MSF validator rejected invalid catalog; ${count} active tracks preserved`,
    announceCatalogUnexpected: "Unexpected acceptance",

    logConnected: "[WASM] Connected (MOQT draft-23 SETUP complete)",
    logCatalogUpdated: ({ count }) =>
      `[WASM] CatalogUpdated (${count} validated MSF draft-02 tracks)`,
    logFrameShed: ({ track, groupId }) =>
      `[RELAY] Shed non-keyframe delta on ${track} group=${groupId} (TID>0 congestion guard)`,
    logVideoBitstream: ({ bytes }) => `[Video Bitstream ${bytes} B]`,
  },

  "zh-CN": {
    pageTitle: "交互式 Wasm-GC 演练场 | LunaCast MOQT draft-23",
    skipToMain: "跳转到演练场主内容",
    navPrimaryLabel: "主导航",
    langGroupLabel: "语言切换",
    navArchitecture: "架构文档",
    navArchitectureHref: "https://github.com/websprit/LunaCast/blob/main/docs/architecture.zh-CN.md",
    navMeetingGuide: "会议部署指南",
    navMeetingGuideHref: "https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.zh-CN.md",

    wasmLoading: "正在加载 lunacast_wasm.wasm...",
    wasmReady: ({ ms }) => `Wasm-GC 就绪 (${ms} ms)`,
    wasmFailed: "Wasm-GC 加载失败",
    e2eeOff: "端到端加密：关",
    e2eeOn: ({ epoch, fp }) => `端到端加密：Epoch ${epoch} (${fp})`,

    heroTitle: "零服务器 MoonBit Wasm-GC MOQT 演练场",
    heroDesc: [
      "两个由纯 MoonBit（",
      { code: "moqt/wire" },
      " + ",
      { code: "moqt/session" },
      " + ",
      { code: "loc" },
      " + ",
      { code: "msf" },
      " + ",
      { code: "SlewClock" },
      "）编译的实时 ",
      { code: "WasmLunaClient" },
      " 实例，直接在你的浏览器内收发真实的 ",
      { strong: "IETF MOQT draft-23" },
      " 协议线缆帧——并支持 ",
      { strong: "RFC 9605 SFrame" },
      " WebCrypto 端到端加密，完全无需后端服务器。",
    ],
    badgeZeroImports: "MoonBit wasm-gc（零宿主导入）",
    pipelineCanvasAria:
      "从 MoonBit Wasm 发布端经零知识 MOQT 中继到 MoonBit Wasm 订阅端的实时数据流动画",
    canvasCaption: "发布端 Wasm-GC -> 环回 MOQT 中继（TrackAlias 重映射）-> 订阅端 Wasm-GC",
    canvasPublisher: "发布端",
    canvasSubscriber: "订阅端",
    canvasRelay: "MOQT 中继",
    canvasWasmClient: "Wasm-GC 客户端",
    canvasZeroKnowledge: "零知识密文转发",
    canvasAliasRemap: "别名重映射",
    canvasBanner: ({ bytes, e2eeEnabled, epoch }) =>
      `MOQT draft-23 · 已中继：${bytes} B · 端到端加密：${e2eeEnabled ? `开 (Epoch ${epoch})` : "关"}`,

    metricsSectionAria: "实时遥测指标",
    metricHandshake: "MOQT 握手状态",
    metricVideo: "视频 发送 / 接收",
    metricAudio: "音频 发送 / 接收",
    metricE2ee: "E2EE 解密 / 拦截",
    metricClock: "SlewClock 偏移",
    metricAborts: "语音打断重置",
    handshakeStarting: "初始化中...",
    handshakeConnecting: "连接中...",
    handshakeEstablished: "已建立",

    videoStageTitle: "实时视频舞台（真实 WebCodecs -> MoonBit Wasm-GC MOQT -> VideoDecoder）",
    videoDetecting: "正在检测 WebCodecs...",
    videoCodecStatus: ({ codec, running }) => (running ? `${codec} · 实时传输` : `${codec} · 已暂停`),
    videoBlobFallbackLabel: "WebP/JPEG 图像帧降级",
    btnVideoStart: "启动实时视频 (15 fps)",
    btnVideoPause: "暂停实时视频",
    btnWebcamUse: "使用摄像头",
    btnWebcamBack: "切回合成测试画面",
    btnVideoForceIdr: "强制插入 IDR 关键帧",
    videoTelemetryInit:
      "编码后的真实视频帧将通过 lunacast_wasm.wasm 内的 MOQT draft-23 Subgroup 与 LOC-05 传输",
    videoTelemetryActive: ({ frames, codec, e2eeEnabled }) =>
      `已通过 ${codec} -> MoonBit Wasm-GC MOQT${e2eeEnabled ? " + RFC 9605 SFrame" : ""} 解码 ${frames} 帧真实视频`,
    pubCanvasAria: "送入 WebCodecs VideoEncoder 的发布端实时视频画面",
    subCanvasAria: "经 MoonBit Wasm-GC MOQT 与 SFrame E2EE 解码后的订阅端视频输出",
    pubCaptionTitle: "发布端输入",
    pubCaptionOpenParen: "（",
    pubCaptionSuffix: [" -> WebCodecs ", { code: "VideoEncoder" }, "）"],
    subCaptionRich: [
      { strong: "订阅端解码输出" },
      "（Wasm-GC MOQT/LOC -> SFrame -> ",
      { code: "VideoDecoder" },
      "）",
    ],
    sourceSynthetic: "合成测试画面",
    sourceWebcam: "实时摄像头",
    videoIdleReady: "已就绪 —— 正在启动实时 MOQT 视频...",
    videoBannerCongestion: "拥塞保护：正在丢弃 P 帧（保留 IDR 关键帧）",
    videoBannerTamper: "SFRAME E2EE 已拦截篡改密文帧",
    videoOverlayCleartext: "明文",
    webcamUnavailableErr: "当前浏览器环境不支持摄像头 API (getUserMedia)",

    labsHeading: "交互式协议实验室",
    tablistAria: "协议实验室标签页",
    tabMedia: "音视频与 LOC-05",
    tabE2ee: "RFC 9605 端到端加密",
    tabAgent: "AI 事件与语音打断",
    tabCatalog: "MSF draft-02 目录",

    mediaIntro: [
      "每次点击都会在发布端 Wasm 实例中编码真实的 MOQT ",
      { code: "SUBGROUP_HEADER" },
      " + ",
      { strong: "LOC-05" },
      " 媒体对象，在中继层重映射 ",
      { code: "TrackAlias" },
      "，并由订阅端 Wasm 解码且经 ",
      { code: "SlewClock" },
      " 调度渲染。",
    ],
    btnSendKeyframe: "发送视频关键帧 (IDR)",
    btnSendDelta: "发送视频增量帧 (P-Frame)",
    btnAutoStart: "开启自动推流 (2 fps)",
    btnAutoStop: "停止自动推流",
    chkCongestionLabel: "模拟中继拥塞（主动丢弃非关键 P 帧，保留 IDR 关键帧）",
    audioDbovPrefix: "音频帧音量（RFC 6464 dBov：",
    audioDbovSuffix: " dBov）",
    audioDbovHint:
      "dBov 数值越小（越接近 0）代表声音越响。开启 SFrame 端到端加密后，LunaCast 会省略明文 LOC 音量扩展头以保护元数据隐私。",
    btnSendAudio: "发送 Opus 音频帧",

    e2eeIntro: [
      "通过浏览器 WebCrypto 执行真实的 ",
      { strong: "RFC 9605 SFrame" },
      "（",
      { code: "AES_128_GCM_SHA256_128" },
      "）加解密。房间口令仅保留在本地内存中，中继节点只能转发不透明密文。",
    ],
    e2eePassLabel: "本地房间口令（PBKDF2 10 万次迭代 -> HKDF 房间密钥环）",
    e2eePassHint:
      "绝不经 MOQT 或网络发送给任何服务器。修改口令后会派生新的 8 位十六进制公开指纹。",
    btnE2eeEnable: "启用 SFrame 端到端加密",
    btnE2eeDisable: "关闭 SFrame 端到端加密",
    btnApplyPassphrase: "应用新口令",
    btnRotateEpoch: "轮换 Epoch（HKDF 棘轮）",
    btnTamper: "注入 1 比特密文篡改",
    btnReplay: "模拟重放攻击",
    e2eeTableCaption: "当前 RFC 9605 SFrame 密钥环状态",
    thCipherSuite: "加密套件",
    thEpoch: "轮次 (Epoch)",
    thFingerprint: "公开指纹",
    thKidCtr: "最近 KID / 计数器",
    thBlocked: "拦截篡改 / 重放",
    e2eeSuiteNone: "未启用",
    e2eeFpDisabled: "未开启",

    agentIntro: [
      "测试真实的 ",
      { strong: "MSF draft-02 " },
      { code: "eventtimeline" },
      " JSON 事件推送，以及通过 QUIC ",
      { code: "RESET_STREAM (0x10)" },
      " 实现的低延迟 ",
      { strong: "AI 语音智能体打断（Barge-In）" },
      "，即时触发 Wasm 的 ",
      { code: "SubgroupAborted" },
      " 事件。",
    ],
    agentTextLabel: ["AI 智能体事件内容（", { code: "agent-events" }, " 轨道）"],
    agentDefaultText: "AI 助手播报：欢迎体验 LunaCast MOQT draft-23！",
    agentFallbackText: "来自 LunaCast AI 智能体的消息",
    btnSendEvent: "发布 EventTimeline 事件",
    btnBargeIn: "触发语音打断 RESET_STREAM (0x10)",

    catalogIntro: [
      "演练真实的 ",
      { strong: "MSF draft-02" },
      " ",
      { code: "deltaUpdate" },
      " 轨道增量增删、由 MoonBit ",
      { code: "moonzip" },
      " 解压的 ",
      { strong: "GZIP（" },
      { code: "0x78=1" },
      { strong: "）" },
      " 压缩快照，以及 ",
      { code: "lunacast_wasm.wasm" },
      " 内部的严格模式校验。",
    ],
    btnCatalogAdd1080p: "增量添加：video-1080p (altGroup 1)",
    btnCatalogRemove1080p: "增量移除：video-1080p",
    btnCatalogGzip: "推送 GZIP 压缩快照 (0x78 = 1)",
    btnCatalogInvalid: "测试校验器拒收（非法 SFrame）",
    catalogGzipUntested: "尚未测试",
    catalogStatusNote: ({ deltas, rejects, gzText }) =>
      `已应用增量：${deltas} · 校验拒收：${rejects} · GZIP：${gzText}`,
    catalogTableCaption: "订阅端 Wasm-GC 解码的 MSF 房间轨道",
    thTrack: "轨道",
    thPackaging: "封装",
    thRole: "角色",
    thCodecEvent: "编码 / 事件",
    thEncryption: "加密方式",
    catalogWaiting: "正在等待 MSF 目录...",
    catalogCleartext: "明文",
    catalogJsonAria: "已解码的 MSF 目录 JSON",

    inspectorHeading: "实时线缆十六进制与 Wasm 事件日志",
    btnClearLogs: "清空日志",
    eventLogHeading: "订阅端 Wasm-GC 解码事件",
    wireLogHeading: "MOQT draft-23 协议线缆帧（Hex）",
    eventLogInit: "正在初始化 Wasm-GC 运行时...",
    wireLogInit: "正在等待 SETUP (0x2F00) 握手...",
    logsCleared: "日志已清空。",

    footerLeft: [
      "LunaCast · 纯 MoonBit Media over QUIC（",
      { code: "draft-ietf-moq-transport-23" },
      "）· Apache-2.0",
    ],
    footerRight: [
      "100% 浏览器端本地运行，基于 ",
      { link: "lunacast_wasm.wasm", href: "./lunacast_wasm.wasm" },
      " + WebCrypto",
    ],

    // Screen-reader announcements & event log lines
    announceLangSwitched: "界面语言已切换为简体中文",
    announceVideoPaused: "实时视频已暂停",
    announceVideoStarted: "实时视频已以 15 fps 通过 MoonBit Wasm-GC MOQT 启动",
    announceWebcamBack: "已切回合成测试画面视频源",
    announceWebcamLive: "实时摄像头画面已通过 MoonBit Wasm-GC MOQT 推流",
    announceWebcamUnavailable: "摄像头不可用，继续使用合成测试画面",
    announceForceIdr: "已请求立即生成 WebCodecs IDR 关键帧",
    announceSentKeyframe: ({ groupId }) => `已发送视频关键帧（Group ${groupId}）`,
    announceRelayShed: "拥塞模式下中继已丢弃增量 P 帧",
    announceSentDelta: ({ objectId }) => `已发送视频增量帧（Object ${objectId}）`,
    announceAutoStopped: "已停止自动推流",
    announceAutoStarted: "已开启自动推流",
    announceSentAudio: "已发送 Opus 音频帧",
    announceE2eeEnabled: ({ epoch, fp }) =>
      `已启用 RFC 9605 SFrame 端到端加密，Epoch ${epoch}，指纹 ${fp}`,
    announceE2eeDisabled: "已关闭 SFrame 端到端加密",
    announcePassApplied: ({ epoch, fp }) =>
      `已应用新口令，切换至 Epoch ${epoch}，指纹 ${fp}`,
    announceEpochRotated: ({ epoch, fp }) =>
      `已将 SFrame 密钥环轮换至 Epoch ${epoch}，指纹 ${fp}`,
    announceTamperBlocked: "WebCrypto AES-GCM 认证已拦截被篡改的密文",
    announceReplayBlocked: "128 帧防重放窗口已拦截重放的 SFrame 数据包",
    announceEventPublished: "已发布 MSF EventTimeline 事件记录",
    announceBargeIn: "已触发 AI 语音打断 RESET_STREAM，Wasm 已发出 SubgroupAborted 事件",
    announceCatalogAdded: ({ count }) => `已应用 MSF deltaUpdate 增量添加：当前共 ${count} 条轨道`,
    announceCatalogAlreadyAdded: "轨道已存在",
    announceCatalogRemoved: ({ count }) => `已应用 MSF deltaUpdate 增量移除：当前共 ${count} 条轨道`,
    announceCatalogAlreadyRemoved: "轨道已移除",
    announceCatalogGzip: ({ rawBytes, gzipBytes }) =>
      `Wasm 已解压 GZIP 格式的 MSF 目录（${rawBytes} B -> ${gzipBytes} B）`,
    announceCatalogRejected: ({ count }) =>
      `严格 MSF 校验器已拒收非法目录，保留当前 ${count} 条有效轨道`,
    announceCatalogUnexpected: "意外通过校验",

    logConnected: "[WASM] 已连接（MOQT draft-23 SETUP 握手完成）",
    logCatalogUpdated: ({ count }) =>
      `[WASM] CatalogUpdated（已校验 ${count} 条 MSF draft-02 轨道）`,
    logFrameShed: ({ track, groupId }) =>
      `[RELAY] 拥塞保护丢弃非关键 P 帧：${track} group=${groupId} (TID>0)`,
    logVideoBitstream: ({ bytes }) => `[视频码流 ${bytes} B]`,
  },
};

export function createTranslator(lang) {
  const active = DICT[lang] ? lang : "en";
  const table = DICT[active];
  return (key, params) => {
    const val = table[key];
    if (typeof val === "function") return val(params || {});
    return val;
  };
}
