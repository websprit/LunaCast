export interface TrackName {
  namespace: string[];
  name: string;
}

export type RenderSchedule =
  | { kind: "RenderAt"; presentAtUs: bigint; delayUs: bigint }
  | { kind: "DropLate"; lateByUs: bigint };

export type EventTimelineRecord<T = unknown> =
  | { T: number; data: T }
  | { L: [number, number]; data: T }
  | { M: number; data: T };

export type LunaClientEvent =
  | { type: "Connected" }
  | { type: "PublishAccepted"; streamId: bigint }
  | { type: "SubscribeAccepted"; streamId: bigint; trackAlias: bigint }
  | { type: "RequestRejected"; streamId: bigint; code: bigint; reason: string }
  | { type: "CatalogUpdated"; tracks: Record<string, unknown>[] }
  | {
      type: "MediaFrame";
      track: TrackName;
      groupId: bigint;
      subgroupId: bigint;
      objectId: bigint;
      isKeyframe: boolean;
      audioLevelDbov: number | null;
      audioConfig: Uint8Array | null;
      timestampUs: bigint;
      schedule: RenderSchedule;
      payload: Uint8Array;
    }
  | { type: "Goaway"; timeoutMs: bigint; newSessionUri: string }
  | { type: "TrackEnded"; streamId: bigint; statusCode: bigint; reason: string }
  | {
      type: "PublisherUpdateRequested";
      streamId: bigint;
      paused: boolean | null;
      requestKeyframe: boolean;
      requestedGroup: bigint;
    }
  | {
      type: "EventTimelineUpdated";
      track: TrackName;
      groupId: bigint;
      objectId: bigint;
      records: EventTimelineRecord[];
    }
  | {
      type: "SubgroupAborted";
      track: TrackName | null;
      trackAlias?: bigint;
      groupId: bigint;
      subgroupId: bigint;
      code: bigint;
    };

export interface LunaCastSessionOptions {
  wasmUrl?: string | ArrayBuffer | Uint8Array;
  authJwt?: string;
  targetBufferMs?: number;
  liveMedia?: boolean;
  onEvent?: (ev: LunaClientEvent) => void;
  onClose?: (reason: string) => void;
}

export interface LocFrame {
  trackAlias?: bigint;
  groupId: bigint;
  objectId: bigint;
  timestampUs?: bigint;
  payload: Uint8Array;
  isKeyframe?: boolean;
  endOfGroup?: boolean;
  priority?: number;
  audioLevelDbov?: number | null;
  omitVideoMarking?: boolean;
}

export interface SubscribeTrackOptions {
  paused?: boolean;
  rendezvousMs?: number;
  deliveryTimeoutMs?: number;
}

export declare function fetchServerCertHash(
  adminBaseUrl: string, timeoutMs?: number,
): Promise<{ hex: string; bytes: Uint8Array }>;

export declare class WsQmuxTransport {
  constructor(wsUrl: string);
  connect(timeoutMs?: number): Promise<void>;
  sendStreamData(streamId: bigint, data: Uint8Array, fin?: boolean): boolean;
  sendReset(streamId: bigint, code: bigint): void;
  sendStopSending(streamId: bigint, code: bigint): void;
  sendUni(data: Uint8Array, fin?: boolean): void;
  sendUniParts(header: Uint8Array, payload: Uint8Array | null, fin?: boolean): void;
  sendClose(code?: bigint, reason?: string): void;
  close(): void;
}

export interface PublishTrackOptions {
  /** Called after allocation and before transport I/O. */
  onAllocated?: (streamId: bigint) => void;
}

export interface ConfirmPublicationOptions {
  /** Delay in milliseconds before each retry of a busy track (MOQT 10). */
  delays?: readonly number[];
  /** Per-attempt deadline for the write and response. Expiry closes this session. */
  timeoutMs?: number;
  /** Receives the one-based retry number. */
  onRetry?: (attempt: number) => void;
}

