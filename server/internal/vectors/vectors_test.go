// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package vectors

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/hpke"
	"crypto/mlkem"
	"crypto/mlkem/mlkemtest"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"math/big"
	"os"
	"sort"
	"strconv"
	"strings"
	"testing"
)

const vectorsPath = "../../../docs/sync-protocol-vectors.json"

const (
	versionByte          = 0x01
	gcmNonceSize         = 12
	gcmTagSize           = 16
	fileChunkSize        = 1 << 20
	fileLength           = 2*fileChunkSize + 5
	filePatternModulo    = 251
	paddingStep          = 256
	paddingLinearMax     = 4096
	codeAlphabet         = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	hpkeModeAuth         = 0x02
	x25519KeySize        = 32
	xwingPublicSize      = 1216
	pairingCodeBytes     = 13
	pairingWindowSeconds = 600
	maxPushAheadSeconds  = 24 * 60 * 60
	maxPushPayloadBytes  = 2048
)

// fixture is the JSON file: section -> field -> value. Every field is a string.
type fixture struct {
	t    *testing.T
	data map[string]map[string]string
	read map[string]bool
}

func loadFixture(t *testing.T) *fixture {
	t.Helper()
	raw, err := os.ReadFile(vectorsPath)
	if err != nil {
		t.Fatalf("read vectors: %v", err)
	}
	f := &fixture{t: t, read: map[string]bool{}}
	if err := json.Unmarshal(raw, &f.data); err != nil {
		t.Fatalf("parse vectors: %v", err)
	}
	return f
}

func (f *fixture) str(section, name string) string {
	f.t.Helper()
	s, ok := f.data[section][name]
	if !ok {
		f.t.Fatalf("vectors: missing %s.%s", section, name)
	}
	f.read[section+"."+name] = true
	return s
}

func (f *fixture) hex(section, name string) []byte {
	f.t.Helper()
	b, err := hex.DecodeString(f.str(section, name))
	if err != nil {
		f.t.Fatalf("vectors: %s.%s is not hex: %v", section, name, err)
	}
	return b
}

func (f *fixture) u64(section, name string) uint64 {
	f.t.Helper()
	b := f.hex(section, name)
	if len(b) != 8 {
		f.t.Fatalf("vectors: %s.%s is %d bytes, want 8", section, name, len(b))
	}
	return binary.BigEndian.Uint64(b)
}

func (f *fixture) eq(section, name string, got []byte) {
	f.t.Helper()
	want := f.hex(section, name)
	if !bytes.Equal(got, want) {
		f.t.Errorf("MISMATCH %s.%s\n  computed: %x\n  file:     %x", section, name, got, want)
	}
}

func (f *fixture) eqStr(section, name, got string) {
	f.t.Helper()
	want := f.str(section, name)
	if got != want {
		f.t.Errorf("MISMATCH %s.%s\n  computed: %q\n  file:     %q", section, name, got, want)
	}
}

func (f *fixture) checkAllRead() {
	var missed []string
	for sec, fields := range f.data {
		for name := range fields {
			if !f.read[sec+"."+name] {
				missed = append(missed, sec+"."+name)
			}
		}
	}
	sort.Strings(missed)
	if len(missed) > 0 {
		f.t.Errorf("fields in the file that no check read: %v", missed)
	}
}

// ---- primitives ----

func cat(parts ...[]byte) []byte {
	return bytes.Join(parts, nil)
}

func u64be(n uint64) []byte {
	return binary.BigEndian.AppendUint64(nil, n)
}

// frame is F(...): each field as a 4-byte big-endian length then its bytes.
func frame(fields ...[]byte) []byte {
	var out []byte
	for _, f := range fields {
		out = binary.BigEndian.AppendUint32(out, uint32(len(f)))
		out = append(out, f...)
	}
	return out
}

func sha(b []byte) []byte {
	s := sha256.Sum256(b)
	return s[:]
}

func must[T any](v T, err error) T {
	if err != nil {
		panic(err)
	}
	return v
}

func extract(salt, ikm []byte) []byte {
	return must(hkdf.Extract(sha256.New, ikm, salt))
}

func expand(prk, info []byte, n int) []byte {
	return must(hkdf.Expand(sha256.New, prk, string(info), n))
}

func newGCM(key []byte) cipher.AEAD {
	return must(cipher.NewGCM(must(aes.NewCipher(key))))
}

func gcmSeal(key, nonce, plaintext, aad []byte) []byte {
	return newGCM(key).Seal(nil, nonce, plaintext, aad)
}

func gcmOpen(key, nonce, ct, aad []byte) ([]byte, error) {
	return newGCM(key).Open(nil, nonce, ct, aad)
}

// ---- codes ----

// bitsToChars writes the first n characters (5 bits each, MSB first) of b.
func bitsToChars(b []byte, n int) string {
	var sb strings.Builder
	for i := 0; i < n; i++ {
		var v byte
		for j := 0; j < 5; j++ {
			bit := i*5 + j
			v = v<<1 | (b[bit/8]>>(7-bit%8))&1
		}
		sb.WriteByte(codeAlphabet[v])
	}
	return sb.String()
}

func group4(s string) string {
	var parts []string
	for len(s) > 0 {
		n := min(4, len(s))
		parts = append(parts, s[:n])
		s = s[n:]
	}
	return strings.Join(parts, "-")
}

// charsToBits reads a code: ignores case, spaces and hyphens, O is 0, I and L are 1.
// It returns the bits packed MSB first, zero-padded in the last byte.
func charsToBits(text string) []byte {
	var out []byte
	nbits := 0
	for _, r := range strings.ToUpper(text) {
		switch r {
		case ' ', '-':
			continue
		case 'O':
			r = '0'
		case 'I', 'L':
			r = '1'
		}
		v := strings.IndexRune(codeAlphabet, r)
		if v < 0 {
			panic("bad code character " + string(r))
		}
		for j := 4; j >= 0; j-- {
			if nbits%8 == 0 {
				out = append(out, 0)
			}
			out[nbits/8] |= byte(v>>j&1) << (7 - nbits%8)
			nbits++
		}
	}
	return out
}

// ---- padding ----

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

func padJSON(js []byte) []byte {
	out := binary.BigEndian.AppendUint32(nil, uint32(len(js)))
	out = append(out, js...)
	return append(out, make([]byte, paddedLength(len(js))-len(out))...)
}

func unpadJSON(padded []byte) ([]byte, bool) {
	if len(padded) < 4 {
		return nil, false
	}
	n := int(binary.BigEndian.Uint32(padded))
	if n > len(padded)-4 || paddedLength(n) != len(padded) {
		return nil, false
	}
	for _, b := range padded[4+n:] {
		if b != 0 {
			return nil, false
		}
	}
	return padded[4 : 4+n], true
}

// ---- HPKE (RFC 9180), mode_auth, DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, AES-256-GCM ----
//
// Go 1.27 crypto/hpke exposes Export only on base-mode contexts from NewSender and
// NewRecipient. schedule and hpkeExport are the authenticated key schedule (mode 0x02).
// checkPairingPQ checks the exporter against pairing_pq.exporter. Base mode would drop
// the sender authentication this exchange requires.

var (
	kemSuiteID  = []byte{'K', 'E', 'M', 0x00, 0x20}
	hpkeSuiteID = []byte{'H', 'P', 'K', 'E', 0x00, 0x20, 0x00, 0x01, 0x00, 0x02}
)

const hpkeLabelPrefix = "HPKE-v1"

func labeledExtract(suiteID, salt []byte, label string, ikm []byte) []byte {
	return extract(salt, cat([]byte(hpkeLabelPrefix), suiteID, []byte(label), ikm))
}

func labeledExpand(suiteID, prk []byte, label string, info []byte, n int) []byte {
	li := cat(binary.BigEndian.AppendUint16(nil, uint16(n)), []byte(hpkeLabelPrefix), suiteID, []byte(label), info)
	return expand(prk, li, n)
}

func x25519(priv, pub []byte) []byte {
	x := ecdh.X25519()
	p := must(x.NewPrivateKey(priv))
	q := must(x.NewPublicKey(pub))
	return must(p.ECDH(q)) // refuses an all-zero result
}

func x25519Public(priv []byte) []byte {
	return must(ecdh.X25519().NewPrivateKey(priv)).PublicKey().Bytes()
}

// kemExtractAndExpand is ExtractAndExpand(dh, kem_context).
func kemExtractAndExpand(dh, kemContext []byte) (eaePRK, sharedSecret []byte) {
	eaePRK = labeledExtract(kemSuiteID, nil, "eae_prk", dh)
	sharedSecret = labeledExpand(kemSuiteID, eaePRK, "shared_secret", kemContext, 32)
	return
}

type keySchedule struct {
	pskIDHash, infoHash, context, secret, key, baseNonce, exporterSecret []byte
}

