// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license
// that can be found in the LICENSE file at the root of the repository.

//! Network and Interface Probing for Termaxal.
//!
//! Automatically detects common VPN overlays (Tailscale, NetBird, WireGuard, ZeroTier, OpenVPN),
//! container bridges (Docker, CNI, LXD), and local network interfaces, scanning for reachable
//! open SSH servers.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use tokio::io::AsyncReadExt;
use tokio::net::TcpStream;
use tokio::time::timeout;

use crate::error::Result;
use crate::now_unix;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct NetworkInterfaceInfo {
    pub name: String,
    pub kind: String,
    pub label: String,
    pub ips: Vec<String>,
    pub is_up: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiscoveredTarget {
    pub host: String,
    pub port: u16,
    pub network_kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interface: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub banner: Option<String>,
    pub latency_ms: u64,
    pub alias_suggestion: String,
    #[serde(default)]
    pub is_ssh: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct ProbeScanParams {
    /// Port to probe (defaults to 22)
    #[serde(default)]
    pub port: Option<u16>,
    /// Per-target connection timeout in milliseconds (default 400ms)
    #[serde(default)]
    pub timeout_ms: Option<u64>,
    /// Specific IPs or subnets to scan in addition to detected interfaces
    #[serde(default)]
    pub custom_targets: Vec<String>,
    /// Whether to scan local subnet range (/24) or just known neighbors/peers
    #[serde(default = "default_true")]
    pub scan_subnet: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProbeScanResult {
    pub interfaces: Vec<NetworkInterfaceInfo>,
    pub discovered_targets: Vec<DiscoveredTarget>,
    pub tailscale_peers_count: usize,
    pub netbird_peers_count: usize,
    pub scanned_hosts_count: usize,
    pub duration_ms: u64,
    pub timestamp: u64,
}

/// Discovers active network interfaces and classifies them.
pub fn detect_interfaces() -> Vec<NetworkInterfaceInfo> {
    let mut iface_map: HashMap<String, (Vec<IpAddr>, bool)> = HashMap::new();

    #[cfg(unix)]
    unsafe {
        let mut ifaddrs_ptr: *mut libc::ifaddrs = std::ptr::null_mut();
        if libc::getifaddrs(&mut ifaddrs_ptr) == 0 && !ifaddrs_ptr.is_null() {
            let mut cur = ifaddrs_ptr;
            while !cur.is_null() {
                let ifa = &*cur;
                if !ifa.ifa_name.is_null() {
                    let name = std::ffi::CStr::from_ptr(ifa.ifa_name)
                        .to_string_lossy()
                        .into_owned();
                    let is_up = (ifa.ifa_flags & (libc::IFF_UP as u32)) != 0;

                    if !ifa.ifa_addr.is_null() {
                        let family = (*ifa.ifa_addr).sa_family as i32;
                        if family == libc::AF_INET {
                            let sa = &*(ifa.ifa_addr as *const libc::sockaddr_in);
                            let ip = Ipv4Addr::from(u32::from_be(sa.sin_addr.s_addr));
                            let entry =
                                iface_map.entry(name).or_insert_with(|| (Vec::new(), is_up));
                            entry.0.push(IpAddr::V4(ip));
                        } else if family == libc::AF_INET6 {
                            let sa = &*(ifa.ifa_addr as *const libc::sockaddr_in6);
                            let ip = std::net::Ipv6Addr::from(sa.sin6_addr.s6_addr);
                            let entry =
                                iface_map.entry(name).or_insert_with(|| (Vec::new(), is_up));
                            entry.0.push(IpAddr::V6(ip));
                        }
                    } else {
                        iface_map.entry(name).or_insert_with(|| (Vec::new(), is_up));
                    }
                }
                cur = ifa.ifa_next;
            }
            libc::freeifaddrs(ifaddrs_ptr);
        }
    }

    #[cfg(windows)]
    windows_interfaces(&mut iface_map);

    // Fallback if empty or unsupported platform
    if iface_map.is_empty() {
        iface_map.insert(
            "lo".into(),
            (vec![IpAddr::V4(Ipv4Addr::new(127, 0, 0, 1))], true),
        );
    }

    let mut result = Vec::new();
    for (name, (ips, is_up)) in iface_map {
        let (kind, label) = classify_interface(&name, &ips);
        result.push(NetworkInterfaceInfo {
            name,
            kind: kind.to_string(),
            label,
            ips: ips.into_iter().map(|ip| ip.to_string()).collect(),
            is_up,
        });
    }

    // Sort: VPNs first, then LAN, then Bridges, then Loopback
    result.sort_by_key(|i| match i.kind.as_str() {
        "tailscale" => 0,
        "netbird" => 1,
        "wireguard" => 2,
        "zerotier" => 3,
        "openvpn" => 4,
        "lan" => 5,
        "bridge" => 6,
        "loopback" => 7,
        _ => 8,
    });

    result
}

/// Windows: adapters by friendly name ("Ethernet", "Wi-Fi", "Tailscale", …)
/// with their unicast addresses and operational state.
#[cfg(windows)]
fn windows_interfaces(iface_map: &mut HashMap<String, (Vec<IpAddr>, bool)>) {
    use windows_sys::Win32::NetworkManagement::IpHelper::{
        GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER, GAA_FLAG_SKIP_MULTICAST,
        GetAdaptersAddresses, IP_ADAPTER_ADDRESSES_LH,
    };
    use windows_sys::Win32::NetworkManagement::Ndis::IfOperStatusUp;
    use windows_sys::Win32::Networking::WinSock::{
        AF_INET, AF_INET6, AF_UNSPEC, SOCKADDR_IN, SOCKADDR_IN6,
    };
    const ERROR_BUFFER_OVERFLOW: u32 = 111;

    let flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
    let mut len: u32 = 16 * 1024;
    let mut buf: Vec<u64>;
    let mut tries = 0;
    loop {
        // u64 backing keeps the adapter structs correctly aligned.
        buf = vec![0u64; (len as usize).div_ceil(8)];
        // SAFETY: `buf` holds `len` bytes; the API writes at most that much.
        let rc = unsafe {
            GetAdaptersAddresses(
                AF_UNSPEC as u32,
                flags,
                std::ptr::null(),
                buf.as_mut_ptr() as *mut IP_ADAPTER_ADDRESSES_LH,
                &mut len,
            )
        };
        if rc == ERROR_BUFFER_OVERFLOW && tries < 3 {
            tries += 1;
            continue;
        }
        if rc != 0 {
            return;
        }
        break;
    }

    // SAFETY: on success `buf` holds a linked list of adapters (and their
    // address lists) that stays valid while `buf` is alive.
    unsafe {
        let mut cur = buf.as_ptr() as *const IP_ADAPTER_ADDRESSES_LH;
        while !cur.is_null() {
            let a = &*cur;
            let name = if a.FriendlyName.is_null() {
                String::from("unknown")
            } else {
                let mut n = 0usize;
                while *a.FriendlyName.add(n) != 0 {
                    n += 1;
                }
                String::from_utf16_lossy(std::slice::from_raw_parts(a.FriendlyName, n))
            };
            let is_up = a.OperStatus == IfOperStatusUp;
            let entry = iface_map.entry(name).or_insert_with(|| (Vec::new(), is_up));
            let mut ua = a.FirstUnicastAddress;
            while !ua.is_null() {
                let sa = (*ua).Address.lpSockaddr;
                if !sa.is_null() {
                    if (*sa).sa_family == AF_INET {
                        let sin = &*(sa as *const SOCKADDR_IN);
                        let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.S_un.S_addr));
                        entry.0.push(IpAddr::V4(ip));
                    } else if (*sa).sa_family == AF_INET6 {
                        let sin6 = &*(sa as *const SOCKADDR_IN6);
                        entry
                            .0
                            .push(IpAddr::V6(std::net::Ipv6Addr::from(sin6.sin6_addr.u.Byte)));
                    }
                }
                ua = (*ua).Next;
            }
            cur = a.Next;
        }
    }
}

/// Classifies interface name and IP into recognized categories.
fn classify_interface(name: &str, ips: &[IpAddr]) -> (&'static str, String) {
    let lower = name.to_lowercase();

    // Check Tailscale
    let is_cgnat = ips.iter().any(|ip| match ip {
        IpAddr::V4(v4) => {
            let oct = v4.octets();
            oct[0] == 100 && (64..=127).contains(&oct[1])
        }
        _ => false,
    });

    if lower.contains("tailscale") || (lower.starts_with("ts") && is_cgnat) {
        return ("tailscale", format!("Tailscale Mesh VPN ({name})"));
    }
    if lower.starts_with("wt") || lower.contains("netbird") {
        return ("netbird", format!("NetBird WireTrustee VPN ({name})"));
    }
    if lower.starts_with("wg") || lower.contains("wireguard") {
        return ("wireguard", format!("WireGuard VPN Tunnel ({name})"));
    }
    if lower.starts_with("zt") || lower.contains("zerotier") {
        return ("zerotier", format!("ZeroTier Mesh Overlay ({name})"));
    }
    if lower.starts_with("tun")
        || lower.starts_with("tap")
        || lower.contains("openvpn")
        || lower.contains("tap-windows")
    {
        return ("openvpn", format!("OpenVPN / TUN Interface ({name})"));
    }
    if lower.starts_with("docker")
        || lower.starts_with("br-")
        || lower.starts_with("cni")
        || lower.starts_with("virbr")
        || lower.starts_with("veth")
        || lower.starts_with("lxd")
        // Windows: Hyper-V / WSL / Docker Desktop virtual switches
        || lower.starts_with("vethernet")
        || lower.contains("hyper-v")
    {
        return (
            "bridge",
            format!("Bridge / Container Virtual Switch ({name})"),
        );
    }
    if lower == "lo" || ips.iter().any(|ip| ip.is_loopback()) {
        return ("loopback", format!("Local Loopback ({name})"));
    }

    ("lan", format!("Local Physical / Wi-Fi Network ({name})"))
}

/// Discovers Tailscale peers via `tailscale status --json` if available.
pub async fn query_tailscale_peers() -> Vec<(String, String, String)> {
    // Returns Vec<(hostname, ip, os)>
    let output = match timeout(
        Duration::from_millis(800),
        crate::proc::tokio_command("tailscale")
            .arg("status")
            .arg("--json")
            .output(),
    )
    .await
    {
        Ok(Ok(o)) if o.status.success() => o.stdout,
        _ => return Vec::new(),
    };

    let val: serde_json::Value = match serde_json::from_slice(&output) {
        Ok(v) => v,
        Err(_) => return Vec::new(),
    };

    let mut peers = Vec::new();
    if let Some(peer_map) = val.get("Peer").and_then(|p| p.as_object()) {
        for (_k, peer_val) in peer_map {
            let online = peer_val
                .get("Online")
                .and_then(|o| o.as_bool())
                .unwrap_or(false);
            if !online {
                continue;
            }
            let host_name = peer_val
                .get("HostName")
                .and_then(|h| h.as_str())
                .unwrap_or("")
                .to_string();
            let os = peer_val
                .get("OS")
                .and_then(|o| o.as_str())
                .unwrap_or("unknown")
                .to_string();

            if let Some(ips) = peer_val.get("TailscaleIPs").and_then(|i| i.as_array())
                && let Some(first_ip) = ips.first().and_then(|ip| ip.as_str())
            {
                peers.push((host_name, first_ip.to_string(), os));
            }
        }
    }

    peers
}

/// Reads Linux ARP table (`/proc/net/arp`) to find known active devices on LAN interfaces.
pub fn get_arp_neighbors() -> Vec<(Ipv4Addr, String)> {
    let mut neighbors = Vec::new();
    if let Ok(content) = std::fs::read_to_string("/proc/net/arp") {
        for line in content.lines().skip(1) {
            let parts: Vec<&str> = line.split_whitespace().collect();
            if parts.len() >= 6
                && let Ok(ip) = parts[0].parse::<Ipv4Addr>()
            {
                let flags = parts[2];
                let dev = parts[5].to_string();
                // flags != "0x0" indicates resolved entry
                if flags != "0x0" && !ip.is_loopback() && !ip.is_multicast() {
                    neighbors.push((ip, dev));
                }
            }
        }
    }
    neighbors
}

/// Runs full network probe scan and checks for open SSH servers.
pub async fn run_probe_scan(params: ProbeScanParams) -> Result<ProbeScanResult> {
    let start_time = Instant::now();
    let port = params.port.unwrap_or(22);
    let timeout_duration = Duration::from_millis(params.timeout_ms.unwrap_or(450));

    let interfaces = detect_interfaces();
    let mut candidate_ips: Vec<(IpAddr, String, String)> = Vec::new(); // (ip, network_kind, interface_name)

    // 1. Check Tailscale peers
    let ts_peers = query_tailscale_peers().await;
    let ts_count = ts_peers.len();
    for (hostname, ip_str, _os) in &ts_peers {
        if let Ok(ip) = ip_str.parse::<IpAddr>() {
            candidate_ips.push((ip, "tailscale".into(), format!("tailscale:{}", hostname)));
        }
    }

    // 2. Add ARP neighbors (LAN active devices)
    let arp_neighbors = get_arp_neighbors();
    for (ip, dev) in arp_neighbors {
        let (kind, _) = classify_interface(&dev, &[IpAddr::V4(ip)]);
        candidate_ips.push((IpAddr::V4(ip), kind.into(), dev));
    }

    // 3. Add local interface IPs themselves and local gateway / small range if scan_subnet is enabled
    for iface in &interfaces {
        if iface.kind == "loopback" {
            // Also test local sshd on 127.0.0.1
            candidate_ips.push((
                IpAddr::V4(Ipv4Addr::new(127, 0, 0, 1)),
                "loopback".into(),
                iface.name.clone(),
            ));
            continue;
        }

        for ip_str in &iface.ips {
            if let Ok(IpAddr::V4(v4)) = ip_str.parse::<IpAddr>()
                && v4.is_private()
            {
                let oct = v4.octets();
                // Add default gateway (x.x.x.1)
                let gateway = Ipv4Addr::new(oct[0], oct[1], oct[2], 1);
                if gateway != v4 {
                    candidate_ips.push((
                        IpAddr::V4(gateway),
                        iface.kind.clone(),
                        iface.name.clone(),
                    ));
                }

                // If subnet scan requested, add sample nearby hosts (e.g. .2 to .20)
                if params.scan_subnet {
                    let sample_limit = 25;
                    for last in 2..=sample_limit {
                        if last != oct[3] {
                            let target_ip = Ipv4Addr::new(oct[0], oct[1], oct[2], last);
                            candidate_ips.push((
                                IpAddr::V4(target_ip),
                                iface.kind.clone(),
                                iface.name.clone(),
                            ));
                        }
                    }
                }
            }
        }
    }

    // 4. Custom targets
    for custom in params.custom_targets {
        if let Ok(ip) = custom.parse::<IpAddr>() {
            candidate_ips.push((ip, "custom".into(), "user-specified".into()));
        }
    }

    // Deduplicate candidate IPs
    let mut seen = std::collections::HashSet::new();
    candidate_ips.retain(|(ip, _, _)| seen.insert(*ip));

    let scanned_hosts_count = candidate_ips.len();

    // 5. Asynchronously probe port with bounded concurrency
    let mut join_set = tokio::task::JoinSet::new();

    for (ip, kind, iface_name) in candidate_ips {
        join_set.spawn(async move {
            let addr = SocketAddr::new(ip, port);
            let probe_start = Instant::now();
            match timeout(timeout_duration, TcpStream::connect(addr)).await {
                Ok(Ok(mut stream)) => {
                    let latency = probe_start.elapsed().as_millis() as u64;

                    // Read SSH identification banner (e.g. "SSH-2.0-OpenSSH_...")
                    let mut buf = [0u8; 256];
                    let banner =
                        match timeout(Duration::from_millis(250), stream.read(&mut buf)).await {
                            Ok(Ok(n)) if n > 0 => {
                                let text = String::from_utf8_lossy(&buf[..n]);
                                text.lines().next().map(|l| l.trim().to_string())
                            }
                            _ => None,
                        };

                    let alias = match kind.as_str() {
                        "tailscale" => iface_name
                            .strip_prefix("tailscale:")
                            .filter(|h| !h.is_empty())
                            .map(|h| h.to_string())
                            .unwrap_or_else(|| format!("ts-{}", ip)),
                        "netbird" => format!("nb-{}", ip),
                        "loopback" => "localhost".into(),
                        _ => format!("host-{}", ip.to_string().replace('.', "-")),
                    };

                    let is_ssh = banner.as_ref().is_some_and(|b| b.starts_with("SSH-"));

                    Some(DiscoveredTarget {
                        host: ip.to_string(),
                        port,
                        network_kind: kind,
                        interface: Some(iface_name),
                        banner,
                        latency_ms: latency,
                        alias_suggestion: alias,
                        is_ssh,
                    })
                }
                _ => None,
            }
        });
    }

    let mut discovered = Vec::new();
    while let Some(res) = join_set.join_next().await {
        if let Ok(Some(target)) = res {
            discovered.push(target);
        }
    }

    // Sort discovered targets by latency
    discovered.sort_by_key(|t| t.latency_ms);

    let duration_ms = start_time.elapsed().as_millis() as u64;

    Ok(ProbeScanResult {
        interfaces,
        discovered_targets: discovered,
        tailscale_peers_count: ts_count,
        netbird_peers_count: 0,
        scanned_hosts_count,
        duration_ms,
        timestamp: now_unix(),
    })
}

/// Describes a target address that belongs to a VPN overlay which is not
/// currently connected on this machine.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct VpnMismatch {
    /// Machine-readable VPN kind: `tailscale`, `netbird`, `wireguard`, `zerotier`, `openvpn`.
    pub vpn_kind: String,
    /// Human-readable VPN name (e.g. `Tailscale / Mesh VPN`).
    pub vpn_name: String,
    /// Target hostname or IP that matched this VPN.
    pub target: String,
    /// Concise explanation of why the connection cannot succeed yet.
    pub reason: String,
    /// Actionable fix for the user.
    pub hint: String,
}

