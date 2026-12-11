// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"bytes"
	"crypto/ecdh"
	"crypto/hpke"
	"crypto/mlkem"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"unicode/utf8"
)

const (
	paddingStep         = 256
	paddingLinearMax    = 4096
	x25519KeySize       = 32
	hpkeTagSize         = 16
	maxNameBytes        = 64
	maxTitleBytes       = 1024
	maxInboxBytes       = 1 << 20
	maxTokens           = 32
	maxGrants           = 64
	maxPasskeys         = 32
	maxShares           = 256
	maxWaitingInbox     = 1024
	legacyInboxHeader   = 48
	inboxKindFieldSize  = 16
	inboxItemVersion    = 2
	inboxItemEncVersion = 3
	inboxEncLenSize     = 2
	inboxItemEncPrefix  = 8 + 8 + inboxEncLenSize
	inboxItemMetaSize   = 1 + maxNameBytes + 1 + inboxKindFieldSize
	inboxItemHeaderSize = 8 + 8 + x25519KeySize + inboxItemMetaSize
	inboxRecordVersion  = 0x01
	xwingPublicSize     = mlkem.EncapsulationKeySize768 + x25519KeySize
	xwingEncSize        = mlkem.CiphertextSize768 + x25519KeySize
	maxInboxCiphertext  = 2<<20 + hpkeTagSize
	maxSealedInboxBody  = (maxInboxCiphertext*8+5)/6 + (xwingPublicSize*8+5)/6 + (xwingEncSize*8+5)/6 + 1024

	// Limits yank-send enforces before it seals. They match the server caps.
	InboxPlaintextMax  = maxInboxBytes
	InboxTitleMax      = maxTitleBytes
	InboxCiphertextMax = maxInboxCiphertext
	shareHeaderSize    = 17
)

func frame(fields ...[]byte) []byte {
	var out []byte
	for _, field := range fields {
		out = binary.BigEndian.AppendUint32(out, uint32(len(field)))
		out = append(out, field...)
	}
	return out
}

func paddedLength(jsonLen int) int {
	n := 4 + jsonLen
	step := paddingStep
	if n > paddingLinearMax {
		k := 0
		for 1<<(k+1) <= n {
			k++
		}
		step = 1 << (k - 3)
	}
	return (n + step - 1) / step * step
}

func padJSON(payload []byte) []byte {
	out := binary.BigEndian.AppendUint32(nil, uint32(len(payload)))
	out = append(out, payload...)
	return append(out, make([]byte, paddedLength(len(payload))-len(out))...)
}

type plainBuffer struct {
	data []byte
}

func (b *plainBuffer) Write(p []byte) (int, error) {
	b.data = append(b.data, p...)
	return len(p), nil
}

func marshalPlain(value any) ([]byte, error) {
	var buf plainBuffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(value); err != nil {
		return nil, err
	}
	if len(buf.data) > 0 && buf.data[len(buf.data)-1] == '\n' {
		buf.data = buf.data[:len(buf.data)-1]
	}
	return buf.data, nil
}

func sealInbox(publicKey, info, plaintext []byte) (enc, ciphertext []byte, err error) {
	pub, err := ecdh.X25519().NewPublicKey(publicKey)
	if err != nil {
		return nil, nil, err
	}
	pk, err := hpke.NewDHKEMPublicKey(pub)
	if err != nil {
		return nil, nil, err
	}
	enc, sender, err := hpke.NewSender(pk, hpke.HKDFSHA256(), hpke.AES256GCM(), info)
	if err != nil {
		return nil, nil, err
	}
	ciphertext, err = sender.Seal(nil, plaintext)
	if err != nil {
		return nil, nil, err
	}
	if len(enc) != x25519KeySize || len(ciphertext) < hpkeTagSize {
		return nil, nil, errors.New("unexpected sealed inbox item")
	}
	return enc, ciphertext, nil
}

