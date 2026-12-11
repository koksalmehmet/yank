// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"bytes"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/go-webauthn/webauthn/protocol"
	"github.com/go-webauthn/webauthn/webauthn"
)

const (
	passkeyFileLimit             = 16 << 10
	passkeyLegacyFileLimit       = 128 << 10
	passkeyCeremonyTTL           = 5 * time.Minute
	maxPasskeyLoginCeremonies    = 1024
	maxPasskeyRegisterCeremonies = 1024
	maxPasskeyLoginPerSource     = 8
	maxPasskeyRegisterPerAccount = 8
	passkeyPRFSaltBytes          = 32
	passkeyWrapOverhead          = 12 + 16
	passkeyChainKeySize          = 20
)

var (
	errInvalidPasskey  = errors.New("invalid stored passkey")
	errPasskeyTooLarge = errors.New("passkey record exceeds size limit")
	errUnknownCred     = errors.New("unknown credential")
)

type passkeyLoc struct {
	account string
	id      string
}

type passkeyEntry struct {
	id           string
	credentialID string
	name         string
	userHandle   []byte
	credential   webauthn.Credential
	hasPRF       bool
	prfSalt      string
	wrappedSeed  string
	// device is the thumbprint of the device that registered the passkey. Removing that device removes the
	// passkey, and a sign-in with it needs that device to be approved.
	device   [32]byte
	created  time.Time
	lastUsed time.Time
}

type storedPasskey struct {
	Version     int                 `json:"version"`
	Name        string              `json:"name"`
	UserHandle  []byte              `json:"userHandle"`
	Credential  webauthn.Credential `json:"credential"`
	HasPRF      bool                `json:"hasPrf"`
	PRFSalt     string              `json:"prfSalt,omitempty"`
	WrappedSeed string              `json:"wrappedSeed,omitempty"`
	Device      []byte              `json:"device,omitempty"`
	Created     time.Time           `json:"created"`
	LastUsed    time.Time           `json:"lastUsed,omitzero"`
}

type passkeyView struct {
	ID             string `json:"id"`
	CredentialID   string `json:"credentialId"`
	UserID         string `json:"userId"`
	Name           string `json:"name"`
	HasPRF         bool   `json:"hasPrf"`
	HasWrappedSeed bool   `json:"hasWrappedSeed"`
	Created        int64  `json:"created"`
	LastUsed       int64  `json:"lastUsed,omitempty"`
}

type passkeyCeremony struct {
	kind      string
	accountID string
	ownerKey  string
	rpID      string
	origin    string
	thumb     [32]byte
	session   webauthn.SessionData
	expires   time.Time
}

type ceremonyStore struct {
	mu          sync.Mutex
	limit       int
	perKeyLimit int
	items       map[string]passkeyCeremony
}

func newCeremonyStore(limit, perKeyLimit int) *ceremonyStore {
	return &ceremonyStore{
		limit:       limit,
		perKeyLimit: perKeyLimit,
		items:       make(map[string]passkeyCeremony),
	}
}

func (c *ceremonyStore) put(entry passkeyCeremony, now time.Time) (string, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.sweepLocked(now)
	if len(c.items) >= c.limit {
		return "", false
	}
	if c.perKeyLimit > 0 && entry.ownerKey != "" {
		count := 0
		for _, existing := range c.items {
			if existing.ownerKey == entry.ownerKey {
				count++
			}
		}
		if count >= c.perKeyLimit {
			return "", false
		}
	}
	id, _, err := newSecret()
	if err != nil {
		return "", false
	}
	c.items[id] = entry
	return id, true
}

func (c *ceremonyStore) peek(id string, now time.Time) (passkeyCeremony, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.sweepLocked(now)
	entry, ok := c.items[id]
	if !ok || !now.Before(entry.expires) {
		return passkeyCeremony{}, false
	}
	return entry, true
}

func (c *ceremonyStore) take(id string, now time.Time) (passkeyCeremony, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.sweepLocked(now)
	entry, ok := c.items[id]
	if !ok {
		return passkeyCeremony{}, false
	}
	delete(c.items, id)
	if !now.Before(entry.expires) {
		return passkeyCeremony{}, false
	}
	return entry, true
}

