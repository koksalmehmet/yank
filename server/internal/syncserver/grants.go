// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"crypto/subtle"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"time"
)

const (
	grantFileLimit = 64 << 10
	maxLiveAccess  = 256
	scopeAccount   = "account"
	scopeSession   = "session"
	kindApp        = "app"
	kindBrowser    = "browser"
)

type accessClass int

const (
	accessSession accessClass = iota
	accessAccountBrowser
	accessAccount
)

var (
	errInvalidGrant = errors.New("invalid stored grant")
	errGrantRevoked = errors.New("grant revoked")
	errForbidden    = errors.New("forbidden")
	errNotReady     = errors.New("successor not ready")
)

type grantLoc struct {
	account string
	id      string
}

type accessEntry struct {
	hash    [32]byte
	thumb   [32]byte
	expires time.Time
}

type grantEntry struct {
	id        string
	name      string
	kind      string
	scope     string
	created   time.Time
	lastUsed  time.Time
	thumb     [32]byte
	passkeyID string
	refresh   [32]byte
	ended     bool
	access    []accessEntry
}

type storedAccess struct {
	Hash    [32]byte  `json:"hash"`
	Thumb   [32]byte  `json:"thumb"`
	Expires time.Time `json:"expires"`
}

type storedGrant struct {
	Version   int            `json:"version"`
	Name      string         `json:"name"`
	Kind      string         `json:"kind"`
	Scope     string         `json:"scope"`
	Created   time.Time      `json:"created"`
	LastUsed  time.Time      `json:"lastUsed"`
	Thumb     [32]byte       `json:"thumb"`
	PasskeyID string         `json:"passkeyId,omitempty"`
	Refresh   [32]byte       `json:"refresh"`
	Ended     bool           `json:"ended,omitempty"`
	Access    []storedAccess `json:"access,omitempty"`
}

type grantView struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Kind       string `json:"kind"`
	Scope      string `json:"scope"`
	CreatedAt  int64  `json:"createdAt"`
	LastUsedAt int64  `json:"lastUsedAt"`
}

type tokenResponse struct {
	AccessToken  string `json:"access_token"`
	TokenType    string `json:"token_type"`
	ExpiresIn    int    `json:"expires_in"`
	RefreshToken string `json:"refresh_token,omitempty"`
	GrantID      string `json:"grant_id"`
}

type caller struct {
	account *account
	grant   grantEntry
}

func compareGrant(a, b grantEntry) int {
	if a.id < b.id {
		return -1
	}
	if a.id > b.id {
		return 1
	}
	return 0
}

func requestKind(r *http.Request) string {
	if hasOrigin(r) {
		return kindBrowser
	}
	return kindApp
}

