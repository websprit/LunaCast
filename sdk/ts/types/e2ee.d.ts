type UInt64 = bigint | number;
type CipherSuite = number | string;
type SecureObjectSuite = keyof typeof MOQ_SECURE_OBJECTS_SUITES | number;

export declare const SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_80: 0x0001;
export declare const SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_64: 0x0002;
export declare const SFRAME_SUITE_AES_128_CTR_HMAC_SHA256_32: 0x0003;
export declare const SFRAME_SUITE_AES_128_GCM_SHA256_128: 0x0004;
export declare const SFRAME_SUITE_AES_256_GCM_SHA512_128: 0x0005;
export declare const SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_80: 0x0006;
export declare const SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_64: 0x0007;
export declare const SFRAME_SUITE_AES_256_CTR_HMAC_SHA512_32: 0x0008;

export interface SFrameCipherSuite {
  readonly id: number;
  readonly name: string;
  readonly hash: "SHA-256" | "SHA-512";
  readonly mode: "AES-CTR-HMAC" | "AES-GCM";
  readonly nh: number;
  readonly nka: number;
  readonly nk: number;
  readonly nn: number;
  readonly nt: number;
}

export declare const SFRAME_CIPHER_SUITES: Readonly<Record<number, SFrameCipherSuite>>;
export declare const MOQ_SECURE_OBJECTS_SUITES: Readonly<{
  "aes-128-gcm-sha256": 4;
  "aes-256-gcm-sha512": 5;
  "aes-128-ctr-hmac-sha256-80": 1;
}>;
export declare const LOC_PROP_PRIVATE_PROPERTIES: 0x0an;
export declare function resolveCipherSuite(suiteIdOrName?: CipherSuite): SFrameCipherSuite;
export declare function isSFrameTrack(trackOrName: string | { name?: string; encryptionScheme?: string }): boolean;
export declare function encodeSFrameHeader(kid: UInt64, ctr: UInt64): Uint8Array;
export declare function decodeSFrameHeader(input: Uint8Array, opts?: { strictCanonical?: boolean }): {
  kid: bigint;
  ctr: bigint;
  headerBytes: Uint8Array;
  byteLength: number;
  isCanonical: boolean;
};
export declare function formSFrameNonce(salt: Uint8Array, ctr: UInt64): Uint8Array;
export declare function deriveSFrameKeySalt(suite: CipherSuite, kid: UInt64, baseKey: Uint8Array): Promise<{
  sframeKeyLabel: Uint8Array;
  sframeSaltLabel: Uint8Array;
  sframeSecret: Uint8Array;
  sframeKey: Uint8Array;
  sframeSalt: Uint8Array;
}>;
export declare function ratchetSFrameBaseKey(suite: CipherSuite, baseKey: Uint8Array): Promise<Uint8Array>;
export declare function sframeAeadSeal(
  suite: CipherSuite, key: Uint8Array, nonce: Uint8Array, aad: Uint8Array, plaintext: Uint8Array,
): Promise<Uint8Array>;
export declare function sframeAeadOpen(
  suite: CipherSuite, key: Uint8Array, nonce: Uint8Array, aad: Uint8Array, ciphertext: Uint8Array,
): Promise<Uint8Array>;
export declare function buildFrameMetadata(
  roomId: string, publisherUid: string, kind: string, groupId: UInt64, objectId: UInt64, isKeyframe: boolean,
): Uint8Array;

export declare class SFrameContext {
  readonly suite: SFrameCipherSuite;
  readonly antiReplay: boolean;
  constructor(cipherSuiteId?: CipherSuite, opts?: { antiReplay?: boolean });
  addSendKey(kid: UInt64, baseKey: Uint8Array): Promise<void>;
  addRecvKey(kid: UInt64, baseKey: Uint8Array): Promise<void>;
  removeKey(kid: UInt64): void;
  protect(kid: UInt64, plaintext: Uint8Array, metadata?: Uint8Array, explicitCtr?: UInt64): Promise<Uint8Array>;
  unprotect(ciphertext: Uint8Array, metadata?: Uint8Array): Promise<{ kid: bigint; ctr: bigint; plaintext: Uint8Array }>;
}

export interface RoomE2eeOptions {
  cipherSuite?: CipherSuite;
  antiReplay?: boolean;
  epoch?: number;
}

export interface StreamEncryptor {
  (bytes: Uint8Array, groupId: UInt64, objectId: UInt64, isKeyframe: boolean): Promise<Uint8Array>;
  readonly kid: bigint;
  readonly epoch: number;
}

interface RotationOptions {
  nowMs?: number;
  graceMs?: number;
}

export interface RoomE2eeContext {
  readonly roomId: string;
  readonly cipherSuiteId: number;
  readonly cipherSuiteName: string;
  readonly epoch: number;
  readonly currentEpoch: number;
  readonly fingerprintHex: string;
  readonly hasPreviousEpoch: boolean;
  rotateRatchet(opts?: RotationOptions & { steps?: number }): Promise<number>;
  rotatePassphrase(passphrase: string, opts?: RotationOptions): Promise<number>;
  rotateRawSecret(secret: Uint8Array, opts?: RotationOptions & { targetEpoch?: number }): Promise<number>;
  dropPreviousEpoch(): void;
  createStreamEncryptor(publisherUid: string, kind: string, kid?: UInt64): StreamEncryptor;
  decryptFrame(
    bytes: Uint8Array, publisherUid: string, kind: string, groupId: UInt64,
    objectId: UInt64, isKeyframe: boolean, nowMs?: number,
  ): Promise<Uint8Array>;
}

export declare function createRoomE2eeContext(
  roomId: string, passphrase: string, opts?: RoomE2eeOptions,
): Promise<RoomE2eeContext | null>;
export declare function createRoomE2eeContextFromRawSecret(
  roomId: string, rawSecret: Uint8Array, opts?: RoomE2eeOptions,
): Promise<RoomE2eeContext>;

export declare function formSecureObjectNonce(salt: Uint8Array, groupId: UInt64, objectId: UInt64): Uint8Array;
export declare function buildSecureObjectAad(
  suite: SecureObjectSuite, trackNsWire: Uint8Array, trackName: Uint8Array, groupId: UInt64,
  objectId: UInt64, kid: UInt64, immutableProps?: Uint8Array,
): Uint8Array;
export declare function deriveSecureObjectKeys(
  suite: SecureObjectSuite, baseKey: Uint8Array, trackNsWire: Uint8Array, trackName: Uint8Array, kid: UInt64,
): Promise<{ key: Uint8Array; salt: Uint8Array }>;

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
  suiteOrName: SecureObjectSuite,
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
