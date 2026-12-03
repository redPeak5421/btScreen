#![deny(unused_must_use)]

//! Lightweight pure-Rust mDNS (`_btscreen._tcp.local.`) discovery client & responder
//! over UDP multicast `224.0.0.251:5353` plus manual `host:port` parsing.
//!
//! All multicast/socket operations degrade gracefully when Windows Firewall or
//! network policy blocks multicast UDP, allowing manual `--connect host:port`
//! operation to continue uninterrupted.

use std::collections::{HashMap, HashSet};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use anyhow::{bail, ensure, Context, Result};
use serde::{Deserialize, Serialize};
use socket2::{Domain, Protocol, SockAddr, Socket, Type};
use tracing::{debug, warn};

use crate::protocol::DEFAULT_LAN_PORT;

/// Standard mDNS IPv4 multicast group (`RFC 6762`).
pub const MDNS_MULTICAST_ADDR: Ipv4Addr = Ipv4Addr::new(224, 0, 0, 251);
/// Standard mDNS UDP port (`RFC 6762`).
pub const MDNS_PORT: u16 = 5353;
/// btScreen Bonjour / mDNS service type.
pub const BTSCREEN_SERVICE_TYPE: &str = "_btscreen._tcp.local.";

const DNS_TYPE_A: u16 = 1;
const DNS_TYPE_PTR: u16 = 12;
const DNS_TYPE_TXT: u16 = 16;
const DNS_TYPE_AAAA: u16 = 28;
const DNS_TYPE_SRV: u16 = 33;
const DNS_CLASS_IN: u16 = 1;

/// A btScreen peer discovered via mDNS or parsed from user configuration.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiscoveredHost {
    pub instance_name: String,
    pub host: String,
    pub port: u16,
    pub ip: Option<IpAddr>,
    pub txt: HashMap<String, String>,
}

impl DiscoveredHost {
    /// Returns the preferred dialable `host:port` string (preferring resolved IP when present).
    pub fn connect_target(&self) -> (String, u16) {
        let host = match self.ip {
            Some(ip) => ip.to_string(),
            None => self.host.clone(),
        };
        (host, self.port)
    }

    /// Formats the dialable endpoint as `ip:port` (bracketed for IPv6).
    pub fn socket_addr_string(&self) -> String {
        let (host, port) = self.connect_target();
        if host.contains(':') && !host.starts_with('[') {
            format!("[{host}]:{port}")
        } else {
            format!("{host}:{port}")
        }
    }
}

/// Parses a user-provided endpoint (`host:port`, `host`, `[ipv6]:port`, or bare `ipv6`)
/// into `(host, port)`, defaulting to `DEFAULT_LAN_PORT` (58221) when the port is omitted.
pub fn parse_host_port(input: &str) -> Result<(String, u16)> {
    let trimmed = input.trim();
    ensure!(!trimmed.is_empty(), "host endpoint cannot be empty");
    ensure!(
        !trimmed.chars().any(char::is_whitespace),
        "host endpoint '{trimmed}' must not contain whitespace"
    );

    if let Some(rest) = trimmed.strip_prefix('[') {
        let Some(end_bracket) = rest.find(']') else {
            bail!("missing closing ']' in IPv6 endpoint '{trimmed}'");
        };
        let host = &rest[..end_bracket];
        ensure!(!host.is_empty(), "empty host inside brackets in '{trimmed}'");
        let after = &rest[end_bracket + 1..];
        if after.is_empty() {
            return Ok((host.to_string(), DEFAULT_LAN_PORT));
        }
        let Some(port_str) = after.strip_prefix(':') else {
            bail!("unexpected trailing characters after ']' in '{trimmed}'");
        };
        let port = parse_valid_port(port_str, trimmed)?;
        return Ok((host.to_string(), port));
    }

    let colon_count = trimmed.bytes().filter(|&b| b == b':').count();
    match colon_count {
        0 => Ok((trimmed.to_string(), DEFAULT_LAN_PORT)),
        1 => {
            let (host, port_str) = trimmed
                .split_once(':')
                .expect("checked exactly one colon");
            ensure!(!host.is_empty(), "missing host before ':' in '{trimmed}'");
            let port = parse_valid_port(port_str, trimmed)?;
            Ok((host.to_string(), port))
        }
        _ => {
            // Bare IPv6 address without port (e.g. "::1" or "fe80::1")
            let _: Ipv6Addr = trimmed
                .parse()
                .with_context(|| format!("invalid host:port or IPv6 literal '{trimmed}'"))?;
            Ok((trimmed.to_string(), DEFAULT_LAN_PORT))
        }
    }
}

