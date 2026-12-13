// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use super::client::SyncApiError;
use super::links::{InviteLink, SyncLink, parse_link};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use reqwest::{Certificate, Client, ClientBuilder, header::HeaderValue};
use serde::{Deserialize, Serialize};
use std::net::{Ipv4Addr, SocketAddrV4};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::process::{Child, Command};
use tokio::sync::Mutex;
use url::Url;

const EVENT_BYTES: u64 = 64 * 1024;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5 * 60);
const PRIVATE_KEY_HEX_LENGTH: usize = 32;
const CLOUDFLARE_CLIENT_ID_LENGTH: usize = 32;
const CLOUDFLARE_CLIENT_ID_ENV: &str = "YANK_CLOUDFLARE_CLIENT_ID";
pub(super) const SESSION_HEADER: &str = "yank-local-session";

pub fn normalize_cloudflare_client_id(text: &str) -> Result<Option<String>, SyncApiError> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    if trimmed.len() != CLOUDFLARE_CLIENT_ID_LENGTH
        || !trimmed.bytes().all(|byte| byte.is_ascii_hexdigit())
    {
        return Err(SyncApiError::PrivateNetwork(
            "Enter a 32-character Cloudflare client ID using only 0–9 and A–F.",
        ));
    }
    Ok(Some(trimmed.to_ascii_lowercase()))
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SyncProvider {
    #[default]
    Direct,
    Tailscale,
    NetBird,
    Cloudflare,
}

impl SyncProvider {
    pub const ALL: [Self; 4] = [
        Self::Direct,
        Self::Tailscale,
        Self::NetBird,
        Self::Cloudflare,
    ];

    pub fn available() -> Vec<Self> {
        let executable = std::env::current_exe().ok();
        Self::ALL
            .into_iter()
            .filter(|provider| {
                provider.helper().is_none_or(|name| {
                    executable.as_ref().is_some_and(|path| {
                        path.with_file_name(name)
                            .symlink_metadata()
                            .is_ok_and(|entry| entry.is_file())
                    })
                })
            })
            .collect()
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Direct => "Direct",
            Self::Tailscale => "Tailscale",
            Self::NetBird => "NetBird",
            Self::Cloudflare => "Cloudflare",
        }
    }

    pub fn infer(address: &str) -> Option<Self> {
        let url = Url::parse(address).ok()?;
        let host = url.host_str()?;
        if url.scheme() != "https" || url.port_or_known_default() != Some(443) {
            return None;
        }
        mesh_provider(host).or_else(|| is_worker_host(host).then_some(Self::Cloudflare))
    }

    pub fn validate_address(self, address: &str) -> Result<(), SyncApiError> {
        PrivateRoute::new(address, self, false, None).map(|_| ())
    }

    fn helper(self) -> Option<&'static str> {
        match self {
            Self::Direct => None,
            Self::Tailscale => Some("yank-tailscale"),
            Self::NetBird => Some("yank-netbird"),
            Self::Cloudflare => Some("yank-cloudflare"),
        }
    }
}

pub(super) struct PrivateRoute {
    host: String,
    provider: SyncProvider,
    cloudflare_client_id: Option<String>,
    connection: Mutex<Option<Connection>>,
}

pub(super) enum Connection {
    ValidatedHttps,
    Local {
        child: Child,
        endpoint: LocalEndpoint,
    },
}

#[derive(Clone)]
pub(super) struct LocalEndpoint {
    pub client: Client,
    pub address: SocketAddrV4,
    pub session: HeaderValue,
    generation: Arc<()>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Event {
    sign_in: Option<String>,
    error: Option<String>,
    host: Option<String>,
    local: Option<SocketAddrV4>,
    leaf: Option<String>,
    session: Option<String>,
    invite: Option<String>,
}

impl PrivateRoute {
    pub fn new(
        server: &str,
        provider: SyncProvider,
        previously_validated: bool,
        cloudflare_client_id: Option<String>,
    ) -> Result<Option<Self>, SyncApiError> {
        let url = Url::parse(server).map_err(|_| connection_error())?;
        let host = url.host_str().ok_or_else(connection_error)?;
        let private_peer = is_private_peer(host);
        if mesh_provider(host).is_some_and(|inferred| inferred != provider) {
            return Err(SyncApiError::PrivateNetwork(
                "This link does not match the selected connection.",
            ));
        }
        if provider == SyncProvider::Direct {
            return if private_peer {
                Err(SyncApiError::PrivateNetwork(
                    "Choose Tailscale or NetBird for this server.",
                ))
            } else {
                Ok(None)
            };
        }
        if url.scheme() != "https" || url.port_or_known_default() != Some(443) {
            return Err(SyncApiError::PrivateNetwork(
                "This connection requires an HTTPS link on port 443.",
            ));
        }
        if private_peer != matches!(provider, SyncProvider::Tailscale | SyncProvider::NetBird) {
            return Err(SyncApiError::PrivateNetwork(
                "This link does not match the selected connection.",
            ));
        }
        if !matches!(url.host(), Some(url::Host::Domain(_))) || host.ends_with('.') {
            return Err(SyncApiError::PrivateNetwork(
                "This connection requires a server hostname.",
            ));
        }
        let connection = (previously_validated && provider == SyncProvider::Cloudflare)
            .then_some(Connection::ValidatedHttps);
        Ok(Some(Self {
            host: host.to_owned(),
            provider,
            cloudflare_client_id,
            connection: Mutex::new(connection),
        }))
    }

