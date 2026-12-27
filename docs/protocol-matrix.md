# LunaCast Protocol Compatibility Matrix

Baseline commit `56de354`. The machine-readable source of truth is [`protocol-matrix.json`](./protocol-matrix.json).

| Protocol | Specification | Status | Highlights |
| --- | --- | --- | --- |
| MOQT Transport | `draft-ietf-moq-transport-23` | `wg-draft` | Control/data codecs, deterministic fuzzing, `SUBSCRIBE`/`FETCH`/`FILL_PARAMETERS`, Range Filters (`0x25-0x29` + `MAX_FILTER_RANGES`), `REQUEST_UPDATE` |
| WebTransport over HTTP/3 | `draft-ietf-webtrans-http3-17` | `wg-draft` | `SETTINGS_WT_ENABLED`, Extended `CONNECT`, dynamic `WT_MAX_DATA`/`WT_MAX_STREAMS` credits (`--wt-max-sessions`), strict `Origin` checks, 20k fuzzing |
| LOC | `draft-ietf-moq-loc-05` | `wg-draft` | 7 standard properties, `IMMUTABLE_PROPERTIES (0x0B)`, Private Properties (`0x0A`), E2EE hidden audio-level mode, single-track SVC `LID+TID` shedding |
| MSF | `draft-ietf-moq-msf-02` | `wg-draft` | Independent & delta catalogs, `validate_catalog` (`trackBaseKey` guardrail), `eventtimeline` (`0x7B`) & `mediatimeline` (explicit/template + seek), `altGroup` cutovers |
| SFrame & Secure Objects | `RFC 9605` + `RFC 10079` + `moq-secure-objects` | `standard` / `wg-draft` | All 8 SFrame suites, 128-frame anti-replay, MoonBit <-> WebCrypto epoch ratchet/PCS & 3 `moq-secure-objects` suites |
| LunaCast Cluster | Project-defined control plane | `project-defined` | L1 CID/eBPF steering, L2 loopback & L3 mTLS + 3-tier `--cascade-reannounce` tree cascade, room-scoped revocations, `agent.dispatch`, `e2ee-ctrl` admin guard, `GOAWAY` migration |
| Live Archive & RTMP Ingest | `.moqa` / CMAF fMP4 / S3 SigV4 / RTMP 1.0 + Enhanced RTMP | `project-defined` | Lossless `.moqa` + incremental `mediatimeline` DVR seek (`--from-ms`), per-GOP CMAF fMP4 (`0600`), post-DNS/IPv6 SSRF-hardened S3 Multipart, zero-transcode H.264/H.265/AAC-LC/Opus ingest |

Run `python3 scripts/check_protocol_matrix.py` to validate schema integrity and verify every bound test reference by regex.

## Live delivery evidence

Each row identifies an independent check in [the recorded Linux suite](./build-and-interop.md). The control suite records responses. The media stages additionally compare the transmitted and received objects.

| Path | Stage | Required observation |
| --- | --- | --- |
| Direct PUBLISH | `multi` | A direct source sends the expected payload and object sequence across workers. |
| Namespace announcement | `missing`, `multi-missing`, `recovery`, `multi-recovery` | A missing track returns 16 without a wait and 2 after an explicit wait expires. Both return no bytes. After the publisher is killed, a new publisher on the same relay supplies the first and subsequent objects. |
| Waiting subscriber | `late`, `multi-late` | The CLI is connected before the announcement and receives the first two fragments within a positive wait. |
| Multiple publishers | `owners`, `multi-owners`, `multi-local-owners` | Six publishers announce the same namespace. Only the matching source sends data. Unit tests distinguish exhausted stream credit from a missing track. |
| Cross-worker pull | `multi-announce`, `multi-wt-pub`, `multi-wt-sub` | Both worker slots observe objects. The checks distinguish upstream confirmation from first-frame arrival, verify bytes and ordering and cover both WebTransport directions. |
| Handover | `stale-late`, `wrong-first` and their `multi-` stages | After an abrupt loss or a rejection for a different track in the namespace, wait for the correct source and compare the first two objects. |
| Continuing delivery | `additional`, `multi-additional` | The second announcer receives one matching request while the first five objects come from the selected source. |
| Cross-worker files | `scripts/test_cluster_process.mbtx` | Compare direct files, immediate writes, delayed attachment and confirmed starts byte for byte. Exercise a missing prefix, cache expiry and process signals. |
