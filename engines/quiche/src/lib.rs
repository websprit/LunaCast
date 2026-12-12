//! LunaCast server adapter for Cloudflare quiche. The host implements HTTP/3,
//! WebTransport and MOQT. This library owns the UDP socket, TLS and QUIC only.
mod peer;

use peer::{Peer, MTU};
use quiche::{Config, CongestionControlAlgorithm as Cc, ConnectionId, Header, RecvInfo, Type};
use std::collections::HashMap;
use std::ffi::{c_char, c_int, c_void, CStr};
use std::io;
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::ptr;

const CONNECTED: i32 = 1;
const DATA: i32 = 2;
const RESET: i32 = 3;
const STOPPED: i32 = 4;
const DATAGRAM: i32 = 5;
const CLOSED: i32 = 6;
const CID_LEN: usize = 16;
const MAX_PEERS: usize = 4096;

type Callback = unsafe extern "C" fn(*mut c_void, c_int, u64, u64, u64, *const u8, usize);
struct Events {
    callback: Callback,
    ctx: *mut c_void,
    id: u64,
}

impl Events {
    fn emit(&self, kind: i32, stream: u64, code: u64, bytes: &[u8]) {
        // The host copies bytes synchronously during poll.
        unsafe {
            (self.callback)(
                self.ctx,
                kind,
                self.id,
                stream,
                code,
                bytes.as_ptr(),
                bytes.len(),
            )
        };
    }
}

fn config(cert: &str, key: &str, cc: i32) -> Result<Config, Box<dyn std::error::Error>> {
    let mut config = Config::new(quiche::PROTOCOL_VERSION)?;
    config.load_cert_chain_from_pem_file(cert)?;
    config.load_priv_key_from_pem_file(key)?;
    config.set_application_protos(&[b"h3", b"moqt-23"])?;
    config.set_max_idle_timeout(60_000);
    config.set_max_ack_delay(2);
    config.set_max_send_udp_payload_size(MTU);
    config.set_max_recv_udp_payload_size(65_527);
    config.set_initial_max_data(64 << 20);
    config.set_initial_max_stream_data_bidi_local(8 << 20);
    config.set_initial_max_stream_data_bidi_remote(8 << 20);
    config.set_initial_max_stream_data_uni(8 << 20);
    config.set_initial_max_streams_bidi(512);
    config.set_initial_max_streams_uni(4096);
    config.set_disable_active_migration(true);
    config.set_enable_send_streams_blocked(true);
    config.enable_dgram(true, 512, 512);
    config.enable_pacing(true);
    match cc {
        0 => (),
        1 => {
            config.set_cc_algorithm(Cc::Bbr2Gcongestion);
            // After a *confirmed spurious loss*, let quiche switch to
            // time-based recovery. A reordered media burst can otherwise
            // repeatedly trigger loss recovery from packet number gaps.
            config.set_enable_relaxed_loss_threshold(true);
            // Give delivery samples two extra rounds to recover from those
            // gaps before declaring a bandwidth plateau. Keep BBR's loss
            // exit, pacing gains and initial congestion window unchanged.
            config.set_custom_bbr_params(quiche::BbrParams {
                startup_full_bw_rounds: Some(5),
                ..Default::default()
            });
        }
        2 => config.set_cc_algorithm(Cc::Reno),
        3 => config.set_cc_algorithm(Cc::CUBIC),
        _ => return Err("unknown congestion controller".into()),
    }
    Ok(config)
}

struct Server {
    socket: UdpSocket,
    local: SocketAddr,
    config: Config,
    cc: i32,
    next: u64,
    peers: HashMap<u64, Peer>,
    routes: HashMap<Vec<u8>, u64>,
    // Before a client learns our SCID, retransmitted Initials still use its
    // original DCID. Scope this alias to the remote UDP endpoint.
    initials: HashMap<(SocketAddr, Vec<u8>), u64>,
    buf: Vec<u8>,
}

