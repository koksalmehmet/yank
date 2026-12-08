// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Pairing 2: nothing is typed. The new device (guest) answers a code with a hello, the existing device (host)
//! answers the hello the person picked, and both show the same six digits for the person to compare.

use super::{SyncError, SyncSession, now_unix_seconds};
use crate::sync::client::{SyncClient, device_label};
use crate::sync::crypto::{
    CryptoError, HelloIdentity, PairingHello, PairingOffer, PairingRequestState,
    create_pairing_ack, create_pairing_hello, create_scanned_offer, device_mac, device_wrap_keys, open_pairing_ack,
    open_pairing_hello, open_pairing_response,
};
use crate::sync::links::PairingLink;
use crate::sync::models::ApproveDeviceBody;
use crate::sync::secret_store;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use std::path::Path;

const HELLO_PLATFORM: &str = "linux";
const PLATFORM_WEB: &str = "web";
const DEVICE_KIND_APP: &str = "app";
const DEVICE_KIND_BROWSER: &str = "browser";

/// What the mailbox of a guest holds: nothing yet, the host's answer with its digits, or the key chain after that.
pub(super) enum HelloAnswer {
    Waiting,
    Check(String),
    Seed(Vec<u8>),
}

/// The hello this device posts to a pairing 2 code: its keys, the thumbprint of its DPoP key, its name and its wrap key.
pub(super) async fn create_hello(
    client: &SyncClient,
    code: &str,
    device_name: &str,
    now_seconds: u64,
) -> Result<PairingRequestState, SyncError> {
    let thumbprint = client.device_thumbprint().await?;
    let secret = secret_store::load_or_create_wrap_secret(client.base_url()).await?;
    let wrap_keys = device_wrap_keys(&secret)?;
    let name = device_label(device_name);
    Ok(create_pairing_hello(
        code,
        client.base_url(),
        now_seconds,
        &HelloIdentity {
            thumbprint: &thumbprint,
            platform: HELLO_PLATFORM,
            name: &name,
            wrap_key: &wrap_keys.public_key,
        },
    )?)
}

/// Reads the guest's mailbox. The key chain is opened only after the host's answer proved that it holds the code.
pub(super) fn read_hello_answer(
    request: &PairingRequestState,
    responses: &[Vec<u8>],
) -> Result<HelloAnswer, SyncError> {
    match responses {
        [] => Ok(HelloAnswer::Waiting),
        [_] => Ok(HelloAnswer::Check(checked_digits(request, responses)?)),
        [_, seed] => {
            checked_digits(request, &responses[..1])?;
            Ok(HelloAnswer::Seed(open_pairing_response(
                seed,
                request,
                now_unix_seconds(),
            )?))
        }
        _ => Err(SyncError::PairingResponseConflict),
    }
}

fn checked_digits(request: &PairingRequestState, acks: &[Vec<u8>]) -> Result<String, SyncError> {
    open_pairing_ack(request, acks)?.ok_or(SyncError::PairingResponseConflict)
}

fn require_open_offer(offer: &PairingOffer) -> Result<(), SyncError> {
    if now_unix_seconds() >= offer.expires {
        return Err(SyncError::Crypto(CryptoError::PairingExpired));
    }
    Ok(())
}

impl SyncSession {
    /// The offer for a code that a new device shows. The code must name this device's server.
    pub fn create_scanned_offer(&self, link: &PairingLink) -> Result<PairingOffer, SyncError> {
        if link.server_address != self.client.base_url() {
            return Err(SyncError::PairingOtherServer);
        }
        Ok(create_scanned_offer(&link.code, &link.server_address, now_unix_seconds())?)
    }

    /// The devices that answered this offer's code, each once. A message that is not a hello is skipped.
    pub async fn poll_pairing_hellos(&self, offer: &PairingOffer) -> Result<Vec<PairingHello>, SyncError> {
        require_open_offer(offer)?;
        let messages = self
            .client
            .fetch_pairing_messages(&hex::encode(offer.keys.pairing_id), "request")
            .await?;
        require_open_offer(offer)?;
        let mut hellos: Vec<PairingHello> = Vec::new();
        for encoded in messages {
            let Ok(raw) = URL_SAFE_NO_PAD.decode(&encoded) else {
                continue;
            };
            let Ok(hello) = open_pairing_hello(offer, &raw) else {
                continue;
            };
            if hellos.iter().all(|known| known.request_hash != hello.request_hash) {
                hellos.push(hello);
            }
        }
        Ok(hellos)
    }

    /// Answers the hello the person picked and returns the six digits to show beside it. A code gets one answer.
    pub async fn show_pairing_check(
        &self,
        offer: &PairingOffer,
        hello: &PairingHello,
    ) -> Result<String, SyncError> {
        require_open_offer(offer)?;
        let ack = create_pairing_ack(offer, hello)?;
        self.client
            .post_pairing_response(&hex::encode(offer.keys.pairing_id), &ack.message)
            .await?;
        Ok(ack.digits)
    }

    /// Records the code as used, approves the new device on the server with its wrap key and mac, and only then
    /// sends it the key chain.
    pub async fn approve_pairing_hello(
        &self,
        offer: &PairingOffer,
        hello: &PairingHello,
        db_path: &Path,
    ) -> Result<(), SyncError> {
        self.require_current_chain().await?;
        let response = self.claim_pairing_response(
            offer,
            &hello.public_key,
            &hello.mlkem_public,
            &hello.request_hash,
            db_path,
        )?;
        let kind = if hello.platform == PLATFORM_WEB {
            DEVICE_KIND_BROWSER
        } else {
            DEVICE_KIND_APP
        };
        let mac = device_mac(
            &self.keys.data_key,
            &self.keys.account_id,
            &hello.thumbprint,
            &hello.wrap_key,
            &hello.name,
            kind,
        )?;
        let body = ApproveDeviceBody {
            thumbprint: URL_SAFE_NO_PAD.encode(hello.thumbprint),
            name: hello.name.clone(),
            kind: kind.to_string(),
            request_hash: URL_SAFE_NO_PAD.encode(hello.request_hash),
            wrap_key: URL_SAFE_NO_PAD.encode(hello.wrap_key),
            mac: URL_SAFE_NO_PAD.encode(mac),
        };
        self.client.approve_device(&self.keys, &body).await?;
        self.post_claimed_response(offer, &response).await
    }
}
