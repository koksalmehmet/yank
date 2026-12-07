// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	jose "github.com/go-jose/go-jose/v4"
)

const (
	dpopSkew             = 5 * time.Minute
	dpopHeaderLimit      = 8 << 10
	maxJTIChars          = 64
	minJTIBytes          = 16
	nonceLifetime        = 60 * time.Second
	maxNonces            = 65_536
	maxProofReplays      = 65_536
	accessLifetime       = 10 * time.Minute
	refreshLifetime      = 60 * 24 * time.Hour
	lastSeenInterval     = time.Hour
	wwwAuthenticateToken = `DPoP error="invalid_token", algs="ES256"`
	wwwAuthenticateProof = `DPoP error="invalid_dpop_proof", algs="ES256"`
)

type dpopStatus int

const (
	dpopOK dpopStatus = iota
	dpopInvalid
	dpopNonce
)

type dpopProof struct {
	thumb [32]byte
	iat   int64
}

type proofReplay struct {
	mu    sync.Mutex
	until map[[32]byte]time.Time
}

func newProofReplay() *proofReplay {
	return &proofReplay{until: make(map[[32]byte]time.Time)}
}

func (p *proofReplay) sweep(now time.Time) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.sweepLocked(now)
}

func (p *proofReplay) sweepLocked(now time.Time) {
	for key, until := range p.until {
		if !now.Before(until) {
			delete(p.until, key)
		}
	}
}

func (p *proofReplay) reserve(sum [32]byte, until, now time.Time) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.sweepLocked(now)
	if exp, ok := p.until[sum]; ok && now.Before(exp) {
		return false
	}
	if len(p.until) >= maxProofReplays {
		return false
	}
	p.until[sum] = until
	return true
}

type nonceStore struct {
	mu    sync.Mutex
	items map[string]time.Time
}

func newNonceStore() *nonceStore {
	return &nonceStore{items: make(map[string]time.Time)}
}

func (n *nonceStore) sweep(now time.Time) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.sweepLocked(now)
}

func (n *nonceStore) sweepLocked(now time.Time) {
	for value, exp := range n.items {
		if !now.Before(exp) {
			delete(n.items, value)
		}
	}
}

