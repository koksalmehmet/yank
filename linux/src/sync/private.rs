// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use super::client::SyncApiError;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use reqwest::{Certificate, Client, ClientBuilder, header::HeaderValue};
use serde::{Deserialize, Serialize};
use std::net::{Ipv4Addr, SocketAddrV4};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::process::{Child, Command};
use tokio::sync::Mutex;
use url::Url;

const EVENT_BYTES: u64 = 64 * 1024;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5 * 60);
const PRIVATE_KEY_HEX_LENGTH: usize = 32;
pub(super) const SESSION_HEADER: &str = "yank-local-session";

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
        Self::ALL.into_iter().filter(|provider| {
            provider.helper().is_none_or(|name| {
                executable.as_ref().is_some_and(|path| {
                    path.with_file_name(name).symlink_metadata().is_ok_and(|entry| entry.is_file())
                })
            })
        }).collect()
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Direct => "Direct",
            Self::Tailscale => "Tailscale",
            Self::NetBird => "NetBird",
            Self::Cloudflare => "Cloudflare",
        }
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
    helper: &'static str,
    host: String,
    provider: SyncProvider,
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
}

impl PrivateRoute {
    pub fn new(
        server: &str,
        provider: SyncProvider,
        previously_validated: bool,
    ) -> Result<Option<Self>, SyncApiError> {
        let url = Url::parse(server).map_err(|_| connection_error())?;
        let host = url.host_str().ok_or_else(connection_error)?;
        let private_peer = host
            .trim_end_matches('.')
            .split_once('.')
            .is_some_and(|(label, _)| {
                label.strip_prefix("yank-sync-").is_some_and(|commitment| {
                    commitment.len() == PRIVATE_KEY_HEX_LENGTH
                        && commitment.bytes().all(|byte| byte.is_ascii_hexdigit())
                })
            });
        let Some(helper) = provider.helper() else {
            return if private_peer {
                Err(SyncApiError::PrivateNetwork(
                    "Choose Tailscale or NetBird for this server.",
                ))
            } else {
                Ok(None)
            };
        };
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
            helper,
            host: host.to_owned(),
            provider,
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

    async fn connect(
        &self,
        allow_sign_in: bool,
        client_builder: ClientBuilder,
    ) -> Result<Connection, SyncApiError> {
        let executable = std::env::current_exe()
            .map_err(|_| connection_error())?
            .with_file_name(self.helper);
        if !executable
            .symlink_metadata()
            .is_ok_and(|entry| entry.is_file())
        {
            return Err(SyncApiError::PrivateNetwork(
                "This Yank installation is missing the selected connection helper.",
            ));
        }
        let dir = state_directory(self.helper)?;
        let mut child = Command::new(executable)
            .arg("client")
            .arg(dir)
            .arg(&self.host)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|_| connection_error())?;
        let mut events = BufReader::new(child.stdout.take().ok_or_else(connection_error)?);
        let mut line = Vec::new();
        loop {
            line.clear();
            (&mut events)
                .take(EVENT_BYTES)
                .read_until(b'\n', &mut line)
                .await
                .map_err(|_| connection_error())?;
            if line.last() != Some(&b'\n') {
                return Err(connection_error());
            }
            let event: Event = serde_json::from_slice(&line).map_err(|_| connection_error())?;
            match (
                event.sign_in,
                event.error,
                event.host,
                event.local,
                event.leaf,
                event.session,
            ) {
                (Some(link), None, None, None, None, None) => {
                    if !allow_sign_in {
                        return Err(SyncApiError::PrivateNetwork(
                            "Sign in to the private network from Connect.",
                        ));
                    }
                    open_sign_in(&link)?;
                }
                (None, Some(error), None, None, None, None) if error == "notFound" => {
                    return Err(SyncApiError::PrivateNetwork(
                        "The server was not found on the selected connection.",
                    ));
                }
                (None, None, Some(host), None, None, None)
                    if self.provider == SyncProvider::Cloudflare && host == self.host =>
                {
                    return Ok(Connection::ValidatedHttps);
                }
                (None, None, Some(host), Some(address), Some(leaf), Some(token))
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
                        },
                    });
                }
                _ => return Err(connection_error()),
            }
        }
    }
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
