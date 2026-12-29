///|
/// Public decode paths on the same valid datagrams. Setup, encoding and
/// byte comparisons are outside the timed region. The two owned results
/// retain the payload independently of the original packet.
test "decode 100 MOQT media datagrams" (it : @bench.T) {
  for size in [160, 1150] {
    let packets = []
    for seq in 0..<100 {
      let media : @moq22.ObjectDatagram = {
        track_alias: 16384UL,
        group_id: 128UL,
        object_id: seq.to_uint64(),
        publisher_priority: Some(b'\x31'),
        end_of_group: seq == 99,
        properties: b"",
        payload: Bytes::make(size, seq.to_byte()),
        status: Normal,
      }
      let packet = @moq22.encode_object_datagram(media).unwrap()
      let decoded = (try! @wire.parse_object_datagram(packet[:])).unwrap()
      guard @moq22.decode_object_datagram_view(packet[:]) is Complete(got, n) &&
        n == packet.length() &&
        got == media &&
        decoded.track_alias == media.track_alias &&
        decoded.group_id == media.group_id &&
        decoded.object_id == media.object_id &&
        decoded.end_of_group == media.end_of_group &&
        decoded.data == media.payload[:] else {
        abort("benchmark input mismatch")
      }
      packets.push(packet)
    }
    it.bench(name="moq-mbt, \{size} B payload", fn() {
      for packet in packets {
        guard @moq22.decode_object_datagram_view(packet[:]) is Complete(got, _) else {
          abort("invalid datagram")
        }
        it.keep(got.payload)
      }
    })
    it.bench(name="LunaCast + copy, \{size} B payload", fn() {
      for packet in packets {
        let got = (try! @wire.parse_object_datagram(packet[:])).unwrap()
        it.keep(got.data.to_owned())
      }
    })
    it.bench(name="LunaCast view, \{size} B payload", fn() {
      for packet in packets {
        let got = (try! @wire.parse_object_datagram(packet[:])).unwrap()
        it.keep(got.data)
      }
    })
  }
}
