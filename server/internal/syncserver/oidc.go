// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"errors"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
)

const (
	oidcHeaderName             = "Yank-OIDC"
	oidcDiscoveryTimeout       = 15 * time.Second
	oidcVerifyTimeout          = 10 * time.Second
	oidcClockSkew              = time.Minute
	oidcChallengeTTL           = 10 * time.Minute
	oidcGrantTTL               = time.Hour
	maxOIDCTokenBytes          = 16 << 10
	maxOIDCChallenges          = 1024
	maxOIDCChallengesPerSource = 8
	maxOIDCGrants              = 4096
	maxOIDCSpentTokens         = 16_384
)

var errOIDCSetup = errors.New("OIDC setup failed")

type oidcAllowKind int

const (
	oidcAllowSubject oidcAllowKind = iota + 1
	oidcAllowEmail
)

type oidcAllowEntry struct {
	kind  oidcAllowKind
	value string
}

func parseOIDCAllowedEntry(raw string) (oidcAllowEntry, error) {
	trimmed := strings.TrimSpace(raw)
	if sub, ok := strings.CutPrefix(trimmed, "sub:"); ok {
		if sub == "" || strings.TrimSpace(sub) != sub {
			return oidcAllowEntry{}, errors.New("oidcAllowed 'sub:' entries must have a non-empty subject without surrounding spaces")
		}
		return oidcAllowEntry{kind: oidcAllowSubject, value: sub}, nil
	}
	if email, ok := strings.CutPrefix(trimmed, "email:"); ok {
		local, domain, found := strings.Cut(email, "@")
		if !found || local == "" || domain == "" || strings.Contains(domain, "@") || strings.ContainsAny(email, " \t\r\n") {
			return oidcAllowEntry{}, errors.New("oidcAllowed 'email:' entries must be valid email addresses")
		}
		return oidcAllowEntry{kind: oidcAllowEmail, value: email}, nil
	}
	return oidcAllowEntry{}, errors.New("oidcAllowed entries must use 'sub:<subject>' or 'email:<address>'")
}

func parseOIDCAllowList(entries []string) (oidcAllowKind, []string, error) {
	if len(entries) == 0 {
		return 0, nil, errors.New("oidcAllowed must contain at least one 'sub:<subject>' or 'email:<address>' entry when OIDC is enabled")
	}
	var kind oidcAllowKind
	values := make([]string, 0, len(entries))
	for _, raw := range entries {
		parsed, err := parseOIDCAllowedEntry(raw)
		if err != nil {
			return 0, nil, err
		}
		if kind == 0 {
			kind = parsed.kind
		} else if parsed.kind != kind {
			return 0, nil, errors.New("oidcAllowed entries must all use the same claim kind ('sub:' or 'email:')")
		}
		values = append(values, parsed.value)
	}
	return kind, values, nil
}

type oidcChallenge struct {
	nonce    string
	origin   string
	ownerKey string
	expires  time.Time
	native   bool
}

type oidcGrant struct {
	subject   string
	origin    string
	accountID string
	thumb     [32]byte
	bound     bool
	pending   bool
	native    bool
	expires   time.Time
}

type oidcNeed int

const (
	oidcNeedUnbound oidcNeed = iota
	oidcNeedPromotion
	oidcNeedBound
	oidcNeedNativeUnbound
)

type oidcGate struct {
	issuer     string
	clientID   string
	verifier   *oidc.IDTokenVerifier
	allowKind  oidcAllowKind
	allowed    []string
	mu         sync.Mutex
	challenges map[string]oidcChallenge
	grants     map[[32]byte]oidcGrant
	spent      map[[32]byte]time.Time
}

type oidcInfoResponse struct {
	Issuer   string `json:"issuer"`
	ClientID string `json:"clientId"`
}