// schedule is RFC 9180 KeySchedule for one suite and mode, with an empty pre-shared key.
func schedule(suiteID []byte, mode byte, sharedSecret, info []byte) keySchedule {
	var k keySchedule
	k.pskIDHash = labeledExtract(suiteID, nil, "psk_id_hash", nil)
	k.infoHash = labeledExtract(suiteID, nil, "info_hash", info)
	k.context = cat([]byte{mode}, k.pskIDHash, k.infoHash)
	k.secret = labeledExtract(suiteID, sharedSecret, "secret", nil)
	k.key = labeledExpand(suiteID, k.secret, "key", k.context, 32)
	k.baseNonce = labeledExpand(suiteID, k.secret, "base_nonce", k.context, gcmNonceSize)
	k.exporterSecret = labeledExpand(suiteID, k.secret, "exp", k.context, 32)
	return k
}

// hpkeExport is RFC 9180 Context.Export. The context string is not framed.
func hpkeExport(suiteID, exporterSecret []byte, context string, n int) []byte {
	return labeledExpand(suiteID, exporterSecret, "sec", []byte(context), n)
}

// pairingCommitment is the pairing code's commitment, including the capability byte.
func pairingCommitment(pkS, r, capability []byte) (commitInput, c, checkInput []byte, code string) {
	commitInput = frame([]byte("yank-sync/1/pairing-commit"), pkS, r, capability)
	sum := sha(commitInput)
	c = append([]byte(nil), sum[:pairingCodeBytes]...)
	c[pairingCodeBytes-1] &= 0xf0
	checkInput = frame([]byte("yank-sync/1/pairing-check"), c, capability)
	code = group4(bitsToChars(c, 20) + string(codeAlphabet[capability[0]]) + bitsToChars(sha(checkInput), 4))
	return commitInput, c, checkInput, code
}

// ---- the tests ----

func TestSyncProtocolVectors(t *testing.T) {
	f := loadFixture(t)

	// Account keys.
	seed := f.hex("account", "seed")
	seedSalt := []byte("yank-sync/1/seed")
	f.eq("account", "seedSalt", seedSalt)
	prk := extract(seedSalt, seed)
	f.eq("account", "seedPRK", prk)
	infoOf := func(label string) []byte { return frame([]byte("yank-sync/1/" + label)) }
	f.eq("account", "accountIDInfo", infoOf("account-id"))
	f.eq("account", "accessKeyInfo", infoOf("access-key"))
	f.eq("account", "dataKeyInfo", infoOf("data-key"))
	f.eq("account", "pushKeyInfo", infoOf("push-key"))
	accountID := expand(prk, infoOf("account-id"), 16)
	accessKey := expand(prk, infoOf("access-key"), 32)
	dataKey := expand(prk, infoOf("data-key"), 32)
	pushKey := expand(prk, infoOf("push-key"), 32)
	f.eq("account", "accountID", accountID)
	f.eq("account", "accessKey", accessKey)
	f.eq("account", "accessKeySHA256", sha(accessKey))
	f.eq("account", "dataKey", dataKey)
	f.eq("account", "pushKey", pushKey)
	f.eqStr("account", "accountHeader", hex.EncodeToString(accountID))
	f.eqStr("account", "authorizationHeader", "Bearer "+base64.RawURLEncoding.EncodeToString(accessKey))

	recoveryInput := frame([]byte("yank-sync/1/recovery-check"), seed)
	f.eq("account", "recoveryCheckInput", recoveryInput)
	f.eq("account", "recoveryCheckSHA256", sha(recoveryInput))
	f.eqStr("account", "recoveryKey", group4(bitsToChars(seed, 32)+bitsToChars(sha(recoveryInput), 4)))
	if got := charsToBits(strings.ToLower(f.str("account", "recoveryKey"))); !bytes.Equal(got[:len(seed)], seed) {
		t.Errorf("reading account.recoveryKey back gave %x, want the seed %x", got[:len(seed)], seed)
	}

	// Pairing: address, commitment and code.
	address := f.str("pairing", "serverAddress")
	f.eq("pairing", "serverAddressBytes", []byte(address))
	addrB := []byte(address)
	pkS := x25519Public(f.hex("pairing", "senderPrivateKey"))
	pkR := x25519Public(f.hex("pairing", "recipientPrivateKey"))
	f.eq("pairing", "senderPublicKey", pkS)
	f.eq("pairing", "recipientPublicKey", pkR)
	r := f.hex("pairing", "random")

	capability := f.hex("pairing", "capability")
	if len(capability) != 1 || capability[0] > 1 {
		t.Fatalf("pairing.capability must be 0x00 or 0x01, got %x", capability)
	}
	commitInput, c, checkInput, code := pairingCommitment(pkS, r, capability)
	f.eq("pairing", "commitInput", commitInput)
	f.eq("pairing", "commitSHA256", sha(commitInput))
	f.eq("pairing", "commitment", c)
	f.eq("pairing", "pairingCheckInput", checkInput)
	f.eq("pairing", "pairingCheckSHA256", sha(checkInput))
	f.eqStr("pairing", "pairingCode", code)
	// The code is 20 characters of C, one capability character, then the check group.
	rawCode := strings.ReplaceAll(f.str("pairing", "pairingCode"), "-", "")
	if len(rawCode) != 25 {
		t.Fatalf("pairing code is %d characters, want 25", len(rawCode))
	}
	if readBack := charsToBits(rawCode[:20]); !bytes.Equal(readBack, c) || rawCode[20] != codeAlphabet[capability[0]] {
		t.Errorf("reading pairing.pairingCode back gave %x %q, want C %x and %q", readBack, rawCode[20:21], c, string(rune(codeAlphabet[capability[0]])))
	}

	// Pairing keys.
	pairingSalt := []byte("yank-sync/1/pairing")
	f.eq("pairing", "pairingSalt", pairingSalt)
	pprk := extract(pairingSalt, c)
	f.eq("pairing", "pairingPRK", pprk)
	f.eq("pairing", "pairingIDInfo", infoOf("pairing-id"))
	f.eq("pairing", "requestKeyInfo", infoOf("pairing-request-key"))
	f.eq("pairing", "responseKeyInfo", infoOf("pairing-response-key"))
	pairingID := expand(pprk, infoOf("pairing-id"), 16)
	requestKey := expand(pprk, infoOf("pairing-request-key"), 32)
	responseKey := expand(pprk, infoOf("pairing-response-key"), 32)
	f.eq("pairing", "pairingID", pairingID)
	f.eq("pairing", "requestKey", requestKey)
	f.eq("pairing", "responseKey", responseKey)

	// Times: the offer lives ten minutes; the requester starts its own ten-minute window.
	offerTime, requestTime := f.u64("pairing", "offerTime"), f.u64("pairing", "requestTime")
	f.u64("pairing", "approvalTime")
	f.u64("pairing", "openTime")
	f.eq("pairing", "offerExpiry", u64be(offerTime+pairingWindowSeconds))
	f.eq("pairing", "requestExpiry", u64be(requestTime+pairingWindowSeconds))
	offerExpiry := f.u64("pairing", "offerExpiry")

	// Request.
	requestNonce := f.hex("pairing", "requestNonce")
	requestAAD := frame([]byte("yank-sync/1/pairing-request"), pairingID, addrB)
	f.eq("pairing", "requestAAD", requestAAD)
	requestCT := gcmSeal(requestKey, requestNonce, pkR, requestAAD)
	f.eq("pairing", "requestCiphertext", requestCT)
	request := cat([]byte{versionByte}, requestNonce, requestCT)
	f.eq("pairing", "request", request)
	h := sha(request)
	f.eq("pairing", "requestSHA256", h)
	if got, err := gcmOpen(requestKey, request[1:1+gcmNonceSize], request[1+gcmNonceSize:], requestAAD); err != nil || !bytes.Equal(got, pkR) {
		t.Errorf("opening pairing.request failed or gave the wrong key: %x, %v", got, err)
	}

	// Confirmation.
	confInput := frame([]byte("yank-sync/1/pairing-confirm"), pairingID, addrB, pkR)
	f.eq("pairing", "confirmationInput", confInput)
	confHash := sha(confInput)
	f.eq("pairing", "confirmationSHA256", confHash)
	confBits := append([]byte(nil), confHash[:8]...)
	confBits[7] &= 0xf0 // the first 60 bits, the last four bits zero
	f.eq("pairing", "confirmationBits", confBits)
	confCheckInput := frame([]byte("yank-sync/1/confirm-check"), confBits)
	f.eq("pairing", "confirmationCheckInput", confCheckInput)
	f.eq("pairing", "confirmationCheckSHA256", sha(confCheckInput))
	f.eqStr("pairing", "confirmation", group4(bitsToChars(confBits, 12)+bitsToChars(sha(confCheckInput), 1)))

	// HPKE seal of the seed.
	f.eq("hpke", "kemSuiteID", kemSuiteID)
	f.eq("hpke", "hpkeSuiteID", hpkeSuiteID)
	f.eq("hpke", "mode", []byte{hpkeModeAuth})
	skE := f.hex("hpke", "ephemeralPrivateKey")
	skS := f.hex("pairing", "senderPrivateKey")
	skR := f.hex("pairing", "recipientPrivateKey")
	enc := x25519Public(skE)
	f.eq("hpke", "enc", enc)
	dhE := x25519(skE, pkR)
	dhS := x25519(skS, pkR)
	f.eq("hpke", "ephemeralDH", dhE)
	f.eq("hpke", "senderDH", dhS)
	kemContext := cat(enc, pkR, pkS)
	f.eq("hpke", "kemContext", kemContext)
	eaePRK, shared := kemExtractAndExpand(cat(dhE, dhS), kemContext)
	f.eq("hpke", "eaePRK", eaePRK)
	f.eq("hpke", "sharedSecret", shared)

	hpkeInfo := frame([]byte("yank-sync/1/pairing-seed"), pairingID, addrB, pkR, pkS, h)
	f.eq("hpke", "info", hpkeInfo)
	f.eq("hpke", "aad", nil)
	ks := schedule(hpkeSuiteID, hpkeModeAuth, shared, hpkeInfo)
	f.eq("hpke", "pskIDHash", ks.pskIDHash)
	f.eq("hpke", "infoHash", ks.infoHash)
	f.eq("hpke", "keyScheduleContext", ks.context)
	f.eq("hpke", "secret", ks.secret)
	f.eq("hpke", "key", ks.key)
	f.eq("hpke", "baseNonce", ks.baseNonce)
	seedPlain := frame(seed, u64be(offerExpiry))
	f.eq("hpke", "plaintext", seedPlain)
	hpkeCT := gcmSeal(ks.key, ks.baseNonce, seedPlain, nil)
	f.eq("hpke", "ciphertext", hpkeCT)
	sealed := cat(enc, hpkeCT)
	f.eq("hpke", "sealed", sealed)

	// HPKE open (AuthDecap) by the new device, from the sealed bytes and its own private key.
	{
		e, ct := sealed[:x25519KeySize], sealed[x25519KeySize:]
		dh := cat(x25519(skR, e), x25519(skR, pkS))
		_, ss := kemExtractAndExpand(dh, cat(e, pkR, pkS))
		k := schedule(hpkeSuiteID, hpkeModeAuth, ss, hpkeInfo)
		got, err := gcmOpen(k.key, k.baseNonce, ct, nil)
		if err != nil || !bytes.Equal(got, seedPlain) {
			t.Errorf("hpke.sealed did not open to hpke.plaintext: %x, %v", got, err)
		}
	}

	// Response.
	responseNonce := f.hex("pairing", "responseNonce")
	respPlain := frame(pkS, r, sealed)
	f.eq("pairing", "responsePlaintext", respPlain)
	respAAD := frame([]byte("yank-sync/1/pairing-response"), pairingID, addrB, pkR, h)
	f.eq("pairing", "responseAAD", respAAD)
	respCT := gcmSeal(responseKey, responseNonce, respPlain, respAAD)
	f.eq("pairing", "responseCiphertext", respCT)
	response := cat([]byte{versionByte}, responseNonce, respCT)
	f.eq("pairing", "response", response)
	if got, err := gcmOpen(responseKey, response[1:1+gcmNonceSize], response[1+gcmNonceSize:], respAAD); err != nil || !bytes.Equal(got, respPlain) {
		t.Errorf("opening pairing.response failed: %x, %v", got, err)
	}

	checkPairingPQ(t, f, addrB, pkS, pkR, r, skS, skR, seed, u64be(offerExpiry), requestNonce, responseNonce)
	checkPairingPQReject(t, f, addrB, pkS, pkR, r, skS)
	checkPairingPQClassical(t, f, addrB, pkS, pkR, r, skS, skR, seed, u64be(offerExpiry), requestNonce, responseNonce)
	checkInboxPQ(t, f, seed, accountID)
	checkRecord(t, f, accountID, dataKey)
	checkFile(t, f)
	checkPush(t, f, accountID, pushKey)
	checkAuthority(t, f, accountID, f.hex("pairing", "serverAddressBytes"), f.hex("dpop", "jkt"))
	checkDPoP(t, f)
	checkLibrary(t, f, seed, accountID, f.hex("pairing", "serverAddressBytes"))
	f.checkAllRead()
}