func (c *ceremonyStore) sweep(now time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.sweepLocked(now)
}

func (c *ceremonyStore) sweepLocked(now time.Time) {
	for id, entry := range c.items {
		if !now.Before(entry.expires) {
			delete(c.items, id)
		}
	}
}

type passkeyUser struct {
	id          []byte
	name        string
	displayName string
	credentials []webauthn.Credential
}

func (u passkeyUser) WebAuthnID() []byte                         { return u.id }
func (u passkeyUser) WebAuthnName() string                       { return u.name }
func (u passkeyUser) WebAuthnDisplayName() string                { return u.displayName }
func (u passkeyUser) WebAuthnCredentials() []webauthn.Credential { return u.credentials }

func comparePasskey(a, b passkeyEntry) int { return strings.Compare(a.id, b.id) }

func validPRFSalt(text string) bool {
	raw, ok := decodeBinary(text)
	return ok && len(raw) == passkeyPRFSaltBytes
}

func validWrappedSeed(text string) bool {
	raw, ok := decodeBinary(text)
	if !ok || len(raw) <= passkeyWrapOverhead {
		return false
	}
	keys, rest := (len(raw)-passkeyWrapOverhead)/passkeyChainKeySize, (len(raw)-passkeyWrapOverhead)%passkeyChainKeySize
	return rest == 0 && keys <= maxChainKeys
}

func storedCredential(cred webauthn.Credential) webauthn.Credential {
	cred.Attestation = webauthn.CredentialAttestation{}
	return cred
}

func hasRawAttestation(att webauthn.CredentialAttestation) bool {
	return len(att.ClientDataJSON) > 0 || len(att.ClientDataHash) > 0 ||
		len(att.AuthenticatorData) > 0 || len(att.Object) > 0 || att.PublicKeyAlgorithm != 0
}

func marshalPasskey(entry passkeyEntry) ([]byte, error) {
	data, err := json.Marshal(storedPasskey{
		Version:     storageVersion,
		Name:        entry.name,
		UserHandle:  entry.userHandle,
		Credential:  storedCredential(entry.credential),
		HasPRF:      entry.hasPRF,
		PRFSalt:     entry.prfSalt,
		WrappedSeed: entry.wrappedSeed,
		Device:      entry.device[:],
		Created:     entry.created,
		LastUsed:    entry.lastUsed,
	})
	if err != nil {
		return nil, err
	}
	if len(data) > passkeyFileLimit {
		return nil, errPasskeyTooLarge
	}
	return data, nil
}

func (a *account) loadPasskeys() error {
	dir, err := a.childDir("passkeys")
	if err != nil {
		return err
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if !validID(entry.Name()) || !info.Mode().IsRegular() {
			return errInvalidPasskey
		}
		var stored storedPasskey
		rawSize, err := readStoredJSONWithSize(filepath.Join(dir, entry.Name()), passkeyLegacyFileLimit, &stored)
		if err != nil {
			return err
		}
		if stored.Version != storageVersion || !validName(stored.Name) || len(stored.UserHandle) == 0 ||
			len(stored.Credential.ID) == 0 || len(stored.Credential.PublicKey) == 0 || stored.Created.IsZero() {
			return errInvalidPasskey
		}
		if stored.WrappedSeed != "" {
			if !stored.HasPRF || !validPRFSalt(stored.PRFSalt) || !validWrappedSeed(stored.WrappedSeed) {
				return errInvalidPasskey
			}
		} else if stored.PRFSalt != "" && !validPRFSalt(stored.PRFSalt) {
			return errInvalidPasskey
		}
		var device [32]byte
		if len(stored.Device) != 0 {
			if len(stored.Device) != len(device) {
				return errInvalidPasskey
			}
			copy(device[:], stored.Device)
		}
		needsCompaction := rawSize > passkeyFileLimit || hasRawAttestation(stored.Credential.Attestation)
		pk := passkeyEntry{
			id:           entry.Name(),
			credentialID: binaryEncoding.EncodeToString(stored.Credential.ID),
			name:         stored.Name,
			userHandle:   stored.UserHandle,
			credential:   storedCredential(stored.Credential),
			hasPRF:       stored.HasPRF,
			prfSalt:      stored.PRFSalt,
			wrappedSeed:  stored.WrappedSeed,
			device:       device,
			created:      stored.Created,
			lastUsed:     stored.LastUsed,
		}
		if needsCompaction {
			if _, err := marshalPasskey(pk); err != nil {
				return errInvalidPasskey
			}
			if err := a.savePasskey(pk); err != nil {
				return err
			}
		}
		a.passkeys = append(a.passkeys, pk)
	}
	slices.SortFunc(a.passkeys, comparePasskey)
	for i := 1; i < len(a.passkeys); i++ {
		if a.passkeys[i-1].id == a.passkeys[i].id {
			return errInvalidPasskey
		}
	}
	return nil
}