func newOIDCGate(cfg Config, now func() time.Time) (*oidcGate, error) {
	if !cfg.OIDCEnabled() {
		return nil, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), oidcDiscoveryTimeout)
	defer cancel()
	provider, err := oidc.NewProvider(ctx, cfg.OIDCIssuer)
	if err != nil {
		return nil, errors.Join(errOIDCSetup, errors.New("cannot load OIDC discovery document"))
	}
	allowKind, allowed, err := parseOIDCAllowList(cfg.OIDCAllowed)
	if err != nil {
		return nil, errors.Join(errOIDCSetup, err)
	}
	clientID := strings.TrimSpace(cfg.OIDCClientID)
	return &oidcGate{
		issuer:   cfg.OIDCIssuer,
		clientID: clientID,
		verifier: provider.Verifier(&oidc.Config{
			ClientID: clientID,
			Now:      now,
		}),
		allowKind:  allowKind,
		allowed:    allowed,
		challenges: make(map[string]oidcChallenge),
		grants:     make(map[[32]byte]oidcGrant),
		spent:      make(map[[32]byte]time.Time),
	}, nil
}

func (g *oidcGate) isAllowed(subject, email string, emailVerified bool) bool {
	if subject == "" {
		return false
	}
	switch g.allowKind {
	case oidcAllowSubject:
		for _, allowed := range g.allowed {
			if subtle.ConstantTimeCompare([]byte(subject), []byte(allowed)) == 1 {
				return true
			}
		}
	case oidcAllowEmail:
		if !emailVerified || email == "" {
			return false
		}
		for _, allowed := range g.allowed {
			if strings.EqualFold(email, allowed) {
				return true
			}
		}
	}
	return false
}

func (g *oidcGate) validAudienceAndAZP(audiences []string, azp *string) bool {
	if len(audiences) == 0 {
		return false
	}
	for _, aud := range audiences {
		if aud != g.clientID {
			return false
		}
	}
	if len(audiences) > 1 && azp == nil {
		return false
	}
	if azp != nil && *azp != g.clientID {
		return false
	}
	return true
}

func (g *oidcGate) sweep(now time.Time) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.sweepLocked(now)
}

func (g *oidcGate) sweepLocked(now time.Time) {
	for id, ch := range g.challenges {
		if !now.Before(ch.expires) {
			delete(g.challenges, id)
		}
	}
	for hash, grant := range g.grants {
		if !now.Before(grant.expires) {
			delete(g.grants, hash)
		}
	}
	for hash, exp := range g.spent {
		if !now.Before(exp) {
			delete(g.spent, hash)
		}
	}
}

func (g *oidcGate) createChallenge(origin, ownerKey string, native bool, now time.Time) (string, string, time.Time, bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.sweepLocked(now)
	if len(g.challenges) >= maxOIDCChallenges {
		return "", "", time.Time{}, false
	}
	if ownerKey != "" {
		count := 0
		for _, existing := range g.challenges {
			if existing.ownerKey == ownerKey {
				count++
			}
		}
		if count >= maxOIDCChallengesPerSource {
			return "", "", time.Time{}, false
		}
	}
	challengeID, _, err := newSecret()
	if err != nil {
		return "", "", time.Time{}, false
	}
	nonce, _, err := newSecret()
	if err != nil {
		return "", "", time.Time{}, false
	}
	expires := now.Add(oidcChallengeTTL)
	g.challenges[challengeID] = oidcChallenge{
		nonce:    nonce,
		origin:   origin,
		ownerKey: ownerKey,
		expires:  expires,
		native:   native,
	}
	return challengeID, nonce, expires, true
}

func (g *oidcGate) takeChallenge(id string, now time.Time) (oidcChallenge, bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.sweepLocked(now)
	ch, ok := g.challenges[id]
	if !ok {
		return oidcChallenge{}, false
	}
	delete(g.challenges, id)
	if !now.Before(ch.expires) {
		return oidcChallenge{}, false
	}
	return ch, true
}

func parseOIDCGrantHeader(r *http.Request) ([32]byte, bool) {
	headers := r.Header.Values(oidcHeaderName)
	if len(headers) != 1 {
		return missingHash, false
	}
	rawGrant := strings.TrimSpace(headers[0])
	if len(rawGrant) != binaryEncoding.EncodedLen(32) {
		return missingHash, false
	}
	raw, ok := decodeBinary(rawGrant)
	if !ok || len(raw) != 32 {
		return missingHash, false
	}
	return sha256.Sum256(raw), true
}