func sealInboxXWing(publicKey, info, plaintext []byte) (enc, ciphertext []byte, err error) {
	pk, err := hpke.MLKEM768X25519().NewPublicKey(publicKey)
	if err != nil {
		return nil, nil, err
	}
	enc, sender, err := hpke.NewSender(pk, hpke.HKDFSHA256(), hpke.AES256GCM(), info)
	if err != nil {
		return nil, nil, err
	}
	ciphertext, err = sender.Seal(nil, plaintext)
	if err != nil {
		return nil, nil, err
	}
	if len(enc) != xwingEncSize || len(ciphertext) < hpkeTagSize {
		return nil, nil, errors.New("unexpected sealed inbox item")
	}
	return enc, ciphertext, nil
}

func sealInboxDocument(rec inboxKeyRecord, accountID, itemID string, doc inboxDocument, maxPadded int) (enc, ciphertext []byte, err error) {
	payload, err := marshalPlain(doc)
	if err != nil {
		return nil, nil, err
	}
	defer clear(payload)
	padded := padJSON(payload)
	defer clear(padded)
	if maxPadded > 0 && len(padded) > maxPadded {
		return nil, nil, errItemTooLarge
	}
	label := "yank-sync/1/inbox"
	seal := sealInbox
	publicKey := rec.x25519
	if len(rec.xwing) > 0 {
		label = "yank-sync/1/inbox-pq"
		seal = sealInboxXWing
		publicKey = rec.xwing
	}
	info, ok := inboxSealInfo(label, accountID, itemID)
	if !ok {
		return nil, nil, errDisk
	}
	defer clear(info)
	return seal(publicKey, info, padded)
}

func sealInboxPlain(x25519Key, xwingKey []byte, accountID, itemID, text, title, source, kind string, receivedAt int64) (enc, ciphertext []byte, err error) {
	return sealInboxDocument(inboxKeyRecord{x25519: x25519Key, xwing: xwingKey}, accountID, itemID, inboxDocument{
		V: 1, Text: text, Title: title, Source: source, Kind: kind, ReceivedAt: receivedAt,
	}, 0)
}

// SealInboxItem seals one webhook or agent inbox item to an X25519 public key.
// The plaintext is wiped before the function returns.
func SealInboxItem(publicKey []byte, accountID, itemID, text, title, source, kind string, receivedAt int64) (enc, ciphertext []byte, err error) {
	return sealInboxPlain(publicKey, nil, accountID, itemID, text, title, source, kind, receivedAt)
}

// SealInboxHybrid seals one webhook or agent inbox item to an X-Wing public key.
// The plaintext is wiped before the function returns.
func SealInboxHybrid(xwingPublic []byte, accountID, itemID, text, title, source, kind string, receivedAt int64) (enc, ciphertext []byte, err error) {
	return sealInboxPlain(nil, xwingPublic, accountID, itemID, text, title, source, kind, receivedAt)
}

func acceptableInboxKey(raw []byte) bool {
	pub, err := ecdh.X25519().NewPublicKey(raw)
	if err != nil {
		return false
	}
	scalar := make([]byte, x25519KeySize)
	for i := range scalar {
		scalar[i] = 0x42
	}
	priv, err := ecdh.X25519().NewPrivateKey(scalar)
	clear(scalar)
	if err != nil {
		return false
	}
	shared, err := priv.ECDH(pub)
	if shared != nil {
		clear(shared)
	}
	return err == nil
}

func newSecret() (string, [32]byte, error) {
	var hash [32]byte
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", hash, err
	}
	hash = sha256.Sum256(raw)
	encoded := binaryEncoding.EncodeToString(raw)
	clear(raw)
	return encoded, hash, nil
}

func randomID() (string, error) {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	id := hex.EncodeToString(raw)
	clear(raw)
	return id, nil
}

