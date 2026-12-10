// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::sync::SyncSession;
use crate::sync::crypto::{
    ID_SIZE, KEY_SIZE, lan_ack, lan_discovery_tag, lan_key, lan_window, random_bytes,
};
use crate::sync::notices::Notice;
use crate::sync::now_unix_seconds;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::Deserialize;
use std::collections::{HashMap, VecDeque};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Semaphore, mpsc, oneshot};
use tokio::task::JoinSet;
use zbus::Connection;
use zbus::zvariant::OwnedObjectPath;

const SERVICE_TYPE: &str = "_yank._tcp";
const INSTANCE_PREFIX: &str = "Yank";
const INSTANCE_SUFFIX_BYTES: usize = 3;
const TXT_VERSION: &[u8] = b"v=1";
const TXT_TAG_KEY: &str = "t=";
const AVAHI_BUS: &str = "org.freedesktop.Avahi";
const AVAHI_SERVER_PATH: &str = "/";
const AVAHI_SERVER: &str = "org.freedesktop.Avahi.Server";
const AVAHI_ENTRY_GROUP: &str = "org.freedesktop.Avahi.EntryGroup";
const AVAHI_ANY_INTERFACE: i32 = -1;
const AVAHI_PROTOCOL_IPV4: i32 = 0;
const AVAHI_NO_FLAGS: u32 = 0;
const AVAHI_ANY_DOMAIN: &str = "";
const AVAHI_OWN_HOST: &str = "";
const AVAHI_STATE_COLLISION: i32 = 3;
const FRAME_VERSION: u8 = 1;
const LENGTH_PREFIX_BYTES: usize = 4;
const MAX_FRAME_BYTES: usize = 65_536;
const FRAME_READ_TIMEOUT: Duration = Duration::from_secs(2);
const VERDICT_TIMEOUT: Duration = Duration::from_millis(1_000);
const MAX_OPEN_CONNECTIONS: usize = 4;
const MAX_FRAMES_PER_MINUTE: usize = 30;
const MAX_TRACKED_SOURCES: usize = 256;
const RATE_WINDOW: Duration = Duration::from_secs(60);
const TAG_CHECK_INTERVAL: Duration = Duration::from_secs(30);
const STATE_CHECK_INTERVAL: Duration = Duration::from_secs(5);
const ACCEPT_RETRY_DELAY: Duration = Duration::from_secs(1);

pub struct Arrival {
    pub notice: Notice,
    pub verdict: oneshot::Sender<bool>,
}

pub struct Service {
    task: tokio::task::JoinHandle<()>,
}

impl Service {
    pub fn start(runtime: &tokio::runtime::Runtime, session: SyncSession) -> (Self, mpsc::UnboundedReceiver<Arrival>) {
        let (arrivals, receiver) = mpsc::unbounded_channel();
        let task = runtime.spawn(async move {
            if let Err(message) = run(session, arrivals).await {
                eprintln!("yank: typing from a phone over the home network is off: {message}");
            }
        });
        (Self { task }, receiver)
    }
}

impl Drop for Service {
    fn drop(&mut self) {
        self.task.abort();
    }
}

#[derive(Deserialize)]
struct Frame {
    v: u8,
    id: String,
    salt: String,
    ciphertext: String,
}

struct Shared {
    session: SyncSession,
    key: [u8; KEY_SIZE],
    arrivals: mpsc::UnboundedSender<Arrival>,
    recent: Mutex<HashMap<IpAddr, VecDeque<Instant>>>,
    slots: Arc<Semaphore>,
}

impl Shared {
    fn allow(&self, source: IpAddr) -> bool {
        let mut seen = self.recent.lock().unwrap_or_else(PoisonError::into_inner);
        let now = Instant::now();
        seen.retain(|_, times| {
            while times.front().is_some_and(|at| now.duration_since(*at) >= RATE_WINDOW) {
                times.pop_front();
            }
            !times.is_empty()
        });
        if !seen.contains_key(&source) && seen.len() >= MAX_TRACKED_SOURCES {
            return false;
        }
        let times = seen.entry(source).or_default();
        if times.len() >= MAX_FRAMES_PER_MINUTE {
            return false;
        }
        times.push_back(now);
        true
    }

    async fn accept(&self, frame: Frame) -> Result<[u8; KEY_SIZE], &'static str> {
        if frame.v != FRAME_VERSION {
            return Err("an unknown version");
        }
        let id: [u8; ID_SIZE] = hex::decode(&frame.id)
            .ok()
            .and_then(|bytes| bytes.try_into().ok())
            .ok_or("a bad record id")?;
        let notice = self
            .session
            .open_notice(&hex::encode(id), &frame.salt, &frame.ciphertext)
            .map_err(|reason| {
                eprintln!("yank: a frame from the home network could not be opened: {reason}");
                "a frame that could not be opened"
            })?;
        let (verdict, answer) = oneshot::channel();
        self.arrivals.send(Arrival { notice, verdict }).map_err(|_| "typing was turned off")?;
        match tokio::time::timeout(VERDICT_TIMEOUT, answer).await {
            Ok(Ok(true)) => lan_ack(&self.key, &id).map_err(|_| "no reply could be made"),
            _ => Err("a notice that was not accepted"),
        }
    }
}