fn parse_valid_port(port_str: &str, original: &str) -> Result<u16> {
    let port: u16 = port_str
        .parse()
        .with_context(|| format!("invalid port '{port_str}' in '{original}'"))?;
    ensure!(port > 0, "port must be in range 1..=65535 in '{original}'");
    Ok(port)
}

/// Builds a standard mDNS PTR query packet for `service_type` (e.g. `_btscreen._tcp.local.`).
pub fn build_ptr_query(service_type: &str) -> Vec<u8> {
    let mut pkt = Vec::with_capacity(64);
    // Header: ID=0, Flags=0 (standard query), QDCOUNT=1, AN=0, NS=0, AR=0
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0x0000u16.to_be_bytes());
    pkt.extend_from_slice(&1u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());

    encode_dns_name(service_type, &mut pkt);
    pkt.extend_from_slice(&DNS_TYPE_PTR.to_be_bytes());
    pkt.extend_from_slice(&DNS_CLASS_IN.to_be_bytes());
    pkt
}

/// Builds a self-contained mDNS response announcing PTR + SRV + TXT + A records.
pub fn build_service_announcement(
    instance_label: &str,
    service_type: &str,
    hostname: &str,
    ip: Ipv4Addr,
    port: u16,
    txt_entries: &[(&str, &str)],
    ttl: u32,
) -> Vec<u8> {
    let clean_service = service_type.trim_end_matches('.');
    let clean_host = hostname.trim_end_matches('.');
    let full_instance = format!("{}.{}", instance_label.trim_end_matches('.'), clean_service);

    let mut pkt = Vec::with_capacity(256);
    // Header: ID=0, Flags=0x8400 (QR=1, AA=1), QDCOUNT=0, ANCOUNT=4, NS=0, AR=0
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0x8400u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&4u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());

    // 1. PTR: _btscreen._tcp.local -> <instance>._btscreen._tcp.local
    let mut ptr_rdata = Vec::new();
    encode_dns_name(&full_instance, &mut ptr_rdata);
    push_rr(&mut pkt, clean_service, DNS_TYPE_PTR, DNS_CLASS_IN, ttl, &ptr_rdata);

    // 2. SRV: <instance>._btscreen._tcp.local -> priority=0, weight=0, port, target=hostname
    let mut srv_rdata = Vec::new();
    srv_rdata.extend_from_slice(&0u16.to_be_bytes()); // priority
    srv_rdata.extend_from_slice(&0u16.to_be_bytes()); // weight
    srv_rdata.extend_from_slice(&port.to_be_bytes());
    encode_dns_name(clean_host, &mut srv_rdata);
    push_rr(&mut pkt, &full_instance, DNS_TYPE_SRV, DNS_CLASS_IN | 0x8000, ttl, &srv_rdata);

    // 3. TXT: <instance>._btscreen._tcp.local -> key=value pairs
    let mut txt_rdata = Vec::new();
    if txt_entries.is_empty() {
        txt_rdata.push(0);
    } else {
        for (k, v) in txt_entries {
            let entry = if v.is_empty() {
                (*k).to_string()
            } else {
                format!("{k}={v}")
            };
            let bytes = entry.as_bytes();
            let len = bytes.len().min(255);
            txt_rdata.push(len as u8);
            txt_rdata.extend_from_slice(&bytes[..len]);
        }
    }
    push_rr(&mut pkt, &full_instance, DNS_TYPE_TXT, DNS_CLASS_IN | 0x8000, ttl, &txt_rdata);

    // 4. A: hostname -> IPv4
    push_rr(&mut pkt, clean_host, DNS_TYPE_A, DNS_CLASS_IN | 0x8000, ttl, &ip.octets());

    pkt
}