func checkRecord(t *testing.T, f *fixture, accountID, dataKey []byte) {
	t.Helper()
	collection := []byte(f.str("record", "collection"))
	id := f.hex("record", "id")
	f.eq("record", "fixedRecordID", make([]byte, 16))
	salt := f.hex("record", "writeSalt")
	js := []byte(f.str("record", "json"))
	f.eq("record", "jsonLengthPrefix", binary.BigEndian.AppendUint32(nil, uint32(len(js))))

	info := frame([]byte("yank-sync/1/record"), collection, id)
	f.eq("record", "info", info)
	aad := frame([]byte("yank-sync/1/record-aad"), u64be(1), accountID, collection, id, salt)
	f.eq("record", "aad", aad)
	prk := extract(salt, dataKey)
	f.eq("record", "prk", prk)
	okm := expand(prk, info, 44)
	f.eq("record", "okm", okm)
	f.eq("record", "key", okm[:32])
	f.eq("record", "nonce", okm[32:])
	padded := padJSON(js)
	f.eq("record", "padded", padded)
	ct := cat([]byte{versionByte}, gcmSeal(okm[:32], okm[32:], padded, aad))
	f.eq("record", "ciphertext", ct)

	opened, err := gcmOpen(okm[:32], okm[32:], ct[1:], aad)
	if err != nil {
		t.Errorf("record.ciphertext did not open: %v", err)
		return
	}
	if got, ok := unpadJSON(opened); !ok || !bytes.Equal(got, js) {
		t.Errorf("record.ciphertext opened to %q (valid padding %v), want %q", got, ok, js)
	}
	bad := append([]byte(nil), opened...)
	bad[len(bad)-1] = 1
	if _, ok := unpadJSON(bad); ok {
		t.Errorf("a record with a non-zero padding byte was accepted")
	}
}

// chunkNonce is the chunk number as 11 bytes, big-endian, then 1 for the final chunk.
func chunkNonce(i int, final bool) []byte {
	nonce := make([]byte, gcmNonceSize)
	binary.BigEndian.PutUint64(nonce[3:], uint64(i))
	if final {
		nonce[gcmNonceSize-1] = 1
	}
	return nonce
}

func checkFile(t *testing.T, f *fixture) {
	t.Helper()
	f.eq("file", "patternModulo", u64be(filePatternModulo))
	f.eq("file", "chunkSize", u64be(fileChunkSize))
	plain := make([]byte, fileLength)
	for i := range plain {
		plain[i] = byte(i % filePatternModulo)
	}
	id := f.hex("file", "id")
	key := f.hex("file", "key")
	f.eq("file", "length", u64be(uint64(len(plain))))
	chunks := (len(plain) + fileChunkSize - 1) / fileChunkSize
	f.eq("file", "chunks", u64be(uint64(chunks)))
	f.eq("file", "sha256", sha(plain))
	aad := frame([]byte("yank-sync/1/file-chunk"), id)
	f.eq("file", "aad", aad)

	stored := []byte{versionByte}
	for i := 0; i < chunks; i++ {
		part := plain[i*fileChunkSize : min((i+1)*fileChunkSize, len(plain))]
		nonce := chunkNonce(i, i == chunks-1)
		f.eq("file", "chunk"+strconv.Itoa(i)+"Nonce", nonce)
		stored = append(stored, gcmSeal(key, nonce, part, aad)...)
	}
	f.eq("file", "storedLength", u64be(uint64(len(stored))))
	f.eq("file", "storedSHA256", sha(stored))

	var back []byte
	rest := stored[1:]
	for i := 0; i < chunks; i++ {
		size := min(fileChunkSize, len(plain)-i*fileChunkSize) + gcmTagSize
		part, err := gcmOpen(key, chunkNonce(i, i == chunks-1), rest[:size], aad)
		if err != nil {
			t.Errorf("file chunk %d did not open: %v", i, err)
			return
		}
		back = append(back, part...)
		rest = rest[size:]
	}
	if !bytes.Equal(back, plain) || len(rest) != 0 {
		t.Errorf("opened file differs from the plaintext")
	}
}

// uuidString writes 16 bytes as a lower-case UUID string.
func uuidString(u []byte) string {
	h := hex.EncodeToString
	return h(u[0:4]) + "-" + h(u[4:6]) + "-" + h(u[6:8]) + "-" + h(u[8:10]) + "-" + h(u[10:16])
}

