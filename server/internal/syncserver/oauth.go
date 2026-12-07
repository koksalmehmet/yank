// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"errors"
	"hash"
	"mime"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

const (
	authorityChallengeTTL  = 60 * time.Second
	maxAuthorityChallenges = 65_536
	authorityGrantType     = "urn:yank:params:oauth:grant-type:authority"
	refreshGrantType       = "refresh_token"
)

type authorityChallenge struct {
	account string
	scalar  []byte
	dummy   bool
	expires time.Time
}

type authorityStore struct {
	mu    sync.Mutex
	items map[string]authorityChallenge
}

func newAuthorityStore() *authorityStore {
	return &authorityStore{items: make(map[string]authorityChallenge)}
}

func (s *authorityStore) sweep(now time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweepLocked(now)
}

func (s *authorityStore) sweepLocked(now time.Time) {
	for id, item := range s.items {
		if !now.Before(item.expires) {
			clear(item.scalar)
			delete(s.items, id)
		}
	}
}

func (s *authorityStore) put(id string, item authorityChallenge, now time.Time) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweepLocked(now)
	if len(s.items) >= maxAuthorityChallenges {
		clear(item.scalar)
		return false
	}
	s.items[id] = item
	return true
}

func (s *authorityStore) peek(id string, now time.Time) (authorityChallenge, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweepLocked(now)
	item, ok := s.items[id]
	if !ok {
		return authorityChallenge{}, false
	}
	scalar := make([]byte, len(item.scalar))
	copy(scalar, item.scalar)
	item.scalar = scalar
	return item, true
}

func (s *authorityStore) consume(id string, now time.Time) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	item, ok := s.items[id]
	if !ok || !now.Before(item.expires) {
		return false
	}
	clear(item.scalar)
	delete(s.items, id)
	return true
}

func dummyAuthorityKey() ([]byte, error) {
	priv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	return append([]byte(nil), priv.PublicKey().Bytes()...), nil
}

func randomToken(n int) (string, error) {
	raw := make([]byte, n)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	text := binaryEncoding.EncodeToString(raw)
	clear(raw)
	return text, nil
}

func formContentType(w http.ResponseWriter, r *http.Request) bool {
	media, params, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || media != "application/x-www-form-urlencoded" {
		fail(w, http.StatusBadRequest, "bad-request")
		return false
	}
	if len(params) > 1 {
		fail(w, http.StatusBadRequest, "bad-request")
		return false
	}
	if charset, ok := params["charset"]; ok && !strings.EqualFold(charset, "utf-8") {
		fail(w, http.StatusBadRequest, "bad-request")
		return false
	}
	if len(params) == 1 {
		if _, ok := params["charset"]; !ok {
			fail(w, http.StatusBadRequest, "bad-request")
			return false
		}
	}
	return true
}

func parseForm(body []byte) (map[string]string, bool) {
	if len(body) == 0 {
		return nil, false
	}
	fields := make(map[string]string)
	for _, part := range strings.Split(string(body), "&") {
		if part == "" {
			return nil, false
		}
		key, value, ok := strings.Cut(part, "=")
		if !ok || key == "" {
			return nil, false
		}
		decodedKey, err := url.QueryUnescape(key)
		if err != nil {
			return nil, false
		}
		decodedValue, err := url.QueryUnescape(value)
		if err != nil || decodedKey == "" {
			return nil, false
		}
		if _, exists := fields[decodedKey]; exists {
			return nil, false
		}
		fields[decodedKey] = decodedValue
	}
	return fields, true
}

func exactFields(fields map[string]string, keys ...string) bool {
	if len(fields) != len(keys) {
		return false
	}
	for _, key := range keys {
		if _, ok := fields[key]; !ok {
			return false
		}
	}
	return true
}

func (s *Server) readForm(w http.ResponseWriter, r *http.Request) (map[string]string, bool) {
	if !formContentType(w, r) {
		return nil, false
	}
	body, ok := readBody(w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return nil, false
	}
	fields, ok := parseForm(body)
	if !ok {
		fail(w, http.StatusBadRequest, "bad-request")
		return nil, false
	}
	return fields, true
}

func (s *Server) rejectSignIn(w http.ResponseWriter, r *http.Request) {
	if delay := s.limits.signIns.take(s.limits.address(r), s.now()); delay > 0 {
		slowDown(w, delay)
		return
	}
	fail(w, http.StatusBadRequest, "invalid_grant")
}

