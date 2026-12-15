//! The session-bus broker (design §6.2): the child talks to this broker on
//! `<tmpDir>/svc/bus`; the broker holds its own connection to the real
//! session bus (AUTH EXTERNAL + Hello as itself) and forwards only what the
//! per-program policy allows. Everything else is denied with a D-Bus error
//! reply and recorded — never silence.
//!
//! Wire handling uses zbus's message types (`PrimaryHeader::parse_with_len`
//! framing, `Message::from_parts`, the builder with `build_raw_body` for
//! forwarding); the AUTH handshake lines and the body rewriting for
//! session translation are written here (zbus's handshake module is about
//! its own connections, not a broker's). DH sessions are terminated by the
//! broker (the client does DH with the broker; the broker opens a plain
//! session upstream), so returned secret values are seen — and registered
//! for masking — before re-encryption to the child. (libsecret does not
//! fall back to plain when a service refuses DH, so refusing would break
//! every libsecret client; gh/go-keyring does fall back, and termination
//! works for it too.)

use std::collections::{HashMap, HashSet};
use std::io::{Read, Write};
use std::num::NonZeroU32;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex};

use aes::Aes128;
use cbc::{Decryptor, Encryptor};
use num_bigint::BigUint;
use sha2::{Digest, Sha256};
use zbus::message::{Message, PrimaryHeader, Type};

use crate::jobs::MaskRegistry;
use crate::sandbox::{CallerInfo, JobBoxState, Supervisor};

static CHILD_UNIQUE_SEQ: AtomicU32 = AtomicU32::new(1);

/// The 1024-bit MODP prime of the Secret Service DH algorithm
/// `dh-ietf1024-sha256-aes128-cbc-pkcs7`: the Second Oakley Group
/// (RFC 2409, section 6.2), defined there as
/// 2^1024 - 2^960 - 1 + 2^64 * (floor(2^894 * pi) + 129093) —
/// recomputed from the formula in `dh_prime_matches_rfc2409_formula`.
const DH_PRIME_HEX: &str = "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF";
const DH_ALGORITHM: &str = "dh-ietf1024-sha256-aes128-cbc-pkcs7";

// ---------- small helpers ----------

fn rand_bytes(n: usize) -> Vec<u8> {
    let mut buf = vec![0u8; n];
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        let _ = f.read_exact(&mut buf);
    }
    buf
}

fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; 32] {
    let mut k = [0u8; 64];
    if key.len() > 64 {
        let h = Sha256::digest(key);
        k[..32].copy_from_slice(&h);
    } else {
        k[..key.len()].copy_from_slice(key);
    }
    let mut inner = Sha256::new();
    for b in k.iter() {
        inner.update([b ^ 0x36]);
    }
    inner.update(data);
    let inner_hash = inner.finalize();
    let mut outer = Sha256::new();
    for b in k.iter() {
        outer.update([b ^ 0x5c]);
    }
    outer.update(inner_hash);
    outer.finalize().into()
}

/// HKDF-SHA256, salt = zeros(32) (RFC 5869 default), info = "" — the
/// derivation libsecret and go-keyring both use for DH sessions.
fn hkdf_sha256(ikm: &[u8], len: usize) -> Vec<u8> {
    let prk = hmac_sha256(&[0u8; 32], ikm);
    let mut okm = Vec::new();
    let mut t: Vec<u8> = Vec::new();
    let mut counter = 1u8;
    while okm.len() < len {
        let mut data = t.clone();
        data.push(counter);
        t = hmac_sha256(&prk, &data).to_vec();
        okm.extend_from_slice(&t);
        counter += 1;
    }
    okm.truncate(len);
    okm
}

#[test]
fn hkdf_matches_reference() {
    let ikm: Vec<u8> = (0..128u32).map(|i| i as u8).collect();
    assert_eq!(hex(&hkdf_sha256(&ikm, 16)), "d030a065c4f99245756b6fc30d00a294");
    // DH shared-secret agreement for a fixed client keypair exchange:
    // broker side (priv=7) and client side (priv=11) derive the same key.
    let p = dh_prime();
    let client_priv = BigUint::from(11u32);
    let broker_priv = BigUint::from(7u32);
    let client_pub = BigUint::from(2u32).modpow(&client_priv, &p);
    let server_pub = BigUint::from(2u32).modpow(&broker_priv, &p);
    let shared_a = to_fixed_be(&client_pub.modpow(&broker_priv, &p), 128);
    let shared_b = to_fixed_be(&server_pub.modpow(&client_priv, &p), 128);
    assert_eq!(shared_a, shared_b);
    assert_eq!(hkdf_sha256(&shared_a, 16), hkdf_sha256(&shared_b, 16));
}

fn dh_prime() -> BigUint {
    BigUint::parse_bytes(DH_PRIME_HEX.as_bytes(), 16).expect("dh prime hex")
}

/// Recomputes the Second Oakley Group prime (RFC 2409 §6.2) from its
/// defining formula, with pi from a Machin series in integer arithmetic:
/// p = 2^1024 - 2^960 - 1 + 2^64 * (floor(2^894 * pi) + 129093).
#[cfg(test)]
fn oakley1024_prime_from_formula() -> BigUint {
    fn arctan_inv(x: u32, scale: &BigUint) -> BigUint {
        let x = BigUint::from(x);
        let x2 = &x * &x;
        let mut term = scale / &x;
        let mut sum = term.clone();
        let mut n = 1u64;
        loop {
            term /= &x2;
            if term.bits() == 0 {
                break;
            }
            let add = &term / (2 * n + 1);
            if n % 2 == 1 {
                sum -= add;
            } else {
                sum += add;
            }
            n += 1;
        }
        sum
    }
    let guard = 128u32;
    let scale = BigUint::from(1u32) << (894 + guard);
    let pi_scaled = 16u32 * arctan_inv(5, &scale) - 4u32 * arctan_inv(239, &scale);
    let scaled = pi_scaled >> guard;
    (BigUint::from(1u32) << 1024) - (BigUint::from(1u32) << 960) - BigUint::from(1u32)
        + ((scaled + BigUint::from(129093u32)) << 64)
}

#[test]
fn dh_prime_matches_rfc2409_formula() {
    assert_eq!(oakley1024_prime_from_formula(), dh_prime());
}

fn to_fixed_be(v: &BigUint, n: usize) -> Vec<u8> {
    let b = v.to_bytes_be();
    let mut out = vec![0u8; n];
    if b.len() <= n {
        out[n - b.len()..].copy_from_slice(&b);
    }
    out
}

// ---------- D-Bus body reader/writer (little/big endian per message) ----------

struct BodyReader<'a> {
    b: &'a [u8],
    pos: usize,
    le: bool,
}

#[derive(Clone, Debug)]
#[allow(dead_code)] // variant() materializes these; only Str/Bytes/Dict are read
enum V {
    Str(String),
    Bytes(Vec<u8>),
    U32(u32),
    U64(u64),
    Bool(bool),
    Byte(u8),
    PathBytes(String, Vec<u8>), // (o, ay) struct
    Dict(Vec<(String, V)>),
    DictSS(Vec<(String, String)>),
    Paths(Vec<String>),
}