fn is_cgnat_v4(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let o = v4.octets();
            o[0] == 100 && (64..=127).contains(&o[1])
        }
        IpAddr::V6(_) => false,
    }
}

fn is_tailscale_v6(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V6(v6) => {
            // Tailscale ULA prefix: fd7a:115c:a1e0::/48
            let s = v6.segments();
            s[0] == 0xfd7a && s[1] == 0x115c && s[2] == 0xa1e0
        }
        IpAddr::V4(_) => false,
    }
}

fn interface_has_cgnat_or_ts_v6(iface: &NetworkInterfaceInfo) -> bool {
    iface.ips.iter().any(|s| {
        s.parse::<IpAddr>()
            .map(|ip| is_cgnat_v4(ip) || is_tailscale_v6(ip))
            .unwrap_or(false)
    })
}

fn has_connected_vpn(interfaces: &[NetworkInterfaceInfo], kind: &str) -> bool {
    match kind {
        "tailscale" => interfaces
            .iter()
            .any(|i| i.is_up && (i.kind == "tailscale" || interface_has_cgnat_or_ts_v6(i))),
        "netbird" => interfaces
            .iter()
            .any(|i| i.is_up && (i.kind == "netbird" || interface_has_cgnat_or_ts_v6(i))),
        "cgnat_mesh" => interfaces.iter().any(|i| {
            i.is_up
                && (i.kind == "tailscale" || i.kind == "netbird" || interface_has_cgnat_or_ts_v6(i))
        }),
        other => interfaces.iter().any(|i| i.is_up && i.kind == other),
    }
}