// bindUnboundPasskeys binds a passkey that has no device, because it was registered before passkeys were bound,
// to the key of a live grant that signed in with it. A passkey no live grant has used stays unbound, and the
// approval gate treats it as unapproved. The caller holds a.mu, or owns the account while it loads.
func (a *account) bindUnboundPasskeys(now time.Time) error {
	for index, entry := range a.passkeys {
		if entry.device != ([32]byte{}) {
			continue
		}
		for _, grant := range a.grants {
			if grant.passkeyID != entry.id || !grant.refreshLive(now) {
				continue
			}
			entry.device = grant.thumb
			if err := a.savePasskey(entry); err != nil {
				return err
			}
			a.passkeys[index] = entry
			break
		}
	}
	return nil
}

func (a *account) savePasskey(entry passkeyEntry) error {
	data, err := marshalPasskey(entry)
	if err != nil {
		return err
	}
	return writeAtomic(filepath.Join(a.dir, "passkeys", entry.id), func(w io.Writer) error {
		_, err := w.Write(data)
		return err
	})
}

func (a *account) passkeyByID(id string) (int, passkeyEntry, bool) {
	index, ok := slices.BinarySearchFunc(a.passkeys, passkeyEntry{id: id}, comparePasskey)
	if !ok {
		return -1, passkeyEntry{}, false
	}
	return index, a.passkeys[index], true
}

func (s *diskStore) findPasskey(credID string) (passkeyLoc, bool) {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	loc, ok := s.passkeys[credID]
	return loc, ok
}

func (s *diskStore) bindPasskey(credID string, loc passkeyLoc) bool {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	if existing, ok := s.passkeys[credID]; ok && existing != loc {
		return false
	}
	s.passkeys[credID] = loc
	return true
}

func (s *diskStore) unbindPasskey(credID string, loc passkeyLoc) {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	if s.passkeys[credID] == loc {
		delete(s.passkeys, credID)
	}
}

func (s *Server) passkeyOrigin(r *http.Request) (webOriginPolicy, bool) {
	if len(s.webOrigins) == 0 {
		return webOriginPolicy{}, false
	}
	var policy webOriginPolicy
	var ok bool
	if hasOrigin(r) {
		policy, ok = s.allowedOrigin(r)
	} else if len(s.webOrigins) == 1 {
		policy, ok = s.webOrigins[0], true
	}
	if !ok || hostCoveredByRPID(r.Host, policy.rpID) {
		return webOriginPolicy{}, false
	}
	return policy, true
}

func newWebAuthnForOrigin(rpID, origin string) (*webauthn.WebAuthn, error) {
	return webauthn.New(&webauthn.Config{
		RPDisplayName: "Yank",
		RPID:          rpID,
		RPOrigins:     []string{origin},
	})
}

