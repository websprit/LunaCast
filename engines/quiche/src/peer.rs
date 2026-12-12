//! QUIC stream and datagram handling. All callbacks occur on the host poll thread.
use crate::{Events, CLOSED, CONNECTED, DATA, DATAGRAM, RESET, STOPPED};
use quiche::{Connection, Error, SendInfo, Shutdown};
use std::collections::{BTreeMap, VecDeque};
use std::io;
use std::net::UdpSocket;
use std::time::{Duration, Instant};

const MAX_QUEUED_BYTES: usize = 16 * 1024 * 1024;
const MAX_QUEUED_WRITES: usize = 8192;
pub const MTU: usize = 1350;

struct Write {
    payload: Vec<u8>,
    offset: usize,
    fin: bool,
}

#[derive(Default)]
struct Backlog {
    writes: VecDeque<Write>,
    bytes: usize,
}

pub struct Peer {
    pub conn: Connection,
    pub original: (std::net::SocketAddr, Vec<u8>),
    active: bool,
    last_sent: Instant,
    closed: bool,
    pending: BTreeMap<u64, Backlog>,
    bytes: usize,
    writes: usize,
    packet: [u8; MTU],
    since_flush: usize,
    outgoing: Option<(usize, SendInfo)>,
}

impl Peer {
    pub fn new(conn: Connection, original: (std::net::SocketAddr, Vec<u8>)) -> Self {
        Self {
            conn,
            original,
            active: false,
            last_sent: Instant::now(),
            closed: false,
            pending: BTreeMap::new(),
            bytes: 0,
            writes: 0,
            packet: [0; MTU],
            since_flush: 0,
            outgoing: None,
        }
    }

    pub fn buffered(&self, stream: u64) -> usize {
        self.pending.get(&stream).map_or(0, |q| q.bytes)
    }

    fn discard(&mut self, stream: u64) {
        if let Some(q) = self.pending.remove(&stream) {
            self.bytes -= q.bytes;
            self.writes -= q.writes.len();
        }
    }

    fn write(&mut self, stream: u64, fin: bool, data: &[u8]) -> quiche::Result<()> {
        // Reserve room for the full remainder BEFORE giving any prefix to quiche.
        if data.len() > MAX_QUEUED_BYTES - self.bytes || self.writes >= MAX_QUEUED_WRITES {
            return Err(Error::BufferTooShort);
        }
        let offset = if let Some(q) = self.pending.get(&stream) {
            if q.writes.back().is_some_and(|w| w.fin) {
                return Err(Error::FinalSize);
            }
            0
        } else {
            match self.conn.stream_send(stream, data, fin) {
                Ok(n) if n == data.len() => return Ok(()),
                Ok(n) => n,
                Err(Error::Done) if self.conn.stream_closed(stream) => {
                    return Err(Error::InvalidStreamState(stream))
                }
                Err(Error::Done | Error::StreamLimit) => 0,
                Err(e) => return Err(e),
            }
        };
        let rest = &data[offset..];
        let q = self.pending.entry(stream).or_default();
        q.writes.push_back(Write {
            payload: rest.to_vec(),
            offset: 0,
            fin,
        });
        q.bytes += rest.len();
        self.bytes += rest.len();
        self.writes += 1;
        Ok(())
    }

    pub fn send(&mut self, op: i32, stream: u64, code: u64, data: &[u8]) -> quiche::Result<()> {
        if !self.active || self.closed || stream >= 1 << 62 || code >= 1 << 62 {
            return Err(Error::InvalidState);
        }
        match op {
            1 => self.write(stream, code != 0, data),
            2 => {
                self.discard(stream);
                self.conn.stream_shutdown(stream, Shutdown::Write, code)
            }
            3 => self.conn.stream_shutdown(stream, Shutdown::Read, code),
            4 => self.conn.dgram_send(data),
            5 => {
                self.closed = true;
                self.conn.close(true, code, b"")
            }
            _ => Err(Error::InvalidState),
        }
    }