func (s *Server) allowAuthorityOIDC(w http.ResponseWriter, r *http.Request, accountID string, thumb [32]byte, holds bool) bool {
	if s.oidc == nil {
		return true
	}
	if hasOrigin(r) {
		if holds {
			return s.allowOIDC(w, r, oidcNeedPromotion, accountID, thumb)
		}
		return s.allowOIDC(w, r, oidcNeedUnbound, accountID, thumb)
	}
	if !s.cfg.OIDCGateApps {
		return true
	}
	return s.allowOIDC(w, r, oidcNeedNativeUnbound, accountID, thumb)
}

func (s *Server) bindAuthorityOIDC(w http.ResponseWriter, r *http.Request, accountID string, thumb [32]byte, holds bool) (fresh bool, ok bool) {
	if s.oidc == nil || (!hasOrigin(r) && !s.cfg.OIDCGateApps) {
		return false, true
	}
	need := oidcNeedNativeUnbound
	if hasOrigin(r) {
		need = oidcNeedUnbound
		if holds {
			need = oidcNeedPromotion
		}
	}
	return s.claimOIDC(w, r, need, accountID, thumb)
}

func (s *Server) oauthChallenge(w http.ResponseWriter, r *http.Request) {
	proof, ok := s.acceptDPoP(w, r, "", true, false)
	if !ok {
		return
	}
	fields, ok := s.readForm(w, r)
	if !ok {
		return
	}
	if !exactFields(fields, "account") || !validID(fields["account"]) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	accountID := fields["account"]
	holds := false
	if a := s.store.get(accountID); a != nil {
		a.mu.Lock()
		moved := !a.state.MovedAt.IsZero()
		successor := a.state.Successor
		holds = a.liveGrantForThumb(proof.thumb, s.now())
		a.mu.Unlock()
		if moved {
			respond(w, http.StatusGone, movedResponse{Error: "moved", Successor: successor})
			return
		}
	}
	if !s.allowAuthorityOIDC(w, r, accountID, proof.thumb, holds) {
		return
	}
	if delay := s.limits.signIns.take(s.limits.address(r), s.now()); delay > 0 {
		slowDown(w, delay)
		return
	}
	priv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		fail(w, http.StatusInternalServerError, "internal")
		return
	}
	challengeID, err := randomToken(16)
	if err != nil {
		fail(w, http.StatusInternalServerError, "internal")
		return
	}
	now := s.now()
	scalar := append([]byte(nil), priv.Bytes()...)
	dummy := true
	if a := s.store.get(accountID); a != nil {
		a.mu.Lock()
		if !a.state.MovedAt.IsZero() {
			successor := a.state.Successor
			a.mu.Unlock()
			clear(scalar)
			respond(w, http.StatusGone, movedResponse{Error: "moved", Successor: successor})
			return
		}
		dummy = false
		a.mu.Unlock()
	}
	item := authorityChallenge{account: accountID, scalar: scalar, dummy: dummy, expires: now.Add(authorityChallengeTTL)}
	if !s.challenges.put(challengeID, item, now) {
		slowDown(w, time.Minute)
		return
	}
	respond(w, http.StatusOK, struct {
		ChallengeID string `json:"challengeId"`
		ServerKey   string `json:"serverKey"`
		ExpiresAt   int64  `json:"expiresAt"`
	}{
		ChallengeID: challengeID,
		ServerKey:   binaryEncoding.EncodeToString(priv.PublicKey().Bytes()),
		ExpiresAt:   item.expires.Unix(),
	})
}

func authorityProof(scalar, authorityPub, accountID, challengeID, jkt []byte, serverAddress string) ([]byte, error) {
	priv, err := ecdh.X25519().NewPrivateKey(scalar)
	if err != nil {
		return nil, err
	}
	pub, err := ecdh.X25519().NewPublicKey(authorityPub)
	if err != nil {
		return nil, err
	}
	shared, err := priv.ECDH(pub)
	if err != nil || allZero(shared) {
		if shared != nil {
			clear(shared)
		}
		return nil, errors.New("unusable shared secret")
	}
	defer clear(shared)
	prk, err := hkdf.Extract[hash.Hash](sha256.New, shared, []byte("yank-sync/1/authority-proof"))
	if err != nil {
		return nil, err
	}
	keyInfo := frame([]byte("yank-sync/1/authority-proof-key"))
	key, err := hkdf.Expand[hash.Hash](sha256.New, prk, string(keyInfo), 32)
	if err != nil {
		return nil, err
	}
	defer clear(key)
	mac := hmac.New(sha256.New, key)
	mac.Write(frame([]byte("yank-sync/1/authority-proof"), accountID, challengeID, jkt, []byte(serverAddress)))
	return mac.Sum(nil), nil
}