func passkeyViewOf(entry passkeyEntry) passkeyView {
	var lastUsed int64
	if !entry.lastUsed.IsZero() {
		lastUsed = entry.lastUsed.Unix()
	}
	return passkeyView{
		ID:             entry.id,
		CredentialID:   entry.credentialID,
		UserID:         binaryEncoding.EncodeToString(entry.userHandle),
		Name:           entry.name,
		HasPRF:         entry.hasPRF,
		HasWrappedSeed: entry.wrappedSeed != "",
		Created:        entry.created.Unix(),
		LastUsed:       lastUsed,
	}
}

func decodeStrictStdJSON[T any](w http.ResponseWriter, r *http.Request, limit int64) (T, bool) {
	var value T
	data, ok := readBody(w, r, limit)
	if !ok {
		return value, false
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&value); err != nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return value, false
	}
	var trailing any
	if dec.Decode(&trailing) == nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return value, false
	}
	return value, true
}

func (s *Server) listPasskeys(w http.ResponseWriter, r *http.Request, a *account) {
	rpID := ""
	if policy, ok := s.passkeyOrigin(r); ok {
		rpID = policy.rpID
	} else if !hasOrigin(r) && len(s.webOrigins) > 0 {
		rpID = s.webOrigins[0].rpID
	} else if hasOrigin(r) {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	userHandle, valid := decodeID(a.id)
	if !valid {
		fail(w, http.StatusInternalServerError, "internal")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), false); err != nil {
		storeError(w, err)
		return
	}
	views := make([]passkeyView, 0, len(a.passkeys))
	for _, entry := range a.passkeys {
		views = append(views, passkeyViewOf(entry))
	}
	respond(w, http.StatusOK, struct {
		RPID     string        `json:"rpId"`
		UserID   string        `json:"userId"`
		Passkeys []passkeyView `json:"passkeys"`
	}{
		RPID:     rpID,
		UserID:   binaryEncoding.EncodeToString(userHandle),
		Passkeys: views,
	})
}

func (s *Server) passkeyRegisterBegin(w http.ResponseWriter, r *http.Request, a *account) {
	if !withoutBody(w, r) {
		return
	}
	policy, ok := s.passkeyOrigin(r)
	if !ok {
		if len(s.webOrigins) == 0 {
			fail(w, http.StatusForbidden, "forbidden")
		} else {
			fail(w, http.StatusBadRequest, "bad-request")
		}
		return
	}
	rpID, origin := policy.rpID, policy.origin
	wa, err := newWebAuthnForOrigin(rpID, origin)
	if err != nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	userHandle, valid := decodeID(a.id)
	if !valid {
		fail(w, http.StatusInternalServerError, "internal")
		return
	}
	a.mu.Lock()
	now := s.now().UTC()
	if err := a.check(now, true); err != nil {
		a.mu.Unlock()
		storeError(w, err)
		return
	}
	if len(a.passkeys) >= maxPasskeys {
		a.mu.Unlock()
		slowDown(w, time.Minute)
		return
	}
	exclusions := make([]protocol.CredentialDescriptor, 0, len(a.passkeys))
	existingCreds := make([]webauthn.Credential, 0, len(a.passkeys))
	for _, entry := range a.passkeys {
		exclusions = append(exclusions, entry.credential.Descriptor())
		existingCreds = append(existingCreds, entry.credential)
	}
	a.mu.Unlock()

	user := passkeyUser{
		id:          userHandle,
		name:        "yank-" + a.id[:8],
		displayName: "Yank",
		credentials: existingCreds,
	}
	creation, session, err := wa.BeginRegistration(
		user,
		webauthn.WithAuthenticatorSelection(protocol.AuthenticatorSelection{
			ResidentKey:        protocol.ResidentKeyRequirementRequired,
			RequireResidentKey: protocol.ResidentKeyRequired(),
			UserVerification:   protocol.VerificationRequired,
		}),
		webauthn.WithExclusions(exclusions),
	)
	if err != nil {
		fail(w, http.StatusInternalServerError, "internal")
		return
	}
	challengeID, stored := s.registerCeremonies.put(passkeyCeremony{
		kind:      "register",
		accountID: a.id,
		ownerKey:  a.id,
		rpID:      rpID,
		origin:    origin,
		session:   *session,
		expires:   now.Add(passkeyCeremonyTTL),
	}, now)
	if !stored {
		slowDown(w, time.Minute)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusOK, struct {
		ChallengeID string                                      `json:"challengeId"`
		PublicKey   protocol.PublicKeyCredentialCreationOptions `json:"publicKey"`
	}{
		ChallengeID: challengeID,
		PublicKey:   creation.Response,
	})
}