struct Advertisement {
    connection: Connection,
    group: OwnedObjectPath,
    port: u16,
    name: String,
    window: u64,
}

impl Advertisement {
    async fn publish(port: u16, key: &[u8; KEY_SIZE]) -> Result<Self, String> {
        let connection = Connection::system()
            .await
            .map_err(|err| format!("the system bus is not reachable: {err}"))?;
        let reply = connection
            .call_method(Some(AVAHI_BUS), AVAHI_SERVER_PATH, Some(AVAHI_SERVER), "EntryGroupNew", &())
            .await
            .map_err(|err| format!("Avahi did not answer: {err}"))?;
        let group: OwnedObjectPath = reply
            .body()
            .deserialize()
            .map_err(|err| format!("Avahi gave an unexpected answer: {err}"))?;
        let mut advertisement = Self { connection, group, port, name: String::new(), window: 0 };
        advertisement.add_service(key).await?;
        Ok(advertisement)
    }

    async fn add_service(&mut self, key: &[u8; KEY_SIZE]) -> Result<(), String> {
        let name = format!("{INSTANCE_PREFIX}{}", hex::encode(random_bytes::<INSTANCE_SUFFIX_BYTES>()));
        let window = lan_window(now_unix_seconds());
        let txt = txt_records(key, window)?;
        self.connection
            .call_method(
                Some(AVAHI_BUS),
                self.group.as_str(),
                Some(AVAHI_ENTRY_GROUP),
                "AddService",
                &(
                    AVAHI_ANY_INTERFACE,
                    AVAHI_PROTOCOL_IPV4,
                    AVAHI_NO_FLAGS,
                    name.as_str(),
                    SERVICE_TYPE,
                    AVAHI_ANY_DOMAIN,
                    AVAHI_OWN_HOST,
                    self.port,
                    txt,
                ),
            )
            .await
            .map_err(|err| format!("Avahi did not take the service: {err}"))?;
        self.connection
            .call_method(Some(AVAHI_BUS), self.group.as_str(), Some(AVAHI_ENTRY_GROUP), "Commit", &())
            .await
            .map_err(|err| format!("Avahi did not publish the service: {err}"))?;
        self.name = name;
        self.window = window;
        Ok(())
    }

    async fn recover_from_collision(&mut self, key: &[u8; KEY_SIZE]) -> Result<(), String> {
        let reply = self
            .connection
            .call_method(Some(AVAHI_BUS), self.group.as_str(), Some(AVAHI_ENTRY_GROUP), "GetState", &())
            .await
            .map_err(|err| format!("Avahi did not give the state of the service: {err}"))?;
        let state: i32 = reply
            .body()
            .deserialize()
            .map_err(|err| format!("Avahi gave an unexpected state: {err}"))?;
        if state != AVAHI_STATE_COLLISION {
            return Ok(());
        }
        self.connection
            .call_method(Some(AVAHI_BUS), self.group.as_str(), Some(AVAHI_ENTRY_GROUP), "Reset", &())
            .await
            .map_err(|err| format!("Avahi did not clear the service: {err}"))?;
        self.add_service(key).await
    }

    async fn refresh(&mut self, key: &[u8; KEY_SIZE]) -> Result<(), String> {
        let window = lan_window(now_unix_seconds());
        if window == self.window {
            return Ok(());
        }
        let txt = txt_records(key, window)?;
        self.connection
            .call_method(
                Some(AVAHI_BUS),
                self.group.as_str(),
                Some(AVAHI_ENTRY_GROUP),
                "UpdateServiceTxt",
                &(
                    AVAHI_ANY_INTERFACE,
                    AVAHI_PROTOCOL_IPV4,
                    AVAHI_NO_FLAGS,
                    self.name.as_str(),
                    SERVICE_TYPE,
                    AVAHI_ANY_DOMAIN,
                    txt,
                ),
            )
            .await
            .map_err(|err| format!("Avahi did not update the service: {err}"))?;
        self.window = window;
        Ok(())
    }
}

fn txt_records(key: &[u8; KEY_SIZE], window: u64) -> Result<Vec<Vec<u8>>, String> {
    let tag = lan_discovery_tag(key, window).map_err(|err| err.to_string())?;
    Ok(vec![
        TXT_VERSION.to_vec(),
        format!("{TXT_TAG_KEY}{}", URL_SAFE_NO_PAD.encode(tag)).into_bytes(),
    ])
}

fn is_local(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(v4) => {
            let peer = u32::from(v4);
            v4.is_link_local()
                || local_subnets()
                    .into_iter()
                    .any(|(local, mask)| mask != 0 && peer & mask == local & mask)
        }
        IpAddr::V6(_) => false,
    }
}