func (a *account) loadGrants() error {
	dir, err := a.childDir("grants")
	if err != nil {
		return err
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	seenThumb := make(map[[32]byte]struct{}, len(entries))
	seenRefresh := make(map[[32]byte]struct{}, len(entries))
	seenAccess := make(map[[32]byte]struct{})
	for _, entry := range entries {
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if !validID(entry.Name()) || !info.Mode().IsRegular() {
			return errInvalidGrant
		}
		var stored storedGrant
		if err := readStoredJSON(filepath.Join(dir, entry.Name()), grantFileLimit, &stored); err != nil {
			return err
		}
		grant, err := grantFromStored(entry.Name(), stored)
		if err != nil {
			return err
		}
		if _, ok := seenThumb[grant.thumb]; ok {
			return errInvalidGrant
		}
		if _, ok := seenRefresh[grant.refresh]; ok {
			return errInvalidGrant
		}
		seenThumb[grant.thumb] = struct{}{}
		seenRefresh[grant.refresh] = struct{}{}
		for _, access := range grant.access {
			if _, ok := seenAccess[access.hash]; ok {
				return errInvalidGrant
			}
			seenAccess[access.hash] = struct{}{}
		}
		a.grants = append(a.grants, grant)
	}
	slices.SortFunc(a.grants, compareGrant)
	return nil
}

func grantFromStored(id string, stored storedGrant) (grantEntry, error) {
	if stored.Version != accountStorageVersion || !validName(stored.Name) ||
		(stored.Kind != kindApp && stored.Kind != kindBrowser) ||
		(stored.Scope != scopeAccount && stored.Scope != scopeSession) ||
		stored.Created.IsZero() || stored.LastUsed.IsZero() || stored.Refresh == [32]byte{} ||
		stored.Thumb == [32]byte{} || (stored.PasskeyID != "" && !validID(stored.PasskeyID)) ||
		len(stored.Access) > maxLiveAccess {
		return grantEntry{}, errInvalidGrant
	}
	access := make([]accessEntry, 0, len(stored.Access))
	seen := make(map[[32]byte]struct{}, len(stored.Access))
	for _, item := range stored.Access {
		if item.Hash == [32]byte{} || item.Thumb != stored.Thumb || item.Expires.IsZero() {
			return grantEntry{}, errInvalidGrant
		}
		if _, ok := seen[item.Hash]; ok {
			return grantEntry{}, errInvalidGrant
		}
		seen[item.Hash] = struct{}{}
		access = append(access, accessEntry{hash: item.Hash, thumb: item.Thumb, expires: item.Expires})
	}
	return grantEntry{
		id: id, name: stored.Name, kind: stored.Kind, scope: stored.Scope,
		created: stored.Created, lastUsed: stored.LastUsed, thumb: stored.Thumb,
		passkeyID: stored.PasskeyID, refresh: stored.Refresh, ended: stored.Ended, access: access,
	}, nil
}

func storedFromGrant(entry grantEntry) storedGrant {
	access := make([]storedAccess, 0, len(entry.access))
	for _, item := range entry.access {
		access = append(access, storedAccess{Hash: item.hash, Thumb: item.thumb, Expires: item.expires})
	}
	return storedGrant{
		Version: accountStorageVersion, Name: entry.name, Kind: entry.kind, Scope: entry.scope,
		Created: entry.created, LastUsed: entry.lastUsed, Thumb: entry.thumb, PasskeyID: entry.passkeyID,
		Refresh: entry.refresh, Ended: entry.ended, Access: access,
	}
}

func (a *account) saveGrant(entry grantEntry) error {
	if err := writeJSON(filepath.Join(a.dir, "grants", entry.id), storedFromGrant(entry)); err != nil {
		return err
	}
	index, ok := slices.BinarySearchFunc(a.grants, entry, compareGrant)
	if ok {
		a.grants[index] = entry
		return nil
	}
	a.grants = slices.Insert(a.grants, index, entry)
	return nil
}

func (a *account) grantByID(id string) (grantEntry, bool) {
	index, ok := slices.BinarySearchFunc(a.grants, grantEntry{id: id}, compareGrant)
	if !ok {
		return grantEntry{}, false
	}
	return a.grants[index], true
}

func (a *account) grantByThumb(thumb [32]byte) (grantEntry, bool) {
	var found grantEntry
	ok := false
	for _, entry := range a.grants {
		if subtle.ConstantTimeCompare(entry.thumb[:], thumb[:]) == 1 {
			found = entry
			ok = true
		}
	}
	return found, ok
}

func (g grantEntry) refreshLive(now time.Time) bool {
	return !g.ended && now.Before(g.lastUsed.Add(refreshLifetime))
}

func (a *account) liveGrantForThumb(thumb [32]byte, now time.Time) bool {
	entry, ok := a.grantByThumb(thumb)
	return ok && entry.refreshLive(now)
}

func (a *account) liveGrantCount(now time.Time, ignore [32]byte) int {
	count := 0
	for _, entry := range a.grants {
		if !entry.refreshLive(now) || subtle.ConstantTimeCompare(entry.thumb[:], ignore[:]) == 1 {
			continue
		}
		count++
	}
	return count
}

func (s *diskStore) bindRefresh(hash [32]byte, loc grantLoc) bool {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	if _, ok := s.grantRefresh[hash]; ok {
		return false
	}
	s.grantRefresh[hash] = loc
	return true
}

func (s *diskStore) bindAccess(hash [32]byte, loc grantLoc) bool {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	if _, ok := s.grantAccess[hash]; ok {
		return false
	}
	s.grantAccess[hash] = loc
	return true
}

func (s *diskStore) unbindRefresh(hash [32]byte, loc grantLoc) {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	if s.grantRefresh[hash] == loc {
		delete(s.grantRefresh, hash)
	}
}

func (s *diskStore) unbindAccess(hash [32]byte, loc grantLoc) {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	if s.grantAccess[hash] == loc {
		delete(s.grantAccess, hash)
	}
}

func (s *diskStore) findRefresh(hash [32]byte) (grantLoc, bool) {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	loc, ok := s.grantRefresh[hash]
	return loc, ok
}

func (s *diskStore) findAccess(hash [32]byte) (grantLoc, bool) {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	loc, ok := s.grantAccess[hash]
	return loc, ok
}

func (s *diskStore) unbindGrant(accountID string, entry grantEntry) {
	loc := grantLoc{account: accountID, id: entry.id}
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	if s.grantRefresh[entry.refresh] == loc {
		delete(s.grantRefresh, entry.refresh)
	}
	for _, access := range entry.access {
		if s.grantAccess[access.hash] == loc {
			delete(s.grantAccess, access.hash)
		}
	}
}

func (a *account) deleteGrantLocked(store *diskStore, id string, clearFreeze bool, now time.Time) error {
	index, ok := slices.BinarySearchFunc(a.grants, grantEntry{id: id}, compareGrant)
	if !ok {
		return nil
	}
	entry := a.grants[index]
	path := filepath.Join(a.dir, "grants", id)
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		return err
	}
	if err := syncDirectory(filepath.Dir(path)); err != nil {
		a.failed = true
		a.notify()
		return err
	}
	store.unbindGrant(a.id, entry)
	clear(entry.refresh[:])
	for i := range entry.access {
		clear(entry.access[i].hash[:])
	}
	a.grants = slices.Delete(a.grants, index, index+1)
	if clearFreeze {
		if err := a.clearFreezeHeld(entry.thumb, now); err != nil {
			a.notify()
			return err
		}
	}
	a.notify()
	return nil
}