impl Server {
    fn accept(&mut self, len: usize, from: SocketAddr) -> Option<u64> {
        let h = Header::from_slice(&mut self.buf[..len], CID_LEN).ok()?;
        if let Some(&id) = self.routes.get(h.dcid.as_ref()) {
            return Some(id);
        }
        if h.ty != Type::Initial || len < 1200 || h.dcid.len() < 8 {
            return None;
        }
        let original = (from, h.dcid.to_vec());
        if let Some(&id) = self.initials.get(&original) {
            return Some(id);
        }
        if self.peers.len() >= MAX_PEERS {
            return None;
        }
        if !quiche::version_is_supported(h.version) {
            let mut out = [0; MTU];
            if let Ok(n) = quiche::negotiate_version(&h.scid, &h.dcid, &mut out) {
                let _ = self.socket.send_to(&out[..n], from);
            }
            return None;
        }
        let mut cid = [0; CID_LEN];
        getrandom::fill(&mut cid).ok()?;
        if self.routes.contains_key(&cid[..]) {
            return None;
        }
        let scid = ConnectionId::from_ref(&cid);
        let conn = quiche::accept(&scid, None, self.local, from, &mut self.config).ok()?;
        let id = self.next;
        self.next = id.checked_add(1)?;
        self.routes.insert(cid.to_vec(), id);
        self.initials.insert(original.clone(), id);
        self.peers.insert(id, Peer::new(conn, original));
        Some(id)
    }

    fn poll(&mut self, callback: Callback, ctx: *mut c_void) -> io::Result<()> {
        for _ in 0..512 {
            let (len, from) = match self.socket.recv_from(&mut self.buf) {
                Ok(p) => p,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            };
            if let Some(id) = self.accept(len, from) {
                if let Some(peer) = self.peers.get_mut(&id) {
                    let info = RecvInfo {
                        from,
                        to: self.local,
                    };
                    // Packet errors stay local to this connection. quiche
                    // schedules a CONNECTION_CLOSE for fatal transport errors.
                    if peer.conn.recv(&mut self.buf[..len], info).is_ok() {
                        peer.acknowledge(&self.socket);
                    }
                }
            }
        }
        self.peers.retain(|&id, peer| {
            peer.poll(&self.socket, Events { callback, ctx, id }, &mut self.buf);
            if peer.conn.is_closed() {
                self.routes.remove(peer.conn.source_id().as_ref());
                self.initials.remove(&peer.original);
                return false;
            }
            true
        });
        Ok(())
    }
}

// Mirrors ../lc_quic.h. Pointers passed by the host stay valid for the call.
// The host serializes operations and releases the handle exactly once.
#[repr(C)]
pub struct Plugin {
    abi: u32,
    name: *const c_char,
    start: unsafe extern "C" fn(
        *const c_char,
        u16,
        *const c_char,
        *const c_char,
        c_int,
        *mut c_char,
        usize,
    ) -> *mut Server,
    poll: unsafe extern "C" fn(*mut Server, u64, Callback, *mut c_void) -> c_int,
    send: unsafe extern "C" fn(*mut Server, c_int, u64, u64, u64, *const u8, usize) -> c_int,
    buffered: unsafe extern "C" fn(*mut Server, u64, u64) -> u64,
    destroy: unsafe extern "C" fn(*mut Server),
    stat: unsafe extern "C" fn(*mut Server, u64, c_int) -> u64,
    reload: unsafe extern "C" fn(*mut Server, *const c_char, *const c_char) -> c_int,
    port: unsafe extern "C" fn(*mut Server) -> u16,
}

// All fields point to immutable static data or code.
unsafe impl Sync for Plugin {}

unsafe fn string<'a>(ptr: *const c_char) -> Result<&'a str, &'static str> {
    if ptr.is_null() {
        return Err("missing argument");
    }
    CStr::from_ptr(ptr).to_str().map_err(|_| "invalid UTF-8")
}