func (n *nonceStore) issue(now time.Time) (string, error) {
	value, _, err := newSecret()
	if err != nil {
		return "", err
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	n.sweepLocked(now)
	if len(n.items) >= maxNonces {
		return "", errFull
	}
	n.items[value] = now.Add(nonceLifetime)
	return value, nil
}

func (n *nonceStore) accept(value string, now time.Time) bool {
	raw, ok := decodeFixed(value, 32)
	if !ok {
		return false
	}
	canonical := binaryEncoding.EncodeToString(raw)
	if subtle.ConstantTimeCompare([]byte(canonical), []byte(value)) != 1 {
		return false
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	exp, ok := n.items[canonical]
	return ok && now.Before(exp)
}

type nonceWriter struct {
	http.ResponseWriter
	issue func()
	done  bool
}

func (w *nonceWriter) WriteHeader(status int) {
	if !w.done {
		w.issue()
		w.done = true
	}
	w.ResponseWriter.WriteHeader(status)
}

func (w *nonceWriter) Write(data []byte) (int, error) {
	w.WriteHeader(http.StatusOK)
	return w.ResponseWriter.Write(data)
}

func (w *nonceWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }

func (s *Server) acceptDPoP(w http.ResponseWriter, r *http.Request, accessToken string, nonceRequired, resource bool) (dpopProof, bool) {
	proof, status := s.verifyDPoP(r, accessToken, nonceRequired)
	switch status {
	case dpopOK:
		return proof, true
	case dpopNonce:
		fail(w, http.StatusBadRequest, "use_dpop_nonce")
		return dpopProof{}, false
	default:
		failDPoP(w, resource)
		return dpopProof{}, false
	}
}

func (s *Server) nonceRoute(w http.ResponseWriter, r *http.Request, fn func(http.ResponseWriter, *http.Request)) {
	w.Header().Set("Cache-Control", "no-store")
	if delay := s.limits.nonces.take(s.limits.address(r), s.now()); delay > 0 {
		slowDown(w, delay)
		return
	}
	wrapped := &nonceWriter{ResponseWriter: w, issue: func() {
		nonce, err := s.nonces.issue(s.now())
		if err == nil {
			w.Header().Set("DPoP-Nonce", nonce)
		}
	}}
	fn(wrapped, r)
}

func failDPoP(w http.ResponseWriter, resource bool) {
	if resource {
		w.Header().Set("WWW-Authenticate", wwwAuthenticateProof)
		fail(w, http.StatusUnauthorized, "invalid_dpop_proof")
		return
	}
	fail(w, http.StatusBadRequest, "invalid_dpop_proof")
}

func failAccessToken(w http.ResponseWriter) {
	w.Header().Set("WWW-Authenticate", wwwAuthenticateToken)
	fail(w, http.StatusUnauthorized, "unauthorized")
}

func (s *Server) verifyDPoP(r *http.Request, accessToken string, nonceRequired bool) (dpopProof, dpopStatus) {
	if s.publicAddress == "" {
		return dpopProof{}, dpopInvalid
	}
	values := r.Header.Values("DPoP")
	if len(values) != 1 || len(values[0]) == 0 || len(values[0]) > dpopHeaderLimit {
		return dpopProof{}, dpopInvalid
	}
	compact := values[0]
	parsed, err := jose.ParseSigned(compact, []jose.SignatureAlgorithm{jose.ES256})
	if err != nil || len(parsed.Signatures) != 1 {
		return dpopProof{}, dpopInvalid
	}
	headerJSON, ok := protectedHeader(compact)
	if !ok {
		return dpopProof{}, dpopInvalid
	}
	var protected struct {
		Typ string `json:"typ"`
		Alg string `json:"alg"`
		JWK struct {
			Crv string `json:"crv"`
			Kty string `json:"kty"`
			X   string `json:"x"`
			Y   string `json:"y"`
		} `json:"jwk"`
	}
	dec := json.NewDecoder(bytes.NewReader(headerJSON))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&protected); err != nil || dec.More() {
		return dpopProof{}, dpopInvalid
	}
	if protected.Typ != "dpop+jwt" || protected.Alg != "ES256" || protected.JWK.Kty != "EC" || protected.JWK.Crv != "P-256" {
		return dpopProof{}, dpopInvalid
	}
	x, xOK := decodeFixed(protected.JWK.X, 32)
	y, yOK := decodeFixed(protected.JWK.Y, 32)
	if !xOK || !yOK {
		return dpopProof{}, dpopInvalid
	}
	pub := &ecdsa.PublicKey{Curve: elliptic.P256(), X: new(big.Int).SetBytes(x), Y: new(big.Int).SetBytes(y)}
	if !pub.Curve.IsOnCurve(pub.X, pub.Y) {
		return dpopProof{}, dpopInvalid
	}
	jwk := jose.JSONWebKey{Key: pub}
	if !jwk.IsPublic() || !jwk.Valid() {
		return dpopProof{}, dpopInvalid
	}
	payload, err := parsed.Verify(pub)
	if err != nil {
		return dpopProof{}, dpopInvalid
	}
	var claims struct {
		JTI   string          `json:"jti"`
		HTM   string          `json:"htm"`
		HTU   string          `json:"htu"`
		IAT   json.RawMessage `json:"iat"`
		ATH   *string         `json:"ath"`
		Nonce *string         `json:"nonce"`
	}
	if err := json.Unmarshal(payload, &claims); err != nil || !validJTI(claims.JTI) || claims.HTM != r.Method {
		return dpopProof{}, dpopInvalid
	}
	rawPath, ok := requestRawPath(r)
	if !ok || claims.HTU != s.publicAddress+rawPath {
		return dpopProof{}, dpopInvalid
	}
	iat, ok := parseIAT(claims.IAT)
	if !ok {
		return dpopProof{}, dpopInvalid
	}
	issued := time.Unix(iat, 0)
	now := s.now()
	if issued.Before(s.started) || now.Sub(issued) > dpopSkew || issued.Sub(now) > dpopSkew {
		return dpopProof{}, dpopInvalid
	}
	thumb := jwkThumbprint(protected.JWK.X, protected.JWK.Y)
	if accessToken != "" {
		if claims.ATH == nil || !athMatches(*claims.ATH, accessToken) {
			return dpopProof{}, dpopInvalid
		}
	}
	if nonceRequired && (claims.Nonce == nil || !s.nonces.accept(*claims.Nonce, now)) {
		return dpopProof{thumb: thumb, iat: iat}, dpopNonce
	}
	sum := sha256.Sum256(frame(thumb[:], []byte(claims.JTI)))
	if !s.proofs.reserve(sum, issued.Add(dpopSkew), now) {
		return dpopProof{}, dpopInvalid
	}
	return dpopProof{thumb: thumb, iat: iat}, dpopOK
}

func protectedHeader(compact string) ([]byte, bool) {
	encoded, _, ok := strings.Cut(compact, ".")
	if !ok || encoded == "" {
		return nil, false
	}
	raw, err := binaryEncoding.DecodeString(encoded)
	return raw, err == nil && len(raw) > 0
}

func validJTI(jti string) bool {
	if len(jti) == 0 || len(jti) > maxJTIChars {
		return false
	}
	raw, ok := decodeFixed(jti, 0)
	return ok && len(raw) >= minJTIBytes
}

func parseIAT(raw json.RawMessage) (int64, bool) {
	if len(raw) == 0 || raw[0] == '-' || raw[0] == '"' || raw[0] == 'n' {
		return 0, false
	}
	var value int64
	if err := json.Unmarshal(raw, &value); err != nil || value < 0 {
		return 0, false
	}
	encoded, err := json.Marshal(value)
	return value, err == nil && bytes.Equal(encoded, bytes.TrimSpace(raw))
}

func athMatches(ath, token string) bool {
	sum := sha256.Sum256([]byte(token))
	want := binaryEncoding.EncodeToString(sum[:])
	return len(ath) == len(want) && subtle.ConstantTimeCompare([]byte(ath), []byte(want)) == 1
}

func jwkThumbprint(x, y string) [32]byte {
	payload := `{"crv":"P-256","kty":"EC","x":"` + x + `","y":"` + y + `"}`
	return sha256.Sum256([]byte(payload))
}

func decodeFixed(text string, size int) ([]byte, bool) {
	raw, ok := decodeBinary(text)
	if !ok || (size > 0 && len(raw) != size) || binaryEncoding.EncodeToString(raw) != text {
		return nil, false
	}
	return raw, true
}

func requestRawPath(r *http.Request) (string, bool) {
	raw := r.URL.EscapedPath()
	if raw == "" || raw[0] != '/' || strings.Contains(raw, "%") {
		return "", false
	}
	parts := strings.Split(raw, "/")
	for i := 1; i < len(parts); i++ {
		if parts[i] == "" || parts[i] == "." || parts[i] == ".." {
			return "", false
		}
	}
	return raw, true
}

func dpopAuthorization(r *http.Request) (string, bool) {
	values := r.Header.Values("Authorization")
	if len(values) != 1 {
		return "", false
	}
	scheme, token, ok := strings.Cut(values[0], " ")
	if !ok || !strings.EqualFold(scheme, "DPoP") || strings.Contains(token, " ") {
		return "", false
	}
	if _, ok := decodeFixed(token, 32); !ok {
		return "", false
	}
	return token, true
}

func configuredPublicAddress(cfg Config) (string, error) {
	if strings.TrimSpace(cfg.PublicAddress) != "" {
		return canonicalizeServerAddress(cfg.PublicAddress)
	}
	host, port, err := net.SplitHostPort(cfg.Addr)
	if err != nil {
		return "", err
	}
	if wildcardHost(host) {
		return "", nil
	}
	scheme := "http"
	if cfg.TLSCertFile != "" {
		scheme = "https"
	}
	return formatServerAddress(scheme, host, port)
}

func canonicalizeServerAddress(raw string) (string, error) {
	parsed, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || parsed.Host == "" || (parsed.Scheme != "https" && parsed.Scheme != "http") ||
		parsed.User != nil || parsed.Path != "" || parsed.RawQuery != "" || parsed.Fragment != "" || parsed.Hostname() == "" {
		return "", errPublicAddress
	}
	port := parsed.Port()
	if port == "" {
		if parsed.Scheme == "https" {
			port = "443"
		} else {
			port = "80"
		}
	}
	return formatServerAddress(parsed.Scheme, parsed.Hostname(), port)
}

var errPublicAddress = errString("publicAddress must be a scheme, host and port without a path, query or fragment")

type errString string

func (e errString) Error() string { return string(e) }

func formatServerAddress(scheme, host, port string) (string, error) {
	scheme = strings.ToLower(scheme)
	if scheme != "https" && scheme != "http" {
		return "", errPublicAddress
	}
	number, err := strconv.ParseUint(port, 10, 16)
	if err != nil || number == 0 {
		return "", errPublicAddress
	}
	if addr, err := netip.ParseAddr(host); err == nil {
		if addr.Zone() != "" {
			return "", errPublicAddress
		}
		if addr.Is4() {
			host = addr.String()
		} else {
			host = formatIPv6(addr)
		}
	} else {
		host = strings.ToLower(host)
		if host == "" || strings.ContainsAny(host, " \t\r\n/\\#?@[]") {
			return "", errPublicAddress
		}
		for _, r := range host {
			if r > 127 {
				return "", errPublicAddress
			}
		}
	}
	return scheme + "://" + host + ":" + strconv.FormatUint(number, 10), nil
}

func formatIPv6(addr netip.Addr) string {
	raw := addr.As16()
	var groups [8]uint16
	for i := 0; i < 8; i++ {
		groups[i] = uint16(raw[2*i])<<8 | uint16(raw[2*i+1])
	}
	start, length := -1, 0
	for i := 0; i < 8; {
		if groups[i] != 0 {
			i++
			continue
		}
		j := i
		for j < 8 && groups[j] == 0 {
			j++
		}
		if j-i > length {
			start, length = i, j-i
		}
		i = j
	}
	if length < 2 {
		start, length = -1, 0
	}
	var b strings.Builder
	b.WriteByte('[')
	for i := 0; i < 8; {
		if i == start {
			b.WriteString("::")
			i += length
			continue
		}
		if b.Len() > 1 && b.String()[b.Len()-1] != ':' {
			b.WriteByte(':')
		}
		b.WriteString(strconv.FormatUint(uint64(groups[i]), 16))
		i++
	}
	b.WriteByte(']')
	return b.String()
}

func wildcardHost(host string) bool {
	if host == "" {
		return true
	}
	addr, err := netip.ParseAddr(host)
	return err == nil && addr.IsUnspecified()
}
