///|
/// Reusable Native QUIC MOQT `draft-23` Test Client Harness (`testkit`).
/// Thin wrapper delegating core QUIC/MOQT transport & framing to Layer 2 `client::MoqtClient`
/// while preserving the exact testkit API surface and live UDP migration helper.

///|
pub struct MoqtNetClient {
  priv inner : @client.MoqtClient
}

///|
pub async fn MoqtNetClient::connect(
  server_endpoint : String,
  trusted_cert_der : Bytes,
  high_throughput~ : Bool = false,
  quic_cc~ : String = "newreno",
) -> MoqtNetClient {
  let cfg = @client.MoqtClientConfig::new(
    server_endpoint,
    server_name="localhost",
    trusted_cert_ders=[trusted_cert_der],
    high_throughput~,
    quic_cc=@client.QuicCongestion::parse(quic_cc),
    implementation=b"lunacast-net-client/0.2.1",
  )
  { inner: @client.MoqtClient::connect(cfg), }
}

///|
pub fn MoqtNetClient::local_port(self : MoqtNetClient) -> Int32 {
  self.inner.local_port()
}

///|
pub async fn MoqtNetClient::migrate_udp_socket(self : MoqtNetClient) -> Int32 {
  self.inner.migrate_udp_socket()
}

///|
pub fn MoqtNetClient::close(self : MoqtNetClient) -> Unit {
  self.inner.close()
}

///|
pub fn MoqtNetClient::is_established(self : MoqtNetClient) -> Bool {
  self.inner.is_established()
}

///|
pub fn MoqtNetClient::close_code(self : MoqtNetClient) -> UInt64? {
  self.inner.close_code()
}

///|
pub fn MoqtNetClient::sub_ok_count(self : MoqtNetClient) -> Int32 {
  self.inner.sub_ok_count()
}

///|
pub fn MoqtNetClient::pub_ok_count(self : MoqtNetClient) -> Int32 {
  self.inner.pub_ok_count()
}

///|
pub fn MoqtNetClient::req_ok_count(self : MoqtNetClient) -> Int32 {
  self.inner.req_ok_count()
}

///|
pub fn MoqtNetClient::last_req_error(self : MoqtNetClient) -> UInt64? {
  self.inner.last_req_error()
}

///|
pub fn MoqtNetClient::goaway_uri(self : MoqtNetClient) -> String? {
  self.inner.goaway_uri()
}

///|
pub fn MoqtNetClient::take_received_objects(
  self : MoqtNetClient,
) -> Array[(UInt64, UInt64, Bytes)] {
  let objs = self.inner.take_received_objects()
  let out : Array[(UInt64, UInt64, Bytes)] = Array(capacity=objs.length())
  for o in objs {
    out.push((o.group_id, o.object_id, o.payload))
  }
  out
}

///|
pub fn MoqtNetClient::publish_track_with_props(
  self : MoqtNetClient,
  track : @wire.FullTrackName,
  track_alias : UInt64,
  track_properties : Array[@wire.KeyValuePair],
  params~ : Array[@wire.MessageParam] = [],
) -> UInt64? {
  self.inner.publish_track_with_props(
    track,
    track_alias,
    track_properties,
    params~,
  )
}

///|
pub fn MoqtNetClient::publish_track(
  self : MoqtNetClient,
  track : @wire.FullTrackName,
  track_alias : UInt64,
) -> Bool {
  self.inner.publish_track(track, track_alias)
}

///|
pub fn MoqtNetClient::send_fetch(
  self : MoqtNetClient,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
) -> UInt64? {
  self.inner.send_fetch(track, params)
}

///|
pub fn MoqtNetClient::set_fetch_responder(
  self : MoqtNetClient,
  f : (@wire.FullTrackName, UInt64) -> Array[(UInt64, UInt64, Bytes)],
) -> Unit {
  self.inner.set_fetch_responder(f)
}

///|
pub fn MoqtNetClient::last_track_properties(
  self : MoqtNetClient,
) -> Array[@wire.KeyValuePair] {
  self.inner.last_track_properties()
}

///|
pub fn MoqtNetClient::publish_done_count(self : MoqtNetClient) -> Int32 {
  self.inner.publish_done_count()
}

///|
pub fn MoqtNetClient::fetch_finished_count(self : MoqtNetClient) -> Int32 {
  self.inner.fetch_finished_count()
}

