# Yank sync protocol vectors

[The JSON fixture](sync-protocol-vectors.json) contains one deterministic example for
[Appendix C](SYNC-PROTOCOL.md#appendix-c-keys-codes-and-sealed-objects). All binary values are
lowercase hexadecimal. Empty bytes use an empty string. Numeric fields such as times, lengths and
chunk counts are unsigned 8-byte big-endian values, except the 4-byte record JSON length prefix
and the 1-byte HPKE mode. Codes, header values, the server address, collection names and JSON
plaintexts are literal strings. Each test input is public fixture data.

| Section | Inputs and outputs |
| --- | --- |
| `account` | Seed, HKDF salt and framed info, PRK and derived keys, access headers and the recovery code. |
| `pairing` | The server address, four Unix times, both static private keys, `r` as `random`, the capability byte and both nonces. Public keys, deadlines, commitments, check digests, derived keys, AAD, request and response bytes are recorded here. |
| `hpke` | The classical pairing seed exchange with a fixed ephemeral private key. Contains both DH outputs, the KEM context and PRK, shared secret, HPKE info and key schedule, and the sealed plaintext. |
| `pairing_pq` | The hybrid pairing seal. Capability is 0x01. Adds the ML-KEM seed, encapsulation randomness, public key, ciphertext and shared secret, the HPKE exporter and the mixed seed key. The X25519 keys, `random` and nonces are the pairing section's. |
| `inbox_pq` | The X-Wing inbox seal for one item. The account section supplies the seed and the account id. Adds the 32-byte X-Wing seed, the 1216-byte X-Wing public key, the inbox key record, and one fixed base-mode ciphertext opened with that key. |
| `pairing_pq_reject` | Rejections against the hybrid exchange: a capability byte flipped under the same `pkS` and `random`, a check input that keeps `C` and changes the capability byte, a request and confirmation with the ML-KEM key removed, an authenticated-data value that omits that key and its ciphertext, and the classical seal offered in answer to the hybrid request. |
| `pairing_pq_classical` | Acceptance of a classical requester against a valid capability `0x01` offer. The pairing id comes from that offer. The request, confirmation and seed seal use the classical labels and shapes. |
| `record` | A clip ID, write salt and JSON text. The account section supplies the account ID and data key. The stored ciphertext includes its version byte. |
| `file` | The descriptor fields are `id`, `key`, `length`, `chunks` and `sha256`. The plaintext has 2 MiB + 5 bytes, with zero-based byte `i` equal to `i mod 251`. The stored hash covers the version byte, then all three ciphertexts and tags in order. |
| `push` | Destination device ID, message ID, the record's clip ID, salt, Unix times and text. The account section supplies the account ID and push key. The stored payload includes its version and salt. |
| `library_pin` | A second 20-byte seed, an invite id, the invite secret `S` and the epoch-1 library key `K`. The account section supplies the owner's seed. The pairing section supplies the server address. Outputs are the joiner's classical inbox record, the pin key, the MAC input, the tag and the invite link. |
| `library_rotation` | The library id, a 32-byte attempt nonce and epoch 2. Outputs are the owner's inbox scalar and public key, the epoch-1 checkpoint `R1`, the survivor pairs and the rotation id `R`. |
| `library_key` | A fixed ephemeral private key and the new library key `K'`. Outputs are the padded key JSON and the full `mode_auth` seal to the joiner, including the KEM and key-schedule fields. |
| `library_activation` | A second fixed ephemeral private key. Outputs are the same `mode_auth` fields for an empty plaintext. The ciphertext is the 16-byte tag. |
| `library_meta` | A 32-byte write salt and the metadata JSON `{"v":2,"name":"Hello"}`. The library id comes from `library_rotation` and the epoch-1 key `K` from `library_pin`. Outputs are the HKDF fields and the format-2 ciphertext, whose first byte is `0x02`. |
| `library_snippet` | A snippet id, a 32-byte write salt and one field-clock snippet JSON. Same library id, epoch and `K` as `library_meta`. Outputs are the HKDF fields and the format-2 ciphertext, whose first byte is `0x02`. |

## Choices that affect reproduction

- Record padding uses the total unpadded byte count, including the four-byte prefix. A length
  that is already a multiple stays as it is: 256 stays 256 and 4096 stays 4096. The exponent for larger records uses the same unpadded length. The reader
  checks the size and requires every padding byte to be zero.
- An origin has an explicit scheme. The parser trims surrounding whitespace and accepts a lone
  trailing slash as the root. It rejects other paths, user info, queries, fragments, percent
  escapes in the authority, IPv6 zone identifiers and invalid ports. The output uses lowercase
  ASCII DNS names via Foundation's IDNA conversion and retains a DNS trailing dot. It keeps IPv6
  literals bracketed and preserves their spelling apart from case. Ports are decimal, with
  leading zeros removed. The default port is 443 for `https` and 80 for `http`. HTTP is restricted
  to the literal name `localhost`, canonical dotted-decimal addresses in 127/8 and IPv6 loopback
  addresses. No name lookup is needed.
- Codes use hyphens between four-character groups. Reading accepts ASCII whitespace, hyphens
  and the documented letter aliases. Section 5 describes a version field for confirmation and
  HPKE info. The Appendix C frames carry that version in their domain labels. `C` and the
  confirmation bits are packed most significant bit first, with four zero bits at the end of
  their final byte.
- Appendix C gives the exact framing where section 9 speaks generally. The request hash covers
  the raw version, nonce, ciphertext and tag. The inner HPKE plaintext frames the seed and
  expiry, and its output is the encapsulated key followed by ciphertext and tag.
- The `pairing` section's `capability` is the byte 0x00. It is an input of the commitment and of
  the pairing-code check, and the pairing code is 25 characters: 20 from `C`, then the alphabet's
  character for that byte, then 4 check characters. `pairing_pq` is the same exchange with
  capability 0x01 and the hybrid seal. It reuses the account seed and the pairing section's
  X25519 keys, `random`, nonces, server address and offer expiry. `mlkemSeed` is the 64-byte
  decapsulation seed. `mlkemRandom` is the 32-byte encapsulation randomness. The Go vector test
  calls `crypto/mlkem/mlkemtest.Encapsulate768` with that seed's encapsulation key and
  `mlkemRandom`, and checks the ciphertext and the shared secret. A platform whose ML-KEM API
  can only encapsulate at random still checks by decapsulating the recorded ciphertext. The
  seed-sealing key and nonce are the first 32 and the last 12 bytes of a 44-byte expand. The
  exporter context is the raw ASCII string `yank-sync/1/pairing-pq`, not a framed field. Go
  1.27's `crypto/hpke` exposes `Export` only for base mode, so the vector test implements the
  RFC 9180 `mode_auth` key schedule itself and checks `exporter`.
- `inbox_pq` derives the X25519 scalar with `yank-sync/1/inbox-key` and the 32-byte X-Wing seed
  with `yank-sync/1/inbox-xwing-seed`, from the account seed. That seed is the native X-Wing
  private-key seed. The public key is 1216 bytes, the ML-KEM-768 public key followed by the
  X25519 public key, from the platform constructor. The inbox record is 1253 bytes: a version
  byte, the classical X25519 public key, a 2-byte length of 1216, the X-Wing public key, and a
  2-byte extension count of zero. `aad` is empty. The ciphertext is one fixed seal. The public
  X-Wing encapsulation API draws its own randomness, so a test opens `enc` and `ciphertext`
  with that private key and checks the padded JSON. It does not re-seal.
- `pairing_pq_reject` keeps `pkS` and `random` and flips the capability byte to 0x00, so the
  commitment differs from `pairing_pq`. `keptCheckInput` keeps that section's `C` and uses
  capability 0x00; its digest differs from `pairingCheckSHA256`, and the check characters
  derived from it do not match the code. `strippedRequestPlaintext` is the framed X25519 key
  alone. `strippedConfirmationInput` is the hybrid confirmation label over that key alone.
  `strippedHybridAAD` omits the ML-KEM public key and ciphertext, and opening the hybrid seed
  ciphertext under it fails. `classicalSealed` is the classical `mode_auth` seal of the seed, with
  info `yank-sync/1/pairing-seed`, under the hybrid pairing id and the hybrid request hash.
  `classicalResponse` carries it under the hybrid response key. The inner value is 32 bytes of
  encapsulated key plus a short ciphertext. Decapsulation and the hybrid seed open both fail.
- `pairing_pq_classical` is the same capability 0x01 offer. Its pairing id equals
  `pairing_pq.pairingID`. The request plaintext is the raw X25519 key, the confirmation uses
  `yank-sync/1/pairing-confirm`, and the seed seal uses classical HPKE `mode_auth`. The
  new device, which sent no ML-KEM key, opens that seal. The typed confirmation differs from
  `pairing_pq.confirmation`.
- The pairing offer expires 600 seconds after creation. The requester starts its own 600-second
  window when building the request and checks that both its own deadline and the authenticated
  offer expiry are in the future. The caller owns durable one-time consumption before publishing
  the response. Identical request retries are accepted. Two distinct requests matching a
  confirmation are rejected because the confirmation does not select between their request hashes.
  A request authentication failure can indicate a wrong code, different address or tampering.
  A valid code for a different offer derives a different pairing ID, so there may be no request
  for the approver to check.
  A response authentication failure can indicate a different request or tampering. Commitment
  failure and inner sender authentication failure share the sender-key error.
- File descriptors and push message IDs use Appendix A's unpadded base64url in protocol JSON.
  The file descriptor counts and push expiry are JSON integers. The push writer emits compact UTF-8
  JSON in key order `clip`, `expires`, `id`, `text`, with literal Unicode and unescaped slashes.
  The reader accepts any key order. The 2048-byte limit covers the raw version byte, salt,
  ciphertext and tag. The writer takes the longest prefix of Swift extended grapheme clusters
  whose JSON fits, accounting for the bytes added by JSON escaping. Both sides use the caller's
  time and require the expiry to be in the future and at most one day away.
- Section 6 defines one authenticated, zero-byte final chunk for an empty file. For a nonempty
  file with an exact multiple of 1 MiB, its last full chunk is final. A streaming reader writes
  into a private destination, which the caller discards on failure and can publish after length,
  end-of-input and whole-file hash verification succeed.
- The `authority` section uses the account seed and the pairing section's server address bytes.
  `jkt` inside the proof input is the raw 32-byte SHA-256 thumbprint, not its base64url text, and
  `challengeID` is the raw 16 bytes. `serverPrivateKey` stands in for the challenge key the server
  keeps in memory.
- The `dpop` section's `jwk` is the exact RFC 7638 thumbprint input: members `crv`, `kty`, `x`,
  `y` in that order, no spaces. ECDSA signatures are randomised on most platforms, so a client
  checks that the fixed `proof` verifies against `x` and `y`, and that its own proofs use the same
  header, `htu`, `ath` and thumbprint rules, rather than reproducing `signature`. `htu` is the
  pairing section's server address followed by `/v1/changes`. The section's `privateKey` exists
  only to make the vector; a real device key never leaves its key store.
- `library_pin`, `library_rotation`, `library_key` and `library_activation` are one invite and
  the rotation that follows it. The owner's account id and inbox key are derived from the
  account seed, the same way as `inbox_pq`. The joiner's seed is `library_pin.memberSeed`, and
  its inbox record is classical: version `0x01`, the derived X25519 public key, an X-Wing
  length of 0 and an extension count of 0. `S` is the HKDF PRK of the pin key, with no
  extract step. The MAC input appends the epoch-1 checkpoint `R1`. The link percent-encodes
  every byte of the pairing server address that is not an unreserved URI character, then the
  invite id in hex, then the library id in hex, the decimal epoch, and unpadded base64url
  `R1`, `K`, `S` and the owner's inbox public key, separated by `.`.
  `R1` is the genesis hash over the library id, the owner's account id and that public key.
  `R` uses epoch 2, `R1` as `parentR`, the attempt nonce, and one field of survivor pairs.
  Each pair is the 16-byte account id followed by a 32-byte hash. The joiner's id sorts
  before the owner's, so the joiner's pair comes first and carries the SHA-256 of the
  joiner's record. The owner's hash is 32 zero bytes. The key box and the activation are
  HPKE `mode_auth` with the fixed ephemeral keys, from the owner's inbox scalar to the
  joiner's public key, the same schedule as the `hpke` section. Both info values bind the
  server, the library id, epoch 2, `R`, `R1` and the joiner's account id. The key box
  plaintext is the padded compact JSON in `library_key.json`, members `v`, `key`, `epoch`
  in that order. The activation plaintext is empty, so its ciphertext is 16 bytes. Opening
  either seal with the joiner's scalar and the owner's public key returns that plaintext.
  `unpadJSON` of the opened key box is that JSON: `v` is 2, `epoch` is 2 and `key` is 32
  bytes. Opening the same box with any other sender public key fails.
  `library_meta` and `library_snippet` seal under the epoch-1 library key with the format
  integer 2 in the additional data. Each ciphertext starts with `0x02`. Opening either and
  removing the padding returns the JSON in that section.