func checkPush(t *testing.T, f *fixture, accountID, pushKey []byte) {
	t.Helper()
	now := f.u64("push", "now")
	deviceID := f.hex("push", "deviceID")
	msgID := f.hex("push", "id")
	clipID := f.hex("push", "clipID")
	expires := f.u64("push", "expires")
	text := f.str("push", "text")
	salt := f.hex("push", "salt")
	if expires <= now || expires > now+maxPushAheadSeconds {
		t.Errorf("push.expires is not in (now, now + 1 day]")
	}

	// Compact UTF-8 JSON in key order clip, expires, id, text; literal Unicode, unescaped slashes.
	type pushBody struct {
		Clip    string `json:"clip"`
		Expires uint64 `json:"expires"`
		ID      string `json:"id"`
		Text    string `json:"text"`
	}
	writeJSON := func(clip string) []byte {
		var buf bytes.Buffer
		enc := json.NewEncoder(&buf)
		enc.SetEscapeHTML(false)
		body := pushBody{clip, expires, base64.RawURLEncoding.EncodeToString(msgID), text}
		if err := enc.Encode(body); err != nil {
			t.Fatalf("push JSON: %v", err)
		}
		return bytes.TrimSuffix(buf.Bytes(), []byte("\n"))
	}
	fileJSON := []byte(f.str("push", "json"))
	if got := writeJSON(base64.RawURLEncoding.EncodeToString(clipID)); !bytes.Equal(got, fileJSON) {
		t.Errorf("MISMATCH push.json\n  computed: %s\n  file:     %s", got, fileJSON)
	}

	info := frame([]byte("yank-sync/1/push"), deviceID)
	f.eq("push", "info", info)
	aad := frame([]byte("yank-sync/1/push-aad"), accountID, deviceID, salt)
	f.eq("push", "aad", aad)
	prk := extract(salt, pushKey)
	f.eq("push", "prk", prk)
	okm := expand(prk, info, 44)
	f.eq("push", "okm", okm)
	f.eq("push", "key", okm[:32])
	f.eq("push", "nonce", okm[32:])
	payload := cat([]byte{versionByte}, salt, gcmSeal(okm[:32], okm[32:], fileJSON, aad))
	f.eq("push", "payload", payload)
	if len(payload) > maxPushPayloadBytes {
		t.Errorf("push payload is %d bytes, over %d", len(payload), maxPushPayloadBytes)
	}
	got, err := gcmOpen(okm[:32], okm[32:], payload[1+len(salt):], aad)
	if err != nil || !bytes.Equal(got, fileJSON) {
		t.Errorf("push.payload did not open to push.json: %q, %v", got, err)
	}
}

func TestPaddingRule(t *testing.T) {
	cases := [][2]int{
		{0, 256}, {251, 256}, {252, 256}, {253, 512}, {4091, 4096}, {4092, 4096},
		{4093, 4608}, {5000, 5120}, {65536, 73728}, {1000000, 1048576},
	}
	for _, c := range cases {
		if got := paddedLength(c[0]); got != c[1] {
			t.Errorf("padded length for JSON length %d: computed %d, want %d", c[0], got, c[1])
		}
		padded := padJSON(make([]byte, c[0]))
		if len(padded) != c[1] {
			t.Errorf("padJSON for JSON length %d gave %d bytes, want %d", c[0], len(padded), c[1])
		}
		if back, ok := unpadJSON(padded); !ok || len(back) != c[0] {
			t.Errorf("unpadJSON rejected a valid record of JSON length %d", c[0])
		}
	}
	// A length the rule cannot produce is refused.
	if _, ok := unpadJSON(make([]byte, 300)); ok {
		t.Errorf("a padded length of 300 was accepted")
	}
}

// checkAuthority checks the authority key and the challenge proof of the token endpoint.
func checkAuthority(t *testing.T, f *fixture, accountID, serverAddress, jkt []byte) {
	seed := f.hex("authority", "seed")
	f.eq("authority", "seed", f.hex("account", "seed"))
	prk := extract([]byte("yank-sync/1/seed"), seed)
	f.eq("authority", "seedPRK", prk)
	info := frame([]byte("yank-sync/1/authority-key"))
	f.eq("authority", "authorityKeyInfo", info)
	scalar := expand(prk, info, x25519KeySize)
	f.eq("authority", "authorityKey", scalar)
	authority, err := ecdh.X25519().NewPrivateKey(scalar)
	if err != nil {
		t.Fatal(err)
	}
	f.eq("authority", "authorityPublicKey", authority.PublicKey().Bytes())
	server, err := ecdh.X25519().NewPrivateKey(f.hex("authority", "serverPrivateKey"))
	if err != nil {
		t.Fatal(err)
	}
	f.eq("authority", "serverKey", server.PublicKey().Bytes())
	f.eq("authority", "accountID", accountID)
	f.eq("authority", "jkt", jkt)
	f.eq("authority", "serverAddressBytes", serverAddress)
	shared, err := server.ECDH(authority.PublicKey())
	if err != nil {
		t.Fatal(err)
	}
	f.eq("authority", "shared", shared)
	salt := []byte("yank-sync/1/authority-proof")
	f.eq("authority", "proofSalt", salt)
	proofPRK := extract(salt, shared)
	f.eq("authority", "proofPRK", proofPRK)
	keyInfo := frame([]byte("yank-sync/1/authority-proof-key"))
	f.eq("authority", "proofKeyInfo", keyInfo)
	key := expand(proofPRK, keyInfo, 32)
	f.eq("authority", "proofKey", key)
	input := frame(salt, accountID, f.hex("authority", "challengeID"), jkt, serverAddress)
	f.eq("authority", "proofInput", input)
	mac := hmac.New(sha256.New, key)
	mac.Write(input)
	f.eq("authority", "proof", mac.Sum(nil))
}

// checkDPoP checks the device key thumbprint (RFC 7638) and verifies a fixed DPoP proof (RFC 9449).
func checkDPoP(t *testing.T, f *fixture) {
	b64 := base64.RawURLEncoding
	d := f.hex("dpop", "privateKey")
	x, y := elliptic.P256().ScalarBaseMult(d)
	coord := func(n *big.Int) []byte { b := make([]byte, 32); n.FillBytes(b); return b }
	f.eq("dpop", "x", coord(x))
	f.eq("dpop", "y", coord(y))
	jwk := `{"crv":"P-256","kty":"EC","x":"` + b64.EncodeToString(coord(x)) + `","y":"` + b64.EncodeToString(coord(y)) + `"}`
	f.eqStr("dpop", "jwk", jwk)
	f.eqStr("dpop", "jktInput", jwk)
	jkt := sha([]byte(jwk))
	f.eq("dpop", "jkt", jkt)
	f.eqStr("dpop", "jktBase64URL", b64.EncodeToString(jkt))
	ath := b64.EncodeToString(sha([]byte(f.str("dpop", "accessToken"))))
	f.eqStr("dpop", "ath", ath)
	f.eqStr("dpop", "htu", string(f.hex("pairing", "serverAddressBytes"))+"/v1/changes")
	header, payload := f.str("dpop", "header"), f.str("dpop", "payload")
	var claims struct{ Ath, Htu string }
	if err := json.Unmarshal([]byte(payload), &claims); err != nil || claims.Ath != ath || claims.Htu != f.str("dpop", "htu") {
		t.Fatalf("dpop payload does not carry ath and htu: %v", err)
	}
	input := b64.EncodeToString([]byte(header)) + "." + b64.EncodeToString([]byte(payload))
	f.eqStr("dpop", "signingInput", input)
	sig := f.hex("dpop", "signature")
	f.eqStr("dpop", "proof", input+"."+b64.EncodeToString(sig))
	digest := sha256.Sum256([]byte(input))
	public := &ecdsa.PublicKey{Curve: elliptic.P256(), X: x, Y: y}
	if len(sig) != 64 || !ecdsa.Verify(public, digest[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])) {
		t.Fatal("dpop proof signature does not verify")
	}
}