///|
pub fn MoqtNetClient::send_publish_done(
  self : MoqtNetClient,
  bsid : UInt64,
  status_code~ : UInt64 = @wire.pub_done_track_ended,
) -> Bool {
  self.inner.send_publish_done(bsid, status_code~)
}

///|
pub fn MoqtNetClient::publish_namespace(
  self : MoqtNetClient,
  prefix : @wire.TrackNamespace,
) -> UInt64? {
  self.inner.publish_namespace(prefix)
}

///|
pub fn MoqtNetClient::subscribe_namespace(
  self : MoqtNetClient,
  prefix : @wire.TrackNamespace,
) -> UInt64? {
  self.inner.subscribe_namespace(prefix)
}

///|
pub fn MoqtNetClient::send_track_status(
  self : MoqtNetClient,
  track : @wire.FullTrackName,
) -> Bool {
  self.inner.send_track_status(track)
}

///|
pub fn MoqtNetClient::last_ok_largest(self : MoqtNetClient) -> @wire.Location? {
  self.inner.last_ok_largest()
}

///|
pub fn MoqtNetClient::ns_announced(
  self : MoqtNetClient,
) -> Array[@wire.TrackNamespace] {
  self.inner.ns_announced()
}

///|
pub fn MoqtNetClient::ns_done(
  self : MoqtNetClient,
) -> Array[@wire.TrackNamespace] {
  self.inner.ns_done()
}

///|
pub fn MoqtNetClient::close_request_stream(
  self : MoqtNetClient,
  bsid : UInt64,
) -> Bool {
  self.inner.close_request_stream(bsid)
}

///|
pub fn MoqtNetClient::cancel_request_stream(
  self : MoqtNetClient,
  bsid : UInt64,
) -> Bool {
  self.inner.cancel_request_stream(bsid)
}

///|
pub fn MoqtNetClient::subscribe_track_with_params(
  self : MoqtNetClient,
  track : @wire.FullTrackName,
  params : Array[@wire.MessageParam],
) -> UInt64? {
  self.inner.subscribe_track_with_params(track, params)
}

///|
pub fn MoqtNetClient::send_request_update(
  self : MoqtNetClient,
  bsid : UInt64,
  params : Array[@wire.MessageParam],
) -> Bool {
  self.inner.send_request_update(bsid, params)
}

///|
pub fn MoqtNetClient::subscribe_track(
  self : MoqtNetClient,
  track : @wire.FullTrackName,
  rendezvous_timeout_ms~ : UInt64 = 0UL,
) -> Bool {
  self.inner.subscribe_track(track, rendezvous_timeout_ms~)
}

///|
pub fn MoqtNetClient::send_subgroup_object(
  self : MoqtNetClient,
  track_alias : UInt64,
  group_id : UInt64,
  object_id : UInt64,
  props : BytesView,
  payload : BytesView,
) -> Unit {
  self.inner.send_subgroup_object(
    track_alias, group_id, object_id, props, payload,
  )
}

///|
pub async fn MoqtNetClient::pump_once(
  self : MoqtNetClient,
  wait_ms~ : Int32 = 8,
) -> Unit {
  self.inner.pump_once(wait_ms~)
}

///|
pub async fn MoqtNetClient::wait_established(
  self : MoqtNetClient,
  max_steps~ : Int32 = 200,
) -> Bool {
  self.inner.wait_established(max_steps~)
}

///|
pub fn MoqtNetClient::pending_uni_span(self : MoqtNetClient) -> UInt64 {
  self.inner.pending_uni_span()
}

///|
/// Read the primary path's QUIC application-data sender feedback.
pub fn MoqtNetClient::transport_stats(
  self : MoqtNetClient,
) -> @client.TransportStats {
  self.inner.transport_stats()
}

///|
pub fn MoqtNetClient::quic_cc(self : MoqtNetClient) -> String {
  self.inner.quic_cc().name()
}

///|
pub using @client {type PublishCredit}

///|
pub fn MoqtNetClient::publish_credit(
  self : MoqtNetClient,
  payload_bytes : Int32,
  use_bytes? : Bool,
) -> PublishCredit {
  self.inner.publish_credit(payload_bytes, use_bytes?)
}

///|
pub fn MoqtNetClient::initial_restarts(self : MoqtNetClient) -> Int32 {
  self.inner.initial_restarts()
}