func decodeID(id string) ([]byte, bool) {
	if !validID(id) {
		return nil, false
	}
	raw, err := hex.DecodeString(id)
	return raw, err == nil && len(raw) == 16
}

func validName(name string) bool {
	if len(name) < 1 || len(name) > maxNameBytes || !utf8.ValidString(name) {
		return false
	}
	for _, r := range name {
		if r < 0x20 || r == 0x7f {
			return false
		}
	}
	return true
}

func validKind(kind string) bool {
	return kind == "webhook" || kind == "agent" || kind == "email"
}

type inboxKeyRecord struct {
	raw    []byte
	x25519 []byte
	xwing  []byte
}

func parseInboxRecord(raw []byte) (inboxKeyRecord, bool) {
	if len(raw) < 1+x25519KeySize+2+2 || raw[0] != inboxRecordVersion {
		return inboxKeyRecord{}, false
	}
	x25519 := raw[1 : 1+x25519KeySize]
	if !acceptableInboxKey(x25519) {
		return inboxKeyRecord{}, false
	}
	kemLen := int(binary.BigEndian.Uint16(raw[1+x25519KeySize : 1+x25519KeySize+2]))
	if kemLen != 0 && kemLen != xwingPublicSize {
		return inboxKeyRecord{}, false
	}
	off := 1 + x25519KeySize + 2
	if len(raw) < off+kemLen+2 {
		return inboxKeyRecord{}, false
	}
	var xwing []byte
	if kemLen == xwingPublicSize {
		xwing = raw[off : off+kemLen]
		if _, err := hpke.MLKEM768X25519().NewPublicKey(xwing); err != nil ||
			!acceptableInboxKey(xwing[mlkem.EncapsulationKeySize768:]) {
			return inboxKeyRecord{}, false
		}
		off += kemLen
	}
	count := int(binary.BigEndian.Uint16(raw[off : off+2]))
	off += 2
	if count != 0 || off != len(raw) {
		return inboxKeyRecord{}, false
	}
	rec := inboxKeyRecord{raw: bytes.Clone(raw), x25519: bytes.Clone(x25519)}
	if len(xwing) > 0 {
		rec.xwing = bytes.Clone(xwing)
	}
	return rec, true
}

func classicalInboxRecord(x25519 []byte) (inboxKeyRecord, bool) {
	if len(x25519) != x25519KeySize || !acceptableInboxKey(x25519) {
		return inboxKeyRecord{}, false
	}
	raw := make([]byte, 1+x25519KeySize+2+2)
	raw[0] = inboxRecordVersion
	copy(raw[1:], x25519)
	return parseInboxRecord(raw)
}

func storedInboxRecord(raw []byte) (inboxKeyRecord, bool) {
	if rec, ok := parseInboxRecord(raw); ok {
		return rec, true
	}
	if len(raw) == x25519KeySize {
		return classicalInboxRecord(raw)
	}
	return inboxKeyRecord{}, false
}

func (rec inboxKeyRecord) clear() {
	clear(rec.raw)
	clear(rec.x25519)
	clear(rec.xwing)
}

// InboxRecordKeys parses an inbox key record. xwing is nil when that key is absent.
func InboxRecordKeys(record []byte) (x25519, xwing []byte, ok bool) {
	rec, ok := parseInboxRecord(record)
	if !ok {
		return nil, nil, false
	}
	clear(rec.raw)
	return rec.x25519, rec.xwing, true
}

func inboxSealInfo(label, accountID, itemID string) ([]byte, bool) {
	account, ok := decodeID(accountID)
	if !ok {
		return nil, false
	}
	item, ok := decodeID(itemID)
	if !ok {
		clear(account)
		return nil, false
	}
	return frame([]byte(label), account, item), true
}

func secretHash(encoded string) ([32]byte, bool) {
	raw, ok := decodeFixed(encoded, 32)
	if !ok {
		return missingHash, false
	}
	return sha256.Sum256(raw), true
}