func (a *account) clearFreezeHeld(thumb [32]byte, now time.Time) error {
	if !now.Before(a.state.FrozenUntil) || len(a.state.FreezeThumb) != 32 ||
		subtle.ConstantTimeCompare(a.state.FreezeThumb, thumb[:]) != 1 {
		return nil
	}
	state := a.state
	state.FrozenUntil = time.Time{}
	state.FreezeStart = time.Time{}
	state.FreezeThumb = nil
	state.FreezeSuccessors = nil
	return a.saveState(state)
}

func (a *account) issueGrantLocked(store *diskStore, name, kind, scope, passkeyID string, thumb [32]byte, now time.Time, keepPasskey bool) (tokenResponse, error) {
	if !a.state.MovedAt.IsZero() {
		return tokenResponse{}, movedError{a.state.Successor}
	}
	if now.Before(a.state.FrozenUntil) {
		return tokenResponse{}, errFrozen
	}
	if a.liveGrantCount(now, thumb) >= maxGrants {
		return tokenResponse{}, errFull
	}
	if old, ok := a.grantByThumb(thumb); ok {
		if keepPasskey && passkeyID == "" {
			passkeyID = old.passkeyID
		}
		if err := a.deleteGrantLocked(store, old.id, false, now); err != nil {
			return tokenResponse{}, err
		}
	}
	refreshText, refreshHash, err := newSecret()
	if err != nil {
		return tokenResponse{}, err
	}
	accessText, accessHash, err := newSecret()
	if err != nil {
		return tokenResponse{}, err
	}
	id, err := freshID(func(id string) bool {
		_, taken := a.grantByID(id)
		return taken
	})
	if err != nil {
		return tokenResponse{}, err
	}
	loc := grantLoc{account: a.id, id: id}
	if !store.bindRefresh(refreshHash, loc) {
		return tokenResponse{}, errDisk
	}
	if !store.bindAccess(accessHash, loc) {
		store.unbindRefresh(refreshHash, loc)
		return tokenResponse{}, errDisk
	}
	entry := grantEntry{
		id: id, name: name, kind: kind, scope: scope, created: now, lastUsed: now,
		thumb: thumb, passkeyID: passkeyID, refresh: refreshHash,
		access: []accessEntry{{hash: accessHash, thumb: thumb, expires: now.Add(accessLifetime)}},
	}
	if err := a.saveGrant(entry); err != nil {
		store.unbindRefresh(refreshHash, loc)
		store.unbindAccess(accessHash, loc)
		a.failed = true
		a.notify()
		return tokenResponse{}, err
	}
	return tokenResponse{
		AccessToken: accessText, TokenType: "DPoP", ExpiresIn: int(accessLifetime / time.Second),
		RefreshToken: refreshText, GrantID: id,
	}, nil
}

func pruneAccess(access []accessEntry, now time.Time) (kept, dropped []accessEntry) {
	for _, item := range access {
		if now.Before(item.expires) {
			kept = append(kept, item)
			continue
		}
		dropped = append(dropped, item)
	}
	return kept, dropped
}