/// Checks whether a raw mDNS packet is a query asking for `service_type` (PTR or ANY).
pub fn is_service_ptr_query(packet: &[u8], service_type: &str) -> bool {
    if packet.len() < 12 {
        return false;
    }
    let flags = u16::from_be_bytes([packet[2], packet[3]]);
    if (flags & 0x8000) != 0 {
        return false; // Response, not a query
    }
    let qdcount = u16::from_be_bytes([packet[4], packet[5]]) as usize;
    let target = normalize_dns_name(service_type);
    let mut offset = 12;
    for _ in 0..qdcount {
        let Some((name, next)) = decode_dns_name(packet, offset) else {
            return false;
        };
        if next + 4 > packet.len() {
            return false;
        }
        let qtype = u16::from_be_bytes([packet[next], packet[next + 1]]);
        offset = next + 4;
        if normalize_dns_name(&name) == target && (qtype == DNS_TYPE_PTR || qtype == 255) {
            return true;
        }
    }
    false
}

/// Parses an mDNS response packet and extracts all advertised `_btscreen._tcp.local.` hosts.
pub fn parse_mdns_response(
    packet: &[u8],
    fallback_source_ip: Option<IpAddr>,
) -> Vec<DiscoveredHost> {
    if packet.len() < 12 {
        return Vec::new();
    }
    let flags = u16::from_be_bytes([packet[2], packet[3]]);
    if (flags & 0x8000) == 0 {
        return Vec::new(); // Not a DNS response
    }

    let qdcount = u16::from_be_bytes([packet[4], packet[5]]) as usize;
    let ancount = u16::from_be_bytes([packet[6], packet[7]]) as usize;
    let nscount = u16::from_be_bytes([packet[8], packet[9]]) as usize;
    let arcount = u16::from_be_bytes([packet[10], packet[11]]) as usize;

    let mut offset = 12;
    for _ in 0..qdcount {
        let Some((_, next)) = decode_dns_name(packet, offset) else {
            return Vec::new();
        };
        if next + 4 > packet.len() {
            return Vec::new();
        }
        offset = next + 4;
    }

    let service_norm = normalize_dns_name(BTSCREEN_SERVICE_TYPE);
    let service_suffix = format!(".{service_norm}");

    let mut ptr_instances: HashSet<String> = HashSet::new();
    let mut srv_records: HashMap<String, (String, u16, String)> = HashMap::new();
    let mut txt_records: HashMap<String, HashMap<String, String>> = HashMap::new();
    let mut a_records: HashMap<String, IpAddr> = HashMap::new();

    let total_rrs = ancount.saturating_add(nscount).saturating_add(arcount);
    for _ in 0..total_rrs {
        let Some((rr_name, next)) = decode_dns_name(packet, offset) else {
            break;
        };
        if next + 10 > packet.len() {
            break;
        }
        let rtype = u16::from_be_bytes([packet[next], packet[next + 1]]);
        let rdlength = u16::from_be_bytes([packet[next + 8], packet[next + 9]]) as usize;
        let rdata_start = next + 10;
        let rdata_end = rdata_start.saturating_add(rdlength);
        if rdata_end > packet.len() {
            break;
        }
        let rdata = &packet[rdata_start..rdata_end];
        let rr_norm = normalize_dns_name(&rr_name);

        match rtype {
            DNS_TYPE_PTR => {
                if rr_norm == service_norm {
                    if let Some((target, _)) = decode_dns_name(packet, rdata_start) {
                        ptr_instances.insert(normalize_dns_name(&target));
                    }
                }
            }
            DNS_TYPE_SRV => {
                if rdata.len() >= 6 {
                    let port = u16::from_be_bytes([rdata[4], rdata[5]]);
                    if let Some((target, _)) = decode_dns_name(packet, rdata_start + 6) {
                        srv_records.insert(rr_norm, (rr_name, port, target));
                    }
                }
            }
            DNS_TYPE_TXT => {
                let txt = parse_txt_rdata(rdata);
                txt_records.insert(rr_norm, txt);
            }
            DNS_TYPE_A => {
                if rdata.len() == 4 {
                    let ip = IpAddr::V4(Ipv4Addr::new(rdata[0], rdata[1], rdata[2], rdata[3]));
                    a_records.insert(rr_norm, ip);
                }
            }
            DNS_TYPE_AAAA => {
                if rdata.len() == 16 {
                    let mut octets = [0u8; 16];
                    octets.copy_from_slice(rdata);
                    a_records
                        .entry(rr_norm)
                        .or_insert_with(|| IpAddr::V6(Ipv6Addr::from(octets)));
                }
            }
            _ => {}
        }

        offset = rdata_end;
    }

    let mut results = Vec::new();
    for (norm_instance, (orig_name, port, target_host)) in srv_records {
        if !ptr_instances.contains(&norm_instance) && !norm_instance.ends_with(&service_suffix) {
            continue;
        }
        let target_norm = normalize_dns_name(&target_host);
        let ip = a_records.get(&target_norm).copied().or(fallback_source_ip);
        let txt = txt_records.remove(&norm_instance).unwrap_or_default();
        let trimmed_orig = orig_name.trim_end_matches('.');
        let trimmed_lower = trimmed_orig.to_ascii_lowercase();
        let display_instance = if trimmed_lower.ends_with(&service_suffix) {
            trimmed_orig[..trimmed_orig.len() - service_suffix.len()].to_string()
        } else {
            trimmed_orig.to_string()
        };

        results.push(DiscoveredHost {
            instance_name: display_instance,
            host: target_host.trim_end_matches('.').to_string(),
            port,
            ip,
            txt,
        });
    }

    results
}