/// The address and netmask of every IPv4 interface of this computer, each as a number.
fn local_subnets() -> Vec<(u32, u32)> {
    let mut list: *mut libc::ifaddrs = std::ptr::null_mut();
    if unsafe { libc::getifaddrs(&mut list) } != 0 {
        eprintln!("yank: could not read the network interfaces: {}", std::io::Error::last_os_error());
        return Vec::new();
    }
    let mut subnets = Vec::new();
    let mut cursor = list;
    while !cursor.is_null() {
        let entry = unsafe { &*cursor };
        if let Some(subnet) = subnet_of(entry) {
            subnets.push(subnet);
        }
        cursor = entry.ifa_next;
    }
    unsafe { libc::freeifaddrs(list) };
    subnets
}

fn subnet_of(entry: &libc::ifaddrs) -> Option<(u32, u32)> {
    if entry.ifa_addr.is_null() || entry.ifa_netmask.is_null() {
        return None;
    }
    if i32::from(unsafe { (*entry.ifa_addr).sa_family }) != libc::AF_INET {
        return None;
    }
    let address = unsafe { *entry.ifa_addr.cast::<libc::sockaddr_in>() };
    let mask = unsafe { *entry.ifa_netmask.cast::<libc::sockaddr_in>() };
    Some((u32::from_be(address.sin_addr.s_addr), u32::from_be(mask.sin_addr.s_addr)))
}

async fn run(session: SyncSession, arrivals: mpsc::UnboundedSender<Arrival>) -> Result<(), String> {
    let key = lan_key(&session.keys.data_key, &session.device_id).map_err(|err| err.to_string())?;
    let listener = TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0))
        .await
        .map_err(|err| format!("could not listen: {err}"))?;
    let port = listener
        .local_addr()
        .map_err(|err| format!("could not read the port: {err}"))?
        .port();
    let mut advertisement = Advertisement::publish(port, &key).await?;
    let shared = Arc::new(Shared {
        session,
        key,
        arrivals,
        recent: Mutex::new(HashMap::new()),
        slots: Arc::new(Semaphore::new(MAX_OPEN_CONNECTIONS)),
    });
    let mut connections = JoinSet::new();
    let mut tag_check = tokio::time::interval(TAG_CHECK_INTERVAL);
    let mut state_check = tokio::time::interval(STATE_CHECK_INTERVAL);
    loop {
        tokio::select! {
            accepted = listener.accept() => match accepted {
                Ok((stream, peer)) => admit(&shared, &mut connections, stream, peer),
                Err(err) => {
                    eprintln!("yank: could not accept a connection from the home network: {err}");
                    tokio::time::sleep(ACCEPT_RETRY_DELAY).await;
                }
            },
            _ = state_check.tick() => {
                if let Err(message) = advertisement.recover_from_collision(&shared.key).await {
                    eprintln!("yank: could not publish the service again on the home network: {message}");
                }
            }
            _ = tag_check.tick() => {
                if let Err(message) = advertisement.refresh(&shared.key).await {
                    eprintln!("yank: could not refresh the home network advertisement: {message}");
                }
            }
        }
    }
}

fn admit(shared: &Arc<Shared>, connections: &mut JoinSet<()>, stream: TcpStream, peer: SocketAddr) {
    while connections.try_join_next().is_some() {}
    if !is_local(peer.ip()) || !shared.allow(peer.ip()) {
        return;
    }
    let Ok(permit) = shared.slots.clone().try_acquire_owned() else {
        return;
    };
    let shared = shared.clone();
    connections.spawn(async move {
        let _permit = permit;
        serve(&shared, stream).await;
    });
}

async fn serve(shared: &Shared, mut stream: TcpStream) {
    let frame = match read_frame(&mut stream).await {
        Ok(frame) => frame,
        Err(reason) => {
            eprintln!("yank: dropped {reason} from the home network");
            return;
        }
    };
    let ack = match shared.accept(frame).await {
        Ok(ack) => ack,
        Err(reason) => {
            eprintln!("yank: gave no reply to {reason} from the home network");
            return;
        }
    };
    if let Err(err) = stream.write_all(&ack).await {
        eprintln!("yank: could not send the reply to a phone: {err}");
        return;
    }
    if let Err(err) = stream.shutdown().await {
        eprintln!("yank: could not close a connection from the home network: {err}");
    }
}

async fn read_frame(stream: &mut TcpStream) -> Result<Frame, &'static str> {
    let body = tokio::time::timeout(FRAME_READ_TIMEOUT, read_body(stream))
        .await
        .map_err(|_| "a frame that took too long")??;
    serde_json::from_slice(&body).map_err(|_| "a frame that is not valid")
}

async fn read_body(stream: &mut TcpStream) -> Result<Vec<u8>, &'static str> {
    let mut prefix = [0u8; LENGTH_PREFIX_BYTES];
    stream.read_exact(&mut prefix).await.map_err(|_| "a frame with no length")?;
    let length = u32::from_be_bytes(prefix) as usize;
    if length == 0 || length > MAX_FRAME_BYTES {
        return Err("a frame of the wrong size");
    }
    let mut body = vec![0u8; length];
    stream.read_exact(&mut body).await.map_err(|_| "a frame that broke off")?;
    Ok(body)
}