func dropSoonest(access []accessEntry) (accessEntry, []accessEntry) {
	index := 0
	for i := 1; i < len(access); i++ {
		if access[i].expires.Before(access[index].expires) {
			index = i
		}
	}
	dropped := access[index]
	return dropped, append(access[:index], access[index+1:]...)
}

func (a *account) issueAccessLocked(store *diskStore, entry grantEntry, now time.Time) (string, error) {
	secret, hash, err := newSecret()
	if err != nil {
		return "", err
	}
	loc := grantLoc{account: a.id, id: entry.id}
	if !store.bindAccess(hash, loc) {
		return "", errDisk
	}
	kept, dropped := pruneAccess(entry.access, now)
	entry.access = kept
	for len(entry.access) >= maxLiveAccess {
		extra, rest := dropSoonest(entry.access)
		dropped = append(dropped, extra)
		entry.access = rest
	}
	entry.access = append(entry.access, accessEntry{hash: hash, thumb: entry.thumb, expires: now.Add(accessLifetime)})
	entry.lastUsed = now
	if err := a.saveGrant(entry); err != nil {
		store.unbindAccess(hash, loc)
		a.failed = true
		a.notify()
		return "", err
	}
	for _, item := range dropped {
		store.unbindAccess(item.hash, loc)
	}
	return secret, nil
}

func (a *account) touchGrantLocked(id string, now time.Time) error {
	if !a.state.MovedAt.IsZero() {
		return movedError{a.state.Successor}
	}
	entry, ok := a.grantByID(id)
	if !ok || entry.ended {
		return errGrantRevoked
	}
	if elapsed := now.Sub(entry.lastUsed); elapsed >= 0 && elapsed < lastSeenInterval {
		return nil
	}
	entry.lastUsed = now
	if err := a.saveGrant(entry); err != nil {
		a.failed = true
		a.notify()
		return err
	}
	return nil
}

func (a *account) endGrantsLocked() error {
	for _, entry := range a.grants {
		if entry.ended {
			continue
		}
		entry.ended = true
		if err := a.saveGrant(entry); err != nil {
			return err
		}
	}
	a.notify()
	return nil
}

func (a *account) revokePasskeyGrantsLocked(store *diskStore, passkeyID string, now time.Time) ([][32]byte, error) {
	if passkeyID == "" {
		return nil, nil
	}
	var thumbs [][32]byte
	for _, entry := range a.grants {
		if entry.passkeyID == passkeyID {
			thumbs = append(thumbs, entry.thumb)
		}
	}
	for _, thumb := range thumbs {
		entry, ok := a.grantByThumb(thumb)
		if !ok || entry.passkeyID != passkeyID {
			continue
		}
		if err := a.deleteGrantLocked(store, entry.id, true, now); err != nil {
			return thumbs, err
		}
	}
	return thumbs, nil
}

func (a *account) pruneOrphanPasskeyGrants(store *diskStore) error {
	if !a.state.MovedAt.IsZero() {
		return nil
	}
	var err error
	for _, entry := range append([]grantEntry(nil), a.grants...) {
		if entry.ended || entry.passkeyID == "" {
			continue
		}
		if _, _, exists := a.passkeyByID(entry.passkeyID); exists {
			continue
		}
		err = errors.Join(err, a.deleteGrantLocked(store, entry.id, true, time.Time{}))
	}
	return err
}

func (a *account) expireGrants(store *diskStore, now time.Time) error {
	if !a.state.MovedAt.IsZero() {
		return nil
	}
	var errs error
	for _, entry := range append([]grantEntry(nil), a.grants...) {
		if entry.ended {
			continue
		}
		if now.Before(entry.lastUsed.Add(refreshLifetime)) {
			kept, dropped := pruneAccess(entry.access, now)
			if len(dropped) == 0 {
				continue
			}
			entry.access = kept
			if err := a.saveGrant(entry); err != nil {
				errs = errors.Join(errs, err)
				continue
			}
			loc := grantLoc{account: a.id, id: entry.id}
			for _, item := range dropped {
				store.unbindAccess(item.hash, loc)
			}
			continue
		}
		errs = errors.Join(errs, a.deleteGrantLocked(store, entry.id, true, now))
	}
	return errs
}