export declare class LunaCastSession {
  constructor(opts?: LunaCastSessionOptions);
  onEvent: (ev: LunaClientEvent) => void;
  onClose: (reason: string) => void;
  connect(opts?: {
    mode?: "auto" | "wt" | "ws";
    wtUrl?: string;
    adminUrl?: string;
    wsUrl?: string;
    serverCertHashBytes?: Uint8Array | null;
  }): Promise<{ transport: "ws" | "webtransport"; protocol: string }>;
  publishTrack(nsParts: string[], trackName: string, trackAlias?: bigint, opts?: PublishTrackOptions): Promise<bigint>;
  publishConfirmedTrack(nsParts: string[], trackName: string, trackAlias: bigint, opts?: ConfirmPublicationOptions): Promise<bigint>;
  canSendMedia(isAudio: boolean, isKeyframe: boolean): boolean;
  publishLocFrame(frame: LocFrame & {
    isAudio?: boolean;
    omitAudioLevel?: boolean;
    temporalId?: number;
    referenceFrame?: boolean;
  }): Promise<{ sent: true } | { sent: false; backpressure?: "hard" | "soft" }>;
  clockOffsetUs(): bigint;
  subscribeTrack(
    nsParts: string[],
    trackName: string,
    opts?: SubscribeTrackOptions,
  ): Promise<bigint>;
  subscribeRoomCatalog(roomId: string): Promise<bigint>;
  subscribeEventTimeline(
    nsParts: string[],
    trackName: string,
    opts?: { paused?: boolean; rendezvousMs?: number },
  ): Promise<bigint>;
  publishEventTimeline(opts: {
    trackAlias?: bigint;
    groupId?: bigint;
    objectId?: bigint;
    records: EventTimelineRecord[] | string;
    gzip?: boolean;
  }): Promise<boolean>;
  /** A stalled teardown closes the session and resolves false. Default is 2000 ms. */
  unpublishTrack(streamId: bigint, opts?: { timeoutMs?: number }): Promise<boolean>;
  unsubscribeTrack(streamId: bigint): Promise<boolean>;
  updatePause(streamId: bigint, paused: boolean, requestKeyframe?: boolean, requestedGroup?: bigint): Promise<boolean>;
  close(opts?: { notify?: boolean; reason?: string }): void;
}

export declare class EventTimelineClient {
  readonly session: LunaCastSession;
  constructor(session: LunaCastSession);
  onRecords(
    listener: (ev: Extract<LunaClientEvent, { type: "EventTimelineUpdated" }>) => void,
  ): () => void;
  onSubgroupAborted(
    listener: (ev: Extract<LunaClientEvent, { type: "SubgroupAborted" }>) => void,
  ): () => void;
  publishTrack(nsParts: string[], trackName?: string, trackAlias?: bigint): Promise<bigint>;
  subscribeTrack(
    nsParts: string[],
    trackName?: string,
    opts?: { paused?: boolean; rendezvousMs?: number },
  ): Promise<bigint>;
  publishRecords(
    trackAlias: bigint | number,
    records: EventTimelineRecord[],
    opts?: { groupId?: bigint | number | null; objectId?: bigint | number; gzip?: boolean },
  ): Promise<boolean>;
  sendWallclockEvent(
    trackAlias: bigint | number,
    data: unknown,
    opts?: { timestampMs?: number; gzip?: boolean },
  ): Promise<boolean>;
  sendLocationEvent(
    trackAlias: bigint | number,
    refGroupId: bigint | number,
    refObjectId: bigint | number,
    data: unknown,
    opts?: { gzip?: boolean },
  ): Promise<boolean>;
  sendMediaPtsEvent(
    trackAlias: bigint | number,
    ptsMs: number,
    data: unknown,
    opts?: { gzip?: boolean },
  ): Promise<boolean>;
  sendBargeIn(trackAlias: bigint | number, reason?: string): Promise<boolean>;
  dispose(): void;
}

export declare function validateEventTimelineRecords<T = unknown>(
  records: EventTimelineRecord<T>[],
): EventTimelineRecord<T>[];
export declare function encodeEventTimelineJson(records: EventTimelineRecord[]): string;
export declare function decodeEventTimelineJson(jsonText: string): EventTimelineRecord[];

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
  type SecureObjectsContext,
  type E2eeEpochControlRecord,
  type SFrameCipherSuite,
  type RoomE2eeContext,
  type RoomE2eeOptions,
  type StreamEncryptor,
} from "./e2ee.js";