    pub async fn endpoint(
        &self,
        allow_sign_in: bool,
        client_builder: ClientBuilder,
    ) -> Result<Option<LocalEndpoint>, SyncApiError> {
        let mut slot = self.connection.lock().await;
        if let Some(connection) = slot.as_mut() {
            match connection {
                Connection::ValidatedHttps => return Ok(None),
                Connection::Local { child, endpoint } => {
                    if child_is_running(child)? {
                        return Ok(Some(endpoint.clone()));
                    }
                }
            }
        }
        *slot = None;
        let connection =
            tokio::time::timeout(CONNECT_TIMEOUT, self.connect(allow_sign_in, client_builder))
                .await
                .map_err(|_| {
                    SyncApiError::PrivateNetwork("Connecting to the private network timed out.")
                })??;
        let endpoint = match &connection {
            Connection::ValidatedHttps => None,
            Connection::Local { endpoint, .. } => Some(endpoint.clone()),
        };
        *slot = Some(connection);
        Ok(endpoint)
    }

    pub async fn invalidate(&self, failed: &LocalEndpoint) {
        let mut slot = self.connection.lock().await;
        if let Some(Connection::Local { endpoint, .. }) = slot.as_ref()
            && Arc::ptr_eq(&endpoint.generation, &failed.generation)
        {
            *slot = None;
        }
    }

    async fn connect(
        &self,
        allow_sign_in: bool,
        client_builder: ClientBuilder,
    ) -> Result<Connection, SyncApiError> {
        let (child, mut events) =
            start_helper(self.provider, &self.host, self.cloudflare_client_id.as_deref())?;
        let mut line = Vec::new();
        loop {
            let event = read_event(&mut events, &mut line).await?;
            match (
                event.sign_in,
                event.error,
                event.host,
                event.local,
                event.leaf,
                event.session,
                event.invite,
            ) {
                (Some(link), None, None, None, None, None, None) => {
                    if !allow_sign_in {
                        return Err(SyncApiError::PrivateNetwork(
                            "Sign in to the private network from Connect.",
                        ));
                    }
                    open_sign_in(&link)?;
                }
                (None, Some(error), None, None, None, None, None) if error == "notFound" => {
                    return Err(SyncApiError::PrivateNetwork(
                        "The server was not found on the selected connection.",
                    ));
                }
                (None, None, Some(host), None, None, None, None)
                    if self.provider == SyncProvider::Cloudflare && host == self.host =>
                {
                    return Ok(Connection::ValidatedHttps);
                }
                (None, None, Some(host), Some(address), Some(leaf), Some(token), None)
                    if self.provider != SyncProvider::Cloudflare
                        && host == self.host
                        && *address.ip() == Ipv4Addr::LOCALHOST
                        && address.port() != 0 =>
                {
                    let der = STANDARD.decode(leaf).map_err(|_| connection_error())?;
                    let mut session =
                        HeaderValue::from_str(&token).map_err(|_| connection_error())?;
                    if session.is_empty() {
                        return Err(connection_error());
                    }
                    session.set_sensitive(true);
                    let client = client_builder
                        .https_only(true)
                        .no_proxy()
                        .retry(reqwest::retry::never())
                        .tls_built_in_root_certs(false)
                        .add_root_certificate(
                            Certificate::from_der(&der).map_err(|_| connection_error())?,
                        )
                        .build()?;
                    return Ok(Connection::Local {
                        // Keeping the child keeps its stdin pipe open for this connection.
                        child,
                        endpoint: LocalEndpoint {
                            client,
                            address,
                            session,
                            generation: Arc::new(()),
                        },
                    });
                }
                _ => return Err(connection_error()),
            }
        }
    }
}

fn mesh_provider(host: &str) -> Option<SyncProvider> {
    if !is_private_peer(host) {
        return None;
    }
    let host = host.trim_end_matches('.');
    if host.ends_with(".ts.net") {
        Some(SyncProvider::Tailscale)
    } else if host.ends_with(".netbird.cloud") {
        Some(SyncProvider::NetBird)
    } else {
        None
    }
}

fn is_private_peer(host: &str) -> bool {
    host.trim_end_matches('.')
        .split_once('.')
        .is_some_and(|(label, _)| {
            label.strip_prefix("yank-sync-").is_some_and(|commitment| {
                commitment.len() == PRIVATE_KEY_HEX_LENGTH
                    && commitment.bytes().all(|byte| byte.is_ascii_hexdigit())
            })
        })
}

fn is_worker_host(host: &str) -> bool {
    host.strip_prefix("yank-sync.")
        .and_then(|name| name.strip_suffix(".workers.dev"))
        .is_some_and(|account| {
            !account.is_empty()
                && !account.starts_with('-')
                && !account.ends_with('-')
                && account
                    .bytes()
                    .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
        })
}

pub async fn discover_cloudflare(client_id: Option<&str>) -> Result<InviteLink, SyncApiError> {
    tokio::time::timeout(CONNECT_TIMEOUT, async {
        let (_child, mut events) = start_helper(SyncProvider::Cloudflare, "", client_id)?;
        let mut line = Vec::new();
        loop {
            let Event { sign_in, error, host, local, leaf, session, invite } =
                read_event(&mut events, &mut line).await?;
            match (sign_in, error, host, local, leaf, session, invite) {
                (Some(link), None, None, None, None, None, None) => open_sign_in(&link)?,
                (None, Some(error), None, None, None, None, None) => {
                    return Err(SyncApiError::PrivateNetwork(match error.as_str() {
                        "noInvite" => "This Worker has no setup invite. Paste a pairing link or recovery key.",
                        "multiple" => "More than one Yank Worker was found. Paste the link for the one you want.",
                        "notFound" => "No Yank Worker was found in this Cloudflare account.",
                        _ => return Err(connection_error()),
                    }));
                }
                (None, None, Some(host), None, None, None, Some(link)) if is_worker_host(&host) => {
                    let Some(SyncLink::Invite(invite)) = parse_link(&link) else {
                        return Err(connection_error());
                    };
                    // The helper has already authorized this Worker. Bind the token to that exact origin.
                    if invite.server_address != format!("https://{host}:443")
                        || !link.starts_with("https://")
                        || invite.provider.is_some_and(|provider| provider != SyncProvider::Cloudflare)
                    {
                        return Err(connection_error());
                    }
                    return Ok(invite);
                }
                _ => return Err(connection_error()),
            }
        }
    })
    .await
    .map_err(|_| SyncApiError::PrivateNetwork("Connecting to Cloudflare timed out."))?
}

fn start_helper(
    provider: SyncProvider,
    host: &str,
    cloudflare_client_id: Option<&str>,
) -> Result<(Child, BufReader<tokio::process::ChildStdout>), SyncApiError> {
    let helper = provider.helper().ok_or_else(connection_error)?;
    let executable = std::env::current_exe()
        .map_err(|_| connection_error())?
        .with_file_name(helper);
    if !executable
        .symlink_metadata()
        .is_ok_and(|entry| entry.is_file())
    {
        return Err(SyncApiError::PrivateNetwork(
            "This Yank installation is missing the selected connection helper.",
        ));
    }
    let mut command = Command::new(executable);
    if provider == SyncProvider::Cloudflare
        && let Some(client_id) = cloudflare_client_id
    {
        command.env(CLOUDFLARE_CLIENT_ID_ENV, client_id);
    }
    let mut child = command
        .arg("client")
        .arg(state_directory(helper)?)
        .arg(host)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|_| connection_error())?;
    let events = BufReader::new(child.stdout.take().ok_or_else(connection_error)?);
    Ok((child, events))
}