/// Actively queries `_btscreen._tcp.local.` over mDNS multicast `224.0.0.251:5353`
/// for up to `timeout`, returning deduplicated discovered hosts.
///
/// Gracefully returns an empty list (logging a warning) if multicast UDP is unavailable
/// or blocked by Windows Firewall.
pub fn discover_hosts(timeout: Duration) -> Vec<DiscoveredHost> {
    let socket = match open_mdns_socket(true).or_else(|_| open_mdns_socket(false)) {
        Ok(sock) => sock,
        Err(err) => {
            warn!("mDNS discovery socket unavailable (falling back to manual connect): {err}");
            return Vec::new();
        }
    };

    if let Err(err) = socket.set_read_timeout(Some(Duration::from_millis(150))) {
        warn!("failed to configure mDNS socket timeout: {err}");
        return Vec::new();
    }

    let query = build_ptr_query(BTSCREEN_SERVICE_TYPE);
    let mcast_dest = SocketAddr::V4(SocketAddrV4::new(MDNS_MULTICAST_ADDR, MDNS_PORT));

    if let Err(err) = socket.send_to(&query, mcast_dest) {
        warn!("mDNS query send failed (firewall or multicast blocked): {err}");
        return Vec::new();
    }

    let deadline = Instant::now() + timeout;
    let resend_at = Instant::now() + timeout / 2;
    let mut resent = false;
    let mut seen: HashMap<(String, u16), DiscoveredHost> = HashMap::new();
    let mut buf = [0u8; 4096];

    while Instant::now() < deadline {
        if !resent && Instant::now() >= resend_at {
            let _ = socket.send_to(&query, mcast_dest);
            resent = true;
        }
        match socket.recv_from(&mut buf) {
            Ok((len, src)) => {
                for host in parse_mdns_response(&buf[..len], Some(src.ip())) {
                    let key = (host.instance_name.to_ascii_lowercase(), host.port);
                    seen.entry(key).or_insert(host);
                }
            }
            Err(err)
                if err.kind() == std::io::ErrorKind::WouldBlock
                    || err.kind() == std::io::ErrorKind::TimedOut => {}
            Err(err) => {
                debug!("mDNS receive stopped: {err}");
                break;
            }
        }
    }

    let mut hosts: Vec<DiscoveredHost> = seen.into_values().collect();
    hosts.sort_by(|a, b| a.instance_name.cmp(&b.instance_name).then(a.port.cmp(&b.port)));
    hosts
}