unsafe extern "C" fn start(
    host: *const c_char,
    port: u16,
    cert: *const c_char,
    key: *const c_char,
    cc: c_int,
    err: *mut c_char,
    cap: usize,
) -> *mut Server {
    let result = (|| -> Result<Server, Box<dyn std::error::Error>> {
        let config = config(string(cert)?, string(key)?, cc)?;
        let socket = UdpSocket::bind((string(host)?.parse::<IpAddr>()?, port))?;
        socket.set_nonblocking(true)?;
        let local = socket.local_addr()?;
        Ok(Server {
            socket,
            local,
            config,
            cc,
            next: 1,
            peers: HashMap::new(),
            routes: HashMap::new(),
            initials: HashMap::new(),
            buf: vec![0; 65536],
        })
    })();
    match result {
        Ok(server) => Box::into_raw(Box::new(server)),
        Err(e) => {
            if cap > 0 && !err.is_null() {
                let message = e.to_string();
                let n = message.len().min(cap - 1);
                ptr::copy_nonoverlapping(message.as_ptr(), err.cast(), n);
                *err.add(n) = 0;
            }
            ptr::null_mut()
        }
    }
}

unsafe extern "C" fn poll(
    server: *mut Server,
    _: u64,
    callback: Callback,
    ctx: *mut c_void,
) -> c_int {
    if (*server).poll(callback, ctx).is_ok() {
        0
    } else {
        -1
    }
}

unsafe extern "C" fn send(
    server: *mut Server,
    op: c_int,
    id: u64,
    stream: u64,
    code: u64,
    data: *const u8,
    len: usize,
) -> c_int {
    let Some(peer) = (*server).peers.get_mut(&id) else {
        return -1;
    };
    let bytes = if len == 0 {
        &[]
    } else if data.is_null() || len > isize::MAX as usize {
        return -1;
    } else {
        std::slice::from_raw_parts(data, len)
    };
    match peer.send(op, stream, code, bytes) {
        Ok(()) => 0,
        Err(quiche::Error::StreamStopped(_) | quiche::Error::StreamReset(_)) if op == 1 => 1,
        Err(quiche::Error::InvalidStreamState(_)) if op == 1 && peer.conn.stream_closed(stream) => {
            1
        }
        Err(_) => -1,
    }
}

unsafe extern "C" fn buffered(server: *mut Server, id: u64, stream: u64) -> u64 {
    (*server)
        .peers
        .get(&id)
        .map_or(0, |peer| peer.buffered(stream) as u64)
}

unsafe extern "C" fn destroy(server: *mut Server) {
    if !server.is_null() {
        drop(Box::from_raw(server));
    }
}

unsafe extern "C" fn stat(server: *mut Server, id: u64, key: c_int) -> u64 {
    let Some(peer) = (*server).peers.get(&id) else {
        return 0;
    };
    let Some(path) = peer.conn.path_stats().find(|p| p.active) else {
        return 0;
    };
    match key {
        1 => path.rtt.as_micros() as u64,
        2 => path.cwnd as u64,
        _ => 0,
    }
}

unsafe extern "C" fn reload(server: *mut Server, cert: *const c_char, key: *const c_char) -> c_int {
    let (Ok(cert), Ok(key)) = (string(cert), string(key)) else {
        return -1;
    };
    let Ok(fresh) = config(cert, key, (*server).cc) else {
        return -1;
    };
    (*server).config = fresh;
    0
}

unsafe extern "C" fn port(server: *mut Server) -> u16 {
    (*server).local.port()
}

#[no_mangle]
pub extern "C" fn lc_quic_plugin() -> *const Plugin {
    static PLUGIN: Plugin = Plugin {
        abi: 1,
        name: c"quiche".as_ptr(),
        start,
        poll,
        send,
        buffered,
        destroy,
        stat,
        reload,
        port,
    };
    &PLUGIN
}

#[cfg(test)]
mod tests;