    fn retry(&mut self, events: &Events) {
        // Retry blocked streams independently. A blocked uni stream must not
        // prevent the H3 control stream or a different subscription from sending.
        self.pending.retain(|&stream, q| {
            while let Some(w) = q.writes.front_mut() {
                match self.conn.stream_send(stream, &w.payload[w.offset..], w.fin) {
                    Ok(n) => {
                        q.bytes -= n;
                        self.bytes -= n;
                        w.offset += n;
                        if w.offset != w.payload.len() {
                            return true;
                        }
                        self.writes -= 1;
                        q.writes.pop_front();
                    }
                    Err(Error::Done | Error::StreamLimit) => return true,
                    Err(e) => {
                        self.writes -= q.writes.len();
                        self.bytes -= q.bytes;
                        if let Error::StreamStopped(code) = e {
                            events.emit(STOPPED, stream, code, &[]);
                        } else {
                            // An accepted reliable write must never be dropped silently.
                            self.closed = true;
                            let _ = self.conn.close(false, 1, b"stream write failed");
                        }
                        return false;
                    }
                }
            }
            false
        });
    }

    fn receive(&mut self, events: &Events, buf: &mut [u8]) {
        for stream in self.conn.readable() {
            loop {
                match self.conn.stream_recv(stream, buf) {
                    Ok((len, fin)) => {
                        events.emit(DATA, stream, u64::from(fin), &buf[..len]);
                        if fin || len == 0 {
                            break;
                        }
                    }
                    Err(Error::StreamReset(code)) => {
                        events.emit(RESET, stream, code, &[]);
                        break;
                    }
                    Err(_) => break,
                }
            }
        }
        // STOP_SENDING is reported as a writable stream, including when
        // connection or stream send credit is exhausted.
        while let Some(stream) = self.conn.stream_writable_next() {
            if let Err(Error::StreamStopped(code)) = self.conn.stream_capacity(stream) {
                self.discard(stream);
                events.emit(STOPPED, stream, code, &[]);
            }
        }
        while let Ok(len) = self.conn.dgram_recv(buf) {
            events.emit(DATAGRAM, 0, 0, &buf[..len]);
        }
    }

    pub fn acknowledge(&mut self, socket: &UdpSocket) {
        // Give quiche an ACK opportunity every two packets. Waiting for
        // the entire socket batch compresses ACKs on a busy publisher.
        self.since_flush += 1;
        if self.since_flush >= 2 {
            self.flush(socket);
        }
    }

    fn flush(&mut self, socket: &UdpSocket) {
        self.since_flush = 0;
        // quiche BBRv2 exposes its *next* release time before send. Respect
        // its burst decision and bounded pacing horizon across 1 ms host ticks.
        // CUBIC and Reno instead publish each packet's time in SendInfo.
        let bbr = self.conn.gcongestion_enabled() == Some(true);
        let horizon = Instant::now() + self.conn.max_release_into_future();
        for _ in 0..128 {
            if self.outgoing.is_none() {
                if bbr
                    && self.conn.get_next_release_time().is_some_and(|release| {
                        !release.can_burst() && release.time(horizon).is_some()
                    })
                {
                    break;
                }
                self.outgoing = self.conn.send(&mut self.packet).ok();
            }
            let Some((len, info)) = self.outgoing.as_ref() else {
                break;
            };
            if !bbr && info.at > horizon {
                break;
            }
            if let Err(e) = socket.send_to(&self.packet[..*len], info.to) {
                if matches!(
                    e.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                ) {
                    break;
                }
                // A remote address failure must not stop the whole listener.
                self.closed = true;
                let _ = self.conn.close(false, 1, b"udp send failed");
                self.outgoing = None;
                break;
            }
            self.outgoing = None;
            self.last_sent = Instant::now();
        }
    }

    pub fn poll(&mut self, socket: &UdpSocket, events: Events, buf: &mut [u8]) {
        if self.conn.timeout() == Some(Duration::ZERO) {
            self.conn.on_timeout();
        }
        if self.conn.is_established()
            && !self.closed
            && !self.conn.is_draining()
            && !self.conn.is_closed()
        {
            if !self.active {
                self.active = true;
                events.emit(CONNECTED, 0, 0, self.conn.application_proto());
            }
            self.receive(&events, buf);
            self.retry(&events);
            if self.last_sent.elapsed() >= Duration::from_secs(10) {
                let _ = self.conn.send_ack_eliciting();
            }
        }
        self.flush(socket);
        if self.closed || self.conn.is_draining() || self.conn.is_closed() {
            self.closed = true;
            if self.active {
                self.active = false;
                let code = self
                    .conn
                    .peer_error()
                    .or_else(|| self.conn.local_error())
                    .map_or(0, |e| e.error_code);
                events.emit(CLOSED, 0, code, &[]);
            }
        }
    }
}