// checkPairingPQ checks the hybrid seed seal. mlkemtest.Encapsulate768 applies the
// recorded randomness. Decapsulation of that ciphertext must return the same shared secret.
func checkPairingPQ(t *testing.T, f *fixture, addr, pkS, pkR, r, skS, skR, seed, offerExpiry, requestNonce, responseNonce []byte) {
	t.Helper()
	capability := f.hex("pairing_pq", "capability")
	if len(capability) != 1 || capability[0] != 0x01 {
		t.Fatalf("pairing_pq.capability must be 0x01, got %x", capability)
	}
	commitInput, c, checkInput, code := pairingCommitment(pkS, r, capability)
	f.eq("pairing_pq", "commitInput", commitInput)
	f.eq("pairing_pq", "commitSHA256", sha(commitInput))
	f.eq("pairing_pq", "commitment", c)
	f.eq("pairing_pq", "pairingCheckInput", checkInput)
	f.eq("pairing_pq", "pairingCheckSHA256", sha(checkInput))
	f.eqStr("pairing_pq", "pairingCode", code)
	rawCode := strings.ReplaceAll(f.str("pairing_pq", "pairingCode"), "-", "")
	if len(rawCode) != 25 || charsToBits(rawCode[:20]) == nil || rawCode[20] != codeAlphabet[capability[0]] || !bytes.Equal(charsToBits(rawCode[:20]), c) {
		t.Errorf("reading pairing_pq.pairingCode back gave %q, want capability %q", rawCode, string(rune(codeAlphabet[capability[0]])))
	}

	pprk := extract([]byte("yank-sync/1/pairing"), c)
	f.eq("pairing_pq", "pairingPRK", pprk)
	pairingID := expand(pprk, frame([]byte("yank-sync/1/pairing-id")), 16)
	requestKey := expand(pprk, frame([]byte("yank-sync/1/pairing-request-key")), 32)
	responseKey := expand(pprk, frame([]byte("yank-sync/1/pairing-response-key")), 32)
	f.eq("pairing_pq", "pairingID", pairingID)
	f.eq("pairing_pq", "requestKey", requestKey)
	f.eq("pairing_pq", "responseKey", responseKey)

	mlkemSeed := f.hex("pairing_pq", "mlkemSeed")
	dk := must(mlkem.NewDecapsulationKey768(mlkemSeed))
	mlkemPK := dk.EncapsulationKey().Bytes()
	f.eq("pairing_pq", "mlkemPublicKey", mlkemPK)
	mlkemRandom := f.hex("pairing_pq", "mlkemRandom")
	mlkemSS, mlkemCT, err := mlkemtest.Encapsulate768(dk.EncapsulationKey(), mlkemRandom)
	if err != nil {
		t.Fatalf("pairing_pq encapsulate: %v", err)
	}
	f.eq("pairing_pq", "mlkemCiphertext", mlkemCT)
	f.eq("pairing_pq", "mlkemShared", mlkemSS)
	if opened, err := dk.Decapsulate(mlkemCT); err != nil || !bytes.Equal(opened, mlkemSS) {
		t.Fatalf("pairing_pq decapsulation: %v", err)
	}

	reqPlain := frame(pkR, mlkemPK)
	f.eq("pairing_pq", "requestPlaintext", reqPlain)
	reqAAD := frame([]byte("yank-sync/1/pairing-request-pq"), pairingID, addr)
	f.eq("pairing_pq", "requestAAD", reqAAD)
	reqCT := gcmSeal(requestKey, requestNonce, reqPlain, reqAAD)
	f.eq("pairing_pq", "requestCiphertext", reqCT)
	request := cat([]byte{versionByte}, requestNonce, reqCT)
	f.eq("pairing_pq", "request", request)
	h := sha(request)
	f.eq("pairing_pq", "requestSHA256", h)

	confInput := frame([]byte("yank-sync/1/pairing-confirm-pq"), pairingID, addr, pkR, mlkemPK)
	f.eq("pairing_pq", "confirmationInput", confInput)
	confHash := sha(confInput)
	f.eq("pairing_pq", "confirmationSHA256", confHash)
	confBits := append([]byte(nil), confHash[:8]...)
	confBits[7] &= 0xf0
	f.eq("pairing_pq", "confirmationBits", confBits)
	confCheck := frame([]byte("yank-sync/1/confirm-check"), confBits)
	f.eq("pairing_pq", "confirmationCheckInput", confCheck)
	f.eq("pairing_pq", "confirmationCheckSHA256", sha(confCheck))
	f.eqStr("pairing_pq", "confirmation", group4(bitsToChars(confBits, 12)+bitsToChars(sha(confCheck), 1)))

	skE := f.hex("pairing_pq", "ephemeralPrivateKey")
	enc := x25519Public(skE)
	f.eq("pairing_pq", "enc", enc)
	dhE := x25519(skE, pkR)
	dhS := x25519(skS, pkR)
	f.eq("pairing_pq", "ephemeralDH", dhE)
	f.eq("pairing_pq", "senderDH", dhS)
	kemContext := cat(enc, pkR, pkS)
	f.eq("pairing_pq", "kemContext", kemContext)
	eae, shared := kemExtractAndExpand(cat(dhE, dhS), kemContext)
	f.eq("pairing_pq", "eaePRK", eae)
	f.eq("pairing_pq", "sharedSecret", shared)
	info := frame([]byte("yank-sync/1/pairing-pq"), pairingID, addr, pkR, pkS, mlkemPK, h)
	f.eq("pairing_pq", "info", info)
	ks := schedule(hpkeSuiteID, hpkeModeAuth, shared, info)
	f.eq("pairing_pq", "pskIDHash", ks.pskIDHash)
	f.eq("pairing_pq", "infoHash", ks.infoHash)
	f.eq("pairing_pq", "keyScheduleContext", ks.context)
	f.eq("pairing_pq", "secret", ks.secret)
	f.eq("pairing_pq", "exporterSecret", ks.exporterSecret)
	f.eqStr("pairing_pq", "exporterContext", "yank-sync/1/pairing-pq")
	exporter := hpkeExport(hpkeSuiteID, ks.exporterSecret, "yank-sync/1/pairing-pq", 32)
	f.eq("pairing_pq", "exporter", exporter)

	hybridSalt := []byte("yank-sync/1/pairing-hybrid")
	f.eq("pairing_pq", "hybridSalt", hybridSalt)
	ikm := cat(exporter, mlkemSS)
	f.eq("pairing_pq", "hybridIKM", ikm)
	hybridPRK := extract(hybridSalt, ikm)
	f.eq("pairing_pq", "hybridPRK", hybridPRK)
	seedInfo := frame([]byte("yank-sync/1/pairing-seed-key"))
	f.eq("pairing_pq", "seedKeyInfo", seedInfo)
	okm := expand(hybridPRK, seedInfo, 44)
	f.eq("pairing_pq", "seedOKM", okm)
	f.eq("pairing_pq", "seedKey", okm[:32])
	f.eq("pairing_pq", "seedNonce", okm[32:])
	seedPlain := frame(seed, offerExpiry)
	f.eq("pairing_pq", "seedPlaintext", seedPlain)
	aad := frame([]byte("yank-sync/1/pairing-hybrid-aad"), pairingID, addr, pkR, pkS, mlkemPK, mlkemCT, enc, h, capability)
	f.eq("pairing_pq", "hybridAAD", aad)
	seedCT := gcmSeal(okm[:32], okm[32:], seedPlain, aad)
	f.eq("pairing_pq", "seedCiphertext", seedCT)
	sealed := cat(enc, mlkemCT, seedCT)
	f.eq("pairing_pq", "sealed", sealed)

	// The new device opens the seal from its own keys.
	dh := cat(x25519(skR, enc), x25519(skR, pkS))
	_, ss := kemExtractAndExpand(dh, cat(enc, pkR, pkS))
	openedKS := schedule(hpkeSuiteID, hpkeModeAuth, ss, info)
	openedExport := hpkeExport(hpkeSuiteID, openedKS.exporterSecret, "yank-sync/1/pairing-pq", 32)
	openedSS, err := dk.Decapsulate(sealed[x25519KeySize : x25519KeySize+mlkem.CiphertextSize768])
	if err != nil {
		t.Fatalf("opening pairing_pq.sealed: %v", err)
	}
	openedPRK := extract(hybridSalt, cat(openedExport, openedSS))
	openedOKM := expand(openedPRK, seedInfo, 44)
	got, err := gcmOpen(openedOKM[:32], openedOKM[32:], sealed[x25519KeySize+mlkem.CiphertextSize768:], aad)
	if err != nil || !bytes.Equal(got, seedPlain) {
		t.Errorf("pairing_pq.sealed did not open to the seed: %v", err)
	}

	respPlain := frame(pkS, r, sealed)
	f.eq("pairing_pq", "responsePlaintext", respPlain)
	respAAD := frame([]byte("yank-sync/1/pairing-response"), pairingID, addr, pkR, h)
	f.eq("pairing_pq", "responseAAD", respAAD)
	respCT := gcmSeal(responseKey, responseNonce, respPlain, respAAD)
	f.eq("pairing_pq", "responseCiphertext", respCT)
	response := cat([]byte{versionByte}, responseNonce, respCT)
	f.eq("pairing_pq", "response", response)
	if got, err := gcmOpen(responseKey, response[1:1+gcmNonceSize], response[1+gcmNonceSize:], respAAD); err != nil || !bytes.Equal(got, respPlain) {
		t.Errorf("opening pairing_pq.response failed: %v", err)
	}
}