async fn read_event(
    events: &mut BufReader<tokio::process::ChildStdout>,
    line: &mut Vec<u8>,
) -> Result<Event, SyncApiError> {
    line.clear();
    events
        .take(EVENT_BYTES)
        .read_until(b'\n', line)
        .await
        .map_err(|_| connection_error())?;
    if line.last() != Some(&b'\n') {
        return Err(connection_error());
    }
    serde_json::from_slice(line).map_err(|_| connection_error())
}

fn child_is_running(child: &mut Child) -> Result<bool, SyncApiError> {
    Ok(child.try_wait().map_err(|_| connection_error())?.is_none())
}

fn state_directory(helper: &str) -> Result<PathBuf, SyncApiError> {
    let base = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| {
            std::env::var_os("HOME")
                .map(PathBuf::from)
                .filter(|path| path.is_absolute())
                .map(|path| path.join(".local/share"))
        })
        .ok_or_else(connection_error)?;
    let root = base.join("yank/private-connections");
    let provider = root.join(helper);
    for directory in [&root, &provider] {
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(directory)
            .map_err(|_| connection_error())?;
        require_private_directory(directory)?;
    }
    Ok(provider)
}

fn require_private_directory(path: &Path) -> Result<(), SyncApiError> {
    let meta = path.symlink_metadata().map_err(|_| connection_error())?;
    if meta.is_dir()
        && meta.uid() == unsafe { libc::geteuid() }
        && meta.permissions().mode() & 0o077 == 0
    {
        Ok(())
    } else {
        Err(connection_error())
    }
}

fn open_sign_in(link: &str) -> Result<(), SyncApiError> {
    let url = Url::parse(link).map_err(|_| connection_error())?;
    if url.scheme() != "https"
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || link.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return Err(connection_error());
    }
    gtk4::gio::AppInfo::launch_default_for_uri(url.as_str(), gtk4::gio::AppLaunchContext::NONE)
        .map_err(|_| {
            SyncApiError::PrivateNetwork("Could not open the sign-in page in your browser.")
        })
}

fn connection_error() -> SyncApiError {
    SyncApiError::PrivateNetwork("Could not connect to the selected private network.")
}