impl<'a> BodyReader<'a> {
    fn new(b: &'a [u8], le: bool) -> Self {
        BodyReader { b, pos: 0, le }
    }
    fn align(&mut self, n: usize) {
        self.pos = (self.pos + n - 1) / n * n;
    }
    fn bytes(&mut self, n: usize) -> Option<&'a [u8]> {
        let s = self.b.get(self.pos..self.pos + n)?;
        self.pos += n;
        Some(s)
    }
    fn u32v(&mut self) -> Option<u32> {
        self.align(4);
        let s = self.bytes(4)?;
        Some(if self.le {
            u32::from_le_bytes(s.try_into().ok()?)
        } else {
            u32::from_be_bytes(s.try_into().ok()?)
        })
    }
    fn u64v(&mut self) -> Option<u64> {
        self.align(8);
        let s = self.bytes(8)?;
        Some(if self.le {
            u64::from_le_bytes(s.try_into().ok()?)
        } else {
            u64::from_be_bytes(s.try_into().ok()?)
        })
    }
    fn string(&mut self) -> Option<String> {
        let len = self.u32v()? as usize;
        let raw = self.bytes(len)?;
        self.pos += 1; // NUL (no trailing pad: the next value aligns itself)
        Some(String::from_utf8_lossy(raw).into_owned())
    }
    fn bytearray(&mut self) -> Option<Vec<u8>> {
        let len = self.u32v()? as usize;
        let raw = self.bytes(len)?.to_vec();
        Some(raw)
    }
    fn signature_str(&mut self) -> Option<String> {
        let len = *self.b.get(self.pos)? as usize;
        self.pos += 1;
        let raw = self.bytes(len)?;
        self.pos += 1; // NUL
        Some(String::from_utf8_lossy(raw).into_owned())
    }
    fn variant(&mut self) -> Option<V> {
        let sig = self.signature_str()?;
        match sig.as_str() {
            "s" | "o" => Some(V::Str(self.string()?)),
            "y" => {
                self.align(1);
                Some(V::Byte(*self.b.get(self.pos)?))
            }
            "u" => Some(V::U32(self.u32v()?)),
            "t" => Some(V::U64(self.u64v()?)),
            "b" => Some(V::Bool(self.u32v()? != 0)),
            "ay" => Some(V::Bytes(self.bytearray()?)),
            "(oay)" => {
                self.align(8);
                let p = self.string()?;
                let v = self.bytearray()?;
                Some(V::PathBytes(p, v))
            }
            "a{sv}" => Some(V::Dict(self.dict_sv()?)),
            "a{ss}" => Some(V::DictSS(self.dict_ss()?)),
            "ao" => Some(V::Paths(self.paths()?)),
            _ => None,
        }
    }
    /// Skips one value of the given complete signature / single type at
    /// `sig[*i]`, advancing `i` past that type. Generic over container
    /// types so callers can walk bodies they don't fully materialize
    /// (e.g. CreateItem's a{sv} properties, whose variants include a{ss}
    /// attribute dicts).
    fn skip_value_str(&mut self, s: &str) -> Option<()> {
        let sch: Vec<char> = s.chars().collect();
        let mut i = 0;
        while i < sch.len() {
            self.skip_single(&sch, &mut i)?;
        }
        Some(())
    }
    fn skip_single(&mut self, sig: &[char], i: &mut usize) -> Option<()> {
        let c = *sig.get(*i)?;
        match c {
            'y' => {
                self.bytes(1)?;
                *i += 1;
            }
            'n' | 'q' => {
                self.align(2);
                self.bytes(2)?;
                *i += 1;
            }
            'b' | 'i' | 'u' | 'h' => {
                self.align(4);
                self.bytes(4)?;
                *i += 1;
            }
            'x' | 't' | 'd' => {
                self.align(8);
                self.bytes(8)?;
                *i += 1;
            }
            's' | 'o' => {
                self.string()?;
                *i += 1;
            }
            'g' => {
                self.signature_str()?;
                *i += 1;
            }
            'v' => {
                let inner = self.signature_str()?;
                self.skip_value_str(&inner)?;
                *i += 1;
            }
            'a' => {
                let elem_start = *i + 1;
                let elem_align = type_align(sig, elem_start);
                let len = self.u32v()? as usize;
                self.align(elem_align);
                let end = self.pos + len;
                while self.pos < end {
                    let mut j = elem_start;
                    self.skip_single(sig, &mut j)?;
                }
                *i = type_end(sig, elem_start);
            }
            '(' => {
                self.align(8);
                *i += 1;
                while *sig.get(*i)? != ')' {
                    self.skip_single(sig, i)?;
                }
                *i += 1;
            }
            '{' => {
                self.align(8);
                *i += 1;
                self.skip_single(sig, i)?;
                self.skip_single(sig, i)?;
                *i += 1; // consume '}'
            }
            _ => return None,
        }
        Some(())
    }
    /// a{sv}: Vec of (key, variant value). The array length counts from the
    /// first entry (after its alignment padding), per GVariant marshaling.
    fn dict_sv(&mut self) -> Option<Vec<(String, V)>> {
        let len = self.u32v()? as usize;
        self.align(8);
        let end = self.pos + len;
        let mut out = Vec::new();
        while self.pos < end {
            self.align(8);
            let k = self.string()?;
            let v = self.variant()?;
            out.push((k, v));
        }
        Some(out)
    }
    /// a{ss}
    fn dict_ss(&mut self) -> Option<Vec<(String, String)>> {
        let len = self.u32v()? as usize;
        self.align(8);
        let end = self.pos + len;
        let mut out = Vec::new();
        while self.pos < end {
            self.align(8);
            let k = self.string()?;
            let v = self.string()?;
            out.push((k, v));
        }
        Some(out)
    }
    /// ao
    fn paths(&mut self) -> Option<Vec<String>> {
        let len = self.u32v()? as usize;
        let end = self.pos + len;
        let mut out = Vec::new();
        while self.pos < end {
            out.push(self.string()?);
        }
        Some(out)
    }
}

fn align_out(out: &mut Vec<u8>, n: usize) {
    while out.len() % n != 0 {
        out.push(0);
    }
}
fn put_u32(out: &mut Vec<u8>, v: u32, le: bool) {
    align_out(out, 4);
    out.extend_from_slice(&if le { v.to_le_bytes() } else { v.to_be_bytes() });
}
fn put_string(out: &mut Vec<u8>, s: &str, le: bool) {
    put_u32(out, s.len() as u32, le);
    out.extend_from_slice(s.as_bytes());
    out.push(0);
}
fn put_ay(out: &mut Vec<u8>, b: &[u8], le: bool) {
    put_u32(out, b.len() as u32, le);
    out.extend_from_slice(b);
}
fn put_variant_sig(out: &mut Vec<u8>, sig: &str) {
    out.push(sig.len() as u8);
    out.extend_from_slice(sig.as_bytes());
    out.push(0);
}
fn put_paths(out: &mut Vec<u8>, paths: &[String], le: bool) {
    align_out(out, 4);
    let len_pos = out.len();
    out.extend_from_slice(&[0; 4]);
    let start = out.len();
    for p in paths {
        put_string_no_len_pad(out, p, le);
    }
    let len = (out.len() - start) as u32;
    out[len_pos..len_pos + 4].copy_from_slice(&if le { len.to_le_bytes() } else { len.to_be_bytes() });
}
fn put_string_no_len_pad(out: &mut Vec<u8>, s: &str, le: bool) {
    // Inside an array each string is itself aligned; at array start we're aligned.
    align_out(out, 4);
    out.extend_from_slice(&(s.len() as u32).to_le_bytes_or_be(le));
    out.extend_from_slice(s.as_bytes());
    out.push(0);
}

trait LeBe {
    fn to_le_bytes_or_be(self, le: bool) -> [u8; 4];
}
impl LeBe for u32 {
    fn to_le_bytes_or_be(self, le: bool) -> [u8; 4] {
        if le {
            self.to_le_bytes()
        } else {
            self.to_be_bytes()
        }
    }
}

fn marshal_string_body(s: &str, le: bool) -> Vec<u8> {
    let mut out = Vec::new();
    put_string(&mut out, s, le);
    out
}

fn type_align(sig: &[char], i: usize) -> usize {
    match sig.get(i) {
        Some('y') | Some('g') | Some('v') => 1,
        Some('n') | Some('q') => 2,
        Some('a') => 4,
        Some('(') | Some('{') => 8,
        Some('x') | Some('t') | Some('d') => 8,
        _ => 4,
    }
}

/// Index just past the (possibly container) type starting at `i`.
fn type_end(sig: &[char], i: usize) -> usize {
    match sig.get(i) {
        Some('a') => type_end(sig, i + 1),
        Some('(') => {
            let mut j = i + 1;
            while j < sig.len() && sig[j] != ')' {
                j = type_end(sig, j);
            }
            j + 1
        }
        Some('{') => {
            let mut j = i + 1;
            while j < sig.len() && sig[j] != '}' {
                j = type_end(sig, j);
            }
            j + 1
        }
        _ => i + 1,
    }
}

/// D-Bus signatures arrive parenthesized (`(aoo)`); strip one layer.
fn norm_sig(sig: &str) -> &str {
    sig.strip_prefix('(').and_then(|s| s.strip_suffix(')')).unwrap_or(sig)
}

/// The "service" attribute of a SearchItems/GetSecrets request body.
fn attrs_service(body: &[u8], signature: &str, le: bool) -> Option<String> {
    let mut r = BodyReader::new(body, le);
    if norm_sig(signature) == "a{ss}" {
        return r.dict_ss()?.into_iter().find(|(k, _)| k == "service").map(|(_, v)| v);
    }
    r.dict_sv()?
        .into_iter()
        .find(|(k, _)| k == "service")
        .and_then(|(_, v)| if let V::Str(s) = v { Some(s) } else { None })
}

/// GetSecrets request body: (o session, ao items) or (ao items, o session).
fn parse_getsecrets_req(body: &[u8], signature: &str, le: bool) -> Option<(String, Vec<String>)> {
    let mut r = BodyReader::new(body, le);
    if norm_sig(signature) == "aoo" {
        let items = r.paths()?;
        let session = r.string()?;
        Some((session, items))
    } else {
        let session = r.string()?;
        let items = r.paths()?;
        Some((session, items))
    }
}

/// a{o(oayays)} reply: Vec of (item path, field1 ay, field2 ay, field3 s).
fn parse_getsecrets_reply(body: &[u8], le: bool) -> Option<Vec<(String, Vec<u8>, Vec<u8>)>> {
    let mut r = BodyReader::new(body, le);
    let len = r.u32v()? as usize;
    r.align(8);
    let end = r.pos + len;
    let mut out = Vec::new();
    while r.pos < end {
        r.align(8);
        let key = r.string()?;
        r.align(8);
        let _session = r.string()?;
        let f1 = r.bytearray()?;
        let f2 = r.bytearray()?;
        let _f3 = r.string()?;
        out.push((key, f1, f2));
    }
    Some(out)
}