func accessFound(entry grantEntry, hash [32]byte, now time.Time) (live bool, found bool) {
	matched := 0
	current := 0
	for _, item := range entry.access {
		equal := subtle.ConstantTimeCompare(item.hash[:], hash[:])
		matched |= equal
		if equal == 1 && now.Before(item.expires) {
			current = 1
		}
	}
	return current == 1, matched == 1
}

func (s *Server) authorize(w http.ResponseWriter, r *http.Request, class accessClass) (caller, bool) {
	token, tokenOK := dpopAuthorization(r)
	if !tokenOK {
		failAccessToken(w)
		return caller{}, false
	}
	proof, ok := s.acceptDPoP(w, r, token, false, true)
	if !ok {
		return caller{}, false
	}
	sum, valid := secretHash(token)
	loc, found := s.store.findAccess(sum)
	account := s.store.get(loc.account)
	if !valid || !found || account == nil {
		failAccessToken(w)
		return caller{}, false
	}
	now := s.now()
	account.mu.Lock()
	entry, exists := account.grantByID(loc.id)
	live, present := accessFound(entry, sum, now)
	kind := entry.kind
	thumb := entry.thumb
	successor := account.state.Successor
	moved := !account.state.MovedAt.IsZero() || (exists && entry.ended)
	var checkErr error
	if exists && present && !moved {
		checkErr = account.check(now, false)
	}
	account.mu.Unlock()
	if !exists || !present {
		failAccessToken(w)
		return caller{}, false
	}
	if subtle.ConstantTimeCompare(thumb[:], proof.thumb[:]) != 1 {
		failDPoP(w, true)
		return caller{}, false
	}
	if kind != requestKind(r) {
		fail(w, http.StatusForbidden, "forbidden")
		return caller{}, false
	}
	if moved {
		respond(w, http.StatusGone, movedResponse{Error: "moved", Successor: successor})
		return caller{}, false
	}
	if !live {
		failAccessToken(w)
		return caller{}, false
	}
	if checkErr != nil {
		storeError(w, checkErr)
		return caller{}, false
	}
	if !grantAllows(entry, class) {
		fail(w, http.StatusForbidden, "forbidden")
		return caller{}, false
	}
	if kind == kindBrowser && !s.allowOIDC(w, r, oidcNeedBound, account.id, thumb) {
		return caller{}, false
	}
	if delay := s.limits.account(account.id, s.now()); delay > 0 {
		slowDown(w, delay)
		return caller{}, false
	}
	account.mu.Lock()
	if err := account.touchGrantLocked(entry.id, s.now()); err != nil {
		account.mu.Unlock()
		if errors.Is(err, errGrantRevoked) {
			failAccessToken(w)
		} else {
			storeError(w, err)
		}
		return caller{}, false
	}
	entry, _ = account.grantByID(entry.id)
	account.mu.Unlock()
	return caller{account: account, grant: entry}, true
}

func grantAllows(entry grantEntry, class accessClass) bool {
	switch class {
	case accessSession:
		return entry.scope == scopeAccount || entry.scope == scopeSession
	case accessAccountBrowser:
		return entry.scope == scopeAccount
	case accessAccount:
		return entry.scope == scopeAccount && entry.kind == kindApp
	default:
		return false
	}
}

func (s *Server) listGrants(w http.ResponseWriter, r *http.Request, a *account) {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	if err := a.check(now, false); err != nil {
		storeError(w, err)
		return
	}
	page := struct {
		Grants []grantView `json:"grants"`
	}{Grants: []grantView{}}
	for _, entry := range a.grants {
		if !entry.refreshLive(now) {
			continue
		}
		page.Grants = append(page.Grants, grantView{
			ID: entry.id, Name: entry.name, Kind: entry.kind, Scope: entry.scope,
			CreatedAt: entry.created.Unix(), LastUsedAt: entry.lastUsed.Unix(),
		})
	}
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusOK, page)
}

func (s *Server) deleteGrant(w http.ResponseWriter, r *http.Request, c caller, id string) {
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a := c.account
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	if err := a.check(now, false); err != nil {
		storeError(w, err)
		return
	}
	entry, ok := a.grantByID(id)
	if !ok {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	if id != c.grant.id && c.grant.scope != scopeAccount {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if err := a.deleteGrantLocked(s.store, id, true, now); err != nil {
		storeError(w, err)
		return
	}
	s.revokeOIDCThumb(a.id, entry.thumb)
	w.WriteHeader(http.StatusNoContent)
}
