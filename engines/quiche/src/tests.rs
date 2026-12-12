//! Real UDP loopback over the plugin ABI. Uses openssl only to create ephemeral
//! self-signed test credentials. Run with cargo test --release --locked.
use super::*;
use std::ffi::CString;
use std::process::Command;
use std::time::{Duration, Instant};

#[derive(Debug)]
struct Event {
    kind: i32,
    id: u64,
    stream: u64,
    code: u64,
    data: Vec<u8>,
}

unsafe extern "C" fn capture(
    ctx: *mut c_void,
    kind: i32,
    id: u64,
    stream: u64,
    code: u64,
    bytes: *const u8,
    len: usize,
) {
    let events = &mut *ctx.cast::<Vec<Event>>();
    events.push(Event {
        kind,
        id,
        stream,
        code,
        data: std::slice::from_raw_parts(bytes, len).to_vec(),
    });
}

struct Client {
    socket: UdpSocket,
    conn: quiche::Connection,
    request: bool,
    got_dgram: bool,
    downstream: u32,
    reorder: bool,
    delayed: Option<(Vec<u8>, RecvInfo)>,
    stopped: bool,
    response: Vec<u8>,
    fin: bool,
}

impl Client {
    fn new(alpn: &[u8], port: u16, reorder: bool) -> Self {
        let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
        socket.set_nonblocking(true).unwrap();
        let local = socket.local_addr().unwrap();
        let peer = SocketAddr::from(([127, 0, 0, 1], port));
        let mut cfg = Config::new(quiche::PROTOCOL_VERSION).unwrap();
        cfg.set_application_protos(&[alpn]).unwrap();
        cfg.verify_peer(false);
        // Leave enough credit for a gap and at least three later packets.
        let credit = if reorder { 16_384 } else { 4096 };
        cfg.set_initial_max_data(2 * credit);
        cfg.set_initial_max_streams_uni(2);
        cfg.set_initial_max_streams_bidi(2);
        cfg.set_initial_max_stream_data_bidi_remote(4096);
        cfg.set_initial_max_stream_data_uni(credit);
        cfg.set_max_send_udp_payload_size(MTU);
        cfg.enable_dgram(true, 8, 8);
        let cid = ConnectionId::from_ref(b"test-client");
        let conn = quiche::connect(Some("localhost"), &cid, local, peer, &mut cfg).unwrap();
        Self {
            socket,
            conn,
            request: false,
            got_dgram: false,
            downstream: 0,
            reorder,
            delayed: None,
            stopped: false,
            response: vec![],
            fin: false,
        }
    }

    fn flush(&mut self, buf: &mut [u8]) {
        while let Ok((n, info)) = self.conn.send(buf) {
            self.socket.send_to(&buf[..n], info.to).unwrap();
        }
    }

    fn step(&mut self) {
        let mut buf = [0; 8192];
        let to = self.socket.local_addr().unwrap();
        while let Ok((n, from)) = self.socket.recv_from(&mut buf) {
            if self.got_dgram {
                // Force recovery without making the unreliable echo itself flaky.
                self.downstream += 1;
                if self.reorder && self.downstream == 1 {
                    self.delayed = Some((buf[..n].to_vec(), RecvInfo { from, to }));
                    continue;
                }
                if self.downstream.is_multiple_of(11) {
                    continue;
                }
            }
            let _ = self.conn.recv(&mut buf[..n], RecvInfo { from, to });
        }
        if self.conn.timeout() == Some(Duration::ZERO) {
            self.conn.on_timeout();
        }
        if self.conn.is_established() && !self.request {
            self.request = true;
            self.conn.stream_send(0, b"test", true).unwrap();
            self.conn.dgram_send(b"ping").unwrap();
            self.conn.stream_send(4, b"", false).unwrap();
            self.conn
                .stream_shutdown(4, quiche::Shutdown::Write, 42)
                .unwrap();
        }
        if !self.stopped && self.conn.stream_readable(1) {
            self.conn
                .stream_shutdown(1, quiche::Shutdown::Read, 41)
                .unwrap();
            self.stopped = true;
        }
        while let Ok((n, fin)) = self.conn.stream_recv(3, &mut buf) {
            assert!(!self.fin);
            self.response.extend_from_slice(&buf[..n]);
            self.fin = fin;
        }
        if let Ok(n) = self.conn.dgram_recv(&mut buf) {
            assert_eq!(&buf[..n], b"ping");
            self.got_dgram = true;
        }
        self.flush(&mut buf);
        // Report the gap to the sender before filling it. Later losses (every
        // 11th packet) are real and must still be recovered through FIN.
        if self.downstream >= 4 {
            if let Some((mut bytes, info)) = self.delayed.take() {
                self.conn.recv(&mut bytes, info).unwrap();
                self.conn.send_ack_eliciting().unwrap();
                self.flush(&mut buf);
            }
        }
    }
}

#[test]
fn parallel_alpns_partial_writes_and_empty_fin() {
    for cc in 0..=3 {
        exercise(cc);
    }
}