/// Handle to a running background mDNS responder thread.
pub struct MdnsResponderHandle {
    stop: Arc<AtomicBool>,
    join: Option<JoinHandle<()>>,
}

impl MdnsResponderHandle {
    /// Signals the background mDNS responder to exit and waits for its thread to finish.
    pub fn stop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(handle) = self.join.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for MdnsResponderHandle {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Starts a lightweight background mDNS responder advertising `_btscreen._tcp.local.`
/// on `224.0.0.251:5353`.
pub fn start_mdns_responder(
    instance_label: String,
    port: u16,
    txt_entries: Vec<(String, String)>,
) -> Result<MdnsResponderHandle> {
    let socket = open_mdns_socket(true).context("bind mDNS multicast responder socket")?;
    socket
        .set_read_timeout(Some(Duration::from_millis(250)))
        .context("set mDNS responder read timeout")?;

    let stop = Arc::new(AtomicBool::new(false));
    let stop_worker = Arc::clone(&stop);

    let hostname = std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| "btscreen-host".to_string());
    let mdns_hostname = format!("{}.local.", hostname.trim_end_matches(".local"));
    let ip = detect_local_ipv4();

    let join = thread::Builder::new()
        .name("btscreen-mdns-responder".to_string())
        .spawn(move || {
            let txt_refs: Vec<(&str, &str)> = txt_entries
                .iter()
                .map(|(k, v)| (k.as_str(), v.as_str()))
                .collect();
            let announcement = build_service_announcement(
                &instance_label,
                BTSCREEN_SERVICE_TYPE,
                &mdns_hostname,
                ip,
                port,
                &txt_refs,
                120,
            );
            let mcast_dest = SocketAddr::V4(SocketAddrV4::new(MDNS_MULTICAST_ADDR, MDNS_PORT));

            // Send unsolicited startup announcement.
            let _ = socket.send_to(&announcement, mcast_dest);

            let mut buf = [0u8; 2048];
            while !stop_worker.load(Ordering::SeqCst) {
                match socket.recv_from(&mut buf) {
                    Ok((len, _src)) => {
                        if is_service_ptr_query(&buf[..len], BTSCREEN_SERVICE_TYPE) {
                            let _ = socket.send_to(&announcement, mcast_dest);
                        }
                    }
                    Err(err)
                        if err.kind() == std::io::ErrorKind::WouldBlock
                            || err.kind() == std::io::ErrorKind::TimedOut => {}
                    Err(err) => {
                        debug!("mDNS responder loop exiting: {err}");
                        break;
                    }
                }
            }
        })
        .context("spawn mDNS responder thread")?;

    Ok(MdnsResponderHandle {
        stop,
        join: Some(join),
    })
}

fn open_mdns_socket(bind_mdns_port: bool) -> Result<UdpSocket> {
    let socket = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))
        .context("create UDP socket")?;
    socket
        .set_reuse_address(true)
        .context("set SO_REUSEADDR")?;

    let bind_port = if bind_mdns_port { MDNS_PORT } else { 0 };
    let bind_addr = SockAddr::from(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, bind_port));
    socket
        .bind(&bind_addr)
        .with_context(|| format!("bind UDP 0.0.0.0:{bind_port}"))?;

    if bind_mdns_port {
        socket
            .join_multicast_v4(&MDNS_MULTICAST_ADDR, &Ipv4Addr::UNSPECIFIED)
            .context("join mDNS multicast group 224.0.0.251")?;
        let _ = socket.set_multicast_loop_v4(true);
        let _ = socket.set_multicast_ttl_v4(255);
    }

    Ok(socket.into())
}