type oidcCheckResult int

const (
	oidcOK oidcCheckResult = iota
	oidcRequired
	oidcForbidden
)

func (g *oidcGate) exchangeIDToken(
	ctx context.Context,
	origin string,
	native bool,
	challengeID string,
	rawToken string,
	now time.Time,
) (string, time.Time, oidcCheckResult) {
	ch, ok := g.takeChallenge(challengeID, now)
	if !ok || ch.native != native || (!native && ch.origin != origin) {
		return "", time.Time{}, oidcRequired
	}
	trimmed := strings.TrimSpace(rawToken)
	if trimmed == "" || len(trimmed) > maxOIDCTokenBytes || strings.ContainsAny(trimmed, " \t\r\n") {
		return "", time.Time{}, oidcRequired
	}
	tokenHash := sha256.Sum256([]byte(trimmed))

	verifyCtx, cancel := context.WithTimeout(ctx, oidcVerifyTimeout)
	defer cancel()
	idToken, err := g.verifier.Verify(verifyCtx, trimmed)
	if err != nil {
		return "", time.Time{}, oidcRequired
	}
	if idToken.Subject == "" || !now.Before(idToken.Expiry) || idToken.IssuedAt.IsZero() || idToken.IssuedAt.After(now.Add(oidcClockSkew)) {
		return "", time.Time{}, oidcRequired
	}
	var claims struct {
		Subject         string  `json:"sub"`
		Email           string  `json:"email"`
		EmailVerified   bool    `json:"email_verified"`
		AuthorizedParty *string `json:"azp"`
		Nonce           *string `json:"nonce"`
	}
	if err := idToken.Claims(&claims); err != nil {
		return "", time.Time{}, oidcRequired
	}
	if claims.Subject == "" || claims.Subject != idToken.Subject {
		return "", time.Time{}, oidcRequired
	}
	if claims.Nonce == nil || subtle.ConstantTimeCompare([]byte(*claims.Nonce), []byte(ch.nonce)) != 1 {
		return "", time.Time{}, oidcRequired
	}
	if !g.validAudienceAndAZP(idToken.Audience, claims.AuthorizedParty) {
		return "", time.Time{}, oidcRequired
	}
	if !g.isAllowed(claims.Subject, claims.Email, claims.EmailVerified) {
		return "", time.Time{}, oidcForbidden
	}

	grantToken, grantHash, err := newSecret()
	if err != nil {
		return "", time.Time{}, oidcRequired
	}
	grantExpiry := now.Add(oidcGrantTTL)
	if idToken.Expiry.Before(grantExpiry) {
		grantExpiry = idToken.Expiry
	}
	spentUntil := idToken.Expiry.Add(oidcClockSkew)

	g.mu.Lock()
	defer g.mu.Unlock()
	g.sweepLocked(now)
	if _, alreadySpent := g.spent[tokenHash]; alreadySpent {
		return "", time.Time{}, oidcRequired
	}
	if len(g.spent) >= maxOIDCSpentTokens || len(g.grants) >= maxOIDCGrants {
		return "", time.Time{}, oidcRequired
	}
	g.spent[tokenHash] = spentUntil
	g.grants[grantHash] = oidcGrant{
		subject: claims.Subject,
		origin:  ch.origin,
		native:  ch.native,
		expires: grantExpiry,
	}
	return grantToken, grantExpiry, oidcOK
}

func (g *oidcGate) liveGrant(hash [32]byte, now time.Time) (oidcGrant, bool) {
	grant, ok := g.grants[hash]
	if !ok || !now.Before(grant.expires) {
		if ok {
			delete(g.grants, hash)
		}
		return oidcGrant{}, false
	}
	return grant, true
}

func (g *oidcGate) browserGrant(hash [32]byte, origin string, now time.Time) (oidcGrant, bool) {
	grant, ok := g.liveGrant(hash, now)
	if !ok || grant.native || grant.origin != origin {
		return oidcGrant{}, false
	}
	return grant, true
}

