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
  onEvent?: (ev: LunaClientEvent) => void;
  onClose?: (reason: string) => void;
}

export declare class LunaCastSession {
  constructor(opts?: LunaCastSessionOptions);
  onEvent: (ev: LunaClientEvent) => void;
  onClose: (reason: string) => void;
  connect(opts: {
    mode?: "auto" | "wt" | "ws";
    wtUrl?: string;
    adminUrl?: string;
    wsUrl?: string;
    serverCertHashBytes?: Uint8Array | null;
  }): Promise<void>;
  publishTrack(nsParts: string[], trackName: string, trackAlias?: bigint): Promise<bigint>;
  subscribeTrack(
    nsParts: string[],
    trackName: string,
    opts?: { paused?: boolean; rendezvousMs?: number },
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
  unpublishTrack(streamId: bigint): Promise<boolean>;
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

export interface SecureObjectsContext {
  readonly kid: bigint;
  readonly suiteId: number;
  sealObject(
    groupId: bigint | number,
    objectId: bigint | number,
    immutableProps: Uint8Array,
    plaintext: Uint8Array,
  ): Promise<Uint8Array>;
  openObject(
    groupId: bigint | number,
    objectId: bigint | number,
    immutableProps: Uint8Array,
    ciphertext: Uint8Array,
  ): Promise<Uint8Array>;
}

export declare function createSecureObjectsContext(
  suiteOrName: "aes-128-gcm-sha256" | "aes-256-gcm-sha512" | "aes-128-ctr-hmac-sha256-80" | number,
  trackBaseKey: Uint8Array,
  trackNsWire: Uint8Array,
  trackName: Uint8Array,
  kid: bigint | number,
): Promise<SecureObjectsContext>;

export declare function encodePrivateLocPayload(
  privatePropsKvp: Uint8Array,
  mediaPayload: Uint8Array,
): Uint8Array;

export declare function decodePrivateLocPayload(plaintext: Uint8Array): {
  privatePropsRaw: Uint8Array;
  mediaPayload: Uint8Array;
};

export interface WasmLunaClient {
  startHandshake(): Uint8Array;
  publishTrack(nsParts: string[], trackName: string, trackAlias?: bigint): bigint;
  subscribeTrack(
    nsParts: string[],
    trackName: string,
    opts?: { paused?: boolean; rendezvousMs?: number },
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

export interface WasmLunaModule {
  createClient(opts?: {
    transport?: "webtransport" | "native";
    authJwt?: string;
    targetBufferMs?: number;
  }): WasmLunaClient;
}

export declare function loadLunaCastWasm(
  wasmUrl?: string | ArrayBuffer | Uint8Array,
): Promise<WasmLunaModule>;

export declare const E2EE_EPOCH_EVENT_TYPE: "lunacast.e2ee.epoch.v1";
export declare const E2EE_MAX_EPOCH_JUMP: 64;

export interface E2eeEpochControlRecord {
  epoch: number;
  scheme: "sframe" | "moq-secure-objects";
  keyDelivery: "ratchet" | "external-kms" | "mls";
  graceMs: number;
  fingerprint: string;
}

export declare function validateE2eeEpochControlRecord(
  data: Record<string, unknown>,
): E2eeEpochControlRecord;

export declare class E2eeEpochCoordinator {
  constructor(
    roomE2eeCtx: unknown,
    opts?: {
      onExternalKeyRequest?: (
        rec: E2eeEpochControlRecord & { curEpoch: number },
      ) => Promise<Uint8Array>;
      onRotated?: (res: Record<string, unknown>) => void;
      maxJump?: number;
    },
  );
  handleControlRecord(
    rawData: Record<string, unknown>,
    opts?: { nowMs?: number },
  ): Promise<Record<string, unknown>>;
}