export interface WasmLunaClient {
  rotateJwt(newJwt: string): boolean;
  startHandshake(): Uint8Array;
  publishTrack(nsParts: string[], trackName: string, trackAlias?: bigint): bigint;
  publishLocFrame(frame: LocFrame & { returnWire?: true }): Uint8Array;
  publishLocFrame(frame: LocFrame & { returnWire: false }): null;
  publishLocFrame(frame: LocFrame & { returnWire: boolean }): Uint8Array | null;
  encodeLocFrameHeader(frame: Omit<LocFrame, "payload"> & {
    trackAlias: bigint;
    timestampUs: bigint;
    payloadLen: number;
    prevObjectId?: bigint | null;
    includeSubgroupHeader?: boolean;
    temporalId?: number;
    referenceFrame?: boolean;
  }): Uint8Array;
  scheduleLocMeta(input: {
    trackAlias: bigint;
    groupId: bigint;
    subgroupId: bigint;
    objectId: bigint;
    props: Uint8Array;
    nowLocalUs?: bigint;
  }): Pick<Extract<LunaClientEvent, { type: "MediaFrame" }>,
    "track" | "isKeyframe" | "audioLevelDbov" | "audioConfig" | "timestampUs" | "schedule"> | null;
  onBidiData(streamId: bigint, bytes: Uint8Array, fin?: boolean): void;
  onUniData(streamId: bigint, bytes: Uint8Array, fin?: boolean, nowLocalUs?: bigint): void;
  onDatagram(bytes: Uint8Array, nowLocalUs?: bigint): void;
  onStreamReset(streamId: bigint, code?: bigint): void;
  onStopSending(streamId: bigint, code?: bigint): void;
  unpublishTrack(streamId: bigint): boolean;
  unsubscribeTrack(streamId: bigint): boolean;
  subscribeRoomCatalog(roomId: string): bigint;
  subscribeTrack(
    nsParts: string[],
    trackName: string,
    opts?: SubscribeTrackOptions,
  ): bigint;
  subscribeEventTimeline(
    nsParts: string[],
    trackName: string,
    opts?: { paused?: boolean; rendezvousMs?: number },
  ): bigint;
  publishEventTimeline(opts: {
    trackAlias?: bigint;
    groupId?: bigint;
    objectId?: bigint;
    records: EventTimelineRecord[] | string;
    gzip?: boolean;
  }): boolean;
  updatePause(streamId: bigint, paused: boolean, requestKeyframe?: boolean, requestedGroup?: bigint): boolean;
  requestRepair(nsParts: string[], trackName: string, groupId: bigint, objectId: bigint): bigint | null;
  cancelRepair(streamId: bigint): boolean;
  respondRepair(streamId: bigint, timestampUs: bigint, payload: Uint8Array | null): boolean;
  pollActions(): Array<Record<string, unknown>>;
  pollEvents(): Array<LunaClientEvent | {
    type: "RepairRequested";
    streamId: bigint;
    track: TrackName;
    groupId: bigint;
    objectId: bigint;
  } | {
    type: "RepairFrame";
    streamId: bigint;
    track: TrackName;
    groupId: bigint;
    objectId: bigint;
    timestampUs: bigint;
    clockOffsetUs: bigint;
    payload: Uint8Array;
  }>;
  clockOffsetUs(): bigint;
  close(): void;
}

export declare class WasmLunaModule {
  constructor(exports: Readonly<Record<string, unknown>>);
  stageIn(bytes: string | Uint8Array): void;
  readOut(): Uint8Array;
  createClient(opts?: {
    transport?: "webtransport" | "native";
    authJwt?: string;
    targetBufferMs?: number;
  }): WasmLunaClient;
}

export declare function loadLunaCastWasm(
  wasmUrl?: string | ArrayBuffer | Uint8Array,
): Promise<WasmLunaModule>;