func (g *oidcGate) claim(hash [32]byte, origin string, native bool, accountID string, thumb [32]byte, need oidcNeed, now time.Time) (fresh bool, ok bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.claimLocked(hash, origin, native, accountID, thumb, need, now)
}

func (g *oidcGate) claimLocked(hash [32]byte, origin string, native bool, accountID string, thumb [32]byte, need oidcNeed, now time.Time) (fresh bool, ok bool) {
	grant, found := g.liveGrant(hash, now)
	if !found || grant.pending || grant.native != native || (!native && grant.origin != origin) {
		return false, false
	}
	switch need {
	case oidcNeedUnbound, oidcNeedNativeUnbound:
		if grant.bound {
			return false, false
		}
	case oidcNeedPromotion:
		if grant.bound && (grant.accountID != accountID || grant.thumb != thumb) {
			return false, false
		}
	default:
		return false, false
	}
	if grant.bound {
		return false, true
	}
	grant.pending = true
	grant.accountID = accountID
	grant.thumb = thumb
	g.grants[hash] = grant
	return true, true
}

// commit turns a pending claim into a binding once the grant it guards has been issued.
func (g *oidcGate) commit(hash [32]byte, accountID string, thumb [32]byte) {
	g.mu.Lock()
	defer g.mu.Unlock()
	grant, ok := g.grants[hash]
	if !ok || !grant.pending || grant.accountID != accountID || grant.thumb != thumb {
		return
	}
	grant.pending = false
	grant.bound = true
	g.grants[hash] = grant
	g.dropOtherBindingsLocked(hash, accountID, thumb)
}

func (g *oidcGate) dropOtherBindingsLocked(keep [32]byte, accountID string, thumb [32]byte) {
	for otherHash, other := range g.grants {
		if otherHash == keep || !other.bound || other.accountID != accountID || other.thumb != thumb {
			continue
		}
		delete(g.grants, otherHash)
	}
}

func (g *oidcGate) clearBinding(hash [32]byte) {
	g.mu.Lock()
	defer g.mu.Unlock()
	grant, ok := g.grants[hash]
	if !ok || !grant.pending {
		return
	}
	grant.pending = false
	grant.accountID = ""
	grant.thumb = [32]byte{}
	g.grants[hash] = grant
}

func (g *oidcGate) revokeThumb(accountID string, thumb [32]byte) {
	g.mu.Lock()
	defer g.mu.Unlock()
	for hash, grant := range g.grants {
		if grant.bound && grant.accountID == accountID && grant.thumb == thumb {
			delete(g.grants, hash)
		}
	}
}

func (g *oidcGate) revokeAccount(accountID string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	for hash, grant := range g.grants {
		if grant.accountID == accountID {
			delete(g.grants, hash)
		}
	}
}

func (s *Server) nativeRedirect(raw string) (string, bool) {
	parsed, err := url.Parse(raw)
	if err != nil || parsed.User != nil || parsed.RawQuery != "" || parsed.Fragment != "" ||
		parsed.Host == "" || strings.ContainsAny(raw, "#?") {
		return "", false
	}
	if parsed.Scheme != "http" && parsed.Scheme != "https" {
		return "", false
	}
	host := parsed.Hostname()
	if host == "" || strings.EqualFold(host, "localhost") {
		return "", false
	}
	path := parsed.EscapedPath()
	if path == "/" {
		path = ""
	}
	if strings.Contains(path, "%") || strings.Contains(path, "\\") {
		return "", false
	}
	for _, segment := range strings.Split(path, "/") {
		if segment == "." || segment == ".." {
			return "", false
		}
	}
	if parsed.Scheme == "http" {
		port := parsed.Port()
		number, err := strconv.ParseUint(port, 10, 16)
		if err != nil || number == 0 {
			return "", false
		}
		canonicalPort := strconv.FormatUint(number, 10)
		if host == "127.0.0.1" {
			return "http://127.0.0.1:" + canonicalPort + path, true
		}
		addr, err := netip.ParseAddr(host)
		if err != nil || addr.Zone() != "" || addr.String() != "::1" {
			return "", false
		}
		return "http://[::1]:" + canonicalPort + path, true
	}
	port := parsed.Port()
	if port == "" {
		port = "443"
	}
	number, err := strconv.ParseUint(port, 10, 16)
	if err != nil || number == 0 {
		return "", false
	}
	hostPort := host
	if strings.Contains(host, ":") {
		hostPort = "[" + host + "]"
	}
	if number != 443 {
		hostPort += ":" + strconv.FormatUint(number, 10)
	}
	origin, err := parseWebOrigin("https://" + hostPort)
	if err != nil {
		return "", false
	}
	if _, ok := s.webOriginSet[origin.origin]; !ok {
		return "", false
	}
	return origin.origin + path, true
}