fn detect_local_ipv4() -> Ipv4Addr {
    if let Ok(sock) = UdpSocket::bind("0.0.0.0:0") {
        if sock.connect("8.8.8.8:80").is_ok() {
            if let Ok(SocketAddr::V4(local)) = sock.local_addr() {
                if !local.ip().is_unspecified() {
                    return *local.ip();
                }
            }
        }
    }
    Ipv4Addr::LOCALHOST
}

fn normalize_dns_name(name: &str) -> String {
    name.trim_end_matches('.').to_ascii_lowercase()
}

fn encode_dns_name(name: &str, out: &mut Vec<u8>) {
    for label in name.trim_end_matches('.').split('.') {
        if label.is_empty() {
            continue;
        }
        let bytes = label.as_bytes();
        let len = bytes.len().min(63);
        out.push(len as u8);
        out.extend_from_slice(&bytes[..len]);
    }
    out.push(0);
}

fn push_rr(out: &mut Vec<u8>, name: &str, rtype: u16, rclass: u16, ttl: u32, rdata: &[u8]) {
    encode_dns_name(name, out);
    out.extend_from_slice(&rtype.to_be_bytes());
    out.extend_from_slice(&rclass.to_be_bytes());
    out.extend_from_slice(&ttl.to_be_bytes());
    out.extend_from_slice(&(rdata.len() as u16).to_be_bytes());
    out.extend_from_slice(rdata);
}

fn decode_dns_name(packet: &[u8], start_offset: usize) -> Option<(String, usize)> {
    let mut labels: Vec<String> = Vec::new();
    let mut cursor = start_offset;
    let mut next_offset: Option<usize> = None;
    let mut jumps = 0usize;

    loop {
        if cursor >= packet.len() {
            return None;
        }
        let len = packet[cursor];
        if len == 0 {
            let end = next_offset.unwrap_or(cursor + 1);
            return Some((labels.join("."), end));
        }
        if (len & 0xC0) == 0xC0 {
            if cursor + 1 >= packet.len() || jumps >= 16 {
                return None;
            }
            let ptr = (((len & 0x3F) as usize) << 8) | (packet[cursor + 1] as usize);
            if next_offset.is_none() {
                next_offset = Some(cursor + 2);
            }
            cursor = ptr;
            jumps += 1;
            continue;
        }
        if (len & 0xC0) != 0 {
            return None;
        }
        let label_len = len as usize;
        let label_start = cursor + 1;
        let label_end = label_start.checked_add(label_len)?;
        if label_end > packet.len() {
            return None;
        }
        labels.push(String::from_utf8_lossy(&packet[label_start..label_end]).into_owned());
        cursor = label_end;
    }
}

fn parse_txt_rdata(rdata: &[u8]) -> HashMap<String, String> {
    let mut map = HashMap::new();
    let mut idx = 0;
    while idx < rdata.len() {
        let len = rdata[idx] as usize;
        idx += 1;
        if idx + len > rdata.len() {
            break;
        }
        if len > 0 {
            let entry = String::from_utf8_lossy(&rdata[idx..idx + len]);
            if let Some((k, v)) = entry.split_once('=') {
                map.insert(k.to_string(), v.to_string());
            } else {
                map.insert(entry.into_owned(), String::new());
            }
        }
        idx += len;
    }
    map
}