// checkPairingPQReject checks the published rejection cases for the hybrid exchange.
func checkPairingPQReject(t *testing.T, f *fixture, addr, pkS, pkR, r, skS []byte) {
	t.Helper()
	tampered := f.hex("pairing_pq_reject", "tamperedCapability")
	if len(tampered) != 1 || tampered[0] != 0x00 {
		t.Fatalf("pairing_pq_reject.tamperedCapability must be 0x00, got %x", tampered)
	}
	commitInput, c, _, _ := pairingCommitment(pkS, r, tampered)
	f.eq("pairing_pq_reject", "tamperedCommitInput", commitInput)
	f.eq("pairing_pq_reject", "tamperedCommitSHA256", sha(commitInput))
	f.eq("pairing_pq_reject", "tamperedCommitment", c)
	if bytes.Equal(c, f.hex("pairing_pq", "commitment")) {
		t.Error("flipping the capability byte left the pairing_pq commitment unchanged")
	}

	kept := frame([]byte("yank-sync/1/pairing-check"), f.hex("pairing_pq", "commitment"), tampered)
	f.eq("pairing_pq_reject", "keptCheckInput", kept)
	keptHash := sha(kept)
	f.eq("pairing_pq_reject", "keptCheckSHA256", keptHash)
	if bytes.Equal(keptHash, f.hex("pairing_pq", "pairingCheckSHA256")) {
		t.Error("a check input that keeps C and changes the capability byte still matches")
	}
	rawCode := strings.ReplaceAll(f.str("pairing_pq", "pairingCode"), "-", "")
	if got := bitsToChars(keptHash, 4); len(rawCode) != 25 || got == rawCode[21:] {
		t.Errorf("edited capability still verifies the code's check characters %q", got)
	}

	strippedPlain := frame(pkR)
	f.eq("pairing_pq_reject", "strippedRequestPlaintext", strippedPlain)
	if bytes.Equal(strippedPlain, f.hex("pairing_pq", "requestPlaintext")) {
		t.Error("a request plaintext with the ML-KEM key removed still matches")
	}
	pairingID := f.hex("pairing_pq", "pairingID")
	strippedConf := frame([]byte("yank-sync/1/pairing-confirm-pq"), pairingID, addr, pkR)
	f.eq("pairing_pq_reject", "strippedConfirmationInput", strippedConf)
	if bytes.Equal(strippedConf, f.hex("pairing_pq", "confirmationInput")) {
		t.Error("a confirmation over pkR alone still matches the hybrid confirmation")
	}
	capability := f.hex("pairing_pq", "capability")
	strippedAAD := frame([]byte("yank-sync/1/pairing-hybrid-aad"), pairingID, addr, pkR, pkS, f.hex("pairing_pq", "enc"), f.hex("pairing_pq", "requestSHA256"), capability)
	f.eq("pairing_pq_reject", "strippedHybridAAD", strippedAAD)
	if _, err := gcmOpen(f.hex("pairing_pq", "seedKey"), f.hex("pairing_pq", "seedNonce"), f.hex("pairing_pq", "seedCiphertext"), strippedAAD); err == nil {
		t.Error("hybrid seed ciphertext opened under AAD that omits the ML-KEM key and ciphertext")
	}

	h := f.hex("pairing_pq", "requestSHA256")
	info := frame([]byte("yank-sync/1/pairing-seed"), pairingID, addr, pkR, pkS, h)
	f.eq("pairing_pq_reject", "classicalInfo", info)
	skE := f.hex("hpke", "ephemeralPrivateKey")
	enc := x25519Public(skE)
	_, shared := kemExtractAndExpand(cat(x25519(skE, pkR), x25519(skS, pkR)), cat(enc, pkR, pkS))
	ks := schedule(hpkeSuiteID, hpkeModeAuth, shared, info)
	seedCT := gcmSeal(ks.key, ks.baseNonce, f.hex("pairing_pq", "seedPlaintext"), nil)
	sealed := cat(enc, seedCT)
	f.eq("pairing_pq_reject", "classicalSealed", sealed)
	if len(sealed) >= x25519KeySize+mlkem.CiphertextSize768 {
		t.Errorf("classical response to a hybrid request is %d bytes and has room for an ML-KEM ciphertext", len(sealed))
	}
	if _, err := must(mlkem.NewDecapsulationKey768(f.hex("pairing_pq", "mlkemSeed"))).Decapsulate(sealed[x25519KeySize:]); err == nil {
		t.Error("classical inner seal decapsulated as ML-KEM")
	}
	if _, err := gcmOpen(f.hex("pairing_pq", "seedKey"), f.hex("pairing_pq", "seedNonce"), sealed[x25519KeySize:], f.hex("pairing_pq", "hybridAAD")); err == nil {
		t.Error("hybrid seed open accepted a classical response to the hybrid request")
	}
	respAAD := frame([]byte("yank-sync/1/pairing-response"), pairingID, addr, pkR, h)
	f.eq("pairing_pq_reject", "classicalResponseAAD", respAAD)
	responseNonce := f.hex("pairing", "responseNonce")
	response := cat([]byte{versionByte}, responseNonce, gcmSeal(f.hex("pairing_pq", "responseKey"), responseNonce, frame(pkS, r, sealed), respAAD))
	f.eq("pairing_pq_reject", "classicalResponse", response)
}

// checkPairingPQClassical checks that a capability 0x01 offer accepts a classical
// requester using a classical request, confirmation and mode_auth seal with that
// offer's pairing id.
func checkPairingPQClassical(t *testing.T, f *fixture, addr, pkS, pkR, r, skS, skR, seed, offerExpiry, requestNonce, responseNonce []byte) {
	t.Helper()
	capability := f.hex("pairing_pq_classical", "capability")
	if len(capability) != 1 || capability[0] != 0x01 {
		t.Fatalf("pairing_pq_classical.capability must be 0x01, got %x", capability)
	}
	_, c, _, _ := pairingCommitment(pkS, r, capability)
	pprk := extract([]byte("yank-sync/1/pairing"), c)
	pairingID := expand(pprk, frame([]byte("yank-sync/1/pairing-id")), 16)
	f.eq("pairing_pq_classical", "pairingID", pairingID)
	if !bytes.Equal(pairingID, f.hex("pairing_pq", "pairingID")) || bytes.Equal(pairingID, f.hex("pairing", "pairingID")) {
		t.Error("classical requester did not use the capability 0x01 pairing id")
	}
	requestKey := expand(pprk, frame([]byte("yank-sync/1/pairing-request-key")), 32)
	responseKey := expand(pprk, frame([]byte("yank-sync/1/pairing-response-key")), 32)

	reqAAD := frame([]byte("yank-sync/1/pairing-request"), pairingID, addr)
	f.eq("pairing_pq_classical", "requestAAD", reqAAD)
	f.eq("pairing_pq_classical", "requestPlaintext", pkR)
	if bytes.Equal(pkR, f.hex("pairing_pq", "requestPlaintext")) {
		t.Error("classical request plaintext matches the hybrid request plaintext")
	}
	reqCT := gcmSeal(requestKey, requestNonce, pkR, reqAAD)
	f.eq("pairing_pq_classical", "requestCiphertext", reqCT)
	request := cat([]byte{versionByte}, requestNonce, reqCT)
	f.eq("pairing_pq_classical", "request", request)
	h := sha(request)
	f.eq("pairing_pq_classical", "requestSHA256", h)

	confInput := frame([]byte("yank-sync/1/pairing-confirm"), pairingID, addr, pkR)
	f.eq("pairing_pq_classical", "confirmationInput", confInput)
	confHash := sha(confInput)
	f.eq("pairing_pq_classical", "confirmationSHA256", confHash)
	confBits := append([]byte(nil), confHash[:8]...)
	confBits[7] &= 0xf0
	f.eq("pairing_pq_classical", "confirmationBits", confBits)
	confCheck := frame([]byte("yank-sync/1/confirm-check"), confBits)
	f.eq("pairing_pq_classical", "confirmationCheckInput", confCheck)
	f.eq("pairing_pq_classical", "confirmationCheckSHA256", sha(confCheck))
	confirmation := group4(bitsToChars(confBits, 12) + bitsToChars(sha(confCheck), 1))
	f.eqStr("pairing_pq_classical", "confirmation", confirmation)
	if confirmation == f.str("pairing_pq", "confirmation") {
		t.Error("classical confirmation matches the hybrid confirmation")
	}

	skE := f.hex("hpke", "ephemeralPrivateKey")
	enc := x25519Public(skE)
	f.eq("pairing_pq_classical", "enc", enc)
	info := frame([]byte("yank-sync/1/pairing-seed"), pairingID, addr, pkR, pkS, h)
	f.eq("pairing_pq_classical", "info", info)
	f.eq("pairing_pq_classical", "aad", nil)
	_, shared := kemExtractAndExpand(cat(x25519(skE, pkR), x25519(skS, pkR)), cat(enc, pkR, pkS))
	ks := schedule(hpkeSuiteID, hpkeModeAuth, shared, info)
	seedPlain := frame(seed, offerExpiry)
	ct := gcmSeal(ks.key, ks.baseNonce, seedPlain, nil)
	f.eq("pairing_pq_classical", "ciphertext", ct)
	sealed := cat(enc, ct)
	f.eq("pairing_pq_classical", "sealed", sealed)
	dh := cat(x25519(skR, enc), x25519(skR, pkS))
	_, ss := kemExtractAndExpand(dh, cat(enc, pkR, pkS))
	openedKS := schedule(hpkeSuiteID, hpkeModeAuth, ss, info)
	if got, err := gcmOpen(openedKS.key, openedKS.baseNonce, ct, nil); err != nil || !bytes.Equal(got, seedPlain) {
		t.Errorf("capability 0x01 offer did not open the classical seal for a classical requester: %v", err)
	}

	respAAD := frame([]byte("yank-sync/1/pairing-response"), pairingID, addr, pkR, h)
	f.eq("pairing_pq_classical", "responseAAD", respAAD)
	respCT := gcmSeal(responseKey, responseNonce, frame(pkS, r, sealed), respAAD)
	f.eq("pairing_pq_classical", "responseCiphertext", respCT)
	response := cat([]byte{versionByte}, responseNonce, respCT)
	f.eq("pairing_pq_classical", "response", response)
}