fn exercise(cc: i32) {
    let root = std::env::temp_dir().join(format!("lc-quiche-test-{}", std::process::id()));
    std::fs::create_dir(&root).unwrap();
    for name in ["a", "b"] {
        assert!(Command::new("openssl")
            .current_dir(&root)
            .args([
                "req",
                "-x509",
                "-newkey",
                "ec",
                "-pkeyopt",
                "ec_paramgen_curve:P-256",
                "-nodes",
                "-days",
                "1",
                "-subj",
                "/CN=localhost",
                "-keyout",
                &format!("{name}.key"),
                "-out",
                &format!("{name}.pem")
            ])
            .output()
            .unwrap()
            .status
            .success());
    }
    let path = |name: &str| CString::new(root.join(name).to_str().unwrap()).unwrap();
    let (cert, key, second, second_key) =
        (path("a.pem"), path("a.key"), path("b.pem"), path("b.key"));
    let api = unsafe { &*lc_quic_plugin() };
    let mut err = [0; 128];
    let server = unsafe {
        (api.start)(
            c"0.0.0.0".as_ptr(),
            0,
            cert.as_ptr(),
            key.as_ptr(),
            cc,
            err.as_mut_ptr(),
            err.len(),
        )
    };
    assert!(!server.is_null(), "{:?}", unsafe {
        CStr::from_ptr(err.as_ptr())
    });
    let port = unsafe { (api.port)(server) };
    assert_ne!(port, 0);
    assert_ne!(
        unsafe { (api.reload)(server, second.as_ptr(), key.as_ptr()) },
        0
    );
    assert_eq!(
        unsafe { (api.reload)(server, second.as_ptr(), second_key.as_ptr()) },
        0
    );
    std::fs::remove_dir_all(root).unwrap();
    let mut clients = [
        Client::new(b"h3", port, false),
        Client::new(b"moqt-23", port, cc == 1),
    ];
    let payload: Vec<u8> = (0..65536).map(|i| (i / 137) as u8).collect();
    let mut connected = HashMap::new();
    let mut events: Vec<Event> = vec![];
    let mut stops = std::collections::HashSet::new();
    let mut resets = std::collections::HashSet::new();
    let deadline = Instant::now() + Duration::from_secs(6);
    while clients.iter().any(|c| !c.fin || !c.got_dgram) || stops.len() < 2 || resets.len() < 2 {
        assert!(Instant::now() < deadline, "loopback timeout");
        for client in &mut clients {
            client.step();
        }
        let ctx = ptr::from_mut(&mut events).cast();
        assert_eq!(unsafe { (api.poll)(server, 0, capture, ctx) }, 0);
        for e in events.drain(..) {
            let write = |op, stream, code, data: &[u8]| {
                assert_eq!(
                    unsafe {
                        (api.send)(server, op, e.id, stream, code, data.as_ptr(), data.len())
                    },
                    0
                );
            };
            match e.kind {
                CONNECTED => {
                    assert!(connected.insert(e.id, e.data).is_none());
                }
                RESET => {
                    assert_eq!((e.stream, e.code), (4, 42));
                    assert!(resets.insert(e.id));
                }
                STOPPED => {
                    assert_eq!((e.stream, e.code), (1, 41));
                    assert!(stops.insert(e.id));
                    assert_eq!(unsafe { (api.buffered)(server, e.id, 1) }, 0);
                    assert_eq!(
                        unsafe { (api.send)(server, 1, e.id, 1, 0, b"x".as_ptr(), 1) },
                        1
                    );
                }
                DATAGRAM => write(4, 0, 0, &e.data),
                DATA => {
                    assert!(connected.contains_key(&e.id));
                    assert_eq!(
                        (e.stream, e.code, e.data.as_slice()),
                        (0, 1, b"test".as_slice())
                    );
                    write(1, 1, 0, &payload);
                    write(1, 3, 0, &[]);
                    for chunk in payload.chunks(10_000) {
                        write(1, 3, 0, chunk);
                    }
                    write(1, 3, 1, &[]);
                    assert!(unsafe { (api.buffered)(server, e.id, 3) } > 0);
                }
                _ => panic!("unexpected event {e:?}"),
            }
        }
        std::thread::sleep(Duration::from_micros(250));
    }
    assert_eq!(connected.len(), 2);
    for client in &clients {
        assert!(connected
            .values()
            .any(|alpn| alpn.as_slice() == client.conn.application_proto()));
        assert_eq!(client.response, payload);
        assert!(client.downstream >= 11);
        assert!(client.delayed.is_none());
    }
    for &id in connected.keys() {
        let peer = unsafe { &*server }.peers.get(&id).unwrap();
        assert_eq!(peer.conn.gcongestion_enabled(), Some(cc == 1));
        if cc == 1 && peer.conn.application_proto() == b"moqt-23" {
            assert!(peer.conn.stats().spurious_lost > 0);
        }
        assert_eq!(unsafe { (api.buffered)(server, id, 3) }, 0);
        assert!(unsafe { (api.stat)(server, id, 2) } > 0);
        assert_eq!(
            unsafe { (api.send)(server, 5, id, 0, 0, ptr::null(), 0) },
            0
        );
    }
    for _ in 0..3 {
        assert_eq!(
            unsafe { (api.poll)(server, 0, capture, ptr::from_mut(&mut events).cast()) },
            0
        );
    }
    assert_eq!(events.len(), 2);
    assert!(events.iter().all(|e| e.kind == CLOSED));
    unsafe { (api.destroy)(server) };
}