func allZero(b []byte) bool {
	var n byte
	for _, c := range b {
		n |= c
	}
	return len(b) == 0 || n == 0
}

func (s *Server) oauthToken(w http.ResponseWriter, r *http.Request) {
	fields, preliminary := s.tokenFields(w, r)
	if fields == nil {
		return
	}
	switch fields["grant_type"] {
	case authorityGrantType:
		keys := []string{"grant_type", "challenge_id", "proof", "name", "kind"}
		if _, recovery := fields["recovery"]; recovery {
			keys = append(keys, "recovery")
		}
		if !exactFields(fields, keys...) || (fields["recovery"] != "" && fields["recovery"] != "1") {
			fail(w, http.StatusBadRequest, "bad-request")
			return
		}
		s.authorityToken(w, r, fields, preliminary)
	case refreshGrantType:
		if !exactFields(fields, "grant_type", "refresh_token") {
			fail(w, http.StatusBadRequest, "bad-request")
			return
		}
		s.refreshToken(w, r, fields, preliminary)
	default:
		fail(w, http.StatusBadRequest, "bad-request")
	}
}

func (s *Server) tokenFields(w http.ResponseWriter, r *http.Request) (map[string]string, dpopProof) {
	proof, ok := s.acceptDPoP(w, r, "", true, false)
	if !ok {
		return nil, dpopProof{}
	}
	fields, ok := s.readForm(w, r)
	if !ok {
		return nil, dpopProof{}
	}
	return fields, proof
}

