# Yank sync protocol

Status: **draft 14. The sync server and the Swift core implement drafts 13 and 14; clients move to draft 14 one by one.**
The web client reads shared libraries. Android, Windows and Linux sync other data and
have no shared library support. Drafts 1 and 2 use per-device keys. Draft 3
introduces a shared account key, and drafts 4 to 8 specify pairing and account key changes.
Draft 11 specifies per-device, DPoP-bound OAuth 2.1 tokens. Draft 12 specifies hybrid seals
for the account seed and inbox items on devices with ML-KEM-768. Draft 13 pins a member’s
inbox key at invite acceptance, authenticates rotated library keys with the owner’s inbox key,
and excludes libraries and passkeys from account key changes. Draft 14 adds pairing 2 (a link or QR code and
six digits shown on both devices, nothing typed), single-use invite links, approval of device keys, removal of
one device without a new account key, a device name on each clip, and the Saved and Keep clips for
records. Its sections are in [Pairing 2](#pairing-2-nothing-typed), [Removing one device](#removing-one-device)
and [Invite links](#invite-links). See [the open points](#15-open-points)
for the verification work and protocol limitations that remain.

This document describes how Yank syncs through a server that a person runs themselves. People who
only use Apple devices keep iCloud sync, which this protocol does not change or replace. A device
syncs through one route at a time, iCloud or a server, never both: two routes feeding one history
would undo the rule that a newly paired device takes the account as the truth.

## 1. Goals

1. A person's synced items reach every device they own. The protocol carries clips, snippets,
   quicklinks, memory items and forget markers, and synced settings; which of those each app
   implements is listed in the README.
2. The server never holds a key that opens a synced record, a file or a share, and never sees that
   content. Webhook and agent text reaches the inbox already sealed by the sender. Email is the one
   exception: a mail server cannot seal, so the server sees an email in that request, seals it at
   once to the account's inbox key, and stores only the seal (section 10).
3. Yank writes no cryptographic primitive of its own. It only combines the ones below. Apple
   devices use CryptoKit, which ships with the platform. The server, written in Go, uses Go's
   standard library. Windows uses CNG, which ships with the platform, and uses the Bouncy Castle
   library for X25519. ML-KEM-768 comes from the platform where the platform has it, and from a
   library where it does not (section 2). Older Apple systems use the classical seal.
4. As little machinery as the goals allow. An account is one person with a handful of devices.

The device key (section 4) is kept by the platform. A Secure Enclave key, an Android Keystore key
and a Windows TPM or CNG key are non-exportable. A WebCrypto key is non-extractable. Linux keeps
the key in the Secret Service, which returns its bytes to the app, so the Linux key is protected
only by the desktop keyring. Windows may fall back to a software CNG key where no TPM exists.

## 2. Building blocks

| Purpose | Primitive |
|---|---|
| Encrypting records, files and pairing messages | AES-256-GCM, 12-byte nonce, 16-byte tag |
| Deriving keys | HKDF-SHA256 |
| Handing the account seed to a new device | HPKE in its sender-authenticated mode (RFC 9180, `mode_auth`): DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, AES-256-GCM. When both devices support ML-KEM-768, the seed is encrypted under a key mixed from that context's exporter secret and an ML-KEM-768 shared secret (Appendix C) |
| Sealing a new library key, and activating a library rotation | HPKE `mode_auth` with that same X25519 suite, from the owner's inbox key to a member's pinned X25519 key. This is not the hybrid inbox seal. No post-quantum sender authentication is used (section 14) |
| Binding a library invite to one account's inbox key | HMAC-SHA256, under a key derived from a fresh invite secret (section 14) |
| Sealing an inbox item for the account | HPKE in its base mode (RFC 9180, `mode_base`): DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, AES-256-GCM. A sender that supports X-Wing instead uses base mode with the platform's MLKEM768-X25519 KEM. That KEM's public key is the ML-KEM-768 public key followed by its X25519 public key |
| Proving the account to the server | X25519 challenge on the seed-derived authority key, HKDF-SHA256, HMAC-SHA256 |
| Binding tokens to one device | ECDSA P-256 with SHA-256 (DPoP, RFC 9449), with the device key section 4 stores on that device |
| Hashing | SHA-256 |
| Random values | the platform's secure random source |

ML-KEM-768 (FIPS 203) is used only where this document says so. CryptoKit provides it on macOS and
iOS 26 and later. Go provides it as `crypto/mlkem`. .NET 10 provides it as `MLKem`. Android uses
Bouncy Castle, Linux uses the Rust `ml-kem` crate, and the web uses `@noble/post-quantum`.
An audit of the Linux implementation remains open (section 15). A Mac or an iPhone on an older
system has no ML-KEM and uses the classical seal. A device advertises capability 0x01 only
after a runtime check that the provider on that machine can run ML-KEM. Targeting a build that
contains the type, such as .NET 10 on Windows, is not that check: the operating system may have no
native ML-KEM. When the check fails, the device uses the classical path.

There are no passwords. The only signatures are DPoP proofs, which bind tokens to a device key and protect no content. Every secret is random and long enough that guessing is not possible. Yank's own code never compares secret bytes on a device, except the library-pin tag, which the owner compares in constant time (section 14). Every other check of a secret on a device is an AES-GCM or HPKE open, which the platform performs. The server compares token hashes and authority proofs in constant time.

## 3. Threats

The adversaries are: someone who copies the server's disk; the server itself, acting against its
users; anyone on the network path; a device that was removed; someone who obtained a pairing code
or the recovery key; and the push relay. For a shared library the same server is called S. A
current member who holds the current library key and works with S is called M. A removed member,
or a removed device, who holds an older library key or an older seed and works with S is called R.
A person who forwards an invite link they already hold, and a compromised owner device, are out
of scope: whoever holds the link is the invitee, and an owner device holds the key that
authenticates a rotation.

| Threat | Result |
|---|---|
| A disk thief reads stored records, files, shares or inbox items | **Stopped.** Records, files and shares are encrypted on the device, and those keys never reach the server. An inbox item is sealed to the inbox key before it is stored. |
| Someone keeps a hybrid seed seal or a hybrid inbox item until either X25519 or ML-KEM-768 is broken | **Stopped.** The seed key needs both the authenticated X25519 exchange and the ML-KEM shared secret, and a hybrid inbox item is sealed to both. A classical seal, which a device without ML-KEM still produces, does not have this property. |
| The server reads a synced record, a file or a share | **Stopped.** That content is encrypted on the device, and the server never holds the key. |
| The server reads text sent to the inbox by a webhook or an agent | **Stopped.** The sender seals the text with `yank-send` to an inbox key record it got from a device, not from the server, so the server only ever holds the seal. |
| The server reads an email sent to the inbox | **Accepted on arrival.** A mail server cannot seal, so the request carries the email in the clear. The server seals it immediately and does not keep the clear text, so a later copy of the disk does not contain it. |
| The sync server tries to alter web client code, broaden passkey RP scope, or redirect SSO to capture the seed or PRF output | **Stopped on a dedicated client host.** The sync server is API-only and never serves the web client or HTML share pages. The web client runs on its own dedicated origin with build provenance attestation, `SHA256SUMS`, Subresource Integrity, HTTP anti-framing headers and strict CSP; it derives its WebAuthn RP ID solely from its own hostname, rejects API hosts covered by that RP ID, refuses API/token redirects, asks before switching servers from links, pins each server's OIDC provider on first confirmation, keeps the unwrapped seed only in tab memory and deletes legacy `yank-web-vault` storage on startup. **Still trusted:** the CI workflow and static host that build and publish the web client, the browser running it, and the sync server and OIDC provider the person explicitly confirms. |
| A grant or a passkey is revoked | **Partly stopped.** Revoking a grant ends its refresh token and the access tokens issued from it. It does not shut out a device that still knows the seed: that device signs in again with the authority grant. Only changing the account key (section 5) shuts a device out. Revoking a passkey deletes its wrapped seed, ends every grant bound to that passkey, and asks open tabs to wipe the seed. A browser that has already unwrapped the seed can still sign in with the authority grant after that revocation, as any seed holder can, until the account key changes. Revocation cannot take back a seed already unwrapped. An active browser clears its unwrapped seed before any new sign-in attempt after a rejection. Removing server rows cannot retract a seed already extracted by a compromised browser, nor historical ciphertext or backups already copied by a previous key holder. Historical copies already taken remain outside revocation's reach. |
| The server gives a device a key of its own choosing, or adds a device | **Stopped.** Keys travel only inside a pairing exchange the server cannot read or alter (section 5). |
| Someone who learned a pairing 2 code posts a request with a copied name, or races the real device | **Stopped.** The guest shows digits only after an ack that proves the host key the code names, and only for its own request. The host acts on the request the person picks and sends the seed only after the person confirms matching digits. An attacker cannot compute the digits of a request it did not make for the guest. A wrong pick ends with digits on one screen and none on the other, and the person cancels. |
| A removed device, alone and without the server, signs in again or gets the new key | **Stopped.** Removing a device rotates the key chain: the authority key changes and the server refuses the old one, so the removed device cannot sign in. It is not in the device list, so no wrap is made for it and it never gets the new key. The recovery key is replaced at the same moment, so a copy the removed device kept stops working. It can still read what it copied before its removal and the inbox items and push payloads sent after it, because the push, inbox and X-Wing keys do not rotate (section 5, removing one device). |
| A removed device that also controls the server forges a rotation to a device that has not synced yet | **Accepted.** A rotation wrap is an HPKE sender-authenticated seal from the rotating device's wrap key, and the receiver accepts it only when the sender's entry carries a valid device mac under the receiver's own newest data key, the chain it opens starts with the chain the receiver holds, and the receiver's own entry carries the mac that the new data key makes. All three checks need a data key. A removed device holds the data keys of the epochs it knew, so while a device has not synced since that removal, the removed device and the server together can forge a wrap to it, with a chain of their own. A device that has synced after the removal holds a newer data key that the removed device lacks, so it cannot be forged to. The longer a device stays offline, the more removed devices this covers. |
| The server hands a recovering device a chain of its own choosing | **Accepted.** A device that recovers with the recovery key opens a blob sealed to that key, and the sender key in the blob is fresh and authenticates nothing, so the server alone can serve a chain it made. The recovering device holds no earlier key to check it against, so it cannot tell. Pairing with a device that still holds the account does not have this limit. |
| The server adds a device, swaps a device's wrap key, or swaps the recovery seal key | **Stopped.** A wrap-key registration is authenticated by the device mac: an HMAC-SHA-256 under the account's data key over the account id, the device's thumbprint, wrap key, name and kind. The recovery seal key is authenticated the same way by the recovery mac. The server does not hold a data key, so it cannot make either. A rotating device sends a wrap only to a device whose mac it has checked, and seals the new chain only to a recovery seal key whose mac it has checked. |
| The server changes a record, or moves it to another id, collection or account | **Stopped.** These are authenticated with the record. |
| The server replaces part of a file | **Stopped.** The record holds a hash of the whole file, checked before the file is shown. |
| The server replays an older copy of a record | **Harmless** to a device that holds the newer state: merging is per field by change time, and an old copy changes nothing. Deleted items stay deleted because the deletion is kept for good. |
| The server shows an old state to a newly paired device, withholds new records, or skips some | **Accepted.** A device cannot know about what it was never shown. |
| A removed device reads or changes anything after its removal | **Stopped** for the account's records once the account key has been changed (section 5): the removed device has no key for the new account and no grant to fetch with. Three things stay as they were: an inbox send key it made keeps posting until the person deletes it in Devices, a share link it holds keeps working until it expires or is revoked, and it still holds the key of any shared library, which it can use only together with the server, since its grant is gone. |
| A removed device reads data that existed before its removal | **Accepted.** It held the old key, and with it the key of every file that existed then, whether or not it had downloaded the file. Captured copies and backups of the old account stay readable to it for good. |
| The server, or a current member together with the server, plants or swaps the first pin of a library member's inbox key | **Stopped.** The pin tag is a MAC under a fresh invite secret. Forging it needs that secret, which only the owner and the holder of that invite ever have (section 14). |
| The server hands a member a library key of its own choosing | **Stopped.** The new key is sealed with HPKE in sender-authenticated mode from the owner's inbox key. The member adopts it only when that box, and an activation for the same rotation, open under the owner key it pinned from the invite (section 14). |
| The server shows an owner device an older genuine roster, and that device re-admits a member another owner device removed | **Accepted.** Nothing here is a freshness source the server cannot roll back. Section 15 keeps this open. |
| The server withholds a removal or a rotation, and a member keeps writing under a key a removed member still holds | **Accepted.** Revocation covers a write only after the client has verified that removal. Section 15 keeps this open. |
| The server hides a member's leaving while the owner's last verified rotation is still current, and so receives a fresh key box for the departed account | **Accepted.** The same limit. A verified, activated rotation that leaves that account out is what shuts it out of later keys. |
| A former owner device that still holds the seed behind the owner's inbox key makes a library key box or an activation | **Accepted.** It holds the key those seals are authenticated with. |
| An authorized member discloses library content to someone who was removed | **Accepted.** Revocation does not reach a survivor who still holds the key. |
| Someone who has the pairing code joins in place of the intended device | **Stopped.** The existing device sends the seed only to the key whose confirmation the person typed in from the new device's screen. |
| Someone who has the pairing code, and controls the server, gives the new device a seed of their own | **Stopped.** The new device accepts a seed only from the key that the pairing code itself commits to. |
| Someone guesses a pairing code or the recovery key | **Stopped.** They carry 100 and 160 random bits. |
| Someone holds the recovery key, or takes over a paired device | **By design** they can read and change everything. Changing the account key ends that for new data. |
| The push relay or the server reads or forges a clip sent to the phone | **Stopped.** Neither can open or create a payload. |
| The push relay, or a server holding a phone's push handle, makes the phone show a notification | **Accepted.** Either can drop, delay or repeat a push, or cause a notification without content. Whoever holds the publisher's Apple key can show any notification under Yank's name; that is the trust placed in the relay. |
| Sizes, counts and timing | **Accepted, reduced.** The server sees how many records exist and when they change, each record's id, collection and padded size, each file's size, pairing attempts, and the network address of each device. It can tell a person's signed-in devices apart, because each has its own grant and device key, and it sees each grant's name and kind; a push handle also identifies one phone. |
| The server refuses service or deletes everything | **Accepted.** Each device keeps what it has already downloaded. |

## 4. Keys

Everything comes from the **account seed**: 20 random bytes made on the first device.

- The **recovery key** is shown once at setup as eight groups of four characters and a check group, to print or
  keep in a password manager. On an account made before draft 14 it is the seed itself; from draft 14 it is a
  separate secret that opens the key chain through the server's recovery data (section 5, "Key chain, recovery key
  and rotation").
- HKDF over the seed, with a distinct label for each purpose, gives:
  the **account id** (16 bytes, the account's name on the server);
  the **authority key** (32 bytes, an X25519 scalar; the server stores only the authority public key);
  the **data key** (32 bytes, never leaves the devices);
  the **push key** (32 bytes, never leaves the devices);
  the **inbox key**, an X25519 key pair and, on a device that can run it, an X-Wing
  (MLKEM768-X25519) key. Both private keys never leave the devices. The X25519 public key and the
  X-Wing public key are registered together as one inbox key record. A device that cannot run
  X-Wing registers that record with the X-Wing public key absent. The server uses the record
  only to seal an email it accepts (section 10). A webhook or an agent seals to the copy in its
  send key, not to a key the server sends it. A version-1 send key carries the X25519 public key
  and sends a classical item. A version-2 send key carries the record.
- Each device stores the seed in the platform's protected storage: on Apple devices the Keychain,
  this device only, available after the first unlock.
- Each app install and each browser profile makes its own **device key**: a P-256 ECDSA key pair
  used for its DPoP proofs (section 13). It is not derived from the seed. A browser keeps one
  non-extractable key per server, stored in IndexedDB, and reuses it across tabs and reloads, so a
  reload does not make a new key. It keeps that key's refresh token in the same store. The refresh
  token is useless without the key. All tabs of the profile share that one grant. A tab that finds
  a grant already stored uses it instead of signing in again. A tab whose refresh fails reads
  IndexedDB again before it asks the person to sign in. A Secure Enclave key, an Android Keystore key and a Windows TPM
  or CNG key are non-exportable. A WebCrypto key is non-extractable. Linux keeps the key in the
  Secret Service, which returns its bytes to the app, so the Linux key is protected only by the
  desktop keyring. Windows may fall back to a software CNG key where no TPM exists.
- Each device also has a random 16-byte **device id**. It is not a key. It names the device in the
  encrypted list of device names and addresses a push.

## 5. Devices

### Adding a device

The exchange must do two things at once: the existing device must send the seed only to the new
device, and the new device must accept a seed only from the existing device. Each direction has its
own check, and neither relies on the pairing code staying secret.

1. On a device in the account the person chooses "Add a device". That device makes a one-time
   X25519 key pair and 16 random bytes, and sets a **capability byte**: 0x01 when a runtime
   check shows it can run ML-KEM-768, and 0x00 when it cannot. It shows the server address and a
   **pairing code**: 20 characters from the first 100 bits of the SHA-256 of its public key, those
   random bytes and the
   capability byte, then one character for that byte, then four check characters, and shows the
   same as a QR code. The characters are in groups of four, and the last group has one. The code
   is unpredictable, and it is a commitment to that public key and to the capability
   byte. The new device reads the byte from the code, so it knows, before it sends anything,
   whether the existing device supports ML-KEM. The code works once, for ten minutes; both devices
   keep that deadline themselves, across restarts.
2. The person types or scans the code on the new device. HKDF with distinct labels derives from it
   a *pairing id*, a *request key* and a *response key*.
3. The new device makes its own one-time X25519 key pair. When the capability byte is 0x01 and the
   new device's own runtime check shows it can run ML-KEM-768, it also makes a one-time ML-KEM-768 key pair and seals
   both public keys under the request key. Otherwise it seals only its X25519 public key. The seal
   is bound to the pairing id and the server address. The two shapes use different labels, so one
   does not open as the other.
4. The new device shows a **confirmation**: 12 characters and a check character, from the SHA-256
   of a label, the pairing id, the server address and the public keys it sealed. When it sealed an
   ML-KEM key, that key is part of the hash. The person types the confirmation into the existing
   device, or the existing device scans it. The existing device answers only the request whose
   keys give that confirmation, so the typed value authenticates the ML-KEM key as well as the
   X25519 key. Before it answers it records, in storage that survives a restart, that this pairing
   code is used up.
5. When the request that matches the confirmation carries an ML-KEM public key, both devices
   support it, and the existing device uses the hybrid seal. It runs HPKE in
   sender-authenticated mode with no plaintext, to the new device's X25519 key, from its own
   one-time private key, and takes the exporter secret. It encapsulates a fresh shared secret to
   the new device's ML-KEM key. It encrypts the account seed and the expiry under a key derived
   from both secrets. The authenticated data of that encryption binds the pairing id, the server
   address, both X25519 public keys, the ML-KEM public key and ciphertext, the HPKE encapsulated
   key, the SHA-256 of the request, and the capability byte. It sends that seal, with its public
   key and the 16 random bytes, under the response key. When the request has no ML-KEM key, one
   device does not support it, and the existing device uses the classical seal: the seed and the expiry
   are the HPKE plaintext, as Appendix C shows for that case, sent the same way.
6. The new device opens the outer seal and checks that the public key, the random bytes and the
   capability byte it read from the code are the commitment it was given. Only then does it open
   the seed. When it sent an ML-KEM key it accepts only the hybrid seal.
   If any check fails it stops and wipes what it opened. It then derives the account's keys,
   checks that the account exists (see Recovering), adds itself to the encrypted list of devices
   together with the SHA-256 of the request it sent, and starts syncing.
7. The existing device reports success when the new device appears in that list with the hash of
   the request it approved. Only a holder of the seed can write that. Both devices erase the one-time keys and the code. A device that
   restarts in the middle of a pairing abandons it.

The server passes these messages along. Without the code it cannot read or change them. With the
code it still cannot make the existing device answer a key the person did not confirm, and cannot
make the new device accept a seed from any key but the one the code commits to. The new device
uses the capability character to choose its request, and does not trust that character until the
commitment check. Changing the character, and the check group with it, makes that check fail, so
the exchange cannot fall back to the classical seal when both devices support ML-KEM.

The hybrid seal uses HPKE's authenticated mode for sender authentication. X-Wing and ML-KEM
have no authenticated mode. A base-mode seal to the new device would let anyone who had seen
the existing device's public key substitute a seed. The existing device
still runs the authenticated X25519 exchange and exports its secret instead of putting the seed
in the HPKE plaintext, then mixes in the ML-KEM shared secret. The key that encrypts the seed
depends on both, so breaking either X25519 or ML-KEM alone does not reveal it, and the new device
still accepts a seed only from the private key the pairing code commits to. The authenticated
data names every public value in the exchange, including the ML-KEM key the person confirmed, the
HPKE encapsulated key and the capability byte. The seed's nonce is derived with its key, because
this exchange seals one message. The hybrid seal protects a captured ciphertext when either
X25519 or ML-KEM-768 survives. Live sender authentication still depends on X25519. During a live
exchange, an attacker who can break X25519 can forge that sender authentication while using an
ordinary public ML-KEM encapsulation.

### Pairing 2: nothing typed

A code whose capability byte has bit 0x02 set starts **pairing 2**. Bit 0x01 keeps its meaning (ML-KEM-768).
A device that predates pairing 2 reads the byte as an unknown capability and refuses the code with
"not a valid code". A device that wants to add such a device offers a code without bit 0x02 (the
steps above, with the typed confirmation). Both kinds of code share the mailbox endpoints. All keys
below are known only to the two devices of one pairing: the server, other pairings and the
account never hold them. Each is fresh for one pairing, used for one kind of message, and never reused.
Every sealed message has its own random 96-bit nonce under a key that seals one message,
or, for the request key, messages that each carry a new random nonce.

1. The existing device (the **host**) makes its one-time key pair, the 16 random bytes and the code, as before, and shows
   the link `<server address>/pair#<code>` as a QR code. A device that opens the link reads the
   server address from its origin and the code from the part after `#`, which no server or proxy
   receives. The page at that address is not part of the protocol.
2. The new device (the **guest**) derives the pairing id and the request key from the code, makes
   a one-time X25519 key pair, an ML-KEM-768 key pair when bit 0x01 is set and it can run it, and
   seals under the request key a **hello**: its public keys, the SHA-256 thumbprint of the key it uses
   for DPoP, its platform, its name and its long-term wrap key (see the key chain below). The authenticated data is the label `pairing-hello`, the
   pairing id and the server address. A hello is not shaped like a pairing 1 request, so neither opens as the other.
3. The host lists the hellos it can open, with name and platform. The person picks the new device.
   Nothing is typed. For the picked hello the host computes the X25519 shared secret with the guest's key,
   the transcript (pairing id, server address, both public keys, ML-KEM key, SHA-256 of the hello, capability byte),
   a MAC key and the **check**. It posts an **ack** as the first response: its public key, the 16 random
   bytes and the MAC of the transcript, sealed under an *ack key* that HKDF derives from the code with
   its own label.
4. The guest opens the ack, checks that the key and the bytes are the commitment in the code, computes the
   same secret and checks the MAC in constant time. Only then does it show the **check**: six decimal digits that HKDF
   derives from the same secret and transcript (a 32-bit value modulo one million; the bias is under one
   part in four thousand). A guest never shows digits before a valid ack, so a person who
   posted a hello with a copied name cannot make the guest show anything: an attacker who knows the
   code cannot compute the shared secret of a hello it did not make for the guest. The host shows the
   same six digits.
5. The person compares the digits and confirms on the host. Only then does the host record the code as used,
   admit the guest's DPoP thumbprint (`POST /v1/devices/approve`) and post the seed as the second response, sealed
   exactly as in pairing 1 under the response key. If the digits differ or nothing is shown, the person
   cancels, and the code is not used. A second ack is never posted for a code: after a mismatch the
   host starts again with a new code.
6. The guest opens the seed and joins as in step 6 of the steps above. The exchange ends as before.

**Direction 2: the new device shows the code.** A browser has no camera of its own to use here, and an existing
device usually does. Capability bit 0x04 (always set with 0x02) makes the new device the maker of the code:
it makes the one-time key pair and the 16 random bytes and shows `<server address>/pair#<code>`, where the code
commits to *its* key. It posts a hello (the six fields above plus its 16 random bytes `r` as a seventh) to
`POST /v1/pairing/request`. The existing device scans the link, derives the pairing id and request keys from the
code, makes its own one-time key pair, and opens only a hello whose key and `r` match the code's commitment, so
a person who learned the code cannot post a stand-in. The rest follows: the existing device posts the ack
(its key, its own 16 random bytes and the MAC) and shows the digits, the new device checks the MAC and shows
the same digits, and the person confirms on the existing device, which approves the thumbprint and posts the
seed to the new device's key. The code names the new device's key, but nothing names the existing device's key,
so the six digits are what authenticate it: a device that is not the scanner computes other digits.
The new device checks nothing against the commitment in the ack or the seed; it accepts the seed only from
the key of the ack it showed digits for.

In pairing 2 the seed in the seal is the whole key chain: a multiple of 20 bytes, from 20 to 320 (at most 16
epochs). The seal's size therefore varies with the chain, and a reader checks the length against that range.

A mailbox keeps up to two responses (ack, seed) and up to four requests. With six digits the only
attack that lasts is a live one against the person's comparison: guessing 6 digits has a one in a
million chance for each pairing, and the code, the ack and the confirmation make a pairing end after one try.
The six-digit check needs an independent review before it is called final.

### Recovering

A new device with the server address and the recovery key has the seed (on an account that has a separate recovery
key it fetches the key chain with it, section 5). The check group catches a
mistyped key. The device derives the account's keys and asks for the **account marker**: a record
with a fixed id that the first device wrote, sealed under the data key. If the marker is missing
or does not open, the device says that no account was found for this key on this server. It never
creates an account by itself: creating one is a separate, deliberate choice at setup.

### Removing one device

An account on a server can ask that a device key be approved before it may sign in. Storing the first recovery
data or the first rotation (below) turns this on and approves every key that holds a live grant, so no signed-in device is shut out; the
approved entry keeps the id of the device's grant. Pairing 2 approves the guest's thumbprint
(`POST /v1/devices/approve`) before the seed is sent. The gate counts only once the account has a recovery key
of its own, so an account whose recovery key is its account key can still be recovered from a new device. A device
that signs in with the authority proof of an account whose gate counts, from a key no device approved, is refused:
403 `device-not-approved`. A device cannot remove itself: 409 `current-device`.

#### Key chain, recovery key and rotation

An account made before draft 14 has one **key** (the 20-byte seed), and its recovery key is that seed. A
removed device that still holds the seed could sign in again, so removal needs a key the removed device does
not have. From draft 14 an account has a **key chain**: one 20-byte key per epoch, `K0` the original seed, up to
`K(e)` for epoch `e`, the number of rotations so far. Devices keep the chain, wrapped by their own keychain or
keystore. The chain holds at most 16 keys: `K0`, which is never dropped because the account id and the inbox keys
come from it, and the newest 15 others (see "The chain slides" below). Until the 16th key, the chain is exactly
`K0 ‖ K1 ‖ … ‖ K(e)`. A device does not store the epoch; it reads it from `GET /v1/devices`.

- The account id comes from `K0` as before and never changes. The authority key and the data key come from `Ke`
  with the same labels as before. The push key, inbox key and X-Wing seed keep coming from `K0`, because the
  senders of inbox items and push payloads hold public parts of them. A removed device that also controls the
  server could read inbox items and push payloads sent after its removal; it cannot read records.
- A record is sealed under the newest data key when it is written, and the envelope does not change.
  A reader tries the newest data key first and then each older one, so a chain of one key behaves as before.
  Old records stay under their keys; nothing is re-encrypted.
- The **recovery key** `R` is a separate random 20-byte secret, shown to the person once as the same
  36-character code as before, and **never stored on a device**. It changes every time a device is removed, because a removed device may still hold it.
  `prk = Extract(salt = "yank-sync/1/recovery", ikm = R)` gives a *recovery handle* (16 bytes), an X25519 *recovery
  seal key pair* and an X25519 *recovery authority key pair* (Appendix C). The server stores the handle, the two public
  keys, a **recovery mac** and a **recovery blob**: the whole key chain sealed to the recovery seal public key with
  HPKE. Every device can seal a new chain to that public key, so every rotation makes a fresh blob; only a holder of `R`
  can open one. A device learns the seal public key from `GET /v1/devices` (`recoveryData`) and checks it against the
  recovery mac, which the account's data key makes over the handle, the authority public key and the seal public key.
  The server cannot make that mac, so it cannot swap in a seal key of its own; each rotation makes the mac again under
  the new data key. A person who lost every device enters `R` and the server address, the device fetches the blob by
  handle (`POST /v1/recovery/fetch`), opens the chain, and signs in with a *recovery proof*: the authority proof made
  with the recovery authority key, sent with `recovery=1`. The server then admits that device's DPoP key at once.
  There is no wait. A removed device holds neither `R` nor the current chain, so it cannot do this.
- Each device has a long-term X25519 **wrap key pair**, kept in its keychain or keystore. It puts the public key in
  its pairing hello (the sixth field; direction 2 adds `r` as the seventh) or, for a device that already belongs to the
  account, sends it with `POST /v1/devices/wrap-key`. The approving device stores it on the server with a **device mac**:
  `HMAC-SHA-256(dataKey_e, F("yank-sync/1/device-mac", account id, thumbprint, wrap key, name, kind))`. The server
  cannot forge a device with a wrap key of its choosing, because it does not know `dataKey_e`. A device without a wrap
  key (an app from before draft 14) cannot be given a new key.
- **Removing a device always rotates the key.** The removing device makes `K(e+1)`. It reads
  `GET /v1/devices`, checks each device mac, and for every remaining approved device with a valid wrap key
  makes a **wrap**: an HPKE sender-authenticated seal (mode_auth) of the **whole key chain** `K(0) … K(e+1)` to that
  device's wrap key from the removing device's own wrap key. A device that missed any number of rotations, up to the
  15 the chain keeps, is brought fully up to date by the wrap it finds. A device whose mac is invalid or that has no wrap
  key is dropped instead: it cannot be trusted to receive a key, and it pairs again. The wrap's plaintext is
  `F(e+1 as 4 bytes, chain)`, where the chain is the `e+2` keys of 20 bytes each (for the first rotation, 00 00 00 04,
  the epoch, 00 00 00 28, two keys), and its HPKE `info` and `aad` are both `F("yank-sync/1/key-wrap", account id,
  e+1 as 4 bytes, recipient wrap key, sender wrap key)`. The server makes the account gated as part of the rotation,
  so every signed-in device is in the list the request must name; a device that has signed in but was never approved
  appears in `GET /v1/devices` under the id of its grant, and has no wrap key, so it is dropped.
  It sends everything in one request, `POST /v1/account/rotate`: the new epoch, the removed device id, the public
  authority key of `K(e+1)`, the **recovery** change (the whole recovery data of a new recovery key: its handle, its two public keys, the new chain
  sealed to its seal public key, and its recovery mac under `dataKey(e+1)`), the **sender**, the wraps (each with the device's new mac under `dataKey(e+1)`) and the ids of the dropped devices,
  which the server also ends. The sender is the removing device's own entry (thumbprint, wrap key, name, kind) with
  `macs`: its device mac under the data key of each key of the new chain except the newest, in the order of the new
  chain, so that a receiver can check the one for the newest key it holds. The server checks that the epoch is the
  account's next one, that `macs` has one entry fewer than the new chain has keys, and that
  the request names every approved device exactly once. Then, in one step, it switches the account's authority key,
  stores the new recovery data (a new recovery key's handle, public keys, blob and mac) and the wraps (a wrap not yet
  collected is replaced by the newer one), deletes the
  removed and the dropped devices (tokens, passkeys, approvals) and refuses the old authority key. Other devices keep
  their tokens.
- A remaining device fetches its wrap with `GET /v1/devices/self/wrap` and opens it. It checks that the chain has
  `min(e+1, 16)` keys for the epoch `e` the wrap names. It then checks in this order, so that a replayed or forged
  wrap never makes it give up its keys. If the first key is not `K0`, or every key of the chain is a key the device
  already holds (an older wrap, or the chain it has), the wrap is acknowledged and ignored. Only after that, if the
  device's own newest key is not in the chain, the slide has dropped it (below). Otherwise its own newest key must be
  in the chain and not the last key, and the keys before it must be keys the device holds, in the same order. The entry of
  `macs` at that position must be the device mac that the device's own newest data key makes over the sender's entry.
  It then checks that its own entry in `GET /v1/devices` now carries the mac that the new data key makes (which only a
  holder of the new key could have set), stores the chain, and acknowledges with `DELETE /v1/devices/self/wrap`. A
  wrap that fails a check is acknowledged and refused. A device that was offline fetches it next time. A device
  whose newest key the slide has already dropped, because it missed more than 14 rotations, finds no such key:
  nobody can vouch for it, and it pairs again. Until a device has collected its wrap it cannot read records of the new
  epoch; it keeps working otherwise. Until then, a removed device that also controls the server can forge a wrap
  for it, if that removed device knew the data key of the newest key the receiver holds; the longer a device stays
  offline, the more removed devices that covers. A device that collects promptly closes this.
- **The chain slides.** When the chain already has 16 keys, a rotation drops the key after `K0` (the oldest key
  that is not `K0`) and its data key, and appends the new key, so the chain stays at 16. `K0` is never dropped:
  the account id, the push key, the inbox key and the X-Wing seed come from it, so a device can always still read
  the records that are sealed under the data key of `K0`. Before it sends the rotation, the rotating device
  makes every record that opens only under the dropped key's data key readable under the data key of the newest key,
  which every approved device holds. It lists every record with `GET /v1/records`, fetches each, tries the
  data keys newest first, and writes back with `PUT /v1/records/{collection}/{id}` and `If-Match` each record that
  opened under the dropped key, sealed under the newest data key. That covers the collections `clips`, `snippets`,
  `quicklinks`, `memory`, `settings`, `devices`, `libraries` and the account marker. Files are sealed under their
  own file keys, which sit inside the records, so they are not touched. The pass keeps no state: after a crash the
  device starts again, and records already written back open under the newest key and are skipped. It lists the
  records one more time just before it sends the rotation and writes back any it still finds. A record that another
  device wrote under the dropped key in that short gap, or that fails to open under any key, is unreadable once
  the key is gone; a device that holds its plaintext writes it again at its next sync. A device that stays offline
  past 14 rotations pairs again (above), so a slide never leaves a device that could have read a record without a way
  to read it.
- **Passkey browsers.** A browser that has published a wrap key is a remaining device like any other: a rotation does
  not drop it and does not delete its passkey. Its stored `wrappedSeed` still holds the old chain until the browser
  replaces it. At its next launch the browser signs in with the passkey (the grant has scope `session`), unwraps the
  old chain, fetches its wrap with `GET /v1/devices/self/wrap`, signs in with the new authority key, uploads the new
  chain with `PUT /v1/web/passkeys/{id}/seed` and acknowledges the wrap. A wrapped seed holds a chain of up to 16 keys.
  A browser whose passkey has no PRF output never has a seed to unwrap, and pairs again as it does at every launch.
- Removing a device also replaces the recovery key. The rotating device makes a new `R`, keeps it in the seed vault
  entry for an unconfirmed recovery key before it sends the rotation, sends the new recovery data inside the rotation,
  and shows the new `R` once after the server accepts it. The old recovery key stops working at that moment. After a
  crash or a 409 `epoch-mismatch`, the device keeps the unconfirmed key only if its handle is the server's current
  handle, and deletes it otherwise. A new account makes its recovery key `R` when it is made, uploads the recovery data
  with `POST /v1/recovery`, and shows `R` once.
- The one place a device holds `R` is the seed vault entry of a recovery key the person has not yet confirmed saving,
  so that setup can be resumed; it is deleted on confirmation and never sent anywhere. A rotating device also keeps
  the new chain in a vault entry until it sees the server at the new epoch with its own entry carrying the new mac;
  a crash between sending and noting the result then loses nothing.
- A rotation wraps the new key only to devices in the list `GET /v1/devices` returns, which is the list the person sees.
  A device that is not in it, or that shows no valid mac, gets nothing, so no hidden device receives the new key.
  Updated apps publish their wrap key by themselves the first time they sync after the update; a device that did
  not is dropped, and the remove dialog says so before it starts.
- The recovery blob always holds the whole chain, so a person who recovers can read every record that is still sealed
  under a key of that chain.
- **A new recovery key without a rotation.** `POST /v1/recovery/replace` swaps the recovery data for data made with a
  new recovery key and leaves the account key alone. The old recovery key stops working. The server records when the
  recovery data was last set (account creation, a replacement or a rotation); `GET /v1/devices` returns it as
  `recoverySetAt`. The request carries the epoch of the chain the blob seals, and the server refuses it with 409
  `epoch-mismatch` when that is not the account's epoch, so a device that missed a rotation cannot put an old chain
  back. Such a device collects the new key first and tries again.
- Senders skip any device that the encrypted device list names but that `GET /v1/devices` does not list, once
  the account is gated. An entry of the encrypted list cannot be deleted, so this is what stops a removed
  device from receiving push wakes. A device in the encrypted list is matched to its server entry by the hash of
  its pairing request, by its `ref`, or, for the current device, by its id.
- **Migration.** An account whose recovery key is its seed moves to this scheme when the person chooses "Set up a
  separate recovery key" on an updated device: it makes a recovery key `R`, seals the chain to the recovery seal key
  and uploads the recovery data with `POST /v1/recovery`, which also turns the gate on (admitting every key that holds
  a live grant). No device is dropped and the account key does not change, but from then on a key that only knows the
  account key, such as a device removed before this, can no longer sign in. A rotation seals the new chain to the
  recovery seal key, so a device that removes a device on an account without recovery data first makes the recovery
  key and uploads it (`POST /v1/recovery`), then rotates, in the same action; the person is shown the new recovery key
  once. Every rotation after that brings a new recovery key too. An app from before draft 14 keeps working until the first rotation, after which it cannot sign
  in, because the authority key changed, and shows that the device must pair again. A device whose refresh token has
  expired (60 days without use) cannot fetch its wrap after a rotation, because its old authority key is refused, and
  pairs again.

Every key above is known only to the devices of the account and, for `R`, to the person. The server holds public keys,
wrapped blobs and macs. Each wrap is sealed for one recipient and one epoch with a fresh key and nonce, and a chain
key is never used for two epochs.

`POST /v1/devices/approve` also takes an optional `"requestHash"`, the SHA-256 of the pairing request
(unpadded base64url). `GET /v1/devices` returns it as `"requestHash"`. The device's entry in the encrypted device list holds
the same hash, which is how a client joins the two lists; an entry that no server device matches is not shown.

### Invite links

`yank-sync invite` makes a single-use token and prints `<server address>/invite#<payload>`.
The payload is unpadded base64url JSON: `{"v":1,"t":token,"w":web client address,"h":{header:value}}`, where `w` and `h`
are present when the owner set `webClientAddress` and `inviteHeaders`. The token is stored as its SHA-256 and
is valid for one second to 30 days. `POST /v1/accounts` accepts it in `Yank-Enrol` in place of the operator's
token, once: the same token for the same account answers again, so a lost answer can be repeated. A
client reads the address, the token and the headers from the link, so a person types none of them.
`GET /v1/info` adds `"web"` (the web client address, when set) and `"features"` (a list that includes
`pairing-2`, `devices`, `enrol-invites` and `notice-push`) so that a client can tell what this server does.

## 6. Records

A record is one clip, one snippet, one quicklink, one Saved note, page, meeting or file, one notice, one memory item or forget marker, the synced settings, or the list of device names.

Stored by the server for each record: its **id** (16 random bytes; never derived from content), its
**collection**, a 32-byte **write salt**, the **ciphertext**, and a **position**.

- **Key per sealing.** Each time a device seals a record it picks a fresh random write salt. HKDF
  over the data key, with the write salt as salt and a label, the collection and the record id as
  info, gives 44 bytes: the AES-256-GCM key and nonce. Sending the same sealed bytes again after a
  network failure is fine. Content that changed in any way is sealed again with a new salt.
- **Binding.** The additional authenticated data is the protocol version, the account id, the
  collection, the record id and the write salt.
- **Content.** The plaintext is a versioned JSON object, padded with zero bytes to hide its exact
  length (Appendix C). [SYNC-ITEMS.md](SYNC-ITEMS.md) documents the fields and change clocks
  that client codecs read and write to match the logical records in iCloud sync. The source of
  a clip, the page address or file path it was copied from, has its own change clock.
- **One shape for everything.** Snippets and quicklinks follow the clip's rules. Both sync routes
  read and write the same logical item, so the merge rules exist once, in the shared core, and are
  not restated here.
- **Deleting.** A deleted item becomes a small record holding its id and the time of deletion, and
  that record is kept for good, on the server and on every device. An old copy that reappears is
  therefore deleted again on arrival.

### Positions

- The server gives every accepted write the next **position**, a number that only grows within an
  account. It is only a bookmark for "send me what came after". It proves nothing.
- A write to an existing record names the position it was based on. If the record has moved on, the
  server answers with the current record and changes nothing. The device merges and writes again.
  A new record is written with "must not exist".
- A device stores what it applied and the bookmark it reached in one step, so a crash cannot move
  the bookmark past data it never stored.
- Once a week, and after any sync error, a device asks for the list of all record ids with their
  positions and fetches whatever it lacks. This repairs an honest server's gaps. A hostile server
  can still hide records, as the threat table says.

### Files

Images and long texts are stored as files beside their record.

- Each file has a random 16-byte id and a random 32-byte file key. The record's encrypted content
  holds the file's id, key, exact length, number of chunks and the SHA-256 of the whole file.
- A file is split into chunks of 1 MiB, each sealed with AES-256-GCM under the file key. The nonce
  is the chunk number, counted from zero, as 11 bytes, then one byte that is 1 for the final chunk
  and 0 otherwise. The file id is authenticated with every chunk. An empty file is one final chunk
  with no content.
- A device shows a file only after it has every chunk in order, exactly one final chunk, the
  expected length and the expected hash.
- A file is sealed once and its bytes never change. Content that changed gets a new id and key.
- A file belongs to one record. A device asks the server to delete a file only after the server
  has accepted its own write of that record which no longer names the file. It never deletes a
  file on the strength of an older copy of a record.

**Large files.** Saved files, voice recordings, page text, meeting transcripts and file clips use the
same sealing as images. A client streams and hashes the source while sealing the 1 MiB chunks.
It uses `/v1/files/{id}/upload` for every file when `/v1/info` advertises `"resumableUpload": true`.
Otherwise it uploads the same bytes in a single `PUT /v1/files/{id}`. A download resumes with `Range`.

- `POST /v1/files/{id}/upload` with `{"length": L}` starts or resumes the upload. `L` is the total
  stored length in bytes, including the version byte and every sealed chunk, as for `PUT`. The answer
  is 200 `{"offset": n, "done": false}` with the number of bytes already stored. A completed file
  of that length answers 200 `{"offset": L, "done": true}`. An existing upload or file of another
  length answers 409 `conflict`.
- `PATCH /v1/files/{id}/upload` sends `Yank-Upload-Offset: n` and a `Content-Length` that matches the
  body. Send at most 4 MiB, with the version byte at offset zero and whole sealed chunks after it.
  Each full sealed chunk is 1,048,592 bytes. The final chunk may be shorter. The server discards a
  short body and keeps the previous offset. A wrong offset answers 409 `{"offset": current}`.
  The answer is 200 `{"offset": new, "done": false}` until the last byte. On completion the server
  publishes the file atomically and answers 201 `{"offset": L, "done": true}`.
- `DELETE /v1/files/{id}/upload` drops a pending upload and answers 204. The server also drops an
  upload after 24 hours without a successful start, resume or append. `GET /v1/files/{id}` can read
  the file once it is complete.

After a failure, ask with `POST` for the current offset. Divide that offset by 1,048,592 and round
down to find the next chunk number for an unfinished upload. Re-seal from that chunk's plaintext
position with the original file id and key. Keep the pending id and key with the item across app
restarts.

`L` above `maxFileBytes` from `/v1/info` (256 MiB by default) answers 413 `file-too-large`. The full
declared length of a pending upload counts toward the account quota until the upload is completed,
cancelled or removed. A write that would exceed the quota answers 413 `quota-exceeded`. The client
shows that the account is full. Devices that sync only through iCloud keep large files on the device
where they were saved and say so.

## 7. Talking to the server

All requests use HTTPS to the address the person entered: scheme, host and port. Plain HTTP is
accepted only for an address on the device itself, which is how the server is tested. That plain
HTTP is a deliberate test exception to RFC 9449's HTTPS rule. A device never follows a redirect
and never sends an access token or a refresh token anywhere else. "The server address" in this
document always means that exact address. Every route path in this document is ASCII letters,
digits, `/`, `-` and `_`. Before it dispatches a request, the server refuses a path that contains
`%`, an empty segment or a dot segment (`.` or `..`), with 400 `bad-request`. The raw path that
`htu` covers is the path that routes. A client signs in with its authority key or a passkey
(section 13) and then sends an access token on each request that needs one. Every request that
carries an access token, and every request to the challenge endpoint, the token endpoint, account
creation, or passkey login begin or finish, also carries a DPoP proof. The challenge endpoint, the
token endpoint, account creation and passkey login begin require a server nonce. The server keeps
only a hash of each token and compares hashes. The authority key never leaves the device: the
server stores the authority public key. Access keeps strangers off the server; it protects no
content, since the server is not trusted with any.

| Request | Purpose |
|---|---|
| `GET /v1/info` | protocol versions, size limits and resumable upload support. No credential required |
| `POST /v1/oauth/challenge` | ask for a sign-in challenge (section 13); a DPoP proof and a server nonce; no token |
| `POST /v1/oauth/token` | exchange an authority proof or a refresh token for an access token (section 13); a DPoP proof and a server nonce |
| `POST /v1/accounts` | create an account; the operator's enrolment token or a valid invite; a DPoP proof and a server nonce |
| `POST /v1/pairing/request`, `POST /v1/pairing/response`, `POST /v1/pairing/fetch` | the pairing messages, with the pairing id in the body; no credential; rate limited; several requests may wait under one id |
| `GET /v1/changes?after=N&wait=S` | records after a bookmark, and how many inbox items are waiting; waits up to S seconds when there is nothing new; access token of scope `session` or `account` |
| `GET /v1/records` | every record id with its position, for the weekly check; access token of scope `session` or `account` |
| `PUT /v1/records/{collection}/{id}` | conditional write; access token of scope `session` or `account` |
| `POST /v1/files/{id}/upload` | start or resume an encrypted file upload (section 6) with an access token of scope `session` or `account` |
| `PATCH /v1/files/{id}/upload` | append sealed chunks at the requested offset (section 6) with an access token of scope `session` or `account` |
| `DELETE /v1/files/{id}/upload` | cancel a pending upload with an access token of scope `session` or `account` |
| `PUT /v1/files/{id}`, `GET /v1/files/{id}`, `DELETE /v1/files/{id}` | upload an entire encrypted file, download a completed file or delete one with an access token of scope `session` or `account` |
| `POST /v1/push` | ask the relay, through the server, to notify one device (section 8); access token of scope `account` |
| `PUT /v1/inbox/key` | register the account's inbox key record (section 10); access token of scope `account` |
| `GET /v1/inbox/key` | read the account's registered inbox key record; access token of scope `session` or `account` |
| `POST /v1/inbox/tokens`, `GET /v1/inbox/tokens`, `DELETE /v1/inbox/tokens/{id}` | create, list and revoke inbox tokens; access token of scope `account` |
| `POST /v1/inbox` | hand an item the sender already sealed to the inbox; the bearer is a webhook or agent inbox token |
| `POST /v1/inbox/email` | hand a raw RFC 822 email to the inbox; the bearer is an email inbox token |
| `GET /v1/inbox`, `DELETE /v1/inbox/{id}` | collect sealed inbox items and remove one; access token of scope `session` or `account` |
| `POST /v1/shares`, `GET /v1/shares`, `DELETE /v1/shares/{id}` | create, list and remove share links (section 12); access token of scope `session` or `account` |
| `GET /v1/shares/{id}`, `POST /v1/shares/{id}/open` | public read of a share; no credential |
| `GET /v1/grants`, `DELETE /v1/grants/{id}` | list grants of the token's account, and revoke one (section 13). Scope `session` may revoke only its own grant; revoking any other needs scope `account` |
| `GET /v1/web/passkeys` | list passkeys (section 13); access token of scope `session` or `account` |
| `POST /v1/web/passkeys/register/begin`, `POST /v1/web/passkeys/register/finish`, `PUT /v1/web/passkeys/{id}/seed`, `DELETE /v1/web/passkeys/{id}` | register, update wrapped seed and revoke passkeys (section 13); access token of scope `account` |
| `POST /v1/web/passkeys/login/begin` | start discoverable passkey sign-in (section 13); a DPoP proof and a server nonce; no access token |
| `POST /v1/web/passkeys/login/finish` | finish discoverable passkey sign-in (section 13); a DPoP proof from the same key and origin as begin; no token yet |
| `POST /v1/libraries`, `GET /v1/libraries`, `GET /v1/libraries/{id}`, `DELETE /v1/libraries/{id}` | create, list, inspect and delete shared snippet libraries (section 14); access token of scope `session` or `account` |
| `POST /v1/libraries/{id}/invites`, `POST /v1/libraries/invites/{inviteId}/accept` | create and accept one-time library invite links; access token of scope `session` or `account` |
| `DELETE /v1/libraries/{id}/members/{memberId}`, `POST /v1/libraries/{id}/rotate` | leave a library, or remove members and rotate the library key; the rotation names its id and a retry of that id returns the summary stored for that commit; access token of scope `session` or `account` |
| `POST /v1/libraries/{id}/activations`, `GET /v1/libraries/{id}/history`, `GET /v1/libraries/{id}/rotations/{rotationId}` | store activations for one committed rotation, read the caller's key boxes and activations, and ask whether one rotation id was committed; access token of scope `session` or `account` |
| `GET /v1/libraries/{id}/changes`, `GET /v1/libraries/{id}/snippets/{snippetId}`, `PUT /v1/libraries/{id}/snippets/{snippetId}` | read and write encrypted library snippets; access token of scope `session` or `account` |

Macs and PCs learn of changes by waiting on `changes`. No push service is involved for them.

## 8. Push for iPhone and iPad

iOS does not let an app wait on a server in the background. A push to Apple can only be sent with
the app publisher's key, so pushes pass through one relay that the Yank project runs.

- **Registering.** The iOS app registers its Apple device token with the relay itself and receives
  a random *push handle*, which expires unless renewed. It stores the handle in the encrypted list
  of devices and gives the server only the handle. A server can therefore push only to devices
  that chose it, and never learns an Apple token.
- **Receiving clips.** The optional `receivesClips` device field says whether the phone shows
  clips sent on purpose. An absent field means no. The handle can still receive silent wakes.
- **A clip sent on purpose.** When the person chooses "Send to iPhone" on another device, that
  device seals a small message for the phone: the clip's id, the start of its text, a message id
  and an expiry time at most one day ahead. The key and nonce come from HKDF over the push key
  with a fresh random salt, as for a record, and the message is bound to the account id and the
  phone's device id. The server hands it to the relay with the handle. The
  phone opens it, refuses an expiry more than a day ahead, and claims the message id in durable
  storage before it shows any text, so a repeat shows nothing new. If the phone runs out of time, iOS shows the notification without content. A message that does not open, is addressed to another device, has expired
  or was already seen becomes a notification without content, because iOS shows something for
  every visible push.
- **A notice.** Alerts from another device (keep-awake finished or stalled, a meeting about to start)
  use the second visible kind, `notice`. The sending device seals a small message for the phone with the
  same key, binding and replay claim as a clip, and the relay shows a fixed notification. Unlike a clip,
  the sealed message carries its own title and body and says what kind of notice it is. The Notification
  Service extension opens the message, claims its id, and replaces the fixed title and body with the
  sealed ones. When the person turned on app lock, or the message does not open, the phone keeps the
  fixed text. The same notice is also written to the `notices` collection (section 6), which is how
  computers and Android receive it and how a day's history is built. A phone that cannot be reached by
  the relay finds the record the next time the app syncs.
- **Everything else.** After ordinary changes the device that made them may ask, through the
  server, for a silent wake-up that carries no data. The server and the relay allow at most
  three per phone and hour, as Apple asks. Apple may delay or drop it. The host app also
  catches up when opened and writes a local view of recent text clips to its App Group.
  The keyboard reads that view and has no network access of its own.
- **What the relay can do.** It sees handles, Apple tokens, which server asked, sizes and times.
  It can drop, delay or repeat a push, and can show a notification of its own without content. It
  limits pushes per handle and per server and keeps no history.

## 9. Versions and encodings

- Every stored object and every sealed message starts with a version number. This document
  describes version 1, except a shared library's metadata and snippets, which start with 0x02
  (section 14). A device refuses a version it does not know.
- Support for ML-KEM is not a version, and a device never learns it from the server.
  `GET /v1/info` does not advertise it. A device advertises capability 0x01 only after the
  runtime check in section 2. In pairing, the existing device's support is the
  capability character in the pairing code, and the commitment binds that character to its
  one-time key. The new device's support is its own: it seals an ML-KEM key only when that
  character is 0x01 and its own runtime check succeeds. In the inbox, a sender's support is
  its own. The account's X-Wing public key is the key inside the inbox key record a device
  registered. A version-2 send key carries that record. A version-1 send key carries only the
  X25519 public key and sends a classical item. A device never takes a key, or the choice of
  seal, from the server.
- Everything that is hashed, sealed or used as HKDF input is built from a fixed list of fields in a
  fixed order. Each field is a 4-byte big-endian length followed by its bytes. Numbers are 8 bytes,
  big-endian. Text is UTF-8. The first field is always a label naming the purpose, such as
  `yank-sync/1/record` or `yank-sync/1/pairing-request`, so bytes made for one purpose can never
  be taken for another.
- An X25519 public key is its 32 bytes as in RFC 7748. Every X25519 result that is all zeros is
  refused before it is used, as RFC 9180 requires.
- AES-GCM under a key derived from a pairing code uses a random 12-byte nonce for every message.
  A message that is sent again after a failure is the same sealed bytes, never a new sealing.
- An access token, a refresh token and the pairing id never appear in a web address or a log.
- Codes shown to a person use 32 characters that cannot be confused with one another, ignore case
  and spacing, and end in a check group.
- Appendix C gives the exact bytes of every key, code and sealed object. The three platforms are
  checked against one shared set of test vectors, including the vector for this HPKE suite and
  mode from the set published with RFC 9180. The `pairing_pq` and `inbox_pq` sections are the
  hybrid seal. The `library_pin`, `library_rotation`, `library_key` and `library_activation`
  sections are the library invite tag, the epoch-1 checkpoint and one rotation id, and one
  sender-authenticated key box and activation. The `library_meta` and `library_snippet`
  sections are format-2 metadata and one format-2 snippet. The Go vector test calls `crypto/mlkem/mlkemtest.Encapsulate768` with the recorded
  randomness and checks that ciphertext and shared secret. A platform whose ML-KEM API can only
  encapsulate at random still checks by decapsulating that ciphertext. The inbox ciphertext is a
  fixed X-Wing seal, checked by opening it: the public X-Wing seal draws its own randomness, and
  that randomness is not an input of the platform API.

## 10. Inbox

A device derives the inbox X25519 key from the account seed, as in Appendix C. A device whose
runtime check shows it can run X-Wing also derives the 32-byte X-Wing seed and registers both
public keys as one **inbox key record** with `PUT /v1/inbox/key`. A device that cannot run X-Wing
registers the same record with the X-Wing public key absent. The record is a version byte, the
32-byte X25519 public key, a 2-byte length and the X-Wing public key (1216 bytes, or no key when
the length is zero), then an extension list. Those 1216 bytes are the ML-KEM-768 public key
followed by the X-Wing X25519 public key. This document accepts only an empty extension list.
A library pin is not an extension of this record. The owner keeps it as a hash in its `libraries`
record (section 14). Every
parser validates the complete record before it uses any field: the version, both lengths, that a
present X-Wing key parses as a native X-Wing public key, and that the extension list is fully
consumed. A client that cannot run X-Wing checks the record's lengths and structure only and
never uses the X-Wing key; it does not refuse the record. It refuses an unknown extension id.
This document accepts only a count of zero. The server does those checks and answers 400 for a
record this document does not accept.

Registration is monotonic for one account and one X25519 public key. Replacing a record that has
no X-Wing key with a record that has one is allowed. Once the account has registered an X-Wing
key for that X25519 key, a later registration of the same X25519 key with the X-Wing key absent
is refused with 409 `inbox-key-downgrade` and the stored record is left as it was. A registration
that still carries an X-Wing key replaces the record. A registration whose X25519 public key
differs also replaces the record. Items already stored stay sealed as they
arrived, and a device opens an item with the private keys derived from the seed.

The person creates named inbox tokens. Each is a `webhook`, an `agent` or an `email` token.
`POST /v1/inbox/tokens` returns the token once. The server stores only its SHA-256.
`GET /v1/inbox/tokens` lists the id, name, kind, creation time and last use.
`DELETE /v1/inbox/tokens/{id}` revokes one. A name is 1 to 64 bytes of UTF-8 and contains no
control characters. An account has at most 32 tokens. These calls need an access token of scope
`account`. A browser grant of that scope, from an origin in `webOrigins`, may make them.

A `webhook` or `agent` token is used through a **send key**, which a device composes when the
token is created and shows once in place of the bare token. A version-1 send key carries the
server address, the account id, the token, the token's name and kind, and the 32-byte X25519
inbox public key. It stays valid and sends a classical item. A version-2 send key carries those
same fields and the full inbox key record in place of that public key. A device issues a
version-2 key only after `PUT /v1/inbox/key` of that same record has succeeded, and it issues one
whose record contains an X-Wing key only after that registration has succeeded. A browser grant
cannot call that route, so a browser issues only a version-1 key. The key material is derived on
the device. It never comes from the server, so a server that registers a different record cannot
read what is sent.

`POST /v1/inbox` carries `Authorization: Bearer` and a `webhook` or `agent` inbox token, and no
account header. An `email` token is refused. The sender seals; the server never sees the text and
accepts no clear text on this route. A sender holding a version-2 key whose record contains an
X-Wing key, and that can itself run X-Wing, seals with the hybrid construction in Appendix C and
does not fall back to the classical seal. A sender holding a version-1 key, a sender that cannot
run X-Wing, or a record with no X-Wing key, seals with classical HPKE to the X25519 key.
Neither asks the server which seal to use.

The classical body is JSON `{"id","inboxKey","enc","ciphertext"}`: a fresh random 16-byte item id
the sender chose, the 32-byte X25519 public key, and the HPKE `enc` and ciphertext of the item.
`enc` is 32 bytes. The hybrid body is that object plus `inboxXWing`, the 1216-byte X-Wing public
key, and its `enc` is 1120 bytes. The server rejects any other field, and an `enc` of any other
length. It checks that the posted keys equal the registered record, and that a hybrid post
names a record whose X-Wing key is present (409 `inbox-key-changed` otherwise, so the person
makes a new send key after an account key change), that the id is not in use (409 `exists`), and
that the ciphertext is at most 2 MiB
plus the HPKE tag, and stores the item id, `enc`, ciphertext and time. With no inbox key
registered, the answer is 404. At most 1024 items may be waiting; a further post answers 429.
Posts are limited to one a second per token, with a burst of ten. The last-use time changes only
when an item is stored. A device that opens the item ignores the sealed `source` and `kind` and
labels the clip with the token name and kind the server lists for that item, so a send key cannot
pose as another token. It selects the suite from the length of `enc`: 32 bytes is the classical
seal and 1120 bytes is the X-Wing seal. Any other length is refused. A device that cannot open
an X-Wing item leaves that item queued, continues with the items after it, and tells the person
once that another device can import it. It does not delete the item, and it does not fail the
rest of the collection.

`POST /v1/inbox/email` carries `Authorization: Bearer` and an inbox token of kind `email`, and no
account header. Tokens of other kinds are refused. The body is a raw RFC 822 message with
`Content-Type: message/rfc822`, within the file size limit (allowing for MIME transport encoding).
On arrival the server parses the headers and MIME parts in memory: it extracts the decoded subject,
the sender from the `From` header, the plain-text body (converting `text/html` to plain text when
no `text/plain` part is present), and attachments whose decoded bytes fit within the account's file
size limit. The server can run X-Wing. When the registered record has an X-Wing key, it seals
the resulting JSON with the hybrid construction; when that key is absent, it uses the classical
construction. A refused downgrade leaves the X-Wing key in place, so email sealing stays on the
hybrid construction. It wipes the plaintext buffers, stores only the sealed item in the inbox, and keeps
nothing in plain text. It shares the inbox item cap, account quota and per-token rate limit with
`POST /v1/inbox`.

A device collects with `GET /v1/inbox` and removes one item with `DELETE /v1/inbox/{id}`.
`GET /v1/changes` always includes the number of items waiting. A call that is already waiting
returns early when that number changes from the number it saw at the start. It does not return at
once merely because the number is above zero. A device that wants the items asks for them.

The device imports an item as a clip record whose id is the inbox item's id, with the condition
that the record must not already exist, so only one device imports it. For an `email` item the clip
is labelled `From email · <sender>` (or `From email` when the sender is absent), includes the
subject when present, and imports image or text attachments as additional clip records using
deterministic ids derived from the inbox item id and attachment index so duplicate imports cannot
occur across devices. It then deletes the inbox item. An item it can never import (one that does not open or parse, or
whose `save` is refused) is deleted too; an item that waits for another device or a network stays queued.
A webhook or agent clip is marked as arriving
from the server, with the token's name, and not as coming from a device.

A `webhook` item may carry `save`, which is `"page"` or `"note"`, inside the sealed JSON. The device then
imports it into the `saved` collection instead of the clips, with the same id and the same condition that the
record must not already exist. A `page` item has the web address as its text, the page title as its title, and
at most one attachment named `page.txt` that holds the readable text. The device keeps that text as the page's
`text` file when it is at most 2 MiB. When the text is larger, cannot be read, or the attachment has another
name, the device keeps the address alone. A `note` item has the selected text
as its text, cut to 64 KiB. Any other `save` value, a `save` on an `agent` or `email` item, and an attachment on
a `note` are refused as invalid. A device that does not know `save` imports the text as a clip, as before.

## 11. An agent

The agent tool runs on the person's own machine, not on the server. `yank-send mcp` is a local MCP
server over standard input and output (JSON-RPC 2.0, protocol version `2025-06-18`) with one tool,
`put_on_clipboard`, taking `text` and an optional `title`. It reads a send key of kind `agent`,
seals the item as `yank-send` does, and posts it to `POST /v1/inbox`. It follows section 10.
A version-2 send key whose record has an X-Wing key is sealed with the hybrid construction when
the tool can run X-Wing. A version-1 send key sends a classical item. No tool reads anything. The
success text is `accepted`, and the tool never echoes the submitted text. The sync server has no
agent endpoint; an agent that cannot run `yank-send` cannot send to the inbox. On a Mac, Yank's own
local agent connection is a separate, local-only route that never touches the sync server.

## 12. Share links

A device makes a random 32-byte key `K` that never reaches the server. It seals the shared item as
in Appendix C. `POST /v1/shares` sends the id, the ciphertext, an expiry at most 30 days ahead, and
`oneView`. The link opens in a configured standalone web client:
`<client origin>/#/s/<percent-encoded server address>/<id>/<K in unpadded base64url>` (and the web
client also accepts `<client origin>/s#<server>/<id>/<key>`). Everything after `#` stays in the
browser fragment, so neither the client host nor the sync server sees `K`, and the sync server
never serves the page code. A link opens only that one item. The sealed JSON’s kind is
`text`, `image`, or `tool`. A tool share carries that tool’s name, the things it touches, its
manifest and its entry, and nothing else.

`GET /v1/shares/{id}` is public. It returns the expiry and `oneView`, and, when
the share is not one-view, the ciphertext. A one-view share does not return its ciphertext from a
GET, and a GET does not delete it, so a preview that only fetches the link cannot use up the view.
The ciphertext of a one-view share comes only from `POST /v1/shares/{id}/open`, which deletes the
share in that same step, before the response. If that response is lost, the view is still used up.
Opening a share that is not one-view returns the ciphertext and leaves the share in place. An
expired share, and one already opened, is gone and answers 404. The owner lists shares with `GET /v1/shares` and removes one
with `DELETE /v1/shares/{id}`.

Public responses send `Cache-Control: no-store` and `Referrer-Policy: no-referrer`, including
errors, and are limited per address to five a second with a burst of twenty. The ciphertext is at
most the file limit. An account has at most 256 shares. An id another account already holds
answers 409. A public open still works.

## 13. Grants, passkeys and optional OIDC

The web client is a standalone static build hosted on its own origin, separate from the sync
server. The sync server is API-only and never serves HTML. The browser never asks for the recovery
key; the recovery key stays in the native apps for account recovery. When the browser removes a device, or the person
asks for a new one, it makes the new recovery key, keeps it in its device store until the person confirms saving
it, and shows it once. A person enters their sync
server address in the client (stored in `localStorage`) and signs in with a passkey or a pairing
code approved on one of their devices. Once the tab holds the seed, from a passkey unwrap or from
pairing, it signs in with the authority grant and receives a browser grant of scope `account`. The
unwrapped account seed lives only in tab memory for the lifetime of the tab; reloading the page
asks for the passkey again to unwrap the seed. The browser keeps one non-extractable device key
per server in IndexedDB, and the refresh token beside it, and reuses both across tabs and reloads
(section 4). A tab that finds that grant already stored uses it instead of signing in again. A
tab whose refresh fails reads IndexedDB again before it asks the person to sign in. After a
rejection, the browser clears the unwrapped seed before any new sign-in attempt.

The sync server is the authorization server. A self-hoster runs no separate identity provider. The
optional OIDC gate below stays an outer check. End-to-end keys stay derived from the seed.

### Grants

A **grant** is one signed-in client. It has `id`, `name`, `kind` (`app` or `browser`), `scope`
(`account` or `session`), `createdAt` and `lastUsedAt`. The authority grant and account creation
issue scope `account`. Passkey sign-in issues kind `browser` and scope `session`, bound to that
passkey. An account has at most 64 grants. A grant whose refresh token has expired does not count
toward that limit. `GET /v1/grants` lists the grants of the token's account, and no others.
`DELETE /v1/grants/{id}` first looks the id up in that same account, and answers 404 when it is
absent. It then checks scope: a `session` grant may revoke only itself, and naming another grant
answers 403. A grant of scope `account` may revoke other grants on the account, and a browser
grant of that scope may do so too. Revoking a grant ends its refresh token and every access token
issued from it at once. A grant may revoke itself, which is signing out. Scope `session` may list grants. Revoking any other grant
needs scope `account`. Issuing a grant past 64 answers 429. The server checks that limit
after it has ended any grant the same account and key thumbprint already had, so the replacement
itself is not what pushes the account over the limit.

One account and one key thumbprint have at most one grant. Issuing a grant for a thumbprint that
already has one on that account ends the earlier grant, and its tokens, first. A browser reuses its one device key and its stored refresh token (section 4). A tab
that finds that grant uses it, so a reload does not sign in again. Issuing a grant when none is
stored still replaces any grant that same account and key already had.

When that replacement turns a browser grant of scope `session` into an authority grant on the same
account and the same key thumbprint, the new grant keeps the passkey association. Revoking the
passkey revokes the new grant.

Each grant has one refresh token: 32 random bytes, unpadded base64url, bound to the same device
key as its access tokens. The server stores only the SHA-256 of the refresh token and of each
access token, as it does for an inbox token. The refresh token is not rotated. A refresh answers
with a new access token and no refresh token, so a lost answer cannot lock the device out. The
refresh token ends 60 days after `lastUsedAt`. The server sets `lastUsedAt` when it creates the
grant, and moves it forward when a refresh succeeds or a request presents an access token from
that grant. Revoking the grant ends the refresh token sooner.

An access token is 32 random bytes, unpadded base64url, valid for 10 minutes, and bound to one
key thumbprint. It is sent as `Authorization: DPoP` and the token. The token identifies the
account. The server keeps at most 256 live access tokens per grant and drops the one that expires
soonest when a new one would pass that. An unknown access token answers 401. Scope `session` is accepted for changes, records, files, listing and deleting inbox
items, reading the inbox key, creating, listing and deleting shares, listing grants and revoking its own grant, listing
passkeys, and shared snippet library operations. It is not accepted for creating an account,
push, registering an inbox key, inbox tokens, registering,
updating or revoking passkeys, or revoking a grant other than its own. Anything not in the first
list requires scope `account`.

A device that still knows the seed can always sign in again with the authority grant. Revoking a
grant does not shut that device out. Only a change of account key does (section 5). The clients
choose not to: a native app whose refresh and authority sign-in both answer `invalid_grant` asks
to be paired again, and a browser whose refresh answers `invalid_grant` discards the seed it holds
in memory and signs out in every tab, so a revoked browser needs a passkey or a pairing code to
come back. A client that signs out or disconnects revokes its own grant first, and still forgets
its tokens when that request fails. A revoked or unknown access token answers 401. A revoked or unknown refresh token answers 400
`invalid_grant`. Revoking a grant in the ordinary way deletes its hashes, and a later use of an access
token from it answers 401. A later use of its refresh token answers 400 `invalid_grant`.

When optional OIDC is enabled, every request that uses a browser grant, and every browser
`Origin`-bearing request, also requires a valid `Yank-OIDC` grant header (the opaque grant from
the OIDC exchange), except the routes named under the OIDC gate as exempt.

### DPoP

Each app install and each browser profile has one device key (section 4). The **key thumbprint**
is the RFC 7638 JWK thumbprint of its public key, SHA-256 then unpadded base64url (Appendix C).
The server binds the grant and its tokens to that thumbprint.

Every request that carries an access token carries a `DPoP` header, and so does every request to
the challenge endpoint, the token endpoint, account creation, and passkey login begin and finish.
The header is a compact JWS with `alg` `ES256` and `typ` `dpop+jwt`, as Appendix C defines. The
payload has `jti` (at least 16 random bytes, unpadded base64url), `htm`, `htu` and `iat`. It has
`ath`, the unpadded base64url SHA-256 of the access token's ASCII bytes, when an access token is
sent. It has `nonce` when the route requires one.

Both sides build `htu` from the server address of Appendix C (scheme, host and explicit port) and
the request path exactly as sent. Percent-encoding is left unchanged. `htu` includes no query and
no fragment. The server compares it with its configured public address plus the raw request path,
not a decoded one. Before dispatch the server refuses a path that contains `%`, an empty segment
or a dot segment (`.` or `..`), so the raw path `htu` covers is the path that routes (section 7).
The setting is `publicAddress` (`YANK_SYNC_PUBLIC_ADDRESS`), a server address in the form Appendix C
gives. With none set, the server uses the address it listens on, written in that form. It never
consults the `Host` header or a forwarding header. A server behind a proxy or a tunnel must set
the public address. When it listens on a wildcard address and no public address is set, it refuses
every proof. Plain HTTP on the device itself, which section 7 allows for tests, is a deliberate
exception to RFC 9449's rule that this address be HTTPS.

The server validates a proof as RFC 9449 section 4.3 lists. There is exactly one `DPoP` header.
The value is a well-formed compact JWS with `typ` `dpop+jwt` and `alg` `ES256`. The `jwk` is a
public key and has no private member. The signature verifies. `htm`, `htu` and `iat` match the
rules in this section. `nonce` is present where this document requires one. When the request
presents an access token, `ath` is present and the server recomputes it from that token. The
`DPoP` header is at most 8 KiB, and `jti` is at most 64 characters. The server accepts `iat` no
more than five minutes from its own clock, and refuses a proof whose `iat` is earlier than the
server's own start time, so a restart cannot reopen the replay window. It stores SHA-256 of
`F(thumbprint, jti)`, the 32 raw bytes of the thumbprint before base64url and the `jti` text,
and not the pair itself. It
reserves that hash atomically until the acceptance window ends, five minutes after `iat`, and
refuses a repeat. The reservation holds across every worker that can accept the proof. The server runs as
a single process. A proof these checks reject is `invalid_dpop_proof`. When a token is
presented, a proof whose thumbprint differs from that token's binding is rejected the same way.

The challenge endpoint, the token endpoint and account creation require a server nonce, and so
does passkey login begin. A nonce is 32 random bytes, unpadded base64url. The server accepts one
it issued in the last 60 seconds, on any of these routes. A request without a valid nonce answers
400 `use_dpop_nonce` and sends a fresh `DPoP-Nonce` header. Answers from those routes carry
`Cache-Control: no-store`. Resource requests, and passkey login finish, do not require a nonce.
The server bounds how often an address may be issued a nonce, using the sign-in rate limit's
numbers: a burst of ten, then one every five seconds. Past that limit the answer is 429
`slow-down` with `Retry-After` and no new `DPoP-Nonce`. The client keeps the latest nonce it
already has. Every other answer from those routes carries a fresh `DPoP-Nonce`. A client
keeps the latest nonce it received for the challenge endpoint, the token endpoint, account
creation and passkey login begin, and retries a rejected nonce once, with a fresh proof and a
fresh `jti`.

`POST /v1/oauth/challenge` is form-encoded, with `account` set to the account id in hex, and a
DPoP proof. The answer is `{"challengeId","serverKey","expiresAt"}`. `serverKey` is a fresh
X25519 public key. The server keeps the private half in memory only, for 60 seconds and for one
successful use. `expiresAt` is that deadline, in seconds since 1970. `challengeId` is 16 random
bytes. For an unknown account the challenge and the token request do the same work as for a
known account, so timing does not reveal the account. The challenge still allocates a fresh
server key and stores a fixed dummy authority public key in place of a stored one. The answer
has the same shape. The token request runs the authority-proof computation against that dummy
key and then answers 400 `invalid_grant`, and issues nothing. Issuing a
challenge counts toward the sign-in rate limit below. The 400 that only supplies a nonce does not.

`POST /v1/oauth/token` is form-encoded. It has two grant types.

The authority grant sends `grant_type` `urn:yank:params:oauth:grant-type:authority`,
`challenge_id`, `proof`, `name` and `kind`. The device computes `proof` as Appendix C defines,
from its authority key and `serverKey`. The server computes the same value from the challenge
private key and the stored authority public key, using the DPoP key's thumbprint as `jkt`. An
unknown account uses the fixed dummy authority public key in that computation, and the work is
otherwise the same. An all-zero shared secret is refused, and that challenge is not consumed. The server compares the
proof in constant time and, in one step, consumes the challenge and issues an access token, a
refresh token and a grant of scope `account`. A proof built for a different key does not match. A name is 1 to 64 bytes of UTF-8 and contains no control characters. `kind` is
`app` or `browser`, as the cross-origin rules require.

The refresh grant sends `grant_type` `refresh_token` and `refresh_token`. The proof's thumbprint
must be the one bound to that refresh token. The answer carries a new access token and the same
`grant_id`, and no refresh token. Refresh is never refused for lack of an OIDC grant.

Both answers are JSON
`{"access_token","token_type":"DPoP","expires_in":600,"refresh_token"?,"grant_id"}`.
`refresh_token` is present only when a grant is issued. A wrong authority proof, a refresh token
that is unknown, expired or revoked, or a challenge that is unknown, expired or already used,
answers 400 `invalid_grant`. A DPoP
proof these routes reject answers 400 `invalid_dpop_proof`. A resource request whose access token
is rejected answers 401 `unauthorized` and sends
`WWW-Authenticate: DPoP error="invalid_token", algs="ES256"`. A resource request whose DPoP proof
is rejected answers 401 `invalid_dpop_proof` and sends
`WWW-Authenticate: DPoP error="invalid_dpop_proof", algs="ES256"`. An inbox post's bearer failure
does not send that header.

### Cross-origin access

The server takes a configured list of allowed web client origins (`webOrigins` /
`YANK_SYNC_WEB_ORIGINS`). With no allowed origins configured, browser access is off while native
apps, inbox and the share-link API keep working. When allowed origins are configured, the
server answers CORS (`Access-Control-Allow-Origin` set to the exact matched origin, with
credentials off, so tokens travel only in headers) exclusively for origins in that list and
refuses requests from any other `Origin` with 403 `forbidden`, except account creation and inbox posts from a browser extension (`chrome-extension://` or `moz-extension://` origin), which carry their own credentials. An inbox post from any other `Origin` answers 403. A browser is allowed to send
`Authorization`, `DPoP` and `Yank-OIDC`. It can send `Yank-Upload-Offset` on a `PATCH` to resume a
file upload. On success and on error, a CORS answer exposes
`DPoP-Nonce` and `WWW-Authenticate` through `Access-Control-Expose-Headers`.

On the authority grant, on refresh, and on a request that carries an access token, `kind` is
`browser` when the request carries an `Origin` and `app` when it does not. The server refuses
the other combination with 403 `forbidden`. Passkey sign-in always creates kind `browser`. A browser grant
may call the routes scope `session` allows. With scope `account` it
may also manage inbox tokens, register, update or revoke passkeys, and revoke other grants on the
account. It may not create an
account, push, or register an inbox key. Creating an
account from a browser (`POST /v1/accounts` with `Origin`) is refused with 401 `unauthorized`
and counts as a failed sign-in. Failed sign-ins are limited per address: a burst of ten, then
one every five seconds. A success does not reset that limit. A missing nonce does not count as a
failed sign-in. A rejected authority proof or passkey assertion does.

### Passkeys and key unlocking

Passkeys use WebAuthn bound strictly to the configured `webOrigins` list (`rpId` is the matched
configured origin's host name, never derived from `Host` or unconfigured request headers). With no
`webOrigins` configured, passkey ceremonies are disabled and answer 403 `forbidden`. An account
holds at most 32 passkeys.

- **Registration.** While signed in, the browser calls `POST /v1/web/passkeys/register/begin` with
  its access token of scope `account` from the same origin, requesting a discoverable credential
  (`residentKey: "required"`, `userVerification: "required"`). The browser also requests the WebAuthn PRF
  extension with input `SHA-256("yank-sync/1/passkey-prf")`. The server binds the new passkey to the key
  thumbprint of the device whose token registered it. Removing that device removes the passkey (section 5), and
  once the approval gate is enforced a passkey sign-in answers 403 `device-not-approved` unless that device is
  still approved.
  A passkey registered before this binding is bound, when the server starts and when the account becomes gated, to
  the key of a live grant that signed in with it. A passkey no live grant has used stays unbound and counts as
  unapproved under the gate.
- **Wrapping the seed.** When the authenticator returns a PRF output, the browser generates a
  random 32-byte `prfSalt` and a random 12-byte GCM nonce, derives a 32-byte wrapping key with
  `HKDF-SHA256(ikm = prfOutput, salt = prfSalt, info = "yank-sync/1/passkey-wrap")`, and seals the
  account key chain (20 to 320 bytes; section 5) with AES-256-GCM using associated data
  `F("yank-sync/1/passkey-seed", accountId, credentialId)`. It sends only `prfSalt`,
  `wrappedSeed = nonce || ciphertext` (48 to 348 bytes in unpadded base64url) and the WebAuthn attestation
  to `POST /v1/web/passkeys/register/finish`. The server strips raw attestation blobs before
  persistence and enforces the 16 KiB stored record bound prior to committing. If the authenticator
  enables PRF during registration without returning output until assertion, the browser runs a
  follow-up PRF evaluation with `userVerification: "required"` and sends
  `PUT /v1/web/passkeys/{id}/seed`. The server never sees the PRF output or the seed.
- **Authenticators without PRF or user verification.** An authenticator that cannot verify the user
  is refused for passkey registration and sign-in; use a pairing code instead. An authenticator that
  verifies the user but does not support PRF still registers with `hasPrf: false` and no wrapped
  seed; signing in with it verifies the assertion and then asks for a pairing code from another
  device to unlock the account keys.
- **Sign-in.** `POST /v1/web/passkeys/login/begin` carries a DPoP proof and requires a server
  nonce. The server records the proof's key thumbprint and the `Origin` with the WebAuthn
  challenge. It enforces an issuance rate limit and per-source cap in a login ceremony store
  isolated from authenticated registration, and returns discoverable WebAuthn assertion options
  requiring user verification (`userVerification: "required"`). A missing or invalid nonce answers
  400 `use_dpop_nonce`. A rejected DPoP proof answers 400 `invalid_dpop_proof`.
  `POST /v1/web/passkeys/login/finish` carries a DPoP proof from that same key and that same
  origin, and no access token. Begin and finish without an `Origin` header are refused; a finish
  without one answers 400 `invalid_dpop_proof`. The server verifies the assertion and the user verification flag,
  and applies the per-address sign-in rate limit. Single use is the atomic consumption of the
  challenge. The server does not consult a signature counter for that. Accepting the assertion
  consumes the challenge. When a wrapped seed is present, issuing the grant is part of that same
  step. All authentication failures (including unknown or revoked credentials) return a uniform
  401 `unauthorized`.
  A rejected DPoP proof answers 400 `invalid_dpop_proof`. Password-manager
  cleanup is performed only via authenticated accepted-credential reconciliation or explicit
  revocation. When a valid wrapped seed is stored, the server creates a grant of kind `browser`
  and scope `session`, bound to the proof's key and to the passkey, and returns the tokens
  together with `prfSalt` and `wrappedSeed`; the browser derives the wrapping key from the PRF
  output and unwraps the seed locally. When no wrapped seed is present (a no-PRF passkey), the server returns `status: "pairing-required"`, consumes the
  challenge and issues no tokens, and the browser completes pairing with another device (and
  re-wraps the new seed via `PUT /v1/web/passkeys/{id}/seed` if PRF is available). A browser that
  then holds the seed signs in with the authority grant; that grant has kind `browser` and scope
  `account`. It replaces the session grant on the same account and key thumbprint and keeps the
  passkey association, so revoking the passkey revokes it. After a rejection, the browser clears
  the unwrapped seed before any new sign-in attempt.
- **Revocation.** `DELETE /v1/web/passkeys/{id}` atomically removes the credential, deletes its
  wrapped seed, and revokes every grant bound to that passkey, including an authority grant that
  kept the association when it replaced a session grant on the same account and key thumbprint
  (waking active change polls so open tabs wipe their local unwrapped seed). A browser clears
  that seed before any new sign-in attempt after a rejection. A browser that has already unwrapped
  the seed can still sign in with the authority grant after the passkey is revoked, as any seed
  holder can, until the account key changes. Revocation ends the browser's grants and asks those
  tabs to wipe the seed, but it cannot take back a seed already unwrapped. Historical ciphertext
  already copied by a previous key holder remains outside revocation's reach.

### Optional OIDC gate

A self-hoster may place an OpenID Connect provider in front of web API access by configuring
`webOrigins`, an issuer (`oidcIssuer`), a public PKCE client id (`oidcClientID`—use a distinct
client id per sync server trust boundary), and typed allow-list entries (`oidcAllowed`) using a
single claim kind across the whole list: either all `sub:<subject>` or all `email:<address>`
(requiring `email_verified: true`). When configured:

- `GET /v1/info` advertises `oidc: {"issuer", "clientId"}`. The web client treats this as an
  untrusted suggestion: it fetches the discovery document with redirects refused, shows the issuer,
  client id and endpoint hosts for explicit first-use confirmation, pins them per server in
  `localStorage`, and blocks sign-in if any advertised issuer, client id or endpoint origin later
  changes.
- Before redirecting to the identity provider, the web client requests a one-time challenge and
  nonce from `POST /v1/web/oidc/challenge` (bound to the browser `Origin`).
- The web client runs a public-client Authorization Code flow with PKCE (`S256`), `state`, and the
  server-issued `nonce` directly against the confirmed OIDC provider, redirecting back to
  `<client origin>/`. On callback it verifies `state`, any returned `iss` parameter, exchanges the
  code with redirects refused, and cryptographically verifies the ID token's signature (against the
  pinned `jwks_uri`), `iss`, `sub`, `aud`, `azp`, `exp`, `iat`, `nbf`, and `nonce` in the browser.
- The web client exchanges `{challengeId, idToken}` at `POST /v1/web/oidc/exchange` (refusing
  redirects). The server atomically consumes `challengeId`, verifies the ID token with `go-oidc`
  (signature against the issuer's JWKS, issuer, audience, expiry, `iat`, `azp` whenever present or
  multi-audience, non-empty `sub`, exact constant-time match against the one-time `nonce`, and
  allow-list membership on the configured single claim kind), records the ID token hash in a spent
  replay cache until expiry, and issues a short-lived opaque grant (`token`, `expiresAt`). Raw OIDC
  ID tokens and replayed tokens are refused.
- The web client discards the raw ID token, holds the opaque grant in tab memory bound to that
  exact server origin, and sends it in `Yank-OIDC` only to that origin. No server-side cookies are
  used.
- These routes are exempt from the gate: a CORS preflight, `POST /v1/web/oidc/challenge`,
  `POST /v1/web/oidc/exchange`, `GET /v1/info`, public share reads and opens
  (`GET /v1/shares/{id}`, `POST /v1/shares/{id}/open`), and the refresh grant.
- Browser sign-in routes (`passkey-login-*`, browser `Origin`-bearing pairing routes, and the
  authority grant or the challenge from a browser) require an unbound grant matching the `Origin`,
  except a promotion. A promotion is an authority challenge or token from a browser whose key
  already holds a grant on that account. It accepts the `Yank-OIDC` grant already bound to that
  same account and key thumbprint. The server binds a `Yank-OIDC` grant to the account and the key
  thumbprint only when it issues a grant, not to a grant id. A `pairing-required` answer leaves it
  unbound. The same browser key can move from a passkey session to an authority grant without a
  new OIDC round: replacing the session grant keeps the binding. A fresh OIDC exchange may rebind
  the `Yank-OIDC` grant for an existing grant on the same account and thumbprint. Later requests
  that use a browser grant for that account and thumbprint require the `Yank-OIDC` grant bound to
  that pair, except the exempt routes. Revoking the passkey, or revoking the grant that remains
  on that thumbprint, revokes the bound `Yank-OIDC` grant at once. Ending the session grant only
  because the authority grant replaces it does not. Missing, invalid, unbound-mismatch or expired
  grants answer 401 `oidc-required`; valid ID tokens not on the allow list answer 403 `forbidden`.
- With `oidcGateApps` off, native app routes, native pairing transport, and inbox posts and email
  (`/v1/inbox`, `/v1/inbox/email`) keep their own authentication and are not gated by OIDC. The
  exempt routes above stay exempt either way. Account creation stays gated by the enrolment token
  only.
- The web client implements Authorization Code with PKCE. The server implements the native
  challenge and exchange routes and can gate the native authority grant with `oidcGateApps`
  (`YANK_SYNC_OIDC_GATE_APPS`). The Mac, iOS, Android, Windows and Linux clients have no OIDC
  sign-in flow. Leave this setting off to allow those clients to sign in.
- A native OIDC challenge request has no `Origin` and sends `{"redirect":"<address>"}`. The server
  accepts an HTTP loopback address with a port (`127.0.0.1` or `[::1]`), or an HTTPS address on
  a configured web client origin, and binds the challenge to that address. With `oidcGateApps`
  on, the server requires the resulting `Yank-OIDC` grant for the native authority grant and
  binds it to the account and key thumbprint. Later native requests and refreshes can proceed
  without that header.
- OIDC is strictly an outer gate; it never replaces the passkey, the pairing step or the authority
  grant.

## 14. Shared snippet libraries

A person can create a named snippet library and share it with other people who have their own Yank
accounts on the same server. This document describes **library format 2**. A client and the server
refuse a library, an invite, a key box or an activation of any other format. The protocol defines no library migration. Whoever holds an invite
link is the invitee. Redeeming it with another of one's own accounts is that person's choice.

- **Keys and metadata.** The creator generates a random 16-byte library id and a random 32-byte
  **library key** `K` for **epoch 1**. `K` never reaches the server in the clear. The library's
  name is sealed under `K` as encrypted metadata and stored on the server alongside the library id,
  owner account id, member account ids, epoch, format and monotonically growing position. The
  server knows only member account ids and never sees the library name or any snippet content.
  The epoch-1 checkpoint is `R1`, derived from the library id, the owner's account id and the
  owner's inbox X25519 public key `O` (Appendix C). `O` is the public key of the inbox scalar the
  owner's seed derives. It does not change for the life of the library, because it comes from
  `K0`, which a change of account key keeps (section 5).
- **Syncing membership across a person's own devices.** Each member stores a record in their own
  encrypted `libraries` collection (`PUT /v1/records/libraries/{library id}`), sealed under their
  account's data key. Appendix C lists its fields. It holds the library's name, current key `K`,
  epoch, checkpoint `R`, owner id, owner key `O`, the join checkpoint, the pin map, tombstones,
  any abandoned rotation, one pending rotation and the pending invites. That lets every device
  of that person, and a web client that holds the seed, open the library without re-entering a
  key. The inbox private key a browser needs for a sender-authenticated seal is the inbox
  scalar the seed derives.
  Every device also stores the last pair `(epoch, R)` it accepted, outside that synced record,
  in storage that survives a restart. It refuses a synced `libraries` record, and a server
  answer, that would roll that pair backwards. A device advances that pair within a membership by
  the adoption rule below. A newly paired owner device that has no local `(epoch, R)` takes that
  pair from the finalized checkpoint of the `libraries` record it opened under its data key.
- **Re-joining.** After accepting an invite, the joiner's device stores the invite id and the
  link's `(epoch, R, K)` as the join checkpoint in the synced `libraries` record. It keeps
  that checkpoint when later rotations advance the record. Each device also saves the join
  checkpoint with its local accepted checkpoint. A device may replace its local `(epoch, R)`
  only when its account's synced record names a newer membership for the same library, owner
  and `O`. The invite id must differ from the one the local checkpoint was taken under, and the
  new join epoch must be at or above the local accepted epoch. Re-joining follows the rotation
  that removed the membership or rekeyed the library after departure, so a new membership also
  has a greater join epoch than the previous membership. An older local record may lack a join
  checkpoint. It can still use a synced join checkpoint that meets the accepted epoch requirement.
  The account's data key authenticates the synced record. The server can replay an older record
  but cannot forge a new join. A replayed older record never resets the local checkpoint. The
  device starts its history chain at the synced record's join checkpoint and verifies the chain
  from there.
- **Checkpoints.** The owner's record holds at most one pending entry (the live attempt's `R`,
  its exact surviving pins and the accounts it removes) and one finalized checkpoint (`epoch`,
  `R`, pins, tombstones). Tombstones belong to that finalized `R`. Finalizing a new checkpoint
  `R'` clears `tombstones`: pins merge only within one `R`, so a device still at the old `R`
  cannot merge its pins into `R'`.
  An owner device walking history from its local `(epoch, R)` may open the intermediate
  activated self-boxes along that chain. It accepts the walk when the chain ends at an `R`
  that matches the synced record's finalized `r` or `pending.r`. It pauses owner operations
  on that library, and shows one notice, only when the last self-box it is offered matches
  neither.
  Pins merge only between entries that carry the same `R`, as a union per account. A tombstone
  for an account at that `R` removes it from the union, and a later union at that same `R`
  cannot put it back. Two different hashes for one account at that `R` drop the pin and add
  the account to that `R`'s tombstones. The owner invites that account again only after a
  later checkpoint has cleared tombstones.
  Within the same membership, when two of a person's devices merge `libraries` records,
  `epoch`, `r` and `key` advance only along a verified activated chain, and an equal epoch
  with a different `r` pauses.
  `abandoned` is a union. A device never abandons an `R` that has `activate` true, and a
  merged record that has both pauses. A pending entry whose `parentR` is the older of the
  two is dropped. For the same pending `r`, `activate` is true when either side says so.
  Two different live `pending.r` values for the same `parentR` pause. An `R` that is in
  `abandoned` with `activate` false drops its pending entry. Invites merge by invite id.
  `retired` and `conflict` stay set once either side has set them, and an entry whose
  `epoch` is below the checkpoint epoch is dropped. The owner writes no snippet while any
  invite at the current `R` has `conflict` set, or while `tombstones` is not empty, until
  a rotation advances `R`.
- **Inviting a member.** The owner requests a one-time invite with
  `POST /v1/libraries/{id}/invites`, carrying `expectedEpoch`, the checkpoint `R` the invite
  belongs to, and an expiry at most seven days ahead. The server checks `expectedEpoch` against
  the library's current epoch (answering 412 if it differs) and issues a random 16-byte invite
  id bound to that epoch and that `R`. The owner generates a fresh 32-byte invite secret `S` and
  keeps it in the pending-invite entry of its `libraries` record, together with the expiry, the
  epoch and `R`, until the invite is consumed, retired or expired. The link is
  `yank://library/<percent-encoded server address>/<invite id>#<library id>.<epoch>.<R>.<K>.<S>.<O>`,
  with the encoding in Appendix C. It is not a web address, so no page on the server's origin, or
  on any other origin, can read the fragment; only a Yank app opens it, and the fragment never
  reaches the server.
  The invited person previews the invite, authenticated as their own account, with
  `GET /v1/libraries/invites/{invite id}`. The answer returns the library id, the owner account
  id, the format, the epoch, the checkpoint `R` and the encrypted metadata, and does not consume
  the invite. The client checks that library id, that format is 2, that epoch and that `R`
  against the link, and checks that the owner is not the account it is signed in as. When the
  link's epoch is 1 it also checks that the link's `R` equals
  `SHA-256(F("yank-sync/1/library-genesis", library id, owner, O))`, with `O` from the link.
  Only then does it open the metadata with the link's `K` to verify the key and recover the
  name. It saves library state only from the link's library id, epoch, `R`, `K` and `O`.
  The accept answer is the library summary, and the joiner checks the same library id, format,
  owner and, when the summary carries `r`, that checkpoint, before it keeps the summary.
  A damaged fragment fails before acceptance and leaves the invite unspent.
  A browser accepts an invite only when the account already has an inbox key record, registered
  by a native device (`GET /v1/inbox/key`). Otherwise it shows one notice and does not accept.
  The joiner derives its account id from its seed, uses that id in the tag, and checks it
  against the account it is signed in as. It derives its inbox X25519 public key from that
  seed, and, when it can run X-Wing and the record carries an X-Wing key, that public key too.
  It validates the full record per section 10 and checks each derived public key against the
  record. It then sends that exact record and a tag,
  `POST /v1/libraries/invites/{invite id}/accept`. The tag is
  HMAC-SHA256 under the key `Expand(S, F("yank-sync/1/library-pin-key"), 32)`, over the frame in
  Appendix C. The tag has no nonce: the same record produces the same tag, and a different record
  needs a new tag. There is nothing to replay under a second nonce. The server validates
  `record` per section 10 before it stores the membership, and answers 400 without consuming
  the invite when this document does not accept the record. It does not check the tag. It
  stores the record and the tag with the new membership and deletes the invite in that same
  step.
  An owner device verifies the tag against its pending-invite entry: the invite has not expired,
  `invite.r` equals the current checkpoint `R`, the epoch matches, and it is not yet consumed
  or retired. It validates the record per section 10 before it pins, and it does not pin a
  record this document does not accept. It recomputes the tag with `S` and compares all
  32 bytes in constant time. Only then, in one write of its `libraries` record, it pins
  `accountId → SHA-256(record bytes)` and stores the accepted proof (the account id, the record
  bytes and the tag) as consumption of that invite id. A rotation hashes and seals to that
  pinned record, `members[i].record`, the accept-time record, and not to a later inbox
  registration. It seals later key boxes to the X25519 public key inside those pinned bytes.
  A later inbox registration never replaces a pin. A server answer that an invite is spent does not remove `S`
  before the owner has verified a proof or the invite has expired. The owner refuses a proof for
  an invite it has consumed or retired. Before it retires pending invites to start a rotation,
  it verifies any still-unpinned member's `(record, tag)` against those invites, including an
  invite that is already consumed, and it checks that each such invite's `r` equals the current
  checkpoint `R`. It retires an invite by setting `retired` on that entry, which it keeps until
  the entry's epoch is below the checkpoint epoch. It does that when it writes a rotation's
  pending entry, and when an invite expires.
- **One claim per invite.** Consumption is recorded by invite id with that exact proof. When two
  owner devices find different accepted proofs for the same invite id, both of those pins are
  dropped, both accounts are added to the current checkpoint's tombstones, and that invite entry
  is stored with `conflict` set and with no proof. The next rotation removes both accounts,
  under a fresh key, before any further snippet write, and the owner invites them again after
  that rotation's checkpoint has cleared tombstones. The owner shows one notice. A server that
  keeps the owner devices apart can hide the conflict until those devices sync, which is the
  freshness limit in section 3.
- **Reading and writing snippets.** Every current member may read changes with
  `GET /v1/libraries/{id}/changes?after=N` and add, edit or delete snippets with
  `PUT /v1/libraries/{id}/snippets/{snippet id}`, carrying `Yank-Salt`, `Yank-Epoch` and
  `If-None-Match: *` or `If-Match: "<position>"`. Each snippet uses the same per-field change-time
  JSON and tombstone shape as personal snippets, sealed under `K` at the current epoch (Appendix C).
  A write naming an outdated epoch or position answers 412 so the client refreshes and merges before
  retrying. Non-members receive 404 on every library endpoint. A member writes under an epoch only
  after it has adopted that epoch, as below.
- **Leaving.** A non-owner member leaves with `DELETE /v1/libraries/{id}/members/{member id}`
  (naming their own account id). Leaving a library and removal each set `rekeyRequired`, delete every pending invite and refuse further redemptions, in
  the same server transaction. Accept checks the rekey gate in its own transaction only
  when the invite row still exists. Once that row has been deleted, accept answers 404.
  While `rekeyRequired` is set, the server refuses a snippet write and a new invite with 409
  `rekey-required`, and it refuses an accept with that code only when the invite row is still
  there. Members keep unsent edits locally and send them after they adopt the new key. The
  owner's device rotates as soon as it sees `rekeyRequired`, without asking.
- **Rotation.** The owner may remove any set of members in one rotation, so several unverified
  members never strand a library, and may rotate with an empty removal set. A member whose
  accept-time record, `members[i].record`, does not hash to its pin is not sealed to. The owner removes that
  member in that rotation and shows one notice: "<account id> changed keys; invite them again."
  The owner pulls a complete decrypted snapshot at the current epoch and position, generates a
  fresh 32-byte key `K'` and a fresh 32-byte attempt nonce, and computes the rotation id `R`
  (Appendix C) before it seals any box. `parentR` is the checkpoint the attempt starts from:
  `R1` for the first rotation, and the previous rotation's `R` after that. It is never empty.
  Each submitted rotation is immutable and uses that fresh `K'`. A retry that changes anything
  is a new attempt, with a new nonce, a new `K'` and a new `R`.
  Per parent checkpoint the owner has at most one live attempt. Abandoning an unactivated
  attempt writes that `R` into the record's abandoned list before any new attempt from the
  same parent is sealed. The owner does that only when `POST /v1/libraries/{id}/rotate` for
  that `R` answers 412 or 409 `rotation`, or when the library's member set no longer matches
  the pending entry's members and `GET /v1/libraries/{id}/rotations/{R}` answers 404, which
  confirms that `R` is uncommitted. It does not abandon an `R` once "activate `R`" is
  recorded, and it does not abandon an `R` whose own `POST` of that same `R` returned the
  committed outcome. A 404 by itself is not an abandon. An abandoned attempt is never
  activated, and an opened box with no matching activation is ignored, so abandoning an
  unactivated `R` does not create a branch even when the server lies about what it stored.
  Before it submits, the owner writes `K'`, the new epoch, `R`, the parent, the nonce and the
  exact surviving pin map and the removed account ids to its `libraries` record as the pending
  entry, with `activate` false. Another owner device that finds a pending entry asks the
  server for that `R`. When that answer is 404 and `activate` is false, the device rebuilds
  the snippets and the boxes from the pending entry and submits
  `POST /v1/libraries/{id}/rotate` for that same `R`. If an in-flight post already committed
  `R`, the retry answers 200 and changes nothing. It finalizes and activates only when the
  record already says to activate that `R`, or after it records its own decision to activate it, which it writes before it posts anything.
  It keeps an `R` that the server reports as committed.
  A device whose history walk ends on a self-box that matches neither the finalized checkpoint
  nor the pending entry pauses, as the checkpoint rule says.
  The owner seals `K'` with HPKE `mode_auth` (Appendix C) to each survivor: the sender is the
  owner's inbox private key, and the recipient is that member's pinned X25519 key. The owner's
  own recovery box is `mode_auth` to itself. The owner checks its own target by comparing the
  X25519 public key with the one its seed derives, not by hashing a full inbox record, so a
  device that has no X-Wing key can still recover. There is no base-mode fallback. A box that
  does not open is not stored. The info binds the server, the library id, the new epoch, `R`,
  `parentR` and the member id, so a box opens only as part of that one rotation.
  `POST /v1/libraries/{id}/rotate` carries `R`. A retry of an `R` it has already committed returns the summary stored for that
  commit and does not apply a second body. That summary is the one recorded for that rotation,
  not a later summary if the library has since moved on. A rotation that is not already
  committed must use an `r` different from `parentR` (400 otherwise). When
  `expectedEpoch` is greater than 1, `parentR` must equal that library's current committed `r`,
  and any other parent answers 412. A different `R` from that same parent, after one `R` from
  that parent has committed, answers 409 `rotation`. Otherwise it checks `expectedEpoch`,
  `expectedPosition` and `expectedMembers` (answering 412 if any changed), requires a key box
  for every survivor including the owner and no one else, and rejects a rotation that omits a
  stored snippet id.
  It stages and fsyncs the replacement snippet generation before it switches the library,
  deletes pending invites, clears `rekeyRequired`, and wakes members. The server's answer
  never proves the commit. A false report of success names a rotation the owner had already
  chosen to submit, and it causes no activation the owner has not itself decided to send.
  A server that falsely reports a rotation committed can leave the owner unable to finish
  that rotation, which is a denial of service a server can always cause.
- **Activation.** A key box delivers `K'` and does not make the epoch current. An abandoned
  attempt is never activated, so its boxes are useless. The owner writes "activate `R`" into
  the pending entry, and in that same write adds that entry's removed account ids to the
  current checkpoint's `tombstones`. Only then does it post one activation per survivor, and only for that single
  live attempt. It does not wait for a later proof that the server stored the rotation. Once
  that decision is recorded it is irreversible and closes the parent: that `R` is not added
  to the abandoned list, and no other attempt starts from the same parent. If the commit
  answer was false, the parent stays closed on the owner's devices and recovery only resends
  activations for that `R`.
  Finalizing writes the attempt's epoch, `K'`, `R` and pins into the checkpoint, clears
  `tombstones` and omits the pending entry. The owner does that only after the decision is
  recorded. A second owner device that finds the decision already recorded, or the finalized
  checkpoint for that `R`,
  posts any activation that is missing. It may resend them. Any later removal rotates from
  that `R`.
  An activation is HPKE `mode_auth` from `O` to the member's pinned key. Its info binds the
  same fields as the key box (Appendix C), and the plaintext is empty. The authentication
  tag is the point.
- **Adopting an epoch.** A member stores nothing for a new epoch before a box opens under the
  `O` it pinned from the invite link. It tries `mode_auth` only, with the info it builds from
  the history entry, and it does not try base mode. If the box does not open it keeps the old
  epoch and shows one notice. When the summary's epoch is more than one ahead of the last
  accepted epoch, it fetches `GET /v1/libraries/{id}/history` before it treats that failure as
  final. If the box opens, the epoch, `R` and `parentR` inside that info are the ones the owner
  sealed. After `unpadJSON` the plaintext must have `v` equal to 2, `epoch` equal to the
  history entry's epoch, and a `key` of 32 bytes. Anything else is a box that did not open.
  The member adopts the epoch, and writes under it, only for an **activated rotation**: the
  box and an activation for that same `R` both open under `O`. An opened box with no matching
  opened activation is ignored. It is never adopted and it is never a branch, a gap or a
  conflict.
  Branch, gap and equal-epoch conflict are counted only over activated rotations. The member
  looks at those with `epoch` greater than its last accepted epoch. It adopts one only when
  `parentR` equals its last accepted `R`, or by applying a chain of such rotations in order
  from that `R`. Each step of that chain has `epoch` equal to the previous epoch plus one.
  An activated rotation in that range whose `parentR` is not the last accepted `R`, and that
  the in-order chain does not reach, is a gap. Two activated rotations with the same `parentR`
  and different `R` values are a branch. Two activated rotations at the same epoch with
  different `R` or `parentR` values conflict. An activated rotation also conflicts if it has
  different opened keys for the same `(epoch, R, parentR)`, if it names its own `R` as its
  parent, or if its `R` is in the synced record's `abandoned` set. At the last accepted epoch,
  a different `R` or key is an equal-epoch conflict. The device checks these conflicts even at
  and below its last accepted epoch, and skips rotations at those epochs once checked. A branch,
  a gap or a conflict stops that device's snippet writes and, on an owner device, its invites
  and rotations. It shows one notice and never picks a branch. The joiner's chain starts at the
  `R` on the invite link.
- **History.** The server keeps every key box and every activation addressed to a member for
  the life of that membership, in order, and serves them at `GET /v1/libraries/{id}/history`.
  A box and an activation both carry `parentR`. A member that has been away walks the chain
  from its last `R`. The server does not drop entries the member has not yet accepted.
- **Waking clients.** `GET /v1/changes` includes a `libraries` revision number for the caller's
  account that advances whenever any library the caller belongs to changes (snippet write, member
  change, rotation, activation or deletion), waking waiting clients immediately.

## 15. Open points

1. **Windows verification.** The Windows client protects the stored account seed with DPAPI and
   uses Bouncy Castle for HPKE’s X25519 agreement. Verification on a real PC remains open for
   HPKE interoperability and for ES256 signatures made with the TPM or software CNG provider.
2. **Freshness of a library roster.** Clients have no freshness source independent of the server.
   (a) The server can show an owner device that has not seen a later epoch an older genuine
   roster, and that device can then re-admit a member another owner device removed. It can keep
   two owner devices apart so that a conflict between two accepted proofs for one invite stays
   hidden until they sync.
   (b) The server can withhold a removal or a rotation from a member, who then keeps writing
   under a key a removed member still holds, until that member sees the newer state. It can hide
   a self-leave while the owner's last verified rotation is current, and so
   obtain a fresh key box for the departed account.
   Revocation is guaranteed for a write made after the client has verified an activated rotation
   that excludes the departed account, and not before that, and not against disclosure by a
   member who still holds the key. A former owner device that still holds the seed behind the
   owner's inbox key can still authenticate boxes and activations for that library.
3. **Linux ML-KEM audit.** An audit of the Rust `ml-kem` implementation used on Linux remains open.

## Appendix A. Requests to the sync server

A request that carries an access token sends `Authorization: DPoP` and the token, in unpadded
base64url, and a `DPoP` header (Appendix C). The token identifies the account. An inbox post and
an email post carry `Authorization: Bearer` and the inbox token only. `GET /v1/info`, the pairing
requests and the public share reads carry no credential. `POST /v1/oauth/challenge`,
`POST /v1/oauth/token`, `POST /v1/accounts`, `POST /v1/web/passkeys/login/begin` and
`POST /v1/web/passkeys/login/finish` carry a DPoP proof. The first three, and login begin, also
require a server nonce. Begin and finish carry no access token yet. Binary values inside JSON are
unpadded base64url. Ids
in paths are 32 lowercase hex characters, except a library rotation id, which is 64 lowercase hex
characters (the 32 raw bytes of `R`). A collection is 1 to 32 characters from `a-z` and `-`.
Errors use a JSON object `{"error": "<code>"}` with a matching status, except where the table gives
another response body.

| Status and code | Meaning |
|---|---|
| 400 `bad-request` | malformed request |
| 400 `invalid_grant` | the authority proof, refresh token or challenge is unknown, wrong, expired, revoked or already used. An unknown account answers the same, after the dummy-key computation |
| 400 `invalid_dpop_proof` | the DPoP proof on a challenge, token, account-creation or passkey-login request is missing or not valid |
| 400 `use_dpop_nonce` | that request has no fresh server nonce; the answer carries `DPoP-Nonce` |
| 401 `unauthorized` | a revoked, unknown or expired access token, or a wrong inbox token (these are not told apart). A DPoP resource rejection of the access token also sends `WWW-Authenticate: DPoP error="invalid_token", algs="ES256"` |
| 401 `invalid_dpop_proof` | the DPoP proof on a resource request is missing or not valid. The answer sends `WWW-Authenticate: DPoP error="invalid_dpop_proof", algs="ES256"` |
| 403 `device-not-approved` | the account is gated and no device approved this device's DPoP key |
| 409 `epoch-mismatch` | `POST /v1/account/rotate` does not name the account's next epoch |
| 409 `devices-mismatch` | `POST /v1/account/rotate` does not name every approved device exactly once |
| 409 `current-device` | `POST /v1/account/rotate` names the device that asked as the one to remove |
| 403 `forbidden` | missing or wrong enrolment token, a scope or browser grant the route does not allow |
| 404 `not-found` | no such record, file, upload, inbox item or share, or no inbox key when an item arrives |
| 409 `exists` | the account, a file with other bytes, or a share id held by another account, already exists. |
| 409 `conflict` | a file upload already has a different total length |
| 409 with `{"offset": current}` | a file upload `PATCH` uses a stale offset or the file is already complete |
| 409 `inbox-key-changed` | an inbox post whose keys are not the registered inbox key record |
| 409 `inbox-key-downgrade` | a registration of the same X25519 key that drops an X-Wing key the account already registered. The stored record is unchanged |
| 409 `rekey-required` | a library snippet write or new invite while the library waits for its owner to rotate the key, or an accept whose invite row still exists |
| 409 `rotation` | a library rotation whose parent already has a committed rotation with a different id |
| 412 `conflict` | the record is not at the position the write named; the answer carries the current record |
| 413 `too-large` | over a size limit from `/v1/info`, an upload `PATCH` over 4 MiB, or an inbox item that will not fit |
| 413 `file-too-large` | a resumable upload's declared length exceeds `maxFileBytes` |
| 413 `quota-exceeded` | the write would take the account over its storage quota (`accountQuotaBytes`, 10 GiB unless the operator set another). Nothing was stored. Deleting items or files frees space |
| 429 `slow-down` | rate limit, or a full inbox, token list, grant list or share list; `Retry-After` says how long |

**Info.** No credential. `GET /v1/info` returns `{"versions":[1], "maxRecordBytes":N, "maxFileBytes":N,
"maxWaitSeconds":N, "push":true|false, "resumableUpload":true, "oidc":{"issuer","clientId"}?, "web":"https://…"?,
"features":["pairing-2","devices","enrol-invites","key-rotation","notice-push"]}`. It does not say whether anyone supports ML-KEM.

**Sign-in.** `POST /v1/oauth/challenge` and `POST /v1/oauth/token` are
`application/x-www-form-urlencoded`. Answers are JSON with `Cache-Control: no-store`. A 429 from
the nonce limit carries `Retry-After` and no `DPoP-Nonce`; every other answer carries
`DPoP-Nonce`. Both require a DPoP proof. No access token is sent. See section 13.
- `POST /v1/oauth/challenge` with `account` (32 hex characters). Answers 200
  `{"challengeId","serverKey","expiresAt"}`. `challengeId` is 16 random bytes and `serverKey` is
  a 32-byte X25519 public key, both unpadded base64url. `expiresAt` is seconds since 1970, 60
  seconds ahead. For an unknown account the challenge and the token request do the same work as
  for a known one, using a fixed dummy authority public key. The token request then answers 400
  `invalid_grant`.
- `POST /v1/oauth/token` with `grant_type` `urn:yank:params:oauth:grant-type:authority`,
  `challenge_id`, `proof` (32 bytes, unpadded base64url), `name` and `kind` (`app` or `browser`).
  Answers 200 `{"access_token","token_type":"DPoP","expires_in":600,"refresh_token","grant_id"}`.
  `grant_id` is 32 lowercase hex characters. The grant's scope is `account`. One account and one
  key thumbprint have at most one grant; a new grant for that pair ends the earlier one first.
  Grants whose refresh token has expired do not count toward the limit of 64, and the limit is
  checked after that replacement. Past it, the answer is 429.
- `POST /v1/oauth/token` with `grant_type` `refresh_token` and `refresh_token`. The DPoP
  thumbprint must be the one bound to that refresh token. Answers 200 with the same fields and no
  `refresh_token`. A revoked or unknown refresh token answers 400
  `invalid_grant`. The refresh grant is exempt from the OIDC gate.

**Accounts.**
- `POST /v1/accounts` is form-encoded, with a DPoP proof and a server nonce. Fields are `account`
  (the new account id, 32 lowercase hex), `authority_key` (the 32-byte authority public key,
  unpadded base64url) and `name`. A new account also sends `Yank-Enrol: <the operator's token>`.
  The issued grant has kind `app` and scope `account`. Answers 201 with the token
  answer from the authority grant, so the creating device is signed in. The same account id and
  the same authority public key again answers 200 and issues no new token; the device signs in
  with the authority grant. A different authority public key, or an id already in use, answers
  409. A key the server cannot use answers 400. A request with `Origin` answers 401. Sending neither the enrolment token
  nor a valid invite answers 403 `forbidden`; sending an `Authorization` header as well answers 400 `bad-request`.

**Records.** Every request under this heading takes an access token of scope `session` or `account`.
- `PUT /v1/records/{collection}/{id}` with the ciphertext as the body and the write salt in
  `Yank-Salt`. It must carry `If-None-Match: *` for a new record or `If-Match: "<position>"` for
  an existing one. Answers 200 with `{"position":N}`. On 412 the body is
  `{"error":"conflict","record":{...}}`, with `null` for the record when there is none.
- `GET /v1/records/{collection}/{id}` returns one record as `{"collection","id","position",
  "salt","ciphertext"}`.
- `GET /v1/changes?after=N&limit=L&wait=S` returns `{"records":[...],"next":N,"more":bool,
  "inbox":N,"libraries":N}` in position order: the current version of every record whose position is
  above N, the number of inbox items waiting, and the caller's library revision. A new device starts
  at 0. `next` is the position of the last record returned, or N when there is none, and is the
  `after` of the following request. `more` says that further records were ready. With no records to
  send it holds the request for up to S seconds. A call that is already waiting also returns when
  `inbox` or `libraries` changes from the values it saw at the start. It does not return at once
  only because either is above zero.
- `GET /v1/records?after=C&limit=L` returns `{"records":[{"collection","id","position"}],
  "next":C,"more":bool}` for the weekly check, ordered by collection and id.

**Files.** Uploading, downloading and deleting take an access token of scope `session` or `account`.
- `POST /v1/files/{id}/upload` starts or resumes a file upload and returns the stored offset (section 6).
- `PATCH /v1/files/{id}/upload` appends complete sealed chunks at `Yank-Upload-Offset`. The final
  patch commits the file. `DELETE /v1/files/{id}/upload` cancels a pending upload.
- `PUT /v1/files/{id}` stores a sealed file as one body, starting with its version byte. Answers 201.
  A successful whole-file upload replaces any pending upload of that id. Sending the same bytes
  again answers 200. Other bytes answer 409.
- `GET /v1/files/{id}` returns them and honours `Range`. `DELETE /v1/files/{id}` removes one.

**Pairing.** No credential. The pairing id is 32 hex characters.
- `POST /v1/pairing/request` with `{"id","message"}` stores a request. Up to four may wait.
- `POST /v1/pairing/response` with `{"id","message"}` stores a response. Up to two may wait
  (pairing 2 posts an ack and a seed); a stored response cannot be replaced.
- Both answer 204, also when the same message is sent again.
- `POST /v1/pairing/fetch` with `{"id","kind":"request"|"response"}` returns `{"messages":[...]}`,
  empty when there is none, and all stored responses in the order they came. Fetching removes nothing.
- Pairing 2 messages: the hello (label `pairing-hello`) in a request, the ack (label `pairing-ack`) and the
  seed (as pairing 1) in responses.
- `GET /v1/devices` (session access) returns `{"gated":bool,"epoch":n,"recovery":bool,"recoverySetAt":n,"recoveryData":{"handle","key","sealKey","mac"},"devices":[{"id","name","kind",
  "createdAt","lastUsedAt","lastSeenAt","current","requestHash","thumbprint","wrapKey","mac","wrapPending"}]}`: the approved devices,
  and every signed-in client that is not approved, such as a browser with a passkey. `epoch` counts rotations;
  `recovery` is true once the account has a recovery key of its own, and `recoveryData` (present then) is its public
  data; every time in this answer is seconds since 1970; `recoverySetAt` (seconds) is when it was
  last set, and is absent for an account without one. `lastSeenAt` (seconds) is the device's last authenticated
  request, which the server writes at most once an hour, so a client can say "Up to date" while it is recent and
  "Can't reach it since <date>" once it is more than a day old. `requestHash`, `thumbprint`, `wrapKey`, `mac`
  and `wrapPending` appear when set; `wrapPending` is true while the device has not collected its wrap.
- `POST /v1/devices/approve` (scope `account`, browser or app) with `{"thumbprint":base64url of 32 bytes,"name","kind":"app"|"browser"}`
  answers 204, and takes `"requestHash"`, `"wrapKey"` and `"mac"` (unpadded base64url, the last two together).
  A device cannot be removed except by `POST /v1/account/rotate`.
- `POST /v1/devices/wrap-key` with `{"wrapKey","mac","ref"}` sets the caller's own wrap key and mac and answers 204.
  The device keeps the name and kind its approver gave it, because the mac covers them. `ref`, the SHA-256 of
  `F("yank-sync/1/device-ref", device id)` in base64url, names the device in the encrypted device list; the server
  keeps it only if the device has none yet.
- `POST /v1/recovery` with `{"handle","key","sealKey","mac","blob"}` stores the first recovery data of an account that has none, turns
  the gate on, and answers 204, or 409 `exists`. `POST /v1/recovery/replace` takes the same body plus `"epoch"`, the epoch of the chain the blob seals,
  replaces existing recovery data and answers 204, 404 `not-found` when there is none, or 409 `epoch-mismatch` when
  `epoch` is not the account's epoch. Both answer 409 `exists` when the handle belongs to another account.
- `POST /v1/account/rotate` (scope `account`, app) switches the account's key as described in section 5:
  `{"from":e,"to":e+1,"remove":id or "","authority":pk,"recovery":{"handle","key","sealKey","mac","blob"},
  "sender":{"thumbprint","wrapKey","macs":[min(e+2,16)-1 macs],"name","kind"},"wraps":[{"id","wrapKey","mac","wrapped"}],
  "drop":[ids]}` answers 204 (`e` is the account's epoch, the number of rotations so far, as `GET /v1/devices` returns
  it; there is no upper limit), 409 `epoch-mismatch`,
  409 `devices-mismatch` when the request does not name every approved device once, 409 `recovery-required` when the
  account has no recovery data, 409 `exists` when the new recovery handle belongs to another account, 409 `current-device` when
  `remove` is the caller, or 400 `bad-request`. The caller's own entry in `wraps` has an empty `wrapped`; it carries
  the caller's new mac. `wrapped` is at most 512 bytes. The server gates the account.
- `GET /v1/devices/self/wrap` answers `{"epoch","sender":{"thumbprint","wrapKey","macs","name","kind"},"wrapped"}` for the caller, or 404 `not-found`;
  `DELETE /v1/devices/self/wrap` answers 204.
- `POST /v1/recovery/fetch` with `{"handle"}` (no credential, rate limited) answers `{"account","epoch","blob"}` or
  404 `not-found`. `POST /v1/oauth/token` with `recovery=1` checks the authority proof against the recovery key
  and admits the device's DPoP key.
- 403 `device-not-approved` answers `POST /v1/oauth/token` for a valid authority proof from a key that no device
  approved on a gated account. The challenge is consumed.
- The hash of a request, where section 5 uses one, is the SHA-256 of the decoded `message` bytes.
- Everything under a pairing id is deleted ten minutes after its first message.

**Push.** Access token of scope `account`. `POST /v1/push` with
`{"handle","kind":"clip"|"notice"|"wake","payload"}` asks the relay to
notify one device. `payload` is present only for `clip` and `notice`. The server passes it on unchanged and
stores no handle: the device that sends a clip or makes a change reads the phone's handle from
the encrypted list of devices and asks. Answers 202, or 400, 404 or 413 as the relay does, 429 when the relay asks to slow down, and 502 `bad-gateway` for any other relay answer.

**Inbox key.** `PUT /v1/inbox/key` with `{"record"}`, the inbox key record (Appendix C) in unpadded
base64url. Answers 204. A record this document does not accept answers 400. Once the account has
an X-Wing key for that X25519 public key, a record of the same X25519 key with the X-Wing key
absent answers 409 `inbox-key-downgrade` and changes nothing. Needs an access token
of scope `account`. A browser grant may not call this route.
`GET /v1/inbox/key` answers 200 `{"record"}` with that same record, or 404 when the account has
none. It takes an access token of scope `session` or `account`, and a browser grant may call it.
A browser uses it to MAC the exact record a native device registered (section 14).

**Inbox tokens.** Needs an access token of scope `account`. A browser grant of that scope, from an
origin in `webOrigins`, may call these routes.
- `POST /v1/inbox/tokens` with `{"name","kind":"webhook"|"agent"|"email"}` answers 201
  `{"id","token"}` and `Cache-Control: no-store`. `token` is 32 random bytes in unpadded base64url,
  shown this once. The id is 32 hex characters.
- `GET /v1/inbox/tokens` answers 200 `{"tokens":[{"id","name","kind","created","lastUsed"}]}`.
  Times are seconds since 1970. `lastUsed` is omitted until the token has stored an item.
- `DELETE /v1/inbox/tokens/{id}` answers 204, or 404 when there is no such token.

**Inbox items.**
- `POST /v1/inbox` with a `webhook` or `agent` inbox token and `Content-Type: application/json`.
  A classical post is `{"id","inboxKey","enc","ciphertext"}`. A hybrid post is that object plus
  `inboxXWing`. Any other field answers 400. `id` is 32 hex characters and the other values are
  unpadded base64url. `inboxKey` is the 32-byte X25519 public key. `inboxXWing` is the 1216-byte
  X-Wing public key, the ML-KEM-768 public key followed by the X-Wing X25519 public key. `enc` is
  32 bytes for a classical post and 1120 bytes for a hybrid post.
  Answers 201 `{"id"}`. Any other content type answers 400. A post whose keys are not the
  registered record, or a hybrid post when the record has no X-Wing key, answers 409
  `inbox-key-changed`. An id in use answers 409 `exists`. No inbox key answers 404. More than 1024 waiting items, or the per-token rate, answers 429. The server drops an inbox item that has waited 30 days, so items no device can import never fill the inbox for good. A client deletes an item it can never import (a bad payload or a refused `save`) and keeps only an item that waits for another device.
- `POST /v1/inbox/email` with an `email` inbox token and `Content-Type: message/rfc822`. The body is
  the raw RFC 822 email message. The server extracts subject, sender, plain-text body (or HTML
  converted to plain text) and up to 32 attachments whose sealed file size (`1 + len + chunks × 16`)
  and cumulative attachment bytes fit within `maxFileBytes`, seals them to the inbox key record
  (the hybrid construction when that record has an X-Wing key, and the classical construction
  when it does not), and answers 201 `{"id"}`. Messages with oversized text or attachments (counting
  sealing overhead) or more than 32 attachments answer 413 `too-large` rather than silently dropping
  attachments. No inbox key answers 404. More than 1024 waiting items,
  or the per-token rate, answers 429.
- `GET /v1/inbox?after=I&limit=L` answers 200 `{"items":[{"id","enc","ciphertext","receivedAt",
  "source","kind"}],"next","more"}`. `source` and `kind` are the name and kind of the token that
  posted the item. `enc` and `ciphertext` are unpadded base64url. `after` is an item id.
- `DELETE /v1/inbox/{id}` answers 204, or 404 when there is no such item.
  Listing and deleting take an access token of scope `session` or `account`.

**Shares.** Creating, listing and deleting take an access token of scope `session` or `account`.
- `POST /v1/shares` with `{"id","ciphertext","expiresAt","oneView"}`. `oneView` is required.
  `expiresAt` is seconds since 1970, in the future, and at most 30 days ahead. `ciphertext` is
  not empty and is at most the file limit. Answers 201 `{"id"}`. An id already held answers 409.
- `GET /v1/shares?after=I&limit=L` answers 200 `{"shares":[{"id","expiresAt","oneView"}],"next",
  "more"}`. The list has no ciphertext. Expired shares are left out.
- `DELETE /v1/shares/{id}` answers 204, or 404 when the share is missing or expired.
- `GET /v1/shares/{id}` needs no credentials. It answers 200
  `{"expiresAt","oneView","ciphertext"}`. `ciphertext` is omitted when `oneView` is true.
  `POST /v1/shares/{id}/open` answers 200 `{"ciphertext"}` and, when `oneView` is true, deletes
  the share before that answer. A second open answers 404. These responses, including errors,
  send `Cache-Control: no-store` and `Referrer-Policy: no-referrer`.

**Grants.** Listing takes an access token of scope `session` or `account`. Revoking any grant but
the caller's own takes scope `account`. Lookups stay inside the token's account.
- `GET /v1/grants` answers 200
  `{"grants":[{"id","name","kind","scope","createdAt","lastUsedAt"}]}`. `kind` is `app` or
  `browser`. `scope` is `account` or `session`. Times are seconds since 1970. The list is only
  that account's grants. The answer sends `Cache-Control: no-store`.
- `DELETE /v1/grants/{id}` first looks the id up within the token's account, and answers 404
  when it is absent. A `session` grant that names an id that account does not have is that same
  404, not 403. It then checks scope. A grant may delete itself. A scope `session` grant that
  names another grant in that account answers 403. A grant of scope `account` may revoke other
  grants, and a browser grant of that scope may do so too. It answers 204. It ends that grant's
  refresh token and every access token issued from it at once. An ordinary revocation deletes
  the token hashes. A later use of an access token from it answers 401. A later use of its
  refresh token answers 400 `invalid_grant`.

**Web passkeys.**
- `GET /v1/web/passkeys` (access token of scope `session` or `account`) answers 200
  `{"rpId","userId","passkeys":[{"id","credentialId","userId","name","hasPrf","hasWrappedSeed","created","lastUsed"?}]}`.
- `POST /v1/web/passkeys/register/begin` (access token of scope `account`; configured `webOrigins` allowed) answers 200
  `{"challengeId","publicKey"}` with `Cache-Control: no-store`.
- `POST /v1/web/passkeys/register/finish` (access token of scope `account`; configured `webOrigins` allowed) with
  `{"challengeId","name","hasPrf","prfSalt"?,"wrappedSeed"?,"credential"}` verifies the WebAuthn
  attestation and answers 201 with the passkey summary and `Cache-Control: no-store`.
- `PUT /v1/web/passkeys/{id}/seed` (access token of scope `account`; configured `webOrigins` allowed) with
  `{"prfSalt","wrappedSeed"}` stores or replaces the wrapped seed and answers 204.
- `DELETE /v1/web/passkeys/{id}` (access token of scope `account`; configured `webOrigins` allowed) removes the passkey,
  its wrapped seed and every grant bound to it, and answers 204, or 404 when absent.
- `POST /v1/web/passkeys/login/begin` (a DPoP proof and a server nonce; no access token;
  configured `webOrigins`; rate limited) answers 200 `{"challengeId","publicKey"}` with
  `Cache-Control: no-store` and `DPoP-Nonce`. The server records the proof's key thumbprint and
  the `Origin` with the challenge. A missing nonce answers 400 `use_dpop_nonce`.
- `POST /v1/web/passkeys/login/finish` (no access token; a DPoP proof from the same key and origin
  as begin; configured `webOrigins`; rate limited) with `{"challengeId","name","credential"}`
  verifies the assertion and answers 200 with `Cache-Control: no-store`: either
  `{"status":"ok","accountId","passkeyId","credentialId","prfSalt","wrappedSeed","access_token","token_type":"DPoP","expires_in":600,"refresh_token","grant_id"}`
  or `{"status":"pairing-required","reason":"no-prf"|"unwrapped","accountId","passkeyId","credentialId","hasPrf"}`.
  The server consumes the challenge atomically when it issues the grant. It does not consult a
  signature counter for single use. `pairing-required` consumes the challenge and issues no
  tokens. The `ok` answer's grant
  has kind `browser` and scope `session`, bound to the proof's key and to the passkey. Replacing
  that grant with an authority grant on the same account and key thumbprint keeps the passkey
  association. An unknown or revoked credential answers 401 `unauthorized`. A DPoP proof this
  route rejects answers 400 `invalid_dpop_proof`. A proof from a different key or origin is
  rejected the same way.

**Optional OIDC gate.** `POST /v1/web/oidc/challenge` and `POST /v1/web/oidc/exchange` take no
access token. These routes are exempt from the gate: a CORS preflight, those two routes,
`GET /v1/info`, public share reads and opens (`GET /v1/shares/{id}`,
`POST /v1/shares/{id}/open`), and the refresh grant. Refresh does not carry the header.
- When OIDC is configured, the browser posts the ID token it obtained with client-side PKCE once to
  `POST /v1/web/oidc/exchange` and receives a short-lived opaque grant. Requests that use a browser
  grant, passkey login endpoints and browser `Origin`-bearing requests then carry `Yank-OIDC: <grant>`,
  except the exempt routes. `oidcGateApps` gates only the native authority grant. Account creation
  stays gated by the enrolment token only.
- The server binds a `Yank-OIDC` grant to the account and the key thumbprint only when it issues a
  grant, not to a grant id. A `pairing-required` answer leaves it unbound. A promotion, an
  authority challenge or token from a browser whose key already holds a grant on that account,
  accepts the `Yank-OIDC` grant already bound to that same account and thumbprint. A fresh
  exchange may rebind the `Yank-OIDC` grant for an existing grant on the same account and
  thumbprint. The server checks the ID token's signature, issuer, audience, expiry, `iat`, `azp`
  as appropriate, nonce and single-claim-kind allow-list membership once, at the exchange. On
  later requests it checks the grant by its hash: unexpired, issued for this origin (or, for a
  native app, for its redirect address) and bound to that account and thumbprint. The same
  browser key can move from a passkey session to an authority grant without a new OIDC round:
  replacing the session grant keeps the binding. Revoking the passkey, or the grant that remains
  on that thumbprint, revokes the binding. A missing, expired or unknown grant answers 401
  `oidc-required`; a disallowed identity answers 403 `forbidden` at the exchange. A native
  redirect is a loopback address as RFC 8252 section 7.3 describes, where the platform allows,
  and otherwise a claimed HTTPS redirect on the configured web client origin. It is never a
  generic `yank://` scheme.

**Shared snippet libraries.** Every request under this heading takes an access token of scope
`session` or `account`. Non-members answer 404. A library this document creates has format 2.
The server stores no other format, and a body whose `format` is not 2 answers 400 `bad-request`.
While `rekeyRequired` is set, a snippet
write and a new invite answer 409 `rekey-required`, whatever the epoch. An accept answers 409
`rekey-required` only when the invite row still exists.
- `POST /v1/libraries` with `{"id","format":2,"metaSalt","metaCiphertext"}`. `id` is 32 lowercase
  hex characters; `metaSalt` is 32 bytes and `metaCiphertext` is non-empty, both unpadded
  base64url. The metadata ciphertext starts with `0x02`. An id already held answers 409 `exists`.
  An account may belong to at most 32 libraries (429). Answers 201 with the library summary
  `{"id","format","owner","epoch","position","metaSalt","metaCiphertext","r"?,"parentR"?,
  "members":[{"accountId","joinedAt","inviteId"?,"record"?,"tag"?}],"keyBox"?,"activation"?,
  "rekeyRequired"?}`. `r` is present only after a rotation has committed,
  and is that rotation's id, unpadded base64url. `parentR` is present whenever `r` is, and is that
  rotation's parent checkpoint. `inviteId`, `record`, `tag` and `rekeyRequired` are included only
  for the owner. `record` is the accept-time inbox key record (Appendix C): a rotation hashes that
  record and seals to the X25519 key inside it. `inviteId` is the invite that member consumed.
  `record`, `tag` and `inviteId` are present for a member who joined by invite and omitted for
  the owner. The summary does not carry the member's current inbox key. `keyBox` and
  `activation` are the caller's box and activation for the current epoch, each
  `{"enc","ciphertext"}`, omitted when the caller has none.
- `GET /v1/libraries` answers 200 `{"libraries":[...]}` for every library the caller belongs to.
- `GET /v1/libraries/{id}` answers 200 with that library's summary.
- `DELETE /v1/libraries/{id}` (owner only; non-owner answers 403) deletes a library and answers 204.
- `POST /v1/libraries/{id}/invites` (owner only) with `{"expiresAt","expectedEpoch","r"}`.
  `expiresAt` is in the future and at most 7 days ahead. `r` is the checkpoint the invite is
  issued under, 32 bytes, unpadded base64url. Answers 412
  `{"error":"conflict","epoch":E,"position":P}` if `expectedEpoch` does not match the library's
  current epoch. With a matching epoch, a library that has committed a rotation answers 409
  `rotation` if `r` differs from the current `R`. Up to 16 active invites per library (429).
  While `rekeyRequired` is set the answer is 409 `rekey-required`. This error leaves the invite unstored. Answers 201
  `{"id","expiresAt","epoch","r"}` with `Cache-Control: no-store`.
- `GET /v1/libraries/invites/{inviteId}` returns 200 `{"libraryId","format","owner","epoch","r","metaSalt",
  "metaCiphertext","expiresAt"}` with `Cache-Control: no-store` without consuming the invite, so
  the recipient can check the link's library id, format, owner, epoch and `r`, and then verify
  the fragment key against the encrypted metadata. `owner` is the library owner's account id.
  Already a member answers 409 `exists`. A missing, expired or superseded-epoch invite answers 404.
- `POST /v1/libraries/invites/{inviteId}/accept` with `{"expectedEpoch","record","tag"}`.
  `record` is the joiner's inbox key record and `tag` is the 32-byte pin tag, both unpadded
  base64url. This route carries no library id, so a missing invite row cannot be tied to a
  library. When no invite row exists, a caller who is already a member that joined through this
  invite id answers 409 `exists` without replacing the stored record and tag; every other caller
  answers 404, including after a leave, a removal or a rotation has deleted the
  pending invite. `409 rekey-required` applies only when the invite row
  still exists at the gate check, and then the server does not consume the invite. When the row
  exists, the server validates `record` per section 10 and answers 400 without consuming the
  invite when this document does not accept it. It does not check the tag. An epoch mismatch
  answers 412 without consuming the invite. Already a member answers 409 `exists` without
  consuming the invite and without replacing a record and tag already stored. When the invite
  is unused, unexpired and still at `expectedEpoch`, and neither gate is set, it deletes the
  invite, stores `record`, `tag` and the invite id on the new membership, adds the caller to
  `members` (up to 64 members per library), and answers 200 with the library summary.
- `DELETE /v1/libraries/{id}/members/{memberId}` removes the caller when `memberId` equals the
  caller's account id and the caller is not the owner, answering 204. That same transaction sets `rekeyRequired`, deletes every pending invite and refuses
  further redemptions. Removing another member requires `POST /v1/libraries/{id}/rotate`.
- `POST /v1/libraries/{id}/rotate` (owner only) with `{"expectedEpoch","expectedPosition",
  "expectedMembers":[...],"removeMembers":[...],"parentR","r","epoch","metaSalt","metaCiphertext",
  "keyBoxes":{"<accountId>":{"enc","ciphertext"}},"snippets":[{"id","salt","ciphertext"}]}`.
  `removeMembers` is the set of account ids to remove and may be empty. `parentR` and `r` are
  32 bytes, unpadded base64url. `epoch` is the new epoch and must be `expectedEpoch + 1`.
  `enc` is 32 bytes. These checks are for this library. A `r` it has already committed then answers 200 with the summary stored
  for that commit and does not change state, even when the body differs. That summary is the one
  recorded for that rotation (its epoch, `r`, `parentR`, members, metadata and the caller's key
  box), not a later summary if the library has since moved to a newer epoch. Otherwise `r` must
  differ from `parentR` (400). When `expectedEpoch` is greater than 1, `parentR` must equal this
  library's current committed `r`; if it does not, the answer is 412
  `{"error":"conflict","epoch":E,"position":P}` and the server remembers nothing. A different
  `r` whose `parentR` is the parent of a committed rotation answers 409 `rotation`. Otherwise,
  when `epoch`, `position` or the current member set has changed, it
  answers 412 `{"error":"conflict","epoch":E,"position":P}` and remembers nothing. It requires a
  key box for every surviving member, including the owner, and no others, and rejects a rotation
  that omits a currently stored snippet id (400). Survivors are `expectedMembers` minus
  `removeMembers`. The owner cannot be in `removeMembers` (400). Otherwise it removes those
  members, stages the replacement snippet generation and commits the new epoch, metadata, key
  boxes, `rekeyRequired: false` and snippets atomically, deletes all pending invites, and answers
  200 with the updated library summary. The metadata ciphertext starts with `0x02`.
- `GET /v1/libraries/{id}/rotations/{rotationId}` answers 200 `{"epoch","r","parentR"}` when that
  rotation id was committed, and 404 when it was not. `rotationId` is 64 lowercase hex characters.
  A non-member answers 404. The owner, and any member, may ask.
- `POST /v1/libraries/{id}/activations` (owner only) with `{"r","activations":{"<accountId>":
  {"enc","ciphertext"}}}`. `r` must be a committed rotation (404 otherwise). `enc` is 32 bytes and `ciphertext` is 16 bytes. An
  `accountId` that is not a survivor of `r`, an `enc` of any other length, or a `ciphertext` of
  any other length, answers 400 and the server stores nothing. The server does not open an
  activation. For an `(r, accountId)` it already stores, it keeps those bytes unchanged, including
  when the posted bytes differ. It inserts an activation for each survivor of `r` that has none
  yet. The answer is 204.
- `GET /v1/libraries/{id}/history` answers 200 `{"entries":[{"kind":"box"|"activation","epoch",
  "r","parentR","enc","ciphertext"}]}`. `parentR` is present on a box and on an activation.
  The list is every box and activation addressed to the caller since that caller
  joined, for the life of the membership, in increasing epoch order. Within one epoch the box
  comes before the activation. The server does not drop an entry the caller has not acknowledged.
- `GET /v1/libraries/{id}/changes?after=N&limit=L` answers 200 `{"epoch","r"?,"parentR"?,"position",
  "metaSalt","metaCiphertext","keyBox"?,"activation"?,"snippets":[{"id","position","epoch","salt",
  "ciphertext"}],"next","more"}` in position order. `r`, `parentR`, `keyBox` and `activation` follow the
  summary's rules.
- `GET /v1/libraries/{id}/snippets/{snippetId}` answers 200 `{"id","position","epoch","salt",
  "ciphertext"}`.
- `PUT /v1/libraries/{id}/snippets/{snippetId}` with the ciphertext body, `Yank-Salt`,
  `Yank-Epoch`, and `If-None-Match: *` or `If-Match: "<position>"`. The ciphertext starts with
  `0x02`. Answers 200 `{"position":N,"epoch":E}`. On epoch or position mismatch answers 412
  `{"error":"conflict","epoch":E,"snippet":{...}|null}`. Up to 1024 snippets per library.

## Appendix B. Requests to the push relay

- `POST /v1/register` with `{"token": <Apple device token, hex>, "environment":
  "production"|"sandbox"}` returns `{"handle","expires"}`. Sending it again with the header
  `Yank-Handle` renews the same handle. A handle is 32 random bytes and expires after 30 days.
- `DELETE /v1/register` with the same body and `Yank-Handle` removes the handle. Answers 204
  when removed or 404 when the handle, token or environment does not match.
- `POST /v1/push` with `{"handle","kind":"clip"|"notice"|"wake","payload"}`. For `clip` and `notice` the
  relay sends Apple a visible notification with a fixed title (and a fixed body that differs between the
  two), `mutable-content` set, and the payload under the key `yank`. A `notice` counts against the same
  hourly limit as a `clip`. For `wake` it sends a background notification with no data. Answers 202.
- The relay keeps, per handle, only the Apple token, the expiry and counters for its limits. It
  tells servers apart by their network address, for its limits only. A renewal must name the
  same Apple token and environment.

## Appendix C. Keys, codes and sealed objects

`F(a, b, …)` is the framing of section 9: each field as a 4-byte big-endian length followed by its
bytes. A label is its ASCII bytes. `Extract` and `Expand` are the two steps of HKDF-SHA256.
`GCM(key, nonce, plaintext, aad)` is AES-256-GCM and yields the ciphertext followed by its 16-byte
tag. A number inside `F` is 8 bytes, big-endian. `‖` joins bytes.

**The server address** as bytes is `scheme://host:port` in ASCII, and requests go to exactly that
address. Scheme and host are in lower case. The port is always written: 443 for `https` and 80 for
`http` when the person gave none. (A link such as `https://sync.example/pair#…` leaves the default port out; a
parser gives both forms the same bytes.) There is no path. An international host name is in its ASCII
(`xn--`) form. An IPv6 address is in square brackets, written as RFC 5952 says: lower case, no
leading zeros in a group, the longest run of two or more zero groups (the first, on a tie) written
as `::`, and every group, including the last 32 bits of an IPv4-mapped or IPv4-compatible
address, as hexadecimal, never in dotted form (`[::ffff:192.0.2.1]` is written `[::ffff:c000:201]`).
This is the form the WHATWG URL standard produces, so a browser and a native app write the same
bytes for the same address.

Hash inputs, `Extract` salts and the plaintext of a seal are exactly the bytes written here: they
are framed only where `F` is written.

**Keys from the seed** (20 bytes):

```
prk            = Extract(salt = "yank-sync/1/seed", ikm = seed)
account id     = Expand(prk, F("yank-sync/1/account-id"), 16)
authority key  = Expand(prk, F("yank-sync/1/authority-key"), 32)
data key       = Expand(prk, F("yank-sync/1/data-key"), 32)
push key       = Expand(prk, F("yank-sync/1/push-key"), 32)
inbox key      = Expand(prk, F("yank-sync/1/inbox-key"), 32)
xwing seed     = Expand(prk, F("yank-sync/1/inbox-xwing-seed"), 32)
```

`inbox key` is the X25519 secret scalar. The inbox X25519 public key is that scalar's public key,
as in RFC 7748. The platform clamps the scalar when it is used. `xwing seed` is the 32-byte X-Wing
private-key seed of draft-connolly-cfrg-xwing-kem-11. It is the seed that
CryptoKit's `XWingMLKEM768X25519.PrivateKey(seedRepresentation:)`, Go's
`hpke.MLKEM768X25519().NewPrivateKey`, Bouncy Castle and Noble take. The X-Wing public key is
1216 bytes, the ML-KEM-768 public key followed by the X25519 public key the platform derives from
that seed. Implementations pass the seed to that constructor. They do not import an ML-KEM
private key and an X25519 private key as two halves, and they do not implement the X-Wing
combiner. The X25519 public key inside the X-Wing public key is not the inbox scalar's public
key. A device that cannot run X-Wing does not derive a public key from `xwing seed`. The device
registers an inbox key record, below, not the 32 public bytes alone. `authority key` is an
X25519 secret scalar in the same way. The authority public key is that scalar's public key. The
platform clamps the scalar when it is used. The device sends the 32 public bytes when it creates
the account. The server stores those bytes and never the scalar.

**Inbox key record.** `xwing length` is 1216 when the device can run X-Wing, and 0 when it cannot.
`xwing key` is the X-Wing public key of `xwing seed`, or no bytes when the length is 0. Lengths
below are big-endian.

```
record         = 0x01 ‖ X25519 public key ‖ xwing length as 2 bytes ‖ xwing key ‖ extension list
extension list = count as 2 bytes ‖ count times (id as 2 bytes ‖ value length as 4 bytes ‖ value)
```

This document writes a count of zero and nothing after it. No extension id has a meaning. A library
pin is the hash in the owner's `libraries` record (below), not a field of this record. Every parser
validates the complete record before it selects a seal or uses the X25519 public key: it checks the
version, both lengths, that a present X-Wing key parses as a native X-Wing public key, and that the
extension list is fully consumed. A client that cannot run X-Wing checks the record's lengths and
structure only and never uses the X-Wing key; it does not refuse the record. A client that can run
X-Wing refuses an X-Wing key that does not parse. Every parser refuses a version other than 0x01,
an X-Wing length other than 0 or 1216, an extension id it does not implement, and any bytes past
the list. It accepts only a count of zero. That record is 37 bytes when the X-Wing key is absent
and 1253 bytes when it is present. A classical sender uses the 32 bytes after the version byte
only after that validation has succeeded.

**Codes.** The alphabet is `0123456789ABCDEFGHJKMNPQRSTVWXYZ`, five bits per character, most
significant bit first. Reading a code ignores case, spaces and hyphens and takes `O` as `0` and
`I` and `L` as `1`. Codes are shown in groups of four. The check
characters come last and are not part of the value.

- Recovery key: the seed as 32 characters, then 4 check characters: the first 20 bits of
  `SHA-256(F("yank-sync/1/recovery-check", seed))`.
- Pairing code: `C` as 20 characters, then one character for the capability byte, then 4 check
  characters. The capability byte is 0x01 when the existing device can run ML-KEM and 0x00 when
  it cannot. Any other byte is refused. Its character is that byte's character in the alphabet,
  so these two are `1` and `0`. The check characters are the first 20 bits of
  `SHA-256(F("yank-sync/1/pairing-check", C, capability))`. `capability` inside `F` is that one
  byte, not an 8-byte number. `C` is 13 bytes: the first 100 bits of
  `SHA-256(F("yank-sync/1/pairing-commit", pkS, r, capability))` with the last four bits zero,
  where `pkS` is the existing device's one-time public key and `r` its 16 random bytes. Shown in
  groups of four, the code is 25 characters and the last group has one.
- Confirmation, when the request carries no ML-KEM key: 12 characters, the first 60 bits of
  `SHA-256(F("yank-sync/1/pairing-confirm", pairing id, server address, pkR))`, where `pkR` is the
  new device's one-time public key; then 1 check character, the first 5 bits of
  `SHA-256(F("yank-sync/1/confirm-check", those 60 bits as 8 bytes with the last four bits zero))`.
- Confirmation, when the request carries an ML-KEM key: the same shape, over
  `SHA-256(F("yank-sync/1/pairing-confirm-pq", pairing id, server address, pkR, mlkem public key))`.
  The check uses the same `yank-sync/1/confirm-check` label.

**Pairing.**

```
prk           = Extract(salt = "yank-sync/1/pairing", ikm = C)
pairing id    = Expand(prk, F("yank-sync/1/pairing-id"), 16)
request key   = Expand(prk, F("yank-sync/1/pairing-request-key"), 32)
response key  = Expand(prk, F("yank-sync/1/pairing-response-key"), 32)

request  = 0x01 ‖ nonce ‖ GCM(request key, nonce, pkR,
                              F("yank-sync/1/pairing-request", pairing id, server address))
h        = SHA-256(request)

sealed   = HPKE mode_auth, DHKEM(X25519, HKDF-SHA256) / HKDF-SHA256 / AES-256-GCM,
           to pkR, from the private key of pkS,
           info = F("yank-sync/1/pairing-seed", pairing id, server address, pkR, pkS, h),
           aad empty, plaintext = F(seed, expiry); the output is enc ‖ ciphertext
response = 0x01 ‖ nonce ‖ GCM(response key, nonce, F(pkS, r, sealed),
                              F("yank-sync/1/pairing-response", pairing id, server address, pkR, h))
```

That request and that seal are used when the capability byte is 0x00, or when the new device
cannot run ML-KEM. The request and the seal below are used when the capability byte is 0x01 and
the new device can. A device does not try one shape as the other.

```
request  = 0x01 ‖ nonce ‖ GCM(request key, nonce, F(pkR, mlkem public key),
                              F("yank-sync/1/pairing-request-pq", pairing id, server address))
h        = SHA-256(request)

exporter = Export("yank-sync/1/pairing-pq", 32)
           from HPKE mode_auth, the same suite, to pkR, from the private key of pkS,
           info = F("yank-sync/1/pairing-pq", pairing id, server address, pkR, pkS,
                    mlkem public key, h),
           plaintext empty, so there is no HPKE ciphertext
enc      = the DHKEM encapsulated key, the ephemeral X25519 public key

hybrid prk = Extract(salt = "yank-sync/1/pairing-hybrid", ikm = exporter ‖ mlkem shared)
okm        = Expand(hybrid prk, F("yank-sync/1/pairing-seed-key"), 44)
key, nonce = okm[0..32), okm[32..44)
aad        = F("yank-sync/1/pairing-hybrid-aad", pairing id, server address, pkR, pkS,
               mlkem public key, mlkem ciphertext, enc, h, capability)
sealed     = enc ‖ mlkem ciphertext ‖ GCM(key, nonce, F(seed, expiry), aad)
response   = 0x01 ‖ nonce ‖ GCM(response key, nonce, F(pkS, r, sealed),
                                F("yank-sync/1/pairing-response", pairing id, server address, pkR, h))
```

`Export` is the HPKE exporter of that authenticated context. Its context string is the raw ASCII
bytes `yank-sync/1/pairing-pq` and is not framed. An implementation needs HPKE `mode_auth` and
`Export` on that authenticated context, and it checks the 32 exporter bytes against the
`pairing_pq` exporter. Go 1.27's `crypto/hpke` exposes `Export` only on a context created in base
mode: `NewSender` and `NewRecipient` are base mode. A Go port that uses them for this exchange
derives the wrong exporter, and base mode on both ends loses the sender authentication. Go code
implements this authenticated key schedule itself, as `server/internal/vectors/vectors_test.go`
does. CryptoKit exposes authenticated setup and export directly. `mlkem shared` and
`mlkem ciphertext` are the encapsulation to the new device's one-time ML-KEM key. `capability`
inside `aad` is the one capability byte. The seed's nonce is the last 12 bytes of `okm` and is
not sent. Each outer `nonce` is 12 random bytes, and a message sent again is the same sealed
bytes. `expiry` is the pairing code's own deadline, in seconds since 1970. The HPKE context uses
no pre-shared key and is set up for this one exchange. The new device accepts the response only
if `pkS`, `r` and the capability byte give the `C` it was handed, and it checks that before it
opens the seed. When it sent an ML-KEM key it opens the seed only with the hybrid seal. A
capability of 0x01 with a classical request, one that carries no ML-KEM key, uses the seal above
this hybrid seal, because the typed confirmation is the classical one. A classical inner seal in
answer to a hybrid request is refused: its shape is the 32-byte encapsulated key and the short
ciphertext, and the new device that sent an ML-KEM key does not open it.

**Pairing 2.** Capability bit 0x02 is set in the code. Every label below starts with `yank-sync/1/`.

```
hello plaintext = F(pkG, mlkemG, thumb, platform, name, wrapKey [, r])  wrapKey 32 bytes; r (16 bytes) only in direction 2; pkG 32 bytes, mlkemG 0 or 1184 bytes, thumb 32 bytes,
                                                              platform and name UTF-8, 1 to 32 and 1 to 64 bytes
hello           = 0x01 ‖ nonce ‖ GCM(request key, nonce, hello plaintext, F("yank-sync/1/pairing-hello", pairing id, server address))
requestHash h   = SHA-256(hello)
ack key         = Expand(prk, F("yank-sync/1/pairing-ack-envelope-key"), 32)     prk as in the pairing keys above
shared          = X25519(skS, pkG)
transcript t    = F("yank-sync/1/pairing-transcript", pairing id, server address, pkS, pkG, mlkemG, h, capability)
ack prk         = Extract(salt = "yank-sync/1/pairing-ack", ikm = shared)
mac key         = Expand(ack prk, F("yank-sync/1/pairing-ack-key", t), 32)
mac             = Extract(salt = mac key, ikm = F("yank-sync/1/pairing-ack-mac", t))           HMAC-SHA-256, 32 bytes
check bytes     = Expand(ack prk, F("yank-sync/1/pairing-check-digits", t), 4)
digits          = decimal of (big-endian uint32(check bytes) mod 1000000), left-padded with zeros to 6 characters
ack             = 0x01 ‖ nonce ‖ GCM(ack key, nonce, F(pkS, r, mac),
                                     F("yank-sync/1/pairing-ack", pairing id, server address, h))
```

`F` is the length-prefixed framing used above: each field is a 4-byte big-endian length and the bytes;
fields of a label are `F(label, …)`. `pkS`, `r` and `capability` are the host's public key, its
16 random bytes and the capability byte of the code. The guest checks `pkS`, `r` and `capability` against the commitment `C`,
computes `shared` with `skG`, and compares `mac` in constant time before it shows `digits`. The seed
response is the one above, with `h` the SHA-256 of the hello; the pairing 1 request shapes are not
used. Every key here is derived for one pairing and seals one kind of message.

**Key chain, recovery and rotation.** This is the final byte layout of everything draft 14 adds for key rotation. It
wins over any code. Every label starts with `yank-sync/1/`. Integers are big-endian. An epoch inside `F` is **4 bytes**
(not 8); a length is the 4-byte length of `F`. `X25519(sk)` is the public key of a private key. HPKE below is the
authenticated mode (`mode_auth`, mode byte 0x02) of RFC 9180 with DHKEM(X25519, HKDF-SHA256) (KEM 0x0020), HKDF-SHA256
(KDF 0x0001) and AES-256-GCM (AEAD 0x0002), no pre-shared key, as in Pairing above. `seal(plaintext, to, from, info)`
means `enc ‖ GCM(key, base nonce, plaintext, aad = info)` with the sender key pair `from`, the recipient public key
`to` and a fresh ephemeral key; `enc` is 32 bytes.

```
chain          = K0 ‖ n1 ‖ … ‖ nk                 20 bytes per key, 1 to 16 keys, so 20 to 320 bytes; keys = min(e + 1, 16) for epoch e
                                                   up to epoch 15 the chain is K0 ‖ K1 ‖ … ‖ Ke; from epoch 16 on it is K0 followed by the
                                                   newest 15 keys (the chain slides, section 5)
prk_i          = Extract(salt = "yank-sync/1/seed", ikm = key i of the chain)
account id     = Expand(prk_0, F("yank-sync/1/account-id"), 16)       push key, inbox key and X-Wing seed also from prk_0
authority key  = Expand(prk_last, F("yank-sync/1/authority-key"), 32)  X25519; the last key of the chain signs in
data key_i     = Expand(prk_i, F("yank-sync/1/data-key"), 32)         one per key of the chain; a record is sealed under the
                                                                      newest data key at the time of writing; a reader tries newest first
                                                                      (K0's data key last) and gives up when none opens
```

*Wrap key pair of a device* (long term, never sent; only the public key is):

```
secret         = 20 random bytes in the keychain or keystore
dprk           = Extract(salt = "yank-sync/1/device-wrap", ikm = secret)
wrap private   = Expand(dprk, F("yank-sync/1/device-wrap-key"), 32)
wrap public    = X25519(wrap private)                                 32 bytes
```

*In the pairing hello* the wrap public key is the **sixth** field of the hello plaintext, 32 bytes; direction 2 adds the
16 random bytes `r` as the **seventh** field (Pairing 2 above).

*Device mac* (the registration of a wrap key). `thumbprint` is the 32-byte SHA-256 of the DPoP key's JWK thumbprint
input, `name` is UTF-8, `kind` is `app` or `browser` in ASCII:

```
device mac     = HMAC-SHA-256(key = newest data key,
                   message = F("yank-sync/1/device-mac", account id, thumbprint, wrap public, name, kind))     32 bytes
registration   = POST /v1/devices/wrap-key {"wrapKey": wrap public, "mac": device mac, "ref": ref}  (unpadded base64url)
                 or the same two fields on POST /v1/devices/approve
ref            = SHA-256(F("yank-sync/1/device-ref", device id))                                            32 bytes
```

*Key wrap* (one per remaining device and rotation, and the only wrap there is: it carries the **whole chain**, so a
device that missed up to 14 rotations is brought up to date by one wrap). `e1` is the new epoch (the number of
rotations so far, 4 bytes, no upper limit), `chain1` the new chain, `n1 = min(e1 + 1, 16)` keys:

```
wrap plaintext = F(e1 as 4 bytes, chain1)                = 00 00 00 04 ‖ e1 ‖ length of chain1 as 4 bytes ‖ chain1     (12 + 20·n1 bytes)
info = aad     = F("yank-sync/1/key-wrap", account id, e1 as 4 bytes, recipient wrap public, sender wrap public)
wrapped        = seal(wrap plaintext, to = recipient wrap public, from = sender wrap key pair, info)     enc ‖ ciphertext ‖ tag
```

`wrapped` is at most 512 bytes (60 + 20·n1 at most). The receiver checks that the plaintext's epoch is `e1`, that the
length of `chain1` is 20·n1, that its first key is `K0`, that its own newest key is in `chain1` and not the last key,
and that the keys before it are keys it holds, in the same order.

*Sender entry of a rotation* (`POST /v1/account/rotate`, once for all wraps). `macs` has `n1 − 1` entries. `macs[j]`
is the device mac of the rotating device's own entry, made with the data key of key `j` of `chain1`, for `j = 0 … n1 − 2`
(the last key has none). A receiver whose own newest key is key `j` of `chain1` checks `macs[j]` against the mac that
its own newest data key makes over `thumbprint`, `wrapKey`, `name` and `kind` of the sender entry. Each remaining
device's own entry carries its device mac under the newest data key of `chain1`, which the receiver checks after
opening.

*Sliding the chain.* When `chain` already has 16 keys, `chain1 = K0 ‖ chain[2] ‖ … ‖ chain[15] ‖ new key`. Before
the rotating device sends the request, it makes every record that opens only under the data key of `chain[1]` open
under the newest data key of `chain` instead (section 5, "The chain slides"). The server never sees a chain: it
checks `macs` has `min(e1 + 1, 16) − 1` entries, that `to` is `from + 1`, and nothing more.

*Recovery data.* `R` is the 20-byte recovery key. Every rotation brings a new one:

```
prk_R          = Extract(salt = "yank-sync/1/recovery", ikm = R)
handle         = Expand(prk_R, F("yank-sync/1/recovery-handle"), 16)
seal private   = Expand(prk_R, F("yank-sync/1/recovery-seal-key"), 32)        seal public = X25519(seal private)
authority priv = Expand(prk_R, F("yank-sync/1/recovery-authority-key"), 32)   authority public = X25519(authority priv)
recovery mac   = HMAC-SHA-256(key = newest data key,
                   message = F("yank-sync/1/recovery-mac", account id, handle, authority public, seal public))   32 bytes
info = aad     = F("yank-sync/1/recovery-blob", handle)
blob           = sender public ‖ seal(chain, to = seal public, from = (fresh sender key pair), info)
               = 32 bytes ‖ enc (32) ‖ ciphertext (20 to 320 bytes) ‖ tag (16)        a new sender key pair for every blob
```

The server stores `handle`, `authority public`, `seal public`, `recovery mac` and `blob`. At a rotation the rotating
device makes a new `R` and sends the whole new
recovery data: its `handle`, `authority public`, `seal public`, a `blob` of `chain1` sealed to the new `seal public`, and
a `recovery mac` under the newest data key of `chain1`. The server refuses a rotation whose handle or either public key
equals the current one. The person's device opens a blob with `seal private`
and the `sender public` that leads it.

*Passkey-wrapped chain.* `prfSalt` is 32 random bytes, `nonce` 12 random bytes, `credential id` the raw bytes the
authenticator returned, and `account id` the 16 bytes above:

```
prf input      = SHA-256("yank-sync/1/passkey-prf")                         the input of the WebAuthn PRF extension
wrap key       = HKDF-SHA256(ikm = prf output, salt = prfSalt, info = "yank-sync/1/passkey-wrap", 32 bytes)
wrappedSeed    = nonce ‖ GCM(wrap key, nonce, chain, aad = F("yank-sync/1/passkey-seed", account id, credential id))
```

`chain` is the whole chain (20 to 320 bytes), so `wrappedSeed` is 48 to 348 bytes. After a rotation a browser uploads the
new chain again with `PUT /v1/web/passkeys/{id}/seed`.

**Records.** The collections are `clips`, `snippets`, `quicklinks`, `saved`, `notices`, `memory`, `settings`,
`devices`, `libraries` and `account`. A clip, snippet, quicklink, saved or notice record, or a memory record, has its item's own random id
(a clip-forget marker in `memory` uses that clip's id). A device record has its device id. A
`libraries` record has the shared library's id. The settings record and the account marker have the
id of 16 zero bytes. Memory records carry acted-on text items (cleared when forgotten) and forget
markers for one clip, one app or a time range; each device builds its own embedding index locally
from the synced records.

```
okm        = Expand(Extract(salt = write salt, ikm = data key),
                    F("yank-sync/1/record", collection, record id), 44)
key, nonce = okm[0..32), okm[32..44)
ciphertext = 0x01 ‖ GCM(key, nonce, padded,
                        F("yank-sync/1/record-aad", 1, account id, collection, record id, write salt))
padded     = length of the JSON as 4 bytes, big-endian ‖ JSON ‖ zero bytes
```

Let `n` be 4 plus the length of the JSON. Up to 4096, `padded` is `n` rounded up to a multiple of
256. Above 4096 it is `n` rounded up to a multiple of 2^(k−3), where 2^k is the largest power of
two not above `n`. A value that is already a multiple stays as it is. A device opening a record
refuses a length that this rule cannot produce and a tail that is not all zero. `Yank-Salt` is the
write salt in unpadded base64url.

**Files.** A stored file is `0x01` followed by its chunks. Chunk `i`, counted from zero, is

```
GCM(file key, nonce = i as 11 bytes big-endian ‖ (1 if final, else 0), up to 1 MiB of the file,
    F("yank-sync/1/file-chunk", file id))
```

Every chunk but the last holds exactly 1 MiB. The record's JSON names a file as `{"id", "key",
"length", "chunks", "sha256"}`, the hash being that of the unsealed file.

**A clip sent to a phone.** The `payload` is

```
okm        = Expand(Extract(salt, ikm = push key), F("yank-sync/1/push", device id), 44)
payload    = 0x01 ‖ salt ‖ GCM(key, nonce, JSON,
                               F("yank-sync/1/push-aad", account id, device id, salt))
```

with 32 random bytes of `salt`, `key` and `nonce` taken from `okm` as for a record, the phone's
device id, and a JSON object `{"id", "clip", "text", "expires"}`: a random 16-byte message id in
unpadded base64url, the clip's 16-byte id likewise, the start of its text and the expiry in
seconds since 1970. A payload is at most 2048 bytes before it is written as base64url; the text
is cut between characters to fit. A phone that knows its account is gone shows no text from a
payload.

**A notice sent to a phone.** The `payload` is sealed exactly as a clip: the same `okm`, the same
`0x01 ‖ salt ‖ GCM(...)` layout, the same additional data, the phone's device id. Only the JSON differs:
`{"id", "kind":"notice", "type", "title", "body", "notice", "expires"}`. `id` is a random 16-byte message id in
unpadded base64url, claimed once like a clip's. `kind` is the literal `"notice"`, so a clip message never
opens as a notice and a notice never opens as a clip. `type` is `keep-awake` or `meeting`. `title` is at
most 64 characters and `body` at most 240. `notice` is the id of the matching record in the `notices`
collection, 16 bytes in unpadded base64url, or absent. `expires` is in seconds since 1970, at most one day
ahead. The payload is at most 2048 bytes before it is written as base64url; the body is cut between
characters to fit. A phone running an older build cannot read the JSON as a clip and shows the relay's
fixed text, which is the intended fallback.

**An inbox item.** Two seals. Both are HPKE base mode, one message, no pre-shared key, and `aad`
is empty. The first nonce is the HPKE base nonce. Padding is the rule under Records. A device
opens with the construction that the length of `enc` selects.

Classical, used by a version-1 send key, by a sender that cannot run X-Wing, or when the record's
X-Wing length is 0. DHKEM(X25519, HKDF-SHA256) / HKDF-SHA256 / AES-256-GCM, to the X25519 public
key. The sender has already validated the complete record.

```
info       = F("yank-sync/1/inbox", account id, item id)
plaintext  = padded JSON {"v":1, "text", "title", "sender", "source", "kind", "receivedAt", "attachments"}
enc        = the 32-byte ephemeral public key
output     = enc ‖ ciphertext
```

Hybrid, used by a sender that can run X-Wing when the record's X-Wing length is 1216. The sender
does not fall back to the classical seal. The KEM is the platform's MLKEM768-X25519 (X-Wing), with
HKDF-SHA256 and AES-256-GCM, in HPKE base mode, to the X-Wing public key in the record. The
private key is `xwing seed`, passed to the platform constructor named above. The platform KEM
combines the shared secret. Yank does not import the two private halves and does not implement
that combiner.

```
info       = F("yank-sync/1/inbox-pq", account id, item id)
plaintext  = the same padded JSON
enc        = the KEM encapsulated key
output     = enc ‖ ciphertext
```

`enc` is 1120 bytes. A device that cannot open that suite leaves the item queued (section 10).
The server stores `enc` and `ciphertext` separately and
adds no version byte of its own. For a webhook or agent item the sender seals, choosing the item
id; for an email item the server seals. `account id` and `item id` are the raw 16 bytes. `title`, `sender`
and `attachments` are omitted when absent. `source` is the token's name. `kind` is `webhook`,
`agent` or `email`. `receivedAt` is seconds since 1970. Each entry in `attachments` is
`{"name", "mime", "data"}` with `data` in unpadded base64url. For `email` items with attachments,
each imported attachment clip derives its deterministic 16-byte clip id as the first 16 bytes of
`SHA-256(F("yank-sync/1/inbox-attachment", item id, index))` (with `index` as an 8-byte big-endian
number starting at 0). Padding is the rule under Records. A device refuses a padding length that
rule cannot produce, and a tail that is not all zero.

**A shared snippet library.** Library format 2. `K` is 32 random bytes, generated by the creator
and replaced on each key rotation. `library id`, `invite id` and `snippet id` are raw 16 bytes.
`epoch` is an 8-byte big-endian integer starting at 1. `write salt` is 32 random bytes per write.
`O` is the owner's 32-byte inbox X25519 public key. `S` is the 32-byte invite secret. `R` and
`R1` are 32 bytes. A client refuses a metadata or snippet ciphertext whose first byte is not
`0x02`, and refuses a key box or an activation that does not open under the rules below.

Epoch-1 checkpoint, and a later rotation id. `parentR` is `R1` on the first rotation and the
previous rotation's `R` after that. `attempt nonce` is 32 fresh bytes. `survivors` is one
field. For each account that keeps the library it holds the 16-byte account id followed by
the 32-byte SHA-256 of that account's pinned record. The owner's hash is 32 zero bytes,
because the owner has no record pin. The pairs are sorted by account id, as unsigned bytes,
and concatenated.

```
R1 = SHA-256(F("yank-sync/1/library-genesis", library id, owner account id, O))
R  = SHA-256(F("yank-sync/1/library-rotation", library id, epoch, parentR, attempt nonce,
               survivors))
```

`epoch` inside `R` is the new epoch, the one the boxes are sealed for.

Invite tag. `S` is the HKDF PRK as it stands: there is no `Extract` in front of this `Expand`.
`server` is the server address as bytes. `record` is the exact inbox key record bytes the joiner
sends. `R` here is the checkpoint on the link, `R1` for an invite issued at epoch 1.

```
pin key = Expand(S, F("yank-sync/1/library-pin-key"), 32)
tag     = HMAC-SHA256(pin key,
              F("yank-sync/1/library-pin", server, library id, invite id, epoch,
                account id, record, R))
```

The link is `yank://library/<server>/<invite id>#<library id>.<epoch>.<R>.<K>.<S>.<O>`. It is
never an `http` or `https` address. The server address is one path segment: every byte that is
not an unreserved URI character (`A-Z`, `a-z`, `0-9`, `-`, `.`, `_`, `~`) is percent-encoded,
with uppercase hex. The invite id and the library id are 32 lowercase hex characters. `epoch` is
decimal with no leading zeros. `R`, `K`, `S` and `O` are unpadded base64url, separated by `.`.

Metadata (the library's name). The number in the additional data is the library format, 2.
The label stays `yank-sync/1`.

```
okm        = Expand(Extract(salt = write salt, ikm = K),
                    F("yank-sync/1/library-meta", library id, epoch), 44)
key, nonce = okm[0..32), okm[32..44)
ciphertext = 0x02 ‖ GCM(key, nonce, padded,
                        F("yank-sync/1/library-meta-aad", 2, library id, epoch, write salt))
padded     = padded JSON {"v":2, "name"}
```

Snippets, with the same format number:

```
okm        = Expand(Extract(salt = write salt, ikm = K),
                    F("yank-sync/1/library-snippet", library id, epoch, snippet id), 44)
key, nonce = okm[0..32), okm[32..44)
ciphertext = 0x02 ‖ GCM(key, nonce, padded,
                        F("yank-sync/1/library-snippet-aad", 2, library id, epoch, snippet id, write salt))
padded     = padded JSON (same field-clock shape as a personal snippet record)
```

Rotated key box (HPKE `mode_auth`, DHKEM(X25519, HKDF-SHA256) / HKDF-SHA256 / AES-256-GCM, from
the private key of `O` to the pinned X25519 public key, `aad` empty, one message, no pre-shared
key). The owner validates the pinned record before it uses that key and aborts when the record
is one this document does not accept. The owner's own box uses the X25519 public key the owner's
seed derives as the recipient. This box is not the hybrid inbox seal, and there is no base-mode
box. `epoch` is the new epoch.

```
info       = F("yank-sync/1/library-key", server, library id, epoch, R, parentR, member account id)
plaintext  = padded JSON {"v":2,"key":"<K' in unpadded base64url>","epoch":N}
output     = enc ‖ ciphertext
```

The JSON is compact, with the members in that order. Padding is the record rule.

Activation (the same HPKE mode and suite, from `O` to that same recipient key, `aad` empty).
The plaintext is empty and is not padded. The info binds the same fields as the key box.
`epoch`, `R` and `parentR` are the rotation's.

```
info       = F("yank-sync/1/library-activate", server, library id, epoch, R, parentR,
               member account id)
plaintext  = empty
output     = enc ‖ ciphertext
```

`libraries` record. This is the plaintext of the account record in collection `libraries`,
sealed under the data key by the record rule. Its first byte is the record version `0x01`, not
the library format. The JSON inside is version 2 of the library record. The writer emits compact
UTF-8 with the members in the order below. The reader accepts any member order. Binary values
are unpadded base64url. Account ids and invite ids are 32 lowercase hex characters. Times are
seconds since 1970. A field marked optional is omitted when it has nothing to say: `r`'s
presence is required on a finalized record, `pending` is omitted when there is no live attempt,
`proof` is omitted until the invite is consumed, `retired` and `conflict` are omitted unless
true, and `tombstones` and `abandoned` are omitted when empty. `tombstones` lists account ids
dropped at the current finalized `R` only, and a writer clears it when it finalizes a new `R`.

```
{"v":2, "name", "owner", "key", "epoch", "r", "o", "pins"?, "join"?, "tombstones"?, "abandoned"?,
 "pending"?, "invites"?}
```

`key` is `K`. `r` is the finalized checkpoint, `R1` at epoch 1 and the activated rotation's `R`
after that. `o` is `O`. `join` is `{"epoch", "inviteId", "key", "r"}` and holds the consumed
invite id and the invite link's checkpoint and key. These fields use the same encodings as the
rest of the record.
Owner records omit `join`. Readers also accept its absence on older records. The join epoch is
at most the finalized epoch. At equal epochs the join and finalized checkpoints carry the same
`r` and `key`. `pins` is an object of account id to the SHA-256 of the pinned record.
`tombstones` is an array of removed account ids; a reader treats it as a set. `abandoned` is an
array of rotation ids the owner has tombstoned; a reader treats it as a set. `pending` is
`{"r", "parentR", "epoch", "key", "nonce", "pins", "removed"?, "activate"}`: the attempt's `R`,
its parent, the new epoch, `K'`, the attempt nonce, the exact surviving pin map, the account ids
this attempt removes, and `activate`, which is false until the owner decides and true once that
decision is written. `removed` is omitted when the attempt removes nobody. A reader treats it as
a set, in the same form as `tombstones`. An account is added to `tombstones` when its pin is
dropped by two different hashes or by conflicting invite proofs at this `R`, and when a
rotation that is being activated removes it. `invites` is an object of invite id to
`{"s", "epoch", "r", "expiresAt", "proof"?, "retired"?, "conflict"?}`. `s` is `S`. `proof` is
`{"accountId", "record", "tag"}`, the accepted account, the exact record bytes and the tag.
`retired` and `conflict` are true when set. A retired entry is kept until its epoch is below
the checkpoint epoch. `conflict` means the invite had two proofs; it then carries no proof.
The last accepted `(epoch, R)` that a device keeps outside this record has no bytes in this
document. It is that device's own store.

**A share.** `K` is 32 random bytes and stays on the devices. The salt is 32 zero bytes, which is
HKDF-SHA256 with no salt. `share id` is the raw 16 bytes.

```
okm        = Expand(Extract(salt = 32 zero bytes, ikm = K), F("yank-sync/1/share", share id), 44)
key, nonce = okm[0..32), okm[32..44)
ciphertext = 0x01 ‖ GCM(key, nonce, padded,
                        F("yank-sync/1/share-aad", 1, share id))
padded     = length of the JSON as 4 bytes, big-endian ‖ JSON ‖ zero bytes
```

The JSON is `{"v":1, "kind":"text"|"image"|"tool", "text", "name", "mime", "data", "touches", "manifest", "entry"}`.
A text share has `text`. An image share has `name`, `mime` and `data`, and `data` is the image
bytes in unpadded base64url. A tool share has `name`, `manifest` and `entry`. `touches` is the
list of declared touches, `files` or `network`, and is omitted when the tool declares none.
`manifest` is the tool’s `tool.json` text and `entry` is the full UTF-8 contents of the file the
manifest names as its entry (for a Shortcut tool, the shortcut's name); the file name itself is in
the manifest. Absent
fields are omitted. Padding is the record rule. The server stores this ciphertext as the device
sent it and does not open it. The link's fragment is `K` in unpadded base64url. A link is one
item: opening it shows or imports that clip or that tool, and no other.

**A send key, version 1.** `yank-send-key-1:` followed by unpadded base64url of the JSON
`{"server","account","token","name","kind","inboxKey"}`: the server address as text, the account
id as 32 hex characters, the inbox token, the token's name, `webhook` or `agent`, and the 32-byte
X25519 inbox public key. The token and the public key are unpadded base64url. These keys stay
valid and send classical items.

**A send key, version 2.** `yank-send-key-2:` followed by unpadded base64url of the JSON
`{"server","account","token","name","kind","inboxRecord"}`: the same fields, with the full inbox
key record in place of `inboxKey`. The token and the record are unpadded base64url. A device
issues it only after `PUT /v1/inbox/key` of that same record has succeeded, and it puts an X-Wing
key in the record only after that registration has succeeded. A browser cannot call that route,
so a browser issues only version 1. A device composes either key from what it derived itself and
the token the server returned, and shows it once.

**Tokens.** An inbox token, an access token and a refresh token are each 32 random bytes, written
as unpadded base64url. An inbox token is shown once. The server stores SHA-256 of the raw bytes
and compares the hashes. An access token is valid for 600 seconds. A refresh token ends 60 days
after the grant's `lastUsedAt`. An inbox post sends its token as `Authorization: Bearer` and the
unpadded base64url value. An access token is sent as `Authorization: DPoP` and the unpadded
base64url value, together with the `DPoP` header below.

**Authority proof.** `server public key` is the challenge's X25519 public key. `shared` is 32
bytes. The device uses its authority key and that public key. The server uses the challenge's
private key and the stored authority public key. When the account is unknown, the server runs
this same computation with a fixed dummy authority public key and does not issue a grant. An
all-zero `shared` is refused, and the challenge is not consumed. `account id` and `challenge id`
are the raw 16 bytes. `jkt` is the raw 32-byte SHA-256 of the thumbprint input, before base64url.
`server address` is the server address as bytes, above. `proof` is 32 bytes. The server compares
it in constant time and then consumes the challenge.

```
shared    = X25519(authority key, server public key)
proof key = Expand(Extract(salt = "yank-sync/1/authority-proof", ikm = shared),
                   F("yank-sync/1/authority-proof-key"), 32)
proof     = HMAC-SHA256(proof key,
                   F("yank-sync/1/authority-proof", account id, challenge id, jkt, server address))
```

**DPoP.** A proof is a compact JWS (RFC 7515), signed with the device key, algorithm `ES256`. The
protected header is the UTF-8 JSON
`{"typ":"dpop+jwt","alg":"ES256","jwk":{"crv":"P-256","kty":"EC","x":"...","y":"..."}}`
with those header members and no others, in any member order. `jwk` has only `kty` (`EC`), `crv` (`P-256`), `x` and
`y`. Each of `x` and `y` is 32 bytes in unpadded base64url. The payload is UTF-8 JSON with `jti`,
`htm`, `htu` and `iat`, plus `ath` when an access token is sent, plus `nonce` on a route that
requires one. Unknown payload members are ignored. `jti` is at least 16 random bytes in unpadded
base64url, and at most 64 characters. The `DPoP` header is at most 8 KiB. `htm` is the method in
upper case. `htu` is the server address defined above (scheme, host and explicit port) and then
the request path exactly as sent, percent-encoding unchanged, with no query and no fragment.
Every route path in this document is ASCII letters, digits, `/`, `-` and `_`. Before dispatch
the server refuses a path that contains `%`, an empty segment or a dot segment, so the raw path
`htu` covers is the path that routes (section 7). `iat` is a JSON number, seconds since 1970.
The server also refuses a proof whose `iat` is earlier than its own start time. It stores
SHA-256 of `F(thumbprint, jti)`, the 32 raw bytes of the thumbprint before base64url and the
`jti` text, and not the pair itself. `ath` is unpadded base64url of the SHA-256 of the ASCII
bytes of the access token. `nonce` is the ASCII
value of the `DPoP-Nonce` header, on a route that requires one. The JWS signature is ECDSA P-256
`R ‖ S`, 32 bytes each, in unpadded base64url. The `jwk` has no private member. A server nonce is
32 random bytes, unpadded base64url, carried in the `DPoP-Nonce` response header.

The key thumbprint is the RFC 7638 thumbprint of that `jwk`: unpadded base64url of the SHA-256 of
the UTF-8 JSON `{"crv":"P-256","kty":"EC","x":"<x>","y":"<y>"}` with the members in that order and
no spaces. The `x` and `y` strings are the same ones as in the header. The vector file's
`authority` section gives one worked authority proof. Its `dpop` section gives one DPoP proof of a
resource request, with no nonce; its header lists the members in alphabetical order. ECDSA
signatures are randomised, so a client checks that the fixed proof verifies rather than
reproducing it. The `account` section includes legacy access-key fields for the derivation vector. Clients
authenticate with DPoP tokens.