// checkInboxPQ checks the X-Wing inbox seal. The private key is the 32-byte native
// seed. The public API seals with fresh randomness, so the test opens the fixed ciphertext.
func checkInboxPQ(t *testing.T, f *fixture, seed, accountID []byte) {
	t.Helper()
	itemID := f.hex("inbox_pq", "itemID")
	js := []byte(f.str("inbox_pq", "json"))

	prk := extract([]byte("yank-sync/1/seed"), seed)
	inboxInfo := frame([]byte("yank-sync/1/inbox-key"))
	xwingInfo := frame([]byte("yank-sync/1/inbox-xwing-seed"))
	f.eq("inbox_pq", "inboxKeyInfo", inboxInfo)
	f.eq("inbox_pq", "xwingSeedInfo", xwingInfo)
	scalar := expand(prk, inboxInfo, 32)
	xwingSeed := expand(prk, xwingInfo, 32)
	f.eq("inbox_pq", "inboxScalar", scalar)
	f.eq("inbox_pq", "xwingSeed", xwingSeed)
	pubX := x25519Public(scalar)
	f.eq("inbox_pq", "inboxPublic", pubX)

	priv, err := hpke.MLKEM768X25519().NewPrivateKey(xwingSeed)
	if err != nil {
		t.Fatalf("inbox X-Wing key: %v", err)
	}
	xpub := priv.PublicKey().Bytes()
	if len(xpub) != xwingPublicSize {
		t.Fatalf("X-Wing public key is %d bytes, want %d", len(xpub), xwingPublicSize)
	}
	f.eq("inbox_pq", "xwingPublic", xpub)
	kemLen := binary.BigEndian.AppendUint16(nil, xwingPublicSize)
	record := cat([]byte{versionByte}, pubX, kemLen, xpub, []byte{0x00, 0x00})
	f.eq("inbox_pq", "record", record)

	info := frame([]byte("yank-sync/1/inbox-pq"), accountID, itemID)
	f.eq("inbox_pq", "info", info)
	f.eq("inbox_pq", "aad", nil)
	padded := padJSON(js)
	f.eq("inbox_pq", "padded", padded)
	enc := f.hex("inbox_pq", "enc")
	ct := f.hex("inbox_pq", "ciphertext")
	recip, err := hpke.NewRecipient(enc, priv, hpke.HKDFSHA256(), hpke.AES256GCM(), info)
	if err != nil {
		t.Fatalf("inbox recipient: %v", err)
	}
	got, err := recip.Open(nil, ct)
	if err != nil || !bytes.Equal(got, padded) {
		t.Errorf("crypto/hpke did not open inbox_pq.ciphertext: %v", err)
	}
}

// pctSegment percent-encodes every byte that is not an unreserved URI character.
func pctSegment(s string) string {
	const hexd = "0123456789ABCDEF"
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '.' || c == '_' || c == '~' {
			b.WriteByte(c)
		} else {
			b.WriteByte('%')
			b.WriteByte(hexd[c>>4])
			b.WriteByte(hexd[c&0x0f])
		}
	}
	return b.String()
}

// authSeal is one HPKE mode_auth message with a fixed ephemeral key.
func authSeal(skE, skS, pkR, info, plaintext []byte) (enc, dhE, dhS, kemContext, eaePRK, shared, ct, sealed []byte, ks keySchedule) {
	enc = x25519Public(skE)
	dhE = x25519(skE, pkR)
	dhS = x25519(skS, pkR)
	kemContext = cat(enc, pkR, x25519Public(skS))
	eaePRK, shared = kemExtractAndExpand(cat(dhE, dhS), kemContext)
	ks = schedule(hpkeSuiteID, hpkeModeAuth, shared, info)
	ct = gcmSeal(ks.key, ks.baseNonce, plaintext, nil)
	sealed = cat(enc, ct)
	return
}

func authOpen(skR, pkS, enc, ct, info []byte) ([]byte, error) {
	pkR := x25519Public(skR)
	dh := cat(x25519(skR, enc), x25519(skR, pkS))
	_, ss := kemExtractAndExpand(dh, cat(enc, pkR, pkS))
	k := schedule(hpkeSuiteID, hpkeModeAuth, ss, info)
	return gcmOpen(k.key, k.baseNonce, ct, nil)
}