func (s *Server) passkeyRegisterFinish(w http.ResponseWriter, r *http.Request, a *account, device [32]byte) {
	body, ok := decodeStrictStdJSON[struct {
		ChallengeID string          `json:"challengeId"`
		Name        string          `json:"name"`
		HasPRF      bool            `json:"hasPrf"`
		PRFSalt     string          `json:"prfSalt"`
		WrappedSeed string          `json:"wrappedSeed"`
		Credential  json.RawMessage `json:"credential"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	if body.ChallengeID == "" || !validName(body.Name) || len(body.Credential) == 0 {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if body.WrappedSeed != "" {
		if !body.HasPRF || !validPRFSalt(body.PRFSalt) || !validWrappedSeed(body.WrappedSeed) {
			fail(w, http.StatusBadRequest, "bad-request")
			return
		}
	} else if body.PRFSalt != "" {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}

	policy, ok := s.passkeyOrigin(r)
	if !ok {
		if len(s.webOrigins) == 0 {
			fail(w, http.StatusForbidden, "forbidden")
		} else {
			fail(w, http.StatusBadRequest, "bad-request")
		}
		return
	}
	rpID, origin := policy.rpID, policy.origin
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now().UTC()
	if err := a.check(now, true); err != nil {
		storeError(w, err)
		return
	}
	ceremony, found := s.registerCeremonies.take(body.ChallengeID, now)
	if !found || ceremony.kind != "register" || ceremony.accountID != a.id ||
		ceremony.rpID != rpID || ceremony.origin != origin {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	wa, err := newWebAuthnForOrigin(rpID, origin)
	if err != nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	parsed, err := protocol.ParseCredentialCreationResponseBytes(body.Credential)
	if err != nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	user := passkeyUser{
		id:          ceremony.session.UserID,
		name:        "yank-" + a.id[:8],
		displayName: "Yank",
	}
	credential, err := wa.CreateCredential(user, ceremony.session, parsed)
	if err != nil || !credential.Flags.UserVerified {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	credID := binaryEncoding.EncodeToString(credential.ID)

	if len(a.passkeys) >= maxPasskeys {
		slowDown(w, time.Minute)
		return
	}
	if _, exists := s.store.findPasskey(credID); exists {
		fail(w, http.StatusConflict, "exists")
		return
	}
	id, err := freshID(func(candidate string) bool {
		_, _, taken := a.passkeyByID(candidate)
		return taken
	})
	if err != nil {
		storeError(w, err)
		return
	}
	entry := passkeyEntry{
		id:           id,
		credentialID: credID,
		name:         body.Name,
		userHandle:   slices.Clone(ceremony.session.UserID),
		credential:   storedCredential(*credential),
		hasPRF:       body.HasPRF,
		prfSalt:      body.PRFSalt,
		wrappedSeed:  body.WrappedSeed,
		device:       device,
		created:      now,
	}
	if _, err := marshalPasskey(entry); err != nil {
		if errors.Is(err, errPasskeyTooLarge) {
			fail(w, http.StatusRequestEntityTooLarge, "too-large")
		} else {
			storeError(w, err)
		}
		return
	}
	loc := passkeyLoc{account: a.id, id: id}
	if !s.store.bindPasskey(credID, loc) {
		fail(w, http.StatusConflict, "exists")
		return
	}
	if err := a.savePasskey(entry); err != nil {
		s.store.unbindPasskey(credID, loc)
		a.failed = true
		a.notify()
		storeError(w, err)
		return
	}
	index, _ := slices.BinarySearchFunc(a.passkeys, entry, comparePasskey)
	a.passkeys = slices.Insert(a.passkeys, index, entry)
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusCreated, passkeyViewOf(entry))
}

func (s *Server) updatePasskeySeed(w http.ResponseWriter, r *http.Request, a *account, id string) {
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	body, ok := decodeJSON[struct {
		PRFSalt     string `json:"prfSalt"`
		WrappedSeed string `json:"wrappedSeed"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	if !validPRFSalt(body.PRFSalt) || !validWrappedSeed(body.WrappedSeed) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), true); err != nil {
		storeError(w, err)
		return
	}
	index, entry, exists := a.passkeyByID(id)
	if !exists {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	entry.hasPRF = true
	entry.prfSalt = body.PRFSalt
	entry.wrappedSeed = body.WrappedSeed
	if err := a.savePasskey(entry); err != nil {
		a.failed = true
		a.notify()
		storeError(w, err)
		return
	}
	a.passkeys[index] = entry
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) deletePasskey(w http.ResponseWriter, r *http.Request, a *account, id string) {
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), true); err != nil {
		storeError(w, err)
		return
	}
	found, err := s.removePasskeyLocked(a, id)
	if !found {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	if err != nil {
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// removePasskeyLocked deletes a passkey and every grant bound to it. The caller holds a.mu.
func (s *Server) removePasskeyLocked(a *account, id string) (bool, error) {
	index, entry, exists := a.passkeyByID(id)
	if !exists {
		return false, nil
	}
	path := filepath.Join(a.dir, "passkeys", id)
	if err := os.Remove(path); err != nil {
		return true, err
	}
	if err := syncDirectory(filepath.Dir(path)); err != nil {
		a.failed = true
		a.notify()
		return true, err
	}
	s.store.unbindPasskey(entry.credentialID, passkeyLoc{account: a.id, id: entry.id})
	a.passkeys = slices.Delete(a.passkeys, index, index+1)
	thumbs, err := a.revokePasskeyGrantsLocked(s.store, entry.id, s.now())
	for _, thumb := range thumbs {
		s.revokeOIDCThumb(a.id, thumb)
	}
	return true, err
}

func (s *Server) passkeyLoginBegin(w http.ResponseWriter, r *http.Request) {
	proof, ok := s.acceptDPoP(w, r, "", true, false)
	if !ok {
		return
	}
	if !withoutBody(w, r) {
		return
	}
	if !hasOrigin(r) {
		if len(s.webOrigins) == 0 {
			fail(w, http.StatusForbidden, "forbidden")
		} else {
			fail(w, http.StatusBadRequest, "bad-request")
		}
		return
	}
	policy, ok := s.passkeyOrigin(r)
	if !ok {
		if len(s.webOrigins) == 0 {
			fail(w, http.StatusForbidden, "forbidden")
		} else {
			fail(w, http.StatusBadRequest, "bad-request")
		}
		return
	}
	if !s.allowOIDC(w, r, oidcNeedUnbound, "", [32]byte{}) {
		return
	}
	rpID, origin := policy.rpID, policy.origin
	now := s.now().UTC()
	source := s.limits.address(r)
	if delay := s.limits.passkeyStarts.take(source, now); delay > 0 {
		slowDown(w, delay)
		return
	}
	wa, err := newWebAuthnForOrigin(rpID, origin)
	if err != nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	assertion, session, err := wa.BeginDiscoverableLogin(
		webauthn.WithUserVerification(protocol.VerificationRequired),
	)
	if err != nil {
		fail(w, http.StatusInternalServerError, "internal")
		return
	}
	challengeID, stored := s.loginCeremonies.put(passkeyCeremony{
		kind:     "login",
		ownerKey: source,
		rpID:     rpID,
		origin:   origin,
		thumb:    proof.thumb,
		session:  *session,
		expires:  now.Add(passkeyCeremonyTTL),
	}, now)
	if !stored {
		slowDown(w, time.Minute)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusOK, struct {
		ChallengeID string                                     `json:"challengeId"`
		PublicKey   protocol.PublicKeyCredentialRequestOptions `json:"publicKey"`
	}{
		ChallengeID: challengeID,
		PublicKey:   assertion.Response,
	})
}

func (s *Server) passkeyLoginFinish(w http.ResponseWriter, r *http.Request) {
	proof, ok := s.acceptDPoP(w, r, "", false, false)
	if !ok {
		return
	}
	if s.blockSignIn(w, r) {
		return
	}
	body, ok := decodeStrictStdJSON[struct {
		ChallengeID string          `json:"challengeId"`
		Name        string          `json:"name"`
		Credential  json.RawMessage `json:"credential"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	if body.ChallengeID == "" || !validName(body.Name) || len(body.Credential) == 0 {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if len(s.webOrigins) > 0 && !hasOrigin(r) {
		failDPoP(w, false)
		return
	}
	policy, ok := s.passkeyOrigin(r)
	if !ok {
		if len(s.webOrigins) == 0 {
			fail(w, http.StatusForbidden, "forbidden")
		} else {
			fail(w, http.StatusBadRequest, "bad-request")
		}
		return
	}
	if !s.allowOIDC(w, r, oidcNeedUnbound, "", [32]byte{}) {
		return
	}
	rpID, origin := policy.rpID, policy.origin
	now := s.now().UTC()
	ceremony, found := s.loginCeremonies.peek(body.ChallengeID, now)
	if !found {
		s.failSignIn(w, r)
		return
	}
	if subtle.ConstantTimeCompare(ceremony.thumb[:], proof.thumb[:]) != 1 || ceremony.origin != origin {
		failDPoP(w, false)
		return
	}
	if ceremony.kind != "login" || ceremony.rpID != rpID {
		s.failSignIn(w, r)
		return
	}
	wa, err := newWebAuthnForOrigin(rpID, origin)
	if err != nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	parsed, err := protocol.ParseCredentialRequestResponseBytes(body.Credential)
	if err != nil {
		s.failSignIn(w, r)
		return
	}

	var matchedAccount *account
	var matchedPasskeyID string
	handler := func(rawID, userHandle []byte) (webauthn.User, error) {
		credID := binaryEncoding.EncodeToString(rawID)
		loc, exists := s.store.findPasskey(credID)
		if !exists {
			return nil, errUnknownCred
		}
		acc := s.store.get(loc.account)
		if acc == nil {
			return nil, errUnknownCred
		}
		acc.mu.Lock()
		_, entry, ok := acc.passkeyByID(loc.id)
		acc.mu.Unlock()
		if !ok || entry.credentialID != credID {
			return nil, errUnknownCred
		}
		if len(userHandle) > 0 && !bytes.Equal(userHandle, entry.userHandle) {
			return nil, errors.New("user handle mismatch")
		}
		matchedAccount = acc
		matchedPasskeyID = entry.id
		return passkeyUser{
			id:          entry.userHandle,
			name:        "yank-" + acc.id[:8],
			displayName: "Yank",
			credentials: []webauthn.Credential{entry.credential},
		}, nil
	}

	_, validatedCred, err := wa.ValidatePasskeyLogin(handler, ceremony.session, parsed)
	if err != nil || validatedCred == nil || matchedAccount == nil ||
		!parsed.Response.AuthenticatorData.Flags.HasUserVerified() {
		s.failSignIn(w, r)
		return
	}
	if delay := s.limits.account(matchedAccount.id, now); delay > 0 {
		slowDown(w, delay)
		return
	}

	signedCounter := parsed.Response.AuthenticatorData.Counter
	validatedCredID := binaryEncoding.EncodeToString(validatedCred.ID)

	matchedAccount.mu.Lock()
	now = s.now().UTC()
	index, entry, exists := matchedAccount.passkeyByID(matchedPasskeyID)
	if !exists || entry.credentialID != validatedCredID ||
		!bytes.Equal(entry.credential.ID, validatedCred.ID) ||
		!bytes.Equal(entry.credential.PublicKey, validatedCred.PublicKey) {
		matchedAccount.mu.Unlock()
		s.failSignIn(w, r)
		return
	}
	if err := matchedAccount.check(now, true); err != nil {
		matchedAccount.mu.Unlock()
		storeError(w, err)
		return
	}
	if !matchedAccount.deviceApproved(entry.device) {
		matchedAccount.mu.Unlock()
		fail(w, http.StatusForbidden, "device-not-approved")
		return
	}
	issuing := entry.wrappedSeed != ""
	if issuing && matchedAccount.liveGrantCount(now, proof.thumb) >= maxGrants {
		matchedAccount.mu.Unlock()
		slowDown(w, time.Minute)
		return
	}
	fresh := false
	if issuing && s.oidc != nil {
		var claimed bool
		fresh, claimed = s.claimOIDC(w, r, oidcNeedUnbound, matchedAccount.id, proof.thumb)
		if !claimed {
			matchedAccount.mu.Unlock()
			return
		}
	}
	if _, taken := s.loginCeremonies.take(body.ChallengeID, now); !taken {
		if fresh {
			s.releaseOIDC(r)
		}
		matchedAccount.mu.Unlock()
		s.failSignIn(w, r)
		return
	}
	updatedAuth := entry.credential.Authenticator
	updatedAuth.UpdateCounter(signedCounter)
	entry.credential.Authenticator = updatedAuth
	entry.credential.Flags = validatedCred.Flags
	entry.credential = storedCredential(entry.credential)
	entry.lastUsed = now
	if err := matchedAccount.savePasskey(entry); err != nil {
		if fresh {
			s.releaseOIDC(r)
		}
		matchedAccount.failed = true
		matchedAccount.notify()
		matchedAccount.mu.Unlock()
		storeError(w, err)
		return
	}
	matchedAccount.passkeys[index] = entry

	w.Header().Set("Cache-Control", "no-store")
	if !issuing {
		reason := "no-prf"
		if entry.hasPRF {
			reason = "unwrapped"
		}
		accountID := matchedAccount.id
		passkeyID := entry.id
		credentialID := entry.credentialID
		hasPRF := entry.hasPRF
		matchedAccount.mu.Unlock()
		respond(w, http.StatusOK, struct {
			Status       string `json:"status"`
			Reason       string `json:"reason"`
			AccountID    string `json:"accountId"`
			PasskeyID    string `json:"passkeyId"`
			CredentialID string `json:"credentialId"`
			HasPRF       bool   `json:"hasPrf"`
		}{
			Status:       "pairing-required",
			Reason:       reason,
			AccountID:    accountID,
			PasskeyID:    passkeyID,
			CredentialID: credentialID,
			HasPRF:       hasPRF,
		})
		return
	}

	issued, err := matchedAccount.issueGrantLocked(s.store, body.Name, kindBrowser, scopeSession, entry.id, proof.thumb, now, false)
	accountID := matchedAccount.id
	passkeyID := entry.id
	credentialID := entry.credentialID
	prfSalt := entry.prfSalt
	wrappedSeed := entry.wrappedSeed
	if err != nil {
		if fresh {
			s.releaseOIDC(r)
		}
		matchedAccount.mu.Unlock()
		if errors.Is(err, errFull) {
			slowDown(w, time.Minute)
			return
		}
		storeError(w, err)
		return
	}
	if fresh {
		s.finishFreshOIDC(r, accountID, proof.thumb)
	}
	matchedAccount.mu.Unlock()
	respond(w, http.StatusOK, struct {
		Status       string `json:"status"`
		AccountID    string `json:"accountId"`
		PasskeyID    string `json:"passkeyId"`
		CredentialID string `json:"credentialId"`
		PRFSalt      string `json:"prfSalt"`
		WrappedSeed  string `json:"wrappedSeed"`
		tokenResponse
	}{
		Status:        "ok",
		AccountID:     accountID,
		PasskeyID:     passkeyID,
		CredentialID:  credentialID,
		PRFSalt:       prfSalt,
		WrappedSeed:   wrappedSeed,
		tokenResponse: issued,
	})
}