/// Checks whether `host` / `resolved_ip` (and optional host `tags`) belongs to a
/// known VPN overlay that is not currently connected among `interfaces`.
///
/// Conservative by design: never flags standard LAN (`192.168.x.x`, `10.x.x.x`,
/// `172.16.x.x`) or public IPs unless explicitly tagged with a VPN kind.
pub fn check_vpn_for_target(
    host: &str,
    resolved_ip: Option<IpAddr>,
    tags: &[String],
    interfaces: &[NetworkInterfaceInfo],
) -> Option<VpnMismatch> {
    let lower_host = host.trim().to_ascii_lowercase();
    let ip = resolved_ip.or_else(|| host.trim().parse::<IpAddr>().ok());

    // 1. Tailscale MagicDNS (*.ts.net) or Tailscale IPv6 ULA (fd7a:115c:a1e0::/48)
    if lower_host.ends_with(".ts.net") || ip.is_some_and(is_tailscale_v6) {
        if !has_connected_vpn(interfaces, "tailscale") {
            return Some(VpnMismatch {
                vpn_kind: "tailscale".into(),
                vpn_name: "Tailscale".into(),
                target: host.to_string(),
                reason: format!("Target '{host}' is a Tailscale address, but Tailscale is not connected."),
                hint: "Connect Tailscale (`tailscale up` or enable it in the Tailscale app) and retry.".into(),
            });
        }
        return None;
    }

    // 2. RFC 6598 CGNAT (100.64.0.0/10) — used by Tailscale & NetBird mesh overlays
    if ip.is_some_and(is_cgnat_v4) {
        if !has_connected_vpn(interfaces, "cgnat_mesh") {
            let prefers_netbird = tags.iter().any(|t| t.eq_ignore_ascii_case("netbird"));
            let (vpn_kind, vpn_name, hint) = if prefers_netbird {
                (
                    "netbird",
                    "NetBird VPN",
                    "Connect NetBird (`netbird up`) and retry.",
                )
            } else {
                (
                    "tailscale",
                    "Tailscale / Mesh VPN",
                    "Connect your Tailscale or NetBird VPN (`tailscale up`) and retry.",
                )
            };
            return Some(VpnMismatch {
                vpn_kind: vpn_kind.into(),
                vpn_name: vpn_name.into(),
                target: host.to_string(),
                reason: format!(
                    "Target '{host}' is in the 100.64.0.0/10 VPN range, but {vpn_name} is not connected."
                ),
                hint: hint.into(),
            });
        }
        return None;
    }

    // 3. Explicit ZeroTier suffix (*.zt)
    if lower_host.ends_with(".zt") {
        if !has_connected_vpn(interfaces, "zerotier") {
            return Some(VpnMismatch {
                vpn_kind: "zerotier".into(),
                vpn_name: "ZeroTier".into(),
                target: host.to_string(),
                reason: format!(
                    "Target '{host}' is a ZeroTier host, but ZeroTier is not connected."
                ),
                hint: "Start ZeroTier and join the network, then retry.".into(),
            });
        }
        return None;
    }

    // 4. Explicit VPN tag from saved Vault host metadata
    for tag in tags {
        let t = tag.trim().to_ascii_lowercase();
        let spec = match t.as_str() {
            "tailscale" => Some((
                "tailscale",
                "Tailscale",
                "Connect Tailscale (`tailscale up`) and retry.",
            )),
            "netbird" => Some((
                "netbird",
                "NetBird VPN",
                "Connect NetBird (`netbird up`) and retry.",
            )),
            "wireguard" | "wg" => Some((
                "wireguard",
                "WireGuard VPN",
                "Bring up your WireGuard tunnel (`wg-quick up ...`) and retry.",
            )),
            "zerotier" | "zt" => Some(("zerotier", "ZeroTier", "Connect ZeroTier and retry.")),
            "openvpn" => Some((
                "openvpn",
                "OpenVPN",
                "Connect your OpenVPN tunnel and retry.",
            )),
            _ => None,
        };
        if let Some((kind, name, hint)) = spec
            && !has_connected_vpn(interfaces, kind)
        {
            return Some(VpnMismatch {
                vpn_kind: kind.into(),
                vpn_name: name.into(),
                target: host.to_string(),
                reason: format!(
                    "Target '{host}' requires {name}, which is not currently connected."
                ),
                hint: hint.into(),
            });
        }
    }

    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn iface(name: &str, kind: &str, ip: &str) -> NetworkInterfaceInfo {
        NetworkInterfaceInfo {
            name: name.into(),
            kind: kind.into(),
            label: name.into(),
            ips: vec![ip.into()],
            is_up: true,
        }
    }

    #[test]
    fn test_interface_detection() {
        let ifaces = detect_interfaces();
        assert!(!ifaces.is_empty());
        let has_loopback = ifaces.iter().any(|i| i.kind == "loopback");
        assert!(has_loopback);
    }

    #[test]
    fn test_vpn_mismatch_detection() {
        let lan_only = vec![
            iface("lo", "loopback", "127.0.0.1"),
            iface("eth0", "lan", "192.168.1.10"),
        ];
        let with_ts = vec![
            iface("lo", "loopback", "127.0.0.1"),
            iface("tailscale0", "tailscale", "100.64.1.2"),
        ];
        let with_wg = vec![
            iface("lo", "loopback", "127.0.0.1"),
            iface("wg0", "wireguard", "10.8.0.2"),
        ];

        // Tailscale IPv4 when disconnected -> detected
        let m = check_vpn_for_target("100.101.219.74", None, &[], &lan_only).unwrap();
        assert_eq!(m.vpn_kind, "tailscale");

        // Tailscale IPv4 when connected -> None
        assert!(check_vpn_for_target("100.101.219.74", None, &[], &with_ts).is_none());

        // Tailscale IPv6 & MagicDNS when disconnected -> detected
        assert_eq!(
            check_vpn_for_target("fd7a:115c:a1e0::1", None, &[], &lan_only)
                .unwrap()
                .vpn_kind,
            "tailscale"
        );
        assert_eq!(
            check_vpn_for_target("devbox.tail1234.ts.net", None, &[], &lan_only)
                .unwrap()
                .vpn_kind,
            "tailscale"
        );

        // Tagged WireGuard host when disconnected vs connected
        let wg_tags = vec!["wireguard".to_string()];
        assert_eq!(
            check_vpn_for_target("10.8.0.1", None, &wg_tags, &lan_only)
                .unwrap()
                .vpn_kind,
            "wireguard"
        );
        assert!(check_vpn_for_target("10.8.0.1", None, &wg_tags, &with_wg).is_none());

        // Normal LAN / public IPs -> never false-positive
        assert!(check_vpn_for_target("192.168.1.50", None, &[], &lan_only).is_none());
        assert!(check_vpn_for_target("8.8.8.8", None, &[], &lan_only).is_none());
    }

    #[tokio::test]
    async fn test_probe_scan_runs() {
        let params = ProbeScanParams {
            port: Some(22),
            timeout_ms: Some(150),
            custom_targets: vec!["127.0.0.1".into()],
            scan_subnet: false,
        };
        let res = run_probe_scan(params).await.unwrap();
        assert!(!res.interfaces.is_empty());
    }

    fn ip(s: &str) -> IpAddr {
        s.parse().unwrap()
    }

    #[test]
    fn classify_interface_by_name_and_address() {
        let none: &[IpAddr] = &[];
        let cases: &[(&str, &[IpAddr], &str)] = &[
            ("tailscale0", none, "tailscale"),
            ("ts0", &[ip("100.100.1.1")], "tailscale"),
            ("wt0", none, "netbird"),
            ("NetBird", none, "netbird"),
            ("wg0", none, "wireguard"),
            ("ztabcdef", none, "zerotier"),
            ("tun0", none, "openvpn"),
            ("tap-windows6", none, "openvpn"),
            ("docker0", none, "bridge"),
            ("br-1234", none, "bridge"),
            ("vEthernet (WSL)", none, "bridge"),
            ("lo", none, "loopback"),
            ("Loopback Pseudo-Interface 1", &[ip("::1")], "loopback"),
            ("eth0", &[ip("192.168.1.2")], "lan"),
            // A "ts" prefix alone is not enough without a CGNAT address.
            ("tsx0", &[ip("192.168.1.2")], "lan"),
        ];
        for (name, ips, want) in cases {
            let (kind, label) = classify_interface(name, ips);
            assert_eq!(kind, *want, "{name}");
            assert!(label.ends_with(&format!("({name})")), "{label}");
        }
    }

    #[test]
    fn cgnat_and_tailscale_ranges() {
        assert!(is_cgnat_v4(ip("100.64.0.0")));
        assert!(is_cgnat_v4(ip("100.127.255.255")));
        assert!(!is_cgnat_v4(ip("100.63.255.255")));
        assert!(!is_cgnat_v4(ip("100.128.0.0")));
        assert!(!is_cgnat_v4(ip("10.0.0.1")));
        assert!(!is_cgnat_v4(ip("fd7a:115c:a1e0::1")));

        assert!(is_tailscale_v6(ip("fd7a:115c:a1e0::1")));
        assert!(is_tailscale_v6(ip("fd7a:115c:a1e0:ffff::1")));
        assert!(!is_tailscale_v6(ip("fd7a:115c:a1e1::1")));
        assert!(!is_tailscale_v6(ip("100.64.0.1")));
    }

    #[test]
    fn connected_vpn_ignores_down_interfaces() {
        let mut ts = iface("tailscale0", "tailscale", "100.64.1.2");
        assert!(has_connected_vpn(std::slice::from_ref(&ts), "tailscale"));
        assert!(has_connected_vpn(std::slice::from_ref(&ts), "cgnat_mesh"));
        // CGNAT address also satisfies netbird (both overlays use 100.64/10).
        assert!(has_connected_vpn(std::slice::from_ref(&ts), "netbird"));
        assert!(!has_connected_vpn(std::slice::from_ref(&ts), "wireguard"));
        ts.is_up = false;
        assert!(!has_connected_vpn(&[ts], "tailscale"));

        let lan = iface("eth0", "lan", "not-an-ip");
        assert!(!has_connected_vpn(&[lan], "cgnat_mesh"));
    }

    #[test]
    fn probe_scan_params_serde_defaults() {
        let p: ProbeScanParams = serde_json::from_str("{}").unwrap();
        assert_eq!(p.port, None);
        assert_eq!(p.timeout_ms, None);
        assert!(p.custom_targets.is_empty());
        assert!(p.scan_subnet, "serde default scans the subnet");
    }
}