func (s *Server) authorityToken(w http.ResponseWriter, r *http.Request, fields map[string]string, proof dpopProof) {
	challengeRaw, challengeOK := decodeFixed(fields["challenge_id"], 16)
	proofRaw, proofOK := decodeFixed(fields["proof"], 32)
	if !challengeOK || !proofOK || !validName(fields["name"]) || (fields["kind"] != kindApp && fields["kind"] != kindBrowser) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	item, ok := s.challenges.peek(fields["challenge_id"], s.now())
	if !ok {
		s.rejectSignIn(w, r)
		return
	}
	defer clear(item.scalar)
	accountRaw, accountOK := decodeID(item.account)
	if !accountOK {
		s.rejectSignIn(w, r)
		return
	}
	// A recovery sign-in is proven with the recovery key's public half instead of the authority key.
	recoverySignIn := fields["recovery"] == "1"
	authorityKey := append([]byte(nil), s.dummyKey...)
	var account *account
	if !item.dummy {
		account = s.store.get(item.account)
		if account != nil {
			account.mu.Lock()
			switch {
			case recoverySignIn:
				if account.state.Recovery != nil {
					authorityKey = append([]byte(nil), account.state.Recovery.Key...)
				}
			case len(account.state.AuthorityKey) == x25519KeySize:
				authorityKey = append([]byte(nil), account.state.AuthorityKey...)
			}
			account.mu.Unlock()
		}
	}
	expected, err := authorityProof(item.scalar, authorityKey, accountRaw, challengeRaw, proof.thumb[:], s.publicAddress)
	clear(authorityKey)
	if err != nil || len(expected) != len(proofRaw) || subtle.ConstantTimeCompare(expected, proofRaw) != 1 {
		clear(expected)
		s.rejectSignIn(w, r)
		return
	}
	clear(expected)
	if item.dummy || account == nil {
		s.challenges.consume(fields["challenge_id"], s.now())
		s.rejectSignIn(w, r)
		return
	}
	if fields["kind"] != requestKind(r) {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	account.mu.Lock()
	moved := !account.state.MovedAt.IsZero()
	successor := account.state.Successor
	holds := account.liveGrantForThumb(proof.thumb, s.now())
	account.mu.Unlock()
	if moved {
		s.challenges.consume(fields["challenge_id"], s.now())
		respond(w, http.StatusGone, movedResponse{Error: "moved", Successor: successor})
		return
	}
	if !s.allowAuthorityOIDC(w, r, account.id, proof.thumb, holds) {
		return
	}
	account.mu.Lock()
	if !account.state.MovedAt.IsZero() {
		successor = account.state.Successor
		account.mu.Unlock()
		s.challenges.consume(fields["challenge_id"], s.now())
		respond(w, http.StatusGone, movedResponse{Error: "moved", Successor: successor})
		return
	}
	if s.now().Before(account.state.FrozenUntil) {
		account.mu.Unlock()
		fail(w, http.StatusLocked, "frozen")
		return
	}
	if recoverySignIn && !account.deviceApproved(proof.thumb) {
		if err := account.approveLocked(proof.thumb, approval{Name: fields["name"], Kind: fields["kind"]}, s.now()); err != nil {
			account.mu.Unlock()
			if errors.Is(err, errFull) {
				slowDown(w, time.Minute)
				return
			}
			storeError(w, err)
			return
		}
	}
	if !account.deviceApproved(proof.thumb) {
		account.mu.Unlock()
		s.challenges.consume(fields["challenge_id"], s.now())
		fail(w, http.StatusForbidden, "device-not-approved")
		return
	}
	if account.liveGrantCount(s.now(), proof.thumb) >= maxGrants {
		account.mu.Unlock()
		slowDown(w, time.Minute)
		return
	}
	fresh, bound := s.bindAuthorityOIDC(w, r, account.id, proof.thumb, account.liveGrantForThumb(proof.thumb, s.now()))
	if !bound {
		account.mu.Unlock()
		return
	}
	if !s.challenges.consume(fields["challenge_id"], s.now()) {
		if fresh {
			s.releaseOIDC(r)
		}
		account.mu.Unlock()
		s.rejectSignIn(w, r)
		return
	}
	issued, err := account.issueGrantLocked(s.store, fields["name"], fields["kind"], scopeAccount, "", proof.thumb, s.now(), true)
	if err != nil {
		if fresh {
			s.releaseOIDC(r)
		}
		account.mu.Unlock()
		if errors.Is(err, errFull) {
			slowDown(w, time.Minute)
			return
		}
		storeError(w, err)
		return
	}
	if fresh {
		s.finishFreshOIDC(r, account.id, proof.thumb)
	}
	account.mu.Unlock()
	respond(w, http.StatusOK, issued)
}

func (s *Server) refreshToken(w http.ResponseWriter, r *http.Request, fields map[string]string, proof dpopProof) {
	raw, ok := decodeFixed(fields["refresh_token"], 32)
	if !ok {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	sum := sha256.Sum256(raw)
	clear(raw)
	loc, found := s.store.findRefresh(sum)
	account := s.store.get(loc.account)
	if !found || account == nil {
		fail(w, http.StatusBadRequest, "invalid_grant")
		return
	}
	now := s.now()
	account.mu.Lock()
	entry, exists := account.grantByID(loc.id)
	if !exists || subtle.ConstantTimeCompare(entry.refresh[:], sum[:]) != 1 {
		account.mu.Unlock()
		fail(w, http.StatusBadRequest, "invalid_grant")
		return
	}
	if subtle.ConstantTimeCompare(entry.thumb[:], proof.thumb[:]) != 1 {
		account.mu.Unlock()
		failDPoP(w, false)
		return
	}
	if entry.kind != requestKind(r) {
		account.mu.Unlock()
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if entry.ended || !account.state.MovedAt.IsZero() {
		successor := account.state.Successor
		account.mu.Unlock()
		respond(w, http.StatusGone, movedResponse{Error: "moved", Successor: successor})
		return
	}
	if err := account.check(now, false); err != nil {
		account.mu.Unlock()
		storeError(w, err)
		return
	}
	if !now.Before(entry.lastUsed.Add(refreshLifetime)) {
		account.mu.Unlock()
		fail(w, http.StatusBadRequest, "invalid_grant")
		return
	}
	account.mu.Unlock()
	if delay := s.limits.account(account.id, s.now()); delay > 0 {
		slowDown(w, delay)
		return
	}
	account.mu.Lock()
	entry, exists = account.grantByID(loc.id)
	if !exists || subtle.ConstantTimeCompare(entry.refresh[:], sum[:]) != 1 {
		account.mu.Unlock()
		fail(w, http.StatusBadRequest, "invalid_grant")
		return
	}
	if entry.kind != requestKind(r) {
		account.mu.Unlock()
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if entry.ended || !account.state.MovedAt.IsZero() {
		successor := account.state.Successor
		account.mu.Unlock()
		respond(w, http.StatusGone, movedResponse{Error: "moved", Successor: successor})
		return
	}
	if err := account.check(s.now(), false); err != nil {
		account.mu.Unlock()
		storeError(w, err)
		return
	}
	secret, err := account.issueAccessLocked(s.store, entry, s.now())
	grantID := entry.id
	account.mu.Unlock()
	if err != nil {
		storeError(w, err)
		return
	}
	respond(w, http.StatusOK, tokenResponse{
		AccessToken: secret, TokenType: "DPoP", ExpiresIn: int(accessLifetime / time.Second), GrantID: grantID,
	})
}
