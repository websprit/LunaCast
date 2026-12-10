# LunaCast Protocol Compatibility Matrix

Baseline commit `56de354`. The machine-readable source of truth is [`protocol-matrix.json`](./protocol-matrix.json).

| Protocol | Specification | Status | Highlights |
| --- | --- | --- | --- |
| MOQT Transport | `draft-ietf-moq-transport-23` | `wg-draft` | Control/data codecs, deterministic fuzzing, `SUBSCRIBE`/`FETCH`/`FILL_PARAMETERS`, namespace discovery, `REQUEST_UPDATE` |
| WebTransport over HTTP/3 | `draft-ietf-webtrans-http3-17` | `wg-draft` | `SETTINGS_WT_ENABLED`, Extended `CONNECT`, capsules, datagrams, strict `Origin` checks, 20k mutated-frame fuzzing |
| LOC | `draft-ietf-moq-loc-05` | `wg-draft` | 7 standard properties, single-level `IMMUTABLE_PROPERTIES (0x0B)`, private-property passthrough, E2EE hidden audio-level mode |
| MSF | `draft-ietf-moq-msf-02` | `wg-draft` | Independent & delta catalogs, `validate_catalog`/`validate_delta`, 500-step delta equivalence, `altGroup` Simulcast cutovers |
| SFrame E2EE | `RFC 9605` + `RFC 10079` | `standard` | All 8 cipher suites (`0x0001..0x0008`), 128-frame anti-replay, MoonBit <-> WebCrypto bit-identical epoch ratchet & PCS rotation |
| LunaCast Cluster | Project-defined control plane | `project-defined` | L1 CID/eBPF steering, L2 loopback & L3 mTLS cascade, room-scoped revocations, `GOAWAY` migration (does not bind `draft-lcurley-moq-cluster-01`) |

Run `python3 scripts/check_protocol_matrix.py` to validate schema integrity and verify every bound test reference by regex.