// checkLibrary checks the invite tag, R1, one rotation id, one key box and one activation.
func checkLibrary(t *testing.T, f *fixture, ownerSeed, ownerAccountID, server []byte) {
	t.Helper()
	ownerPRK := extract([]byte("yank-sync/1/seed"), ownerSeed)
	ownerScalar := expand(ownerPRK, frame([]byte("yank-sync/1/inbox-key")), 32)
	ownerPub := x25519Public(ownerScalar)
	f.eq("library_rotation", "ownerInboxScalar", ownerScalar)
	f.eq("library_rotation", "ownerInboxPublic", ownerPub)
	f.eq("library_rotation", "ownerAccountID", ownerAccountID)

	libraryID := f.hex("library_rotation", "libraryID")
	genesisInput := frame([]byte("yank-sync/1/library-genesis"), libraryID, ownerAccountID, ownerPub)
	f.eq("library_rotation", "genesisInput", genesisInput)
	r1 := sha(genesisInput)
	f.eq("library_rotation", "r1", r1)

	memberSeed := f.hex("library_pin", "memberSeed")
	memberPRK := extract([]byte("yank-sync/1/seed"), memberSeed)
	f.eq("library_pin", "memberSeedPRK", memberPRK)
	memberIDInfo := frame([]byte("yank-sync/1/account-id"))
	f.eq("library_pin", "memberAccountIDInfo", memberIDInfo)
	memberID := expand(memberPRK, memberIDInfo, 16)
	f.eq("library_pin", "memberAccountID", memberID)
	memberInboxInfo := frame([]byte("yank-sync/1/inbox-key"))
	f.eq("library_pin", "memberInboxInfo", memberInboxInfo)
	memberScalar := expand(memberPRK, memberInboxInfo, 32)
	f.eq("library_pin", "memberInboxScalar", memberScalar)
	memberPub := x25519Public(memberScalar)
	f.eq("library_pin", "memberInboxPublic", memberPub)
	record := cat([]byte{versionByte}, memberPub, []byte{0x00, 0x00}, []byte{0x00, 0x00})
	f.eq("library_pin", "record", record)
	recordHash := sha(record)
	f.eq("library_pin", "recordSHA256", recordHash)

	inviteID := f.hex("library_pin", "inviteID")
	secret := f.hex("library_pin", "secret")
	libraryKey := f.hex("library_pin", "libraryKey")
	epoch1 := f.u64("library_pin", "epoch")
	f.eq("library_pin", "server", server)
	pinKeyInfo := frame([]byte("yank-sync/1/library-pin-key"))
	f.eq("library_pin", "pinKeyInfo", pinKeyInfo)
	pinKey := expand(secret, pinKeyInfo, 32)
	f.eq("library_pin", "pinKey", pinKey)
	macInput := frame([]byte("yank-sync/1/library-pin"), server, libraryID, inviteID, u64be(epoch1), memberID, record, r1)
	f.eq("library_pin", "macInput", macInput)
	mac := hmac.New(sha256.New, pinKey)
	mac.Write(macInput)
	tag := mac.Sum(nil)
	f.eq("library_pin", "tag", tag)
	link := "yank://library/" + pctSegment(string(server)) + "/" + hex.EncodeToString(inviteID) + "#" +
		hex.EncodeToString(libraryID) + "." + strconv.FormatUint(epoch1, 10) + "." +
		base64.RawURLEncoding.EncodeToString(r1) + "." +
		base64.RawURLEncoding.EncodeToString(libraryKey) + "." +
		base64.RawURLEncoding.EncodeToString(secret) + "." +
		base64.RawURLEncoding.EncodeToString(ownerPub)
	f.eqStr("library_pin", "link", link)

	epoch2 := f.u64("library_rotation", "epoch")
	attempt := f.hex("library_rotation", "attemptNonce")
	type survivor struct {
		id   []byte
		hash []byte
	}
	pairs := []survivor{
		{append([]byte(nil), memberID...), append([]byte(nil), recordHash...)},
		{append([]byte(nil), ownerAccountID...), make([]byte, 32)},
	}
	sort.Slice(pairs, func(i, j int) bool { return bytes.Compare(pairs[i].id, pairs[j].id) < 0 })
	var survivors []byte
	for _, p := range pairs {
		survivors = append(survivors, p.id...)
		survivors = append(survivors, p.hash...)
	}
	f.eq("library_rotation", "survivors", survivors)
	rotationInput := frame([]byte("yank-sync/1/library-rotation"), libraryID, u64be(epoch2), r1, attempt, survivors)
	f.eq("library_rotation", "rotationInput", rotationInput)
	rotation := sha(rotationInput)
	f.eq("library_rotation", "r", rotation)

	newKey := f.hex("library_key", "newKey")
	js := []byte(`{"v":2,"key":"` + base64.RawURLEncoding.EncodeToString(newKey) + `","epoch":` + strconv.FormatUint(epoch2, 10) + `}`)
	f.eqStr("library_key", "json", string(js))
	padded := padJSON(js)
	f.eq("library_key", "padded", padded)
	f.eq("library_key", "plaintext", padded)
	info := frame([]byte("yank-sync/1/library-key"), server, libraryID, u64be(epoch2), rotation, r1, memberID)
	f.eq("library_key", "info", info)
	f.eq("library_key", "aad", nil)
	f.eq("library_key", "mode", []byte{hpkeModeAuth})
	f.eq("library_key", "kemSuiteID", kemSuiteID)
	f.eq("library_key", "hpkeSuiteID", hpkeSuiteID)
	skE := f.hex("library_key", "ephemeralPrivateKey")
	enc, dhE, dhS, kemContext, eae, shared, ct, sealed, ks := authSeal(skE, ownerScalar, memberPub, info, padded)
	f.eq("library_key", "enc", enc)
	f.eq("library_key", "ephemeralDH", dhE)
	f.eq("library_key", "senderDH", dhS)
	f.eq("library_key", "kemContext", kemContext)
	f.eq("library_key", "eaePRK", eae)
	f.eq("library_key", "sharedSecret", shared)
	f.eq("library_key", "pskIDHash", ks.pskIDHash)
	f.eq("library_key", "infoHash", ks.infoHash)
	f.eq("library_key", "keyScheduleContext", ks.context)
	f.eq("library_key", "secret", ks.secret)
	f.eq("library_key", "key", ks.key)
	f.eq("library_key", "baseNonce", ks.baseNonce)
	f.eq("library_key", "ciphertext", ct)
	f.eq("library_key", "sealed", sealed)
	got, err := authOpen(memberScalar, ownerPub, enc, ct, info)
	if err != nil || !bytes.Equal(got, padded) {
		t.Errorf("library_key box did not open: %v", err)
		return
	}
	plain, ok := unpadJSON(got)
	if !ok || !bytes.Equal(plain, js) {
		t.Errorf("library_key unpadJSON ok=%v", ok)
		return
	}
	var keyBody struct {
		V     int    `json:"v"`
		Key   string `json:"key"`
		Epoch uint64 `json:"epoch"`
	}
	if json.Unmarshal(plain, &keyBody) != nil || keyBody.V != 2 || keyBody.Epoch != epoch2 {
		t.Errorf("library_key plaintext v=%d epoch=%d", keyBody.V, keyBody.Epoch)
		return
	}
	rawKey, keyErr := base64.RawURLEncoding.DecodeString(keyBody.Key)
	if keyErr != nil || len(rawKey) != 32 || !bytes.Equal(rawKey, newKey) {
		t.Errorf("library_key key length %d", len(rawKey))
	}
	wrongSender := append([]byte(nil), ownerPub...)
	wrongSender[len(wrongSender)-1] ^= 0xff
	if _, openErr := authOpen(memberScalar, wrongSender, enc, ct, info); openErr == nil {
		t.Errorf("library_key opened for a different sender")
	}

	actInfo := frame([]byte("yank-sync/1/library-activate"), server, libraryID, u64be(epoch2), rotation, r1, memberID)
	f.eq("library_activation", "info", actInfo)
	f.eq("library_activation", "aad", nil)
	f.eq("library_activation", "plaintext", nil)
	f.eq("library_activation", "mode", []byte{hpkeModeAuth})
	f.eq("library_activation", "kemSuiteID", kemSuiteID)
	f.eq("library_activation", "hpkeSuiteID", hpkeSuiteID)
	skA := f.hex("library_activation", "ephemeralPrivateKey")
	aEnc, aDhE, aDhS, aKem, aEae, aShared, aCt, aSealed, aKS := authSeal(skA, ownerScalar, memberPub, actInfo, nil)
	f.eq("library_activation", "enc", aEnc)
	f.eq("library_activation", "ephemeralDH", aDhE)
	f.eq("library_activation", "senderDH", aDhS)
	f.eq("library_activation", "kemContext", aKem)
	f.eq("library_activation", "eaePRK", aEae)
	f.eq("library_activation", "sharedSecret", aShared)
	f.eq("library_activation", "pskIDHash", aKS.pskIDHash)
	f.eq("library_activation", "infoHash", aKS.infoHash)
	f.eq("library_activation", "keyScheduleContext", aKS.context)
	f.eq("library_activation", "secret", aKS.secret)
	f.eq("library_activation", "key", aKS.key)
	f.eq("library_activation", "baseNonce", aKS.baseNonce)
	f.eq("library_activation", "ciphertext", aCt)
	f.eq("library_activation", "sealed", aSealed)
	if got, err := authOpen(memberScalar, ownerPub, aEnc, aCt, actInfo); err != nil || len(got) != 0 {
		t.Errorf("library_activation did not open: %v", err)
	}

	checkLibrarySeal(t, f, "library_meta", "yank-sync/1/library-meta", "yank-sync/1/library-meta-aad", libraryKey, libraryID, epoch1, nil)
	checkLibrarySeal(t, f, "library_snippet", "yank-sync/1/library-snippet", "yank-sync/1/library-snippet-aad", libraryKey, libraryID, epoch1, f.hex("library_snippet", "snippetID"))
}

// checkLibrarySeal checks one format-2 AES-GCM object. extra is the snippet id, or nil for metadata.
func checkLibrarySeal(t *testing.T, f *fixture, section, label, aadLabel string, keyMaterial, libraryID []byte, epoch uint64, extra []byte) {
	t.Helper()
	salt := f.hex(section, "writeSalt")
	js := []byte(f.str(section, "json"))
	fields := [][]byte{[]byte(label), libraryID, u64be(epoch)}
	aadFields := [][]byte{[]byte(aadLabel), u64be(2), libraryID, u64be(epoch)}
	if extra != nil {
		fields = append(fields, extra)
		aadFields = append(aadFields, extra)
	}
	aadFields = append(aadFields, salt)
	info := frame(fields...)
	aad := frame(aadFields...)
	f.eq(section, "info", info)
	f.eq(section, "aad", aad)
	prk := extract(salt, keyMaterial)
	f.eq(section, "prk", prk)
	okm := expand(prk, info, 44)
	f.eq(section, "okm", okm)
	f.eq(section, "key", okm[:32])
	f.eq(section, "nonce", okm[32:])
	padded := padJSON(js)
	f.eq(section, "padded", padded)
	ct := cat([]byte{0x02}, gcmSeal(okm[:32], okm[32:], padded, aad))
	f.eq(section, "ciphertext", ct)
	opened, err := gcmOpen(okm[:32], okm[32:], ct[1:], aad)
	if err != nil {
		t.Errorf("%s did not open: %v", section, err)
		return
	}
	if got, ok := unpadJSON(opened); !ok || !bytes.Equal(got, js) {
		t.Errorf("%s unpadJSON ok=%v", section, ok)
	}
}