func (s *Server) oidcChallenge(w http.ResponseWriter, r *http.Request) {
	if s.oidc == nil {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	native := !hasOrigin(r)
	origin := ""
	if native {
		body, ok := decodeJSON[struct {
			Redirect string `json:"redirect"`
		}](w, r, s.cfg.MaxJSONBytes)
		if !ok {
			return
		}
		redirect, ok := s.nativeRedirect(body.Redirect)
		if !ok {
			fail(w, http.StatusBadRequest, "bad-request")
			return
		}
		origin = redirect
	} else {
		if !withoutBody(w, r) {
			return
		}
		policy, ok := s.allowedOrigin(r)
		if !ok {
			fail(w, http.StatusForbidden, "forbidden")
			return
		}
		origin = policy.origin
	}
	now := s.now().UTC()
	source := s.limits.address(r)
	if delay := s.limits.passkeyStarts.take(source, now); delay > 0 {
		slowDown(w, delay)
		return
	}
	challengeID, nonce, expires, stored := s.oidc.createChallenge(origin, source, native, now)
	if !stored {
		slowDown(w, time.Minute)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusOK, struct {
		ChallengeID string `json:"challengeId"`
		Nonce       string `json:"nonce"`
		ExpiresAt   int64  `json:"expiresAt"`
	}{
		ChallengeID: challengeID,
		Nonce:       nonce,
		ExpiresAt:   expires.Unix(),
	})
}

func (s *Server) oidcExchange(w http.ResponseWriter, r *http.Request) {
	if s.oidc == nil {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	if s.blockSignIn(w, r) {
		return
	}
	native := !hasOrigin(r)
	origin := ""
	if !native {
		policy, ok := s.allowedOrigin(r)
		if !ok {
			fail(w, http.StatusForbidden, "forbidden")
			return
		}
		origin = policy.origin
	}
	body, ok := decodeJSON[struct {
		ChallengeID string `json:"challengeId"`
		IDToken     string `json:"idToken"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	if strings.TrimSpace(body.ChallengeID) == "" || strings.TrimSpace(body.IDToken) == "" {
		w.Header().Set("Cache-Control", "no-store")
		fail(w, http.StatusUnauthorized, "oidc-required")
		return
	}
	token, expires, result := s.oidc.exchangeIDToken(r.Context(), origin, native, body.ChallengeID, body.IDToken, s.now().UTC())
	w.Header().Set("Cache-Control", "no-store")
	switch result {
	case oidcOK:
		respond(w, http.StatusOK, struct {
			Token     string `json:"token"`
			ExpiresAt int64  `json:"expiresAt"`
		}{
			Token:     token,
			ExpiresAt: expires.Unix(),
		})
	case oidcForbidden:
		if delay := s.limits.signIns.take(s.limits.address(r), s.now()); delay > 0 {
			slowDown(w, delay)
			return
		}
		fail(w, http.StatusForbidden, "forbidden")
	default:
		if delay := s.limits.signIns.take(s.limits.address(r), s.now()); delay > 0 {
			slowDown(w, delay)
			return
		}
		fail(w, http.StatusUnauthorized, "oidc-required")
	}
}

func (s *Server) allowOIDC(w http.ResponseWriter, r *http.Request, need oidcNeed, accountID string, thumb [32]byte) bool {
	if s.oidc == nil {
		return true
	}
	hash, valid := parseOIDCGrantHeader(r)
	if !valid {
		return s.handleOIDCResult(w, oidcRequired)
	}
	now := s.now().UTC()
	if need == oidcNeedNativeUnbound {
		if hasOrigin(r) {
			return s.handleOIDCResult(w, oidcRequired)
		}
		s.oidc.mu.Lock()
		grant, ok := s.oidc.liveGrant(hash, now)
		s.oidc.mu.Unlock()
		if !ok || !grant.native || grant.bound || grant.pending {
			return s.handleOIDCResult(w, oidcRequired)
		}
		return true
	}
	if !hasOrigin(r) {
		return s.handleOIDCResult(w, oidcRequired)
	}
	policy, ok := s.allowedOrigin(r)
	if !ok {
		return s.handleOIDCResult(w, oidcForbidden)
	}
	s.oidc.mu.Lock()
	grant, found := s.oidc.browserGrant(hash, policy.origin, now)
	s.oidc.mu.Unlock()
	if !found || grant.pending {
		return s.handleOIDCResult(w, oidcRequired)
	}
	switch need {
	case oidcNeedUnbound:
		if grant.bound {
			return s.handleOIDCResult(w, oidcRequired)
		}
	case oidcNeedPromotion:
		if grant.bound && (grant.accountID != accountID || grant.thumb != thumb) {
			return s.handleOIDCResult(w, oidcRequired)
		}
	case oidcNeedBound:
		if !grant.bound || grant.accountID != accountID || grant.thumb != thumb {
			return s.handleOIDCResult(w, oidcRequired)
		}
	default:
		return s.handleOIDCResult(w, oidcRequired)
	}
	return true
}

func (s *Server) handleOIDCResult(w http.ResponseWriter, result oidcCheckResult) bool {
	switch result {
	case oidcOK:
		return true
	case oidcForbidden:
		w.Header().Set("Cache-Control", "no-store")
		fail(w, http.StatusForbidden, "forbidden")
		return false
	default:
		w.Header().Set("Cache-Control", "no-store")
		fail(w, http.StatusUnauthorized, "oidc-required")
		return false
	}
}

func (s *Server) claimOIDC(w http.ResponseWriter, r *http.Request, need oidcNeed, accountID string, thumb [32]byte) (fresh bool, ok bool) {
	if s.oidc == nil {
		return false, true
	}
	hash, valid := parseOIDCGrantHeader(r)
	if !valid {
		s.handleOIDCResult(w, oidcRequired)
		return false, false
	}
	native := need == oidcNeedNativeUnbound
	origin := ""
	if native {
		if hasOrigin(r) {
			s.handleOIDCResult(w, oidcRequired)
			return false, false
		}
	} else {
		if !hasOrigin(r) {
			s.handleOIDCResult(w, oidcRequired)
			return false, false
		}
		policy, allowed := s.allowedOrigin(r)
		if !allowed {
			s.handleOIDCResult(w, oidcForbidden)
			return false, false
		}
		origin = policy.origin
	}
	fresh, ok = s.oidc.claim(hash, origin, native, accountID, thumb, need, s.now().UTC())
	if !ok {
		s.handleOIDCResult(w, oidcRequired)
		return false, false
	}
	return fresh, true
}

func (s *Server) releaseOIDC(r *http.Request) {
	if s.oidc == nil {
		return
	}
	hash, valid := parseOIDCGrantHeader(r)
	if !valid {
		return
	}
	s.oidc.clearBinding(hash)
}

func (s *Server) finishFreshOIDC(r *http.Request, accountID string, thumb [32]byte) {
	if s.oidc == nil {
		return
	}
	hash, valid := parseOIDCGrantHeader(r)
	if !valid {
		return
	}
	s.oidc.commit(hash, accountID, thumb)
}

func (s *Server) revokeOIDCThumb(accountID string, thumb [32]byte) {
	if s.oidc == nil {
		return
	}
	s.oidc.revokeThumb(accountID, thumb)
}

func (s *Server) revokeOIDCAccount(accountID string) {
	if s.oidc == nil {
		return
	}
	s.oidc.revokeAccount(accountID)
}
