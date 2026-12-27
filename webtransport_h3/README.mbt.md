# `websprit/lunacast/webtransport_h3`

Sans-I/O WebTransport over HTTP/3 (`draft-ietf-webtrans-http3-17` with Chrome draft compatibility) server state machine, stream/datagram framing, dynamic flow-control capsules, and §4.4 error code mapping.

- **Targets**: `native`, `wasm-gc` (100% Sans-I/O)

## Example

```mbt check
///|
test "WebTransport error code mapping and session ID validation" {
  let h3_code = @webtransport_h3.wt_app_code_to_h3(0x1234U)
  assert_eq(@webtransport_h3.h3_code_to_wt_app(h3_code), Some(0x1234U))
  assert_true(@webtransport_h3.is_valid_wt_session_id(0UL))
  assert_true(@webtransport_h3.is_valid_wt_session_id(4UL))
  assert_false(@webtransport_h3.is_valid_wt_session_id(2UL))

  let srv = @webtransport_h3.H3WebTransportServer::new(max_sessions=4UL)
  assert_eq(srv.active_session_count(), 0)
  assert_true(srv.server_init_streams().length() >= 1)
}
```