/// The value field (3rd) of a plain secret struct `(oayays)`, as in an
/// upstream Item.GetSecret reply or a plain-session SetSecret/CreateItem.
fn parse_secret_value_plain(body: &[u8], le: bool) -> Option<Vec<u8>> {
    let mut r = BodyReader::new(body, le);
    r.align(8);
    let _session = r.string()?;
    let _params = r.bytearray()?;
    r.bytearray()
}

// ---------- framing over a UnixStream (with SCM_RIGHTS reception) ----------

struct Conn {
    read_half: UnixStream,
    buf: Vec<u8>,
    fds: Vec<OwnedFd>,
}

impl Conn {
    fn new(stream: UnixStream) -> Conn {
        Conn {
            read_half: stream,
            buf: Vec::new(),
            fds: Vec::new(),
        }
    }

    /// Reads one AUTH line (without buffering past it into the binary phase:
    /// leftover bytes stay in self.buf for the framer).
    fn read_line(&mut self) -> Option<String> {
        loop {
            if let Some(pos) = self.buf.iter().position(|b| *b == b'\n') {
                let line: Vec<u8> = self.buf.drain(..=pos).collect();
                let text = String::from_utf8_lossy(&line).trim_end_matches(['\r', '\n']).to_string();
                return Some(text);
            }
            if !self.fill()? {
                return None;
            }
        }
    }

    /// Receives one chunk (with any fds) into the buffer. False at EOF.
    fn fill(&mut self) -> Option<bool> {
        let mut chunk = [0u8; 16384];
        let mut control = [0u8; 4096];
        let fd = self.read_half.as_raw_fd();
        let mut iov = libc::iovec {
            iov_base: chunk.as_mut_ptr() as *mut libc::c_void,
            iov_len: chunk.len(),
        };
        let mut msg: libc::msghdr = unsafe { std::mem::zeroed() };
        msg.msg_iov = &mut iov;
        msg.msg_iovlen = 1;
        msg.msg_control = control.as_mut_ptr() as *mut libc::c_void;
        msg.msg_controllen = control.len();
        let n = unsafe { libc::recvmsg(fd, &mut msg, 0) };
        if n <= 0 {
            return None;
        }
        // Collect any passed fds (we policy-deny fd-carrying messages; the
        // descriptors themselves are closed unless from_parts takes them).
        let mut cptr = msg.msg_control;
        let cend = unsafe { cptr.add(msg.msg_controllen) };
        while cptr < cend {
            let chdr = unsafe { &*(cptr as *const libc::cmsghdr) };
            if chdr.cmsg_level == libc::SOL_SOCKET && chdr.cmsg_type == libc::SCM_RIGHTS {
                let nfds = (chdr.cmsg_len - std::mem::size_of::<libc::cmsghdr>()) / std::mem::size_of::<i32>();
                let data = unsafe { std::slice::from_raw_parts(cptr.add(std::mem::size_of::<libc::cmsghdr>()) as *const i32, nfds) };
                for f in data {
                    self.fds.push(unsafe { OwnedFd::from_raw_fd(*f) });
                }
            }
            cptr = unsafe { cptr.add(libc::CMSG_SPACE(chdr.cmsg_len as u32) as usize) };
        }
        self.buf.extend_from_slice(&chunk[..n as usize]);
        Some(true)
    }

    fn next_message(&mut self) -> Option<Message> {
        loop {
            if self.buf.len() >= 16 {
                match PrimaryHeader::parse_with_len(&self.buf) {
                    Ok((_, len)) => {
                        if self.buf.len() >= len {
                            let frame: Vec<u8> = self.buf.drain(..len).collect();
                            return match Message::from_parts(frame, &mut self.fds) {
                                Ok(m) => Some(m),
                                Err(_) => None,
                            };
                        }
                    }
                    Err(_) => {
                        return None;
                    }
                }
            }
            self.fill()?;
        }
    }

}

// ---------- caller identification (sock_diag peer inode) ----------

fn socket_inode(stream: &UnixStream) -> Option<u64> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(stream.as_raw_fd(), &mut st) } == 0 {
        Some(st.st_ino as u64)
    } else {
        None
    }
}

/// The peer inode of a Unix socket via NETLINK_SOCK_DIAG dump mode: the
/// accepted socket's peer is the supervisor's dup'd socket, whose inode the
/// supervisor recorded at dial time. The peer inode rides in the
/// UNIX_DIAG_PEER attribute of unix_diag_msg.
fn unix_diag_peer(inode: u64) -> Option<u64> {
    const NETLINK_SOCK_DIAG: i32 = 4;
    const SOCK_DIAG_BY_FAMILY: u16 = 20;
    const NLMSG_DONE: u16 = 3;
    const UNIX_DIAG_PEER: u16 = 2;
    #[repr(C)]
    struct Req {
        family: u8,
        protocol: u8,
        pad: u16,
        states: u32,
        ino: u32,
        show: u32,
        cookie: [u32; 2],
    }
    let fd = unsafe { libc::socket(libc::AF_NETLINK, libc::SOCK_RAW, NETLINK_SOCK_DIAG) };
    if fd < 0 {
        return None;
    }
    let result = (|| {
        let req = Req {
            family: libc::AF_UNIX as u8,
            protocol: 0,
            pad: 0,
            states: u32::MAX,
            ino: inode as u32,
            show: u32::MAX, // incl. UDIAG_SHOW_PEER
            cookie: [0, 0],
        };
        let mut wire = Vec::with_capacity(16 + std::mem::size_of::<Req>());
        let msg_len = (16 + std::mem::size_of::<Req>()) as u32;
        wire.extend_from_slice(&msg_len.to_ne_bytes());
        wire.extend_from_slice(&SOCK_DIAG_BY_FAMILY.to_ne_bytes());
        wire.extend_from_slice(&0x301u16.to_ne_bytes()); // NLM_F_REQUEST | NLM_F_DUMP
        wire.extend_from_slice(&1u32.to_ne_bytes());
        wire.extend_from_slice(&0u32.to_ne_bytes());
        wire.extend_from_slice(unsafe {
            std::slice::from_raw_parts(&req as *const Req as *const u8, std::mem::size_of::<Req>())
        });
        let mut addr: libc::sockaddr_nl = unsafe { std::mem::zeroed() };
        addr.nl_family = libc::AF_NETLINK as libc::sa_family_t;
        let mut mh: libc::msghdr = unsafe { std::mem::zeroed() };
        mh.msg_name = &mut addr as *mut _ as *mut libc::c_void;
        mh.msg_namelen = std::mem::size_of::<libc::sockaddr_nl>() as u32;
        let mut out_iov = libc::iovec {
            iov_base: wire.as_mut_ptr() as *mut libc::c_void,
            iov_len: wire.len(),
        };
        mh.msg_iov = &mut out_iov;
        mh.msg_iovlen = 1;
        if unsafe { libc::sendmsg(fd, &mh, 0) } < 0 {
            return None;
        }
        let mut buf = vec![0u8; 65536];
        let mut found: Option<u64> = None;
        // Scan dump batches until NLMSG_DONE or the target is found.
        'outer: loop {
            let mut iov = libc::iovec {
                iov_base: buf.as_mut_ptr() as *mut libc::c_void,
                iov_len: buf.len(),
            };
            let mut mh2: libc::msghdr = unsafe { std::mem::zeroed() };
            mh2.msg_iov = &mut iov;
            mh2.msg_iovlen = 1;
            let n = unsafe { libc::recvmsg(fd, &mut mh2, 0) };
            if n <= 0 {
                break;
            }
            let data = &buf[..n as usize];
            let mut off = 0usize;
            while off + 16 <= data.len() {
                let len = u32::from_ne_bytes(data[off..off + 4].try_into().ok()?) as usize;
                let ty = u16::from_ne_bytes(data[off + 4..off + 6].try_into().ok()?);
                if len < 16 || off + len > data.len() + 4096 {
                    break 'outer;
                }
                if ty == NLMSG_DONE {
                    break 'outer;
                }
                if ty == SOCK_DIAG_BY_FAMILY && len >= 16 + 16 {
                    let base = off + 16;
                    let ino = u32::from_ne_bytes(data[base + 4..base + 8].try_into().ok()?);
                    if ino as u64 == inode {
                        // Attributes follow the fixed 16-byte unix_diag_msg.
                        let mut aoff = base + 16;
                        while aoff + 4 <= off + len {
                            let alen = u16::from_ne_bytes(data[aoff..aoff + 2].try_into().ok()?) as usize;
                            let aty = u16::from_ne_bytes(data[aoff + 2..aoff + 4].try_into().ok()?);
                            if alen < 4 || aoff + alen > off + len {
                                break;
                            }
                            if aty == UNIX_DIAG_PEER && alen >= 8 {
                                let peer = u32::from_ne_bytes(data[aoff + 4..aoff + 8].try_into().ok()?);
                                if peer != 0 {
                                    found = Some(peer as u64);
                                    break 'outer;
                                }
                            }
                            aoff += (alen + 3) & !3;
                        }
                    }
                }
                off += (len + 3) & !3;
            }
        }
        found
    })();
    unsafe { libc::close(fd) };
    result
}

