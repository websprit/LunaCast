# `websprit/lunacast/sframe`

IETF RFC 9605 (SFrame), RFC 10079, and `moq-secure-objects` end-to-end media encryption with HKDF key derivation, 128-frame anti-replay window, and dual-slot room epoch rotation (`RoomSFrameKeyring`), wire-compatible with WebCrypto (`web/e2ee_crypto.js`).

- **Targets**: `native`, `wasm-gc` (100% Sans-I/O)

## Example

```mbt check
///|
test "SFrame room keyring protect, unprotect, and epoch ratchet" {
  let tx = @sframe.RoomSFrameKeyring::from_passphrase(
    "standup", "shared-e2ee-secret",
  )
  let rx = @sframe.RoomSFrameKeyring::from_passphrase(
    "standup", "shared-e2ee-secret",
  )
  let enc = tx.create_stream_encryptor("alice", "video-sframe", 1UL)
  let ciphertext = enc.encrypt_frame(b"keyframe-payload"[:], 1UL, 0UL, true)
  let opened = rx.decrypt_frame(
    ciphertext[:],
    "alice",
    "video-sframe",
    1UL,
    0UL,
    true,
  )
  assert_eq(opened, b"keyframe-payload")

  let next_epoch = tx.rotate_ratchet()
  assert_eq(next_epoch, 1U)
}
```
