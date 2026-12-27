# `websprit/lunacast/moqt/session`

Sans-I/O MOQT `draft-23` session state machine covering control streams, per-request bidirectional streams, unidirectional data streams, `AUTHORIZATION_TOKEN` alias caching, and `GOAWAY` draining.

- **Targets**: `native`, `wasm-gc` (100% Sans-I/O)

## Example

```mbt check
///|
test "client and server MOQT draft-23 SETUP handshake" {
  let client = @session.MoqtSession::new(Client, transport=WebTransport)
  let server = @session.MoqtSession::new(Server, transport=WebTransport)
  assert_eq(client.state(), @session.AwaitingSetup)

  let c_setup = client.build_setup()
  let s_setup = server.build_setup()
  server.on_uni_stream_data(2UL, c_setup[:], false, _ => ())
  client.on_uni_stream_data(3UL, s_setup[:], false, _ => ())

  assert_eq(server.state(), @session.Established)
  assert_eq(client.state(), @session.Established)
}
```