fn identify_caller(client: &UnixStream, peer: u32, sup: &Supervisor) -> Option<CallerInfo> {
    if peer == std::process::id() {
        // Supervisor-dialed: find the dial record by socket inode pair.
        let inode = socket_inode(client)?;
        for _ in 0..40 {
            if let Some(peer_inode) = unix_diag_peer(inode) {
                if let Some(info) = sup.take_caller_for_inode(peer_inode) {
                    return Some(info);
                }
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        None
    } else if peer != 0 {
        crate::sandbox::caller_info(peer)
    } else {
        None
    }
}

// ---------- the broker ----------

#[derive(Clone, Debug, PartialEq)]
enum Tag {
    Plain,
    SearchItems(Option<String>), // the service searched for (recorded per item on reply)
    GetSecretsPlain,
    GetSecretsDh(String), // child session path
    ItemGetSecretDh(String),
    ItemGetSecretPlain,
    CreateItemDh(String),
    CreateItemPlain,
    SetSecretDh(String),
    SetSecretPlain,
    CloseDh(String),
    Notify,
    Portal,
}

enum Pending {
    Forward { child_serial: u32, tag: Tag },
    DhOpen { tx: std::sync::mpsc::Sender<Result<String, String>> },
}

struct DhSession {
    key: [u8; 16],
    upstream_path: String,
}

struct Shared {
    pending: Mutex<HashMap<u32, Pending>>,
    dh_sessions: Mutex<HashMap<String, DhSession>>,
    notify_ids: Mutex<HashSet<u32>>,
    portal_paths: Mutex<HashSet<String>>,
    item_service: Mutex<HashMap<String, String>>,
    masks: Arc<Mutex<MaskRegistry>>,
    child_write: Mutex<UnixStream>,
    child_unique: String,
    next_child_serial: AtomicU32,
}

impl Shared {
    fn send_child(&self, msg: &Message) -> bool {
        let mut w = match self.child_write.lock() {
            Ok(g) => g,
            Err(_) => return false,
        };
        w.write_all(msg.data().bytes()).is_ok()
    }
    fn next_child_serial(&self) -> NonZeroU32 {
        let n = self.next_child_serial.fetch_add(1, Ordering::SeqCst) + 1;
        NonZeroU32::new(n.wrapping_add(1).max(1)).unwrap_or(NonZeroU32::new(1).unwrap())
    }
}

fn body_bytes(msg: &Message) -> Vec<u8> {
    msg.body().data().bytes().to_vec()
}
fn is_le(msg: &Message) -> bool {
    // EndianSig: LittleEndian == 'l'
    format!("{:?}", msg.primary_header().endian_sig()).contains("Little")
}



/// Handles one child connection to the broker (after svc's peer check).
pub fn handle(
    client: UnixStream,
    leader: u32,
    peer: u32,
    sup: &Supervisor,
    state: &JobBoxState,
    masks: Arc<Mutex<MaskRegistry>>,
    full: bool,
    real_bus: &Path,
) {
    let _ = client.set_nonblocking(false);
    let caller = identify_caller(&client, peer, sup);
    let card_pid = if peer == std::process::id() || peer == 0 { leader } else { peer };
    // Upstream connection + AUTH + Hello.
    let upstream = match UnixStream::connect(real_bus) {
        Ok(u) => u,
        Err(_) => return,
    };
    let _ = upstream.set_nonblocking(false);
    let mut up = Conn::new(match upstream.try_clone() {
        Ok(c) => c,
        Err(_) => return,
    });
    let up_write = upstream;
    if !auth_upstream(&mut up, &up_write) {
        return;
    }
    let upstream_unique = match hello_upstream(&mut up, &up_write) {
        Some(n) => n,
        None => {
            return;
        }
    };
    let seq = CHILD_UNIQUE_SEQ.fetch_add(1, Ordering::SeqCst);
    let child_unique = format!(":1.{}", seq);
    let shared = Arc::new(Shared {
        pending: Mutex::new(HashMap::new()),
        dh_sessions: Mutex::new(HashMap::new()),
        notify_ids: Mutex::new(HashSet::new()),
        portal_paths: Mutex::new(HashSet::new()),
        item_service: Mutex::new(HashMap::new()),
        masks: Arc::clone(&masks),
        child_write: Mutex::new(match client.try_clone() {
            Ok(c) => c,
            Err(_) => return,
        }),
        child_unique: child_unique.clone(),
        next_child_serial: AtomicU32::new(1000),
    });
    // AUTH on the child side (lines until BEGIN; replies generated locally).
    let mut child = Conn::new(match client.try_clone() {
        Ok(c) => c,
        Err(_) => return,
    });
    if !auth_child(&mut child, &client) {
        return;
    }
    // Upstream -> child thread.
    {
        let shared = Arc::clone(&shared);
        let up_write2 = match up_write.try_clone() {
            Ok(c) => c,
            Err(_) => return,
        };
        let _ = up_write2;
        let _ = std::thread::Builder::new().name("dbus-upstream".to_string()).spawn(move || {
            upstream_loop(&mut up, &shared);
        });
    }
    let _ = (card_pid, leader, upstream_unique);
    // Child -> upstream direction runs here.
    child_loop(&mut child, &client, &up_write, &shared, sup, state, masks, full, card_pid, &caller);
    let _ = up_write.shutdown(std::net::Shutdown::Both);
}

fn auth_child(conn: &mut Conn, writer: &UnixStream) -> bool {
    let guid = hex(&rand_bytes(16));
    let mut w = match writer.try_clone() {
        Ok(c) => c,
        Err(_) => return false,
    };
    loop {
        let Some(line) = conn.read_line() else { return false };
        let line = line.trim_start_matches('\0');
        if line.is_empty() {
            continue;
        }
        if line == "BEGIN" {
            return true;
        } else if line == "AUTH" {
            // Bare AUTH (GIO's probe): answer with the mechanism list and let
            // the client retry with a real mechanism line.
            if w.write_all(b"REJECTED EXTERNAL\r\n").is_err() {
                return false;
            }
        } else if line.trim_start_matches("AUTH ") == "NEGOTIATE_UNIX_FD" {
            if w.write_all(b"AGREE_UNIX_FD\r\n").is_err() {
                return false;
            }
        } else if line.starts_with("AUTH EXTERNAL") && !line.starts_with("AUTH EXTERNAL ") {
            // GIO's two-step form: ask for the (empty) initial response with
            // DATA, then answer OK once the client sends it.
            if w.write_all(b"DATA\r\n").is_err() {
                return false;
            }
            match conn.read_line() {
                Some(ref resp) if resp.trim_start_matches('\0').trim() == "DATA" => {}
                _ => {
                    return false;
                }
            }
            if w.write_all(format!("OK {guid}\r\n").as_bytes()).is_err() {
                return false;
            }
        } else if line.starts_with("AUTH ") {
            match w.write_all(format!("OK {guid}\r\n").as_bytes()) {
                Ok(_) => {}
                Err(_) => {
                    return false;
                }
            }
        } else {
            let _ = w.write_all(b"REJECTED EXTERNAL\r\n");
            return false;
        }
    }
}

fn auth_upstream(conn: &mut Conn, writer: &UnixStream) -> bool {
    let uid = unsafe { libc::getuid() };
    let hexuid = hex(uid.to_string().as_bytes());
    let mut w = match writer.try_clone() {
        Ok(c) => c,
        Err(_) => return false,
    };
    // The D-Bus auth stream starts with a single NUL byte (the daemon drops
    // connections that omit it).
    if w.write_all(b"\0AUTH EXTERNAL ").is_err() || w.write_all(format!("{hexuid}\r\n").as_bytes()).is_err() {
        return false;
    }
    match conn.read_line() {
        Some(ref line) if line.starts_with("OK") => {}
        _ => {
            return false;
        }
    }
    w.write_all(b"BEGIN\r\n").is_ok()
}

fn hello_upstream(conn: &mut Conn, writer: &UnixStream) -> Option<String> {
    let msg = unsafe {
        Message::method_call("/org/freedesktop/DBus", "Hello")
            .interface("org.freedesktop.DBus")
            .destination("org.freedesktop.DBus")
            .serial(NonZeroU32::new(1)?)
            .build_raw_body(&[], "", Vec::new())
    }
    .ok()?;
    let mut w = writer.try_clone().ok()?;
    w.write_all(msg.data().bytes()).ok()?;
    let reply = conn.next_message()?;
    let reply_body = reply.body();
    let body = reply_body.data().bytes();
    let mut r = BodyReader::new(body, true);
    r.string()
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn upstream_loop(up: &mut Conn, shared: &Shared) {
    loop {
        let Some(msg) = up.next_message() else {
            break;
        };
        let hdr = msg.header();
        match msg.message_type() {
            Type::MethodReturn | Type::Error => {
                let Some(rs) = hdr.reply_serial() else { continue };
                let pending = shared.pending.lock().unwrap().remove(&rs.get());
                let Some(pending) = pending else { continue };
                match pending {
                    Pending::DhOpen { tx } => {
                        let result = if msg.message_type() == Type::MethodReturn {
                            // (v "" , o session): variant sig+value, then path.
                            let body = body_bytes(&msg);
                            let mut r = BodyReader::new(&body, is_le(&msg));
                            let _ = r.variant();
                            r.string().ok_or_else(|| "no session in reply".to_string())
                        } else {
                            Err("upstream refused the plain session".to_string())
                        };
                        let _ = tx.send(result);
                    }
                    Pending::Forward { child_serial, tag } => {
                        let _ = forward_reply(&msg, child_serial, &tag, shared);
                    }
                }
            }
            Type::Signal => {
                if should_forward_signal(&msg, shared) {
                    let out = rebuild(&msg, None, None, shared.next_child_serial());
                    if let Some(out) = out {
                        shared.send_child(&out);
                    }
                }
            }
            _ => {}
        }
    }
    let _ = shared.child_write.lock().map(|w| w.shutdown(std::net::Shutdown::Both));
}

fn should_forward_signal(msg: &Message, shared: &Shared) -> bool {
    let hdr = msg.header();
    let (Some(iface), Some(member)) = (hdr.interface(), hdr.member()) else { return false };
    let iface = iface.as_str();
    let member = member.as_str();
    if iface == "org.freedesktop.Notifications" && (member == "ActionInvoked" || member == "NotificationClosed") {
        let body = body_bytes(msg);
        let mut r = BodyReader::new(&body, is_le(msg));
        if let Some(id) = r.u32v() {
            return shared.notify_ids.lock().unwrap().contains(&id);
        }
        return false;
    }
    if iface == "org.freedesktop.portal.Request" && member == "Response" {
        let path = hdr.path().map(|p| p.as_str().to_string()).unwrap_or_default();
        return shared.portal_paths.lock().unwrap().contains(&path);
    }
    false
}

/// Rebuilds a message with new serial/destination/reply_serial/sender, raw body.
fn rebuild(msg: &Message, destination: Option<&str>, reply_serial: Option<u32>, serial: NonZeroU32) -> Option<Message> {
    let hdr = msg.header();
    let body = body_bytes(msg);
    let sig = hdr.signature().clone();
    let err_name = hdr.error_name().map(|e| e.as_str().to_string()).unwrap_or_else(|| "org.freedesktop.DBus.Error.Failed".to_string());
    let sig_path = hdr.path().map(|p| p.as_str().to_string()).unwrap_or_default();
    let sig_iface = hdr.interface().map(|i| i.as_str().to_string()).unwrap_or_default();
    let sig_member = hdr.member().map(|m| m.as_str().to_string()).unwrap_or_default();
    let built = match msg.message_type() {
        Type::MethodReturn => {
            let mut b = Message::method_return(&hdr);
            if let Some(sender) = hdr.sender() {
                b = b.sender(sender.as_str());
            }
            b
        }
        Type::Error => {
            let mut b = Message::error(&hdr, err_name.as_str());
            if let Some(sender) = hdr.sender() {
                b = b.sender(sender.as_str());
            }
            b
        }
        Type::Signal => {
            let mut b = Message::signal(sig_path.as_str(), sig_iface.as_str(), sig_member.as_str());
            if let Some(sender) = hdr.sender() {
                b = b.sender(sender.as_str());
            }
            b
        }
        _ => return None,
    };
    let built = if let Some(d) = destination { built.destination(d) } else { built };
    let built = built.reply_serial(reply_serial.and_then(NonZeroU32::new)).serial(serial);
    unsafe { built.build_raw_body(&body, sig, Vec::new()).ok() }
}

fn forward_reply(msg: &Message, child_serial: u32, tag: &Tag, shared: &Shared) -> bool {
    // Mask registration + DH re-encryption happen before the reply is sent.
    let mut out_body: Option<Vec<u8>> = None;
    let mut out_sig: Option<String> = None;
    if msg.message_type() == Type::MethodReturn {
        match tag {
            Tag::SearchItems(service) => {
                if let Some(service) = service {
                    let body = body_bytes(msg);
                    let mut r = BodyReader::new(&body, is_le(msg));
                    if let Some(paths) = r.paths() {
                        let mut map = shared.item_service.lock().unwrap();
                        for p in paths {
                            map.insert(p, service.clone());
                        }
                    }
                }
            }
            Tag::CloseDh(child_session) => {
                shared.dh_sessions.lock().unwrap().remove(child_session);
            }
            Tag::GetSecretsPlain => {
                if let Some(entries) = parse_getsecrets_reply(&body_bytes(msg), is_le(msg)) {
                    let mut reg = shared.masks.lock().unwrap();
                    for (_, _, plain) in &entries {
                        if !plain.is_empty() {
                            reg.register(plain);
                        }
                    }
                }
            }
            Tag::GetSecretsDh(child_session) => {
                if let Some(entries) = parse_getsecrets_reply(&body_bytes(msg), is_le(msg)) {
                    {
                        let mut reg = shared.masks.lock().unwrap();
                        for (_, _, plain) in &entries {
                            if !plain.is_empty() {
                                reg.register(plain);
                            }
                        }
                    }
                    let key = shared.dh_sessions.lock().unwrap().get(child_session).map(|s| s.key);
                    if let Some(key) = key {
                        out_body = Some(build_getsecrets_dh_reply(&entries, child_session, &key, is_le(msg)));
                        out_sig = Some("a{o(oayays)}".to_string());
                    }
                }
            }
            Tag::ItemGetSecretDh(child_session) => {
                // Upstream reply is the secret struct (oayays) with the plain
                // value in field 3; the child gets (oayays) again: child
                // session, IV in field 2, ciphertext in field 3.
                let key = shared.dh_sessions.lock().unwrap().get(child_session).map(|s| s.key);
                if let Some(key) = key {
                    let body = body_bytes(msg);
                    let mut r = BodyReader::new(&body, is_le(msg));
                    r.align(8);
                    let _ = r.string();
                    let _ = r.bytearray();
                    if let Some(plain) = r.bytearray() {
                        shared.masks.lock().unwrap().register(&plain);
                        let iv = rand_bytes(16);
                        let enc = aes_cbc_encrypt(&key, &iv, &plain);
                        let mut v = Vec::new();
                        put_string(&mut v, child_session, is_le(msg));
                        put_ay(&mut v, &iv, is_le(msg));
                        put_ay(&mut v, &enc, is_le(msg));
                        put_string(&mut v, "text/plain", is_le(msg));
                        out_body = Some(v);
                        out_sig = Some("(oayays)".to_string());
                    }
                }
            }
            Tag::ItemGetSecretPlain => {
                if let Some(plain) = parse_secret_value_plain(&body_bytes(msg), is_le(msg)) {
                    shared.masks.lock().unwrap().register(&plain);
                }
            }
            Tag::Notify => {
                let body = body_bytes(msg);
                let mut r = BodyReader::new(&body, is_le(msg));
                if let Some(id) = r.u32v() {
                    shared.notify_ids.lock().unwrap().insert(id);
                }
            }
            Tag::Portal => {
                let body = body_bytes(msg);
                let mut r = BodyReader::new(&body, is_le(msg));
                if let Some(p) = r.string() {
                    shared.portal_paths.lock().unwrap().insert(p);
                }
            }
            _ => {}
        }
    }
    let rebuilt = if let (Some(body2), Some(sig2)) = (out_body, out_sig) {
        let hdr = msg.header();
        let mut b = match msg.message_type() {
            Type::MethodReturn => {
                let mut bb = Message::method_return(&hdr);
                if let Some(s) = hdr.sender() { bb = bb.sender(s.as_str()); }
                bb
            }
            _ => return false,
        };
        b = b.destination(shared.child_unique.as_str()).reply_serial(NonZeroU32::new(child_serial)).serial(shared.next_child_serial());
        unsafe { b.build_raw_body(&body2, sig2.as_str(), Vec::new()).ok() }
    } else {
        rebuild(msg, Some(shared.child_unique.as_str()), Some(child_serial), shared.next_child_serial())
    };
    match rebuilt {
        Some(m) => {
            let ok = shared.send_child(&m);
            ok
        }
        None => {
            false
        }
    }
}

fn aes_cbc_encrypt(key: &[u8; 16], iv: &[u8], plain: &[u8]) -> Vec<u8> {
    use cbc::cipher::{block_padding::Pkcs7, BlockEncryptMut, KeyIvInit};
    let enc = Encryptor::<Aes128>::new(key.into(), iv.into());
    enc.encrypt_padded_vec_mut::<Pkcs7>(plain)
}
fn aes_cbc_decrypt(key: &[u8; 16], iv: &[u8], ct: &[u8]) -> Option<Vec<u8>> {
    use cbc::cipher::{block_padding::Pkcs7, BlockDecryptMut, KeyIvInit};
    let dec = Decryptor::<Aes128>::new(key.into(), iv.into());
    dec.decrypt_padded_vec_mut::<Pkcs7>(ct).ok()
}

fn build_getsecrets_dh_reply(entries: &[(String, Vec<u8>, Vec<u8>)], child_session: &str, key: &[u8; 16], le: bool) -> Vec<u8> {
    // entries: (item path, field1, plain secret) from the upstream plain reply.
    // Built directly into `out` so 8-byte struct alignment is computed from
    // the body's real offsets (after the array length word).
    let mut out = Vec::new();
    let len_pos = out.len();
    out.extend_from_slice(&[0; 4]);
    align_out(&mut out, 8);
    let start = out.len();
    for (path, _f1, plain) in entries {
        align_out(&mut out, 8);
        put_string(&mut out, path, le);
        align_out(&mut out, 8);
        put_string(&mut out, child_session, le);
        let iv = rand_bytes(16);
        let enc = aes_cbc_encrypt(key, &iv, plain);
        put_ay(&mut out, &iv, le);
        put_ay(&mut out, &enc, le);
        put_string(&mut out, "text/plain", le);
    }
    let len = (out.len() - start) as u32;
    out[len_pos..len_pos + 4].copy_from_slice(&if le { len.to_le_bytes() } else { len.to_be_bytes() });
    out
}

#[allow(clippy::too_many_arguments)]
fn child_loop(
    child: &mut Conn,
    client: &UnixStream,
    up_write: &UnixStream,
    shared: &Shared,
    sup: &Supervisor,
    state: &JobBoxState,
    masks: Arc<Mutex<MaskRegistry>>,
    full: bool,
    card_pid: u32,
    caller: &Option<CallerInfo>,
) {
    let _ = masks;
    let mut up_serial: u32 = 100;
    loop {
        let Some(msg) = child.next_message() else { break };
        if msg.message_type() != Type::MethodCall {
            continue;
        }
        let hdr = msg.header();
        let serial = hdr.primary().serial_num();
        let child_serial = serial.get();
        let dest = hdr.destination().map(|d| d.as_str().to_string()).unwrap_or_default();
        let iface = hdr.interface().map(|i| i.as_str().to_string()).unwrap_or_default();
        let member = hdr.member().map(|m| m.as_str().to_string()).unwrap_or_default();
        let path = hdr.path().map(|p| p.as_str().to_string()).unwrap_or_default();
        let place = format!("{iface}.{member}");
        // Calls carrying fds are refused (no allowed member needs them here).
        if hdr.unix_fds().unwrap_or(0) > 0 {
            state.record_denied("other", &place);
            send_err(&hdr, "org.freedesktop.DBus.Error.AccessDenied", "Denied: file descriptors are not forwarded", shared);
            continue;
        }
        // Hello is answered locally with the child's broker-unique name.
        if iface == "org.freedesktop.DBus" && member == "Hello" {
            let reply = unsafe {
                Message::method_return(&hdr)
                    .destination(shared.child_unique.as_str())
                    .sender("org.freedesktop.DBus")
                    .serial(shared.next_child_serial())
                    .build_raw_body(&marshal_string_body(&shared.child_unique, true), "s", Vec::new())
            };
            if let Ok(m) = reply {
                shared.send_child(&m);
            }
            continue;
        }
        match decide(&msg, &dest, &iface, &member, &path, caller, full, sup, state, card_pid, client, shared) {
            Decision::LocalOk => {
                if let Ok(m) = unsafe {
                    Message::method_return(&hdr)
                        .destination(shared.child_unique.as_str())
                        .serial(shared.next_child_serial())
                        .build_raw_body(&[], "", Vec::new())
                } {
                    shared.send_child(&m);
                }
            }
            Decision::Deny => {
                state.record_denied("other", &place);
                send_err(&hdr, "org.freedesktop.DBus.Error.AccessDenied", &format!("Denied: {place}"), shared);
            }
            Decision::DenyPrivate => {
                state.record_denied("private", &place);
                send_err(&hdr, "org.freedesktop.DBus.Error.AccessDenied", &format!("Denied: {place}"), shared);
            }
            Decision::NotSupported => {
                send_err(&hdr, "org.freedesktop.DBus.Error.NotSupported", "Only the plain and dh-ietf1024-sha256-aes128-cbc-pkcs7 algorithms are offered", shared);
            }
            Decision::Forward(tag) => {
                up_serial += 1;
                forward_call(&msg, up_serial, child_serial, tag, shared, up_write);
            }
            Decision::DhOpen => {
                handle_dh_open(&msg, shared, up_write, &mut up_serial);
            }
            Decision::PlainOpen => {
                up_serial += 1;
                forward_call(&msg, up_serial, child_serial, Tag::Plain, shared, up_write);
            }
        }
    }
}

fn send_err(hdr: &zbus::message::Header<'_>, name: &str, text: &str, shared: &Shared) {
    if let Ok(m) = unsafe {
        Message::error(hdr, name)
            .destination(shared.child_unique.as_str())
            .serial(shared.next_child_serial())
            .build_raw_body(&marshal_string_body(text, true), "s", Vec::new())
    } {
        shared.send_child(&m);
    }
}

enum Decision {
    LocalOk,
    Deny,
    DenyPrivate,
    NotSupported,
    Forward(Tag),
    DhOpen,
    PlainOpen,
}

#[allow(clippy::too_many_arguments)]
fn decide(
    msg: &Message,
    dest: &str,
    iface: &str,
    member: &str,
    path: &str,
    caller: &Option<CallerInfo>,
    full: bool,
    sup: &Supervisor,
    state: &JobBoxState,
    card_pid: u32,
    client: &UnixStream,
    shared: &Shared,
) -> Decision {
    let body = body_bytes(msg);
    let le = is_le(msg);
    let sig = msg.header().signature().to_string();
    // org.freedesktop.DBus (the bus daemon itself)
    if dest == "org.freedesktop.DBus" || iface == "org.freedesktop.DBus" {
        return match member {
            "AddMatch" | "RemoveMatch" => Decision::LocalOk,
            "StartServiceByName" => {
                // Clients ask the bus to activate the service they are about
                // to call (libnotify does this for Notifications).
                let mut r = BodyReader::new(&body, le);
                let name = r.string().unwrap_or_default();
                if name == "org.freedesktop.secrets" || name == "org.freedesktop.Notifications" {
                    Decision::Forward(Tag::Plain)
                } else {
                    Decision::Deny
                }
            }
            "GetNameOwner" | "NameHasOwner" => {
                let mut r = BodyReader::new(&body, le);
                let name = r.string().unwrap_or_default();
                if name == "org.freedesktop.secrets" || name == "org.freedesktop.Notifications" {
                    Decision::Forward(Tag::Plain)
                } else {
                    Decision::Deny
                }
            }
            _ => Decision::Deny,
        };
    }
    if iface == "org.freedesktop.DBus.Introspectable" {
        return Decision::Forward(Tag::Plain);
    }
    if dest.starts_with("org.freedesktop.systemd1") || iface.starts_with("org.freedesktop.systemd1") {
        return Decision::Deny;
    }
    // Clients address services by well-known name first, then by the unique
    // name the bus assigned at activation; policy therefore keys on the
    // interface (the service itself still validates the call).
    let is_secrets = dest == "org.freedesktop.secrets"
        || iface.starts_with("org.freedesktop.Secret.");
    let is_notifications = dest == "org.freedesktop.Notifications" || iface == "org.freedesktop.Notifications";
    if is_secrets {
        return decide_secrets(msg, &body, &sig, le, member, path, caller, full, sup, state, card_pid, client, shared);
    }
    if is_notifications {
        return match member {
            "Notify" => Decision::Forward(Tag::Notify),
            "CloseNotification" | "GetCapabilities" | "GetServerInformation" => Decision::Forward(Tag::Plain),
            _ if iface == "org.freedesktop.DBus.Properties" => Decision::Forward(Tag::Plain),
            _ => Decision::Deny,
        };
    }
    if dest.starts_with("org.freedesktop.portal.") || iface.starts_with("org.freedesktop.portal.") {
        if full {
            return Decision::Forward(Tag::Portal);
        }
        let kind = portal_kind(dest);
        let place = dest.to_string();
        return card(sup, kind, &place, card_pid, client, state).map_or(Decision::Deny, |_| Decision::Forward(Tag::Portal));
    }
    if iface == "org.freedesktop.DBus.Properties" && (path.starts_with("/org/freedesktop/secrets") || path.starts_with("/org/freedesktop/Notifications")) {
        return Decision::Forward(Tag::Plain);
    }
    Decision::Deny
}

fn portal_kind(dest: &str) -> &'static str {
    if dest.contains("Screenshot") || dest.contains("FileChooser") {
        "window"
    } else {
        "device"
    }
}

fn card(sup: &Supervisor, kind: &str, place: &str, card_pid: u32, client: &UnixStream, _state: &JobBoxState) -> Option<()> {
    if sup.already_granted(kind, place) {
        return Some(());
    }
    let still = match client.try_clone() {
        Ok(s2) => Box::new(move || crate::svc::peer_still_connected(&s2)) as Box<dyn Fn() -> bool>,
        Err(_) => Box::new(|| false),
    };
    let decision = sup.ask_while(kind, place, Some(place), None, card_pid, still);
    decision.allows().then_some(())
}

#[derive(PartialEq)]
enum CallerKind {
    Gh,
    SecretTool(String), // the service in its own cmdline
    GitHelper,
    Other,
}

fn caller_kind(caller: &Option<CallerInfo>) -> CallerKind {
    let Some(c) = caller else { return CallerKind::Other };
    let exe_name = c.exe.rsplit('/').next().unwrap_or("").to_string();
    if exe_name == "gh" {
        return CallerKind::Gh;
    }
    if exe_name == "secret-tool" {
        if let Some(pos) = c.cmdline.iter().position(|a| a == "service") {
            if let Some(svc) = c.cmdline.get(pos + 1) {
                return CallerKind::SecretTool(svc.clone());
            }
        }
        return CallerKind::Other;
    }
    if exe_name.starts_with("git-credential-") {
        return CallerKind::GitHelper;
    }
    CallerKind::Other
}

#[allow(clippy::too_many_arguments)]
fn decide_secrets(
    msg: &Message,
    body: &[u8],
    sig: &str,
    le: bool,
    member: &str,
    _path: &str,
    caller: &Option<CallerInfo>,
    full: bool,
    sup: &Supervisor,
    state: &JobBoxState,
    card_pid: u32,
    client: &UnixStream,
    shared: &Shared,
) -> Decision {
    let iface = msg.header().interface().map(|i| i.as_str().to_string()).unwrap_or_default();
    if iface == "org.freedesktop.DBus.Properties" {
        return Decision::Forward(Tag::Plain);
    }
    if iface == "org.freedesktop.Secret.Session" && member == "Close" {
        // go-keyring closes sessions on the session object itself.
        let session = _path.to_string();
        if shared.dh_sessions.lock().unwrap().contains_key(&session) {
            return Decision::Forward(Tag::CloseDh(session));
        }
        return Decision::Forward(Tag::Plain);
    }
    match member {
        "OpenSession" => {
            let mut r = BodyReader::new(body, le);
            let alg = r.string().unwrap_or_default();
            if alg == DH_ALGORITHM {
                Decision::DhOpen
            } else if alg == "plain" {
                Decision::PlainOpen
            } else {
                Decision::NotSupported
            }
        }
        "CloseSession" => {
            let mut r = BodyReader::new(body, le);
            let session = r.string().unwrap_or_default();
            if shared.dh_sessions.lock().unwrap().contains_key(&session) {
                Decision::Forward(Tag::CloseDh(session))
            } else {
                Decision::Forward(Tag::Plain)
            }
        }
        "Unlock" | "Lock" | "ReadAlias" | "SetAlias" => Decision::Forward(Tag::Plain),
        "SearchItems" => {
            let service = attrs_service(body, sig, le);
            match gate_search(caller, service.as_deref(), full, sup, state, card_pid, client) {
                Some(()) => Decision::Forward(Tag::SearchItems(service)),
                None => Decision::DenyPrivate,
            }
        }
        "GetSecrets" => {
            let parsed = parse_getsecrets_req(body, sig, le);
            let (session, items) = parsed.unwrap_or_default();
            let is_dh = shared.dh_sessions.lock().unwrap().contains_key(&session);
            match gate_items(caller, &items, full, sup, state, card_pid, client, shared) {
                Some(()) => {
                    if is_dh {
                        Decision::Forward(Tag::GetSecretsDh(session))
                    } else {
                        Decision::Forward(Tag::GetSecretsPlain)
                    }
                }
                None => Decision::DenyPrivate,
            }
        }
        "GetSecret" => {
            // Secret.Item.GetSecret(session): identified callers only.
            let mut r = BodyReader::new(body, le);
            let session = r.string().unwrap_or_default();
            let is_dh = shared.dh_sessions.lock().unwrap().contains_key(&session);
            let allowed = identified(caller)
                || other_gate(full, sup, state, card_pid, client, "org.freedesktop.secrets").is_some();
            if !allowed {
                return Decision::DenyPrivate;
            }
            if is_dh {
                Decision::Forward(Tag::ItemGetSecretDh(session))
            } else {
                Decision::Forward(Tag::ItemGetSecretPlain)
            }
        }
        "CreateItem" => {
            let mut r = BodyReader::new(body, le);
            let _ = r.skip_value_str("a{sv}");
            r.align(8);
            let session = r.string().unwrap_or_default();
            let allowed = identified(caller)
                || other_gate(full, sup, state, card_pid, client, "org.freedesktop.secrets").is_some();
            if !allowed {
                return Decision::DenyPrivate;
            }
            if shared.dh_sessions.lock().unwrap().contains_key(&session) {
                Decision::Forward(Tag::CreateItemDh(session))
            } else {
                Decision::Forward(Tag::CreateItemPlain)
            }
        }
        "SetSecret" => {
            let mut r = BodyReader::new(body, le);
            let session = r.string().unwrap_or_default();
            let allowed = identified(caller)
                || other_gate(full, sup, state, card_pid, client, "org.freedesktop.secrets").is_some();
            if !allowed {
                return Decision::DenyPrivate;
            }
            if shared.dh_sessions.lock().unwrap().contains_key(&session) {
                Decision::Forward(Tag::SetSecretDh(session))
            } else {
                Decision::Forward(Tag::SetSecretPlain)
            }
        }
        "Delete" => match identified(caller) {
            true => Decision::Forward(Tag::Plain),
            false => match other_gate(full, sup, state, card_pid, client, "org.freedesktop.secrets") {
                Some(()) => Decision::Forward(Tag::Plain),
                None => Decision::DenyPrivate,
            },
        },
        _ => Decision::Deny,
    }
}

fn identified(caller: &Option<CallerInfo>) -> bool {
    caller_kind(caller) != CallerKind::Other
}

/// The keyring-by-program gate for SearchItems (design §6.2/§9.2): gh only
/// for its own service; secret-tool only for the service in its cmdline;
/// git credential helpers for any service (git's protocol carries the
/// service to the helper, not its cmdline); anything else cards in ask
/// profiles and is denied in Full.
fn gate_search(
    caller: &Option<CallerInfo>,
    service: Option<&str>,
    full: bool,
    sup: &Supervisor,
    state: &JobBoxState,
    card_pid: u32,
    client: &UnixStream,
) -> Option<()> {
    match caller_kind(caller) {
        CallerKind::Gh => {
            if service == Some("gh:github.com") {
                Some(())
            } else {
                None
            }
        }
        CallerKind::SecretTool(svc) => {
            if service == Some(svc.as_str()) {
                Some(())
            } else {
                None
            }
        }
        CallerKind::GitHelper => Some(()),
        CallerKind::Other => other_gate(full, sup, state, card_pid, client, "org.freedesktop.secrets"),
    }
}

/// The same gate for GetSecrets, over the items' recorded services (from
/// this connection's gated SearchItems replies).
#[allow(clippy::too_many_arguments)]
fn gate_items(
    caller: &Option<CallerInfo>,
    items: &[String],
    full: bool,
    sup: &Supervisor,
    state: &JobBoxState,
    card_pid: u32,
    client: &UnixStream,
    shared: &Shared,
) -> Option<()> {
    let recorded = shared.item_service.lock().unwrap();
    let all_match = |want: &str| items.iter().all(|p| recorded.get(p).map(|s| s.as_str()) == Some(want));
    match caller_kind(caller) {
        CallerKind::Gh => {
            if all_match("gh:github.com") {
                Some(())
            } else {
                None
            }
        }
        CallerKind::SecretTool(svc) => {
            if all_match(&svc) {
                Some(())
            } else {
                None
            }
        }
        CallerKind::GitHelper => Some(()),
        CallerKind::Other => other_gate(full, sup, state, card_pid, client, "org.freedesktop.secrets"),
    }
}

fn other_gate(
    full: bool,
    sup: &Supervisor,
    _state: &JobBoxState,
    card_pid: u32,
    client: &UnixStream,
    place: &str,
) -> Option<()> {
    if full {
        return None;
    }
    card(sup, "private", place, card_pid, client, _state)
}



fn forward_call(msg: &Message, up_serial: u32, child_serial: u32, tag: Tag, shared: &Shared, up_write: &UnixStream) {
    let hdr = msg.header();
    let (mut path, iface, member) = (
        hdr.path().map(|p| p.as_str().to_string()).unwrap_or_default(),
        hdr.interface().map(|i| i.as_str().to_string()).unwrap_or_default(),
        hdr.member().map(|m| m.as_str().to_string()).unwrap_or_default(),
    );
    if let Tag::CloseDh(child_session) = &tag {
        if let Some(up) = shared.dh_sessions.lock().unwrap().get(child_session) {
            path = up.upstream_path.clone();
        }
    }
    let dest = hdr.destination().map(|d| d.as_str().to_string()).unwrap_or_default();
    let body = body_bytes(msg);
    let sig = hdr.signature().clone();
    // Body translation for DH sessions: substitute the upstream session path
    // (and decrypt secrets being written).
    let body2 = translate_call_body(msg, &tag, shared).unwrap_or(body);
    let built = Message::method_call(path.as_str(), member.as_str())
        .interface(iface.as_str())
        .destination(dest.as_str())
        .serial(NonZeroU32::new(up_serial).unwrap_or(NonZeroU32::new(1).unwrap()));
    let out = unsafe { built.build_raw_body(&body2, sig, Vec::new()) };
    let Ok(out) = out else { return };
    shared.pending.lock().unwrap().insert(up_serial, Pending::Forward { child_serial, tag });
    let mut w = match up_write.try_clone() {
        Ok(w) => w,
        Err(_) => return,
    };
    let _ = w.write_all(out.data().bytes());
}

fn translate_call_body(msg: &Message, tag: &Tag, shared: &Shared) -> Option<Vec<u8>> {
    let body = body_bytes(msg);
    let le = is_le(msg);
    let member = msg.header().member().map(|m| m.as_str().to_string()).unwrap_or_default();
    match tag {
        Tag::GetSecretsDh(child_session) => {
            let sig = msg.header().signature().to_string();
            let (_session, items) = parse_getsecrets_req(&body, &sig, le)?;
            let up = shared.dh_sessions.lock().unwrap().get(child_session)?.upstream_path.clone();
            let mut out = Vec::new();
            if norm_sig(&sig) == "aoo" {
                put_paths(&mut out, &items, le);
                put_string(&mut out, &up, le);
            } else {
                put_string(&mut out, &up, le);
                put_paths(&mut out, &items, le);
            }
            Some(out)
        }
        Tag::CloseDh(child_session) => {
            if member == "Close" {
                // Secret.Session.Close: the session is in the path header
                // (already rewritten by the caller), the body stays empty.
                return None;
            }
            let up = shared.dh_sessions.lock().unwrap().get(child_session)?.upstream_path.clone();
            let mut out = Vec::new();
            put_string(&mut out, &up, le);
            Some(out)
        }
        Tag::ItemGetSecretDh(child_session) => {
            let up = shared.dh_sessions.lock().unwrap().get(child_session)?.upstream_path.clone();
            let mut out = Vec::new();
            put_string(&mut out, &up, le);
            Some(out)
        }
        Tag::CreateItemDh(child_session) => create_item_rewrite(&body, child_session, shared, le),
        Tag::CreateItemPlain => {
            // Register the plain value for masking; forward unchanged.
            let mut r = BodyReader::new(&body, le);
            r.skip_value_str("a{sv}")?;
            r.align(8);
            let _sess = r.string()?;
            let _params = r.bytearray()?;
            let plain = r.bytearray()?;
            if !plain.is_empty() {
                shared.masks.lock().unwrap().register(&plain);
            }
            None
        }
        Tag::SetSecretDh(child_session) => {
            // Body is one secret struct (oayays): session, IV, ciphertext, type.
            let mut r = BodyReader::new(&body, le);
            r.align(8);
            let _sess = r.string()?;
            let iv = r.bytearray()?;
            let ct = r.bytearray()?;
            let (key, up) = {
                let m = shared.dh_sessions.lock().unwrap();
                let s = m.get(child_session)?;
                (s.key, s.upstream_path.clone())
            };
            let plain = aes_cbc_decrypt(&key, &iv, &ct)?;
            shared.masks.lock().unwrap().register(&plain);
            let mut out = Vec::new();
            put_string(&mut out, &up, le);
            put_ay(&mut out, &[], le);
            put_ay(&mut out, &plain, le);
            put_string(&mut out, "text/plain", le);
            Some(out)
        }
        Tag::SetSecretPlain => {
            if let Some(plain) = parse_secret_value_plain(&body, le) {
                if !plain.is_empty() {
                    shared.masks.lock().unwrap().register(&plain);
                }
            }
            None
        }
        _ => {
            let _ = member;
            None
        }
    }
}

fn create_item_rewrite(body: &[u8], child_session: &str, shared: &Shared, le: bool) -> Option<Vec<u8>> {
    // (a{sv} properties, (oayays) secret, b replace). The properties are
    // spliced through verbatim (only their extent is walked, with the
    // generic skipper — their variants include a{ss} attribute dicts);
    // the secret struct is rebuilt for the plain upstream session:
    // (upstream session, "" params, plain value, "text/plain").
    let mut r = BodyReader::new(body, le);
    r.skip_value_str("a{sv}")?;
    let props_end = r.pos;
    r.align(8);
    let _sess_in = r.string()?;
    let iv = r.bytearray()?;
    let enc = r.bytearray()?;
    let _ctype = r.string()?;
    let replace = r.u32v()? != 0;
    let (key, up) = {
        let m = shared.dh_sessions.lock().unwrap();
        let s = m.get(child_session)?;
        (s.key, s.upstream_path.clone())
    };
    let plain = aes_cbc_decrypt(&key, &iv, &enc)?;
    shared.masks.lock().unwrap().register(&plain);
    let mut out = body[..props_end].to_vec();
    align_out(&mut out, 8);
    put_string(&mut out, &up, le);
    put_ay(&mut out, &[], le);
    put_ay(&mut out, &plain, le);
    put_string(&mut out, "text/plain", le);
    put_u32(&mut out, replace as u32, le);
    Some(out)
}


fn handle_dh_open(msg: &Message, shared: &Shared, up_write: &UnixStream, up_serial: &mut u32) {
    let hdr = msg.header();
    let child_serial = hdr.primary().serial_num().get();
    let body = body_bytes(msg);
    let le = is_le(msg);
    let mut r = BodyReader::new(&body, le);
    let _alg = r.string();
    let client_pub_bytes = match r.variant() {
        Some(V::Bytes(b)) => b,
        _ => {
            send_err(&hdr, "org.freedesktop.DBus.Error.InvalidArgs", "bad OpenSession input", shared);
            return;
        }
    };
    let p = dh_prime();
    let client_pub = BigUint::from_bytes_be(&client_pub_bytes);
    if client_pub < BigUint::from(2u32) || client_pub > &p - BigUint::from(2u32) {
        send_err(&hdr, "org.freedesktop.DBus.Error.InvalidArgs", "invalid DH public value", shared);
        return;
    }
    let priv_key = BigUint::from_bytes_be(&rand_bytes(128));
    let server_pub = BigUint::from(2u32).modpow(&priv_key, &p);
    let shared_secret = client_pub.modpow(&priv_key, &p);
    let shared_bytes = to_fixed_be(&shared_secret, 128);
    let key_vec = hkdf_sha256(&shared_bytes, 16);
    let mut key = [0u8; 16];
    key.copy_from_slice(&key_vec);
    // Open the upstream plain session.
    *up_serial += 1;
    let up_ser = *up_serial;
    let (tx, rx) = std::sync::mpsc::channel();
    shared.pending.lock().unwrap().insert(up_ser, Pending::DhOpen { tx });
    let mut req_body = Vec::new();
    put_string(&mut req_body, "plain", le);
    put_variant_sig(&mut req_body, "s");
    put_string(&mut req_body, "", le);
    let built = Message::method_call("/org/freedesktop/secrets", "OpenSession")
        .interface("org.freedesktop.Secret.Service")
        .destination("org.freedesktop.secrets")
        .serial(NonZeroU32::new(up_ser).unwrap());
    let out = unsafe { built.build_raw_body(&req_body, "sv", Vec::new()) };
    let Ok(out) = out else {
        send_err(&hdr, "org.freedesktop.DBus.Error.Failed", "session setup failed", shared);
        return;
    };
    let mut w = match up_write.try_clone() {
        Ok(w) => w,
        Err(_) => return,
    };
    if w.write_all(out.data().bytes()).is_err() {
        return;
    }
    let upstream_path = match rx.recv_timeout(std::time::Duration::from_secs(10)) {
        Ok(Ok(p)) => p,
        _ => {
            send_err(&hdr, "org.freedesktop.DBus.Error.Failed", "upstream session failed", shared);
            return;
        }
    };
    let seq = CHILD_UNIQUE_SEQ.fetch_add(1, Ordering::SeqCst);
    let child_session = format!("/org/freedesktop/secrets/session/b{seq}");
    shared.dh_sessions.lock().unwrap().insert(
        child_session.clone(),
        DhSession {
            key,
            upstream_path,
        },
    );
    // Reply (variant ay server_pub, o child_session), signature "vo".
    let mut body_out = Vec::new();
    put_variant_sig(&mut body_out, "ay");
    put_ay(&mut body_out, &to_fixed_be(&server_pub, 128), le);
    put_string(&mut body_out, &child_session, le);
    if let Ok(m) = unsafe {
        Message::method_return(&hdr)
            .destination(shared.child_unique.as_str())
            .serial(shared.next_child_serial())
            .build_raw_body(&body_out, "vo", Vec::new())
    } {
        shared.send_child(&m);
    }
    let _ = child_serial;
}


