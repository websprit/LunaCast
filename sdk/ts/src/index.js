// `@lunacast/client` — Browser & Node ESM Entrypoint for LunaCast v0.2.
// Re-exports core MOQT WebTransport / WebSocket QMUX client, Wasm-GC bridge,
// RFC 9605 SFrame + `moq-secure-objects` + LOC `0x0A` WebCrypto E2EE, and `EventTimelineClient`.

export {
  LunaCastSession,
  WsQmuxTransport,
  fetchServerCertHash,
} from "../../../web/lunacast_client.js";

export {
  WasmLunaModule,
  loadLunaCastWasm,
} from "../../../web/lunacast_wasm.js";

export {
  SFRAME_CIPHER_SUITES,
  SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_80,
  SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_64,
  SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_32,
  SFRAME_SUITE_AES_128_GCM_SHA256_128,
  SFRAME_SUITE_AES_256_GCM_SHA512_128,
  SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_80,
  SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_64,
  SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_32,
  MOQ_SECURE_OBJECTS_SUITES,
  LOC_PROP_PRIVATE_PROPERTIES,
  SFrameContext,
  encodeSFrameHeader,
  decodeSFrameHeader,
  formSFrameNonce,
  deriveSFrameKeySalt,
  ratchetSFrameBaseKey,
  createRoomE2eeContext,
  createRoomE2eeContextFromRawSecret,
  createSecureObjectsContext,
  deriveSecureObjectKeys,
  formSecureObjectNonce,
  buildSecureObjectAad,
  encodePrivateLocPayload,
  decodePrivateLocPayload,
  isSFrameTrack,
  E2EE_EPOCH_EVENT_TYPE,
  E2EE_MAX_EPOCH_JUMP,
  validateE2eeEpochControlRecord,
  E2eeEpochCoordinator,
} from "../../../web/e2ee_crypto.js";

export {
  EventTimelineClient,
  validateEventTimelineRecords,
  encodeEventTimelineJson,
  decodeEventTimelineJson,
} from "./event_timeline.js";
