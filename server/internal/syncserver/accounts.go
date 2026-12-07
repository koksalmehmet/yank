// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"errors"
	"net/http"
	"slices"
	"time"
)

func hasOrigin(r *http.Request) bool {
	return len(r.Header.Values("Origin")) > 0
}

func (s *Server) blockSignIn(w http.ResponseWriter, r *http.Request) bool {
	if delay := s.limits.signIns.blocked(s.limits.address(r), s.now()); delay > 0 {
		slowDown(w, delay)
		return true
	}
	return false
}

func (s *Server) failSignIn(w http.ResponseWriter, r *http.Request) {
	if delay := s.limits.signIns.take(s.limits.address(r), s.now()); delay > 0 {
		slowDown(w, delay)
		return
	}
	fail(w, http.StatusUnauthorized, "unauthorized")
}

func (s *Server) createAccount(w http.ResponseWriter, r *http.Request) {
	if hasOrigin(r) {
		s.failSignIn(w, r)
		return
	}
	accessToken, _ := dpopAuthorization(r)
	proof, ok := s.acceptDPoP(w, r, accessToken, true, false)
	if !ok {
		return
	}
	fields, ok := s.readForm(w, r)
	if !ok {
		return
	}
	if !exactFields(fields, "account", "authority_key", "name") || !validID(fields["account"]) || !validName(fields["name"]) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	authority, keyOK := decodeFixed(fields["authority_key"], x25519KeySize)
	if !keyOK || !acceptableInboxKey(authority) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	enrol := r.Header.Values("Yank-Enrol")
	authorization := r.Header.Values("Authorization")
	if len(enrol) > 1 || len(authorization) > 1 || (len(enrol) > 0 && len(authorization) > 0) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if len(enrol) == 0 && len(authorization) == 0 {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	accountID := fields["account"]
	var predecessor *account
	if len(enrol) == 1 {
		sum := sha256.Sum256([]byte(enrol[0]))
		if subtle.ConstantTimeCompare(sum[:], s.enrolHash[:]) != 1 && !s.enrolInvites.redeem(enrol[0], accountID, s.now()) {
			fail(w, http.StatusForbidden, "forbidden")
			return
		}
	} else {
		predecessor = s.stagingPredecessor(w, r, accessToken, proof.thumb, accountID)
		if predecessor == nil {
			return
		}
	}
	s.finishCreate(w, predecessor, proof.thumb, accountID, authority, fields["name"])
}

func (s *Server) stagingPredecessor(w http.ResponseWriter, r *http.Request, token string, thumb [32]byte, successor string) *account {
	if token == "" {
		failAccessToken(w)
		return nil
	}
	sum, valid := secretHash(token)
	loc, found := s.store.findAccess(sum)
	account := s.store.get(loc.account)
	if !valid || !found || account == nil {
		failAccessToken(w)
		return nil
	}
	account.mu.Lock()
	defer account.mu.Unlock()
	entry, exists := account.grantByID(loc.id)
	live, present := accessFound(entry, sum, s.now())
	if !exists || !present {
		failAccessToken(w)
		return nil
	}
	if subtle.ConstantTimeCompare(entry.thumb[:], thumb[:]) != 1 {
		failDPoP(w, false)
		return nil
	}
	if entry.ended || !account.state.MovedAt.IsZero() {
		respond(w, http.StatusGone, movedResponse{Error: "moved", Successor: account.state.Successor})
		return nil
	}
	if !live {
		failAccessToken(w)
		return nil
	}
	if err := account.check(s.now(), false); err != nil {
		storeError(w, err)
		return nil
	}
	if entry.kind != kindApp || entry.scope != scopeAccount || !account.freezeCovers(s.now(), thumb, successor) {
		fail(w, http.StatusForbidden, "forbidden")
		return nil
	}
	if delay := s.limits.account(account.id, s.now()); delay > 0 {
		slowDown(w, delay)
		return nil
	}
	if err := account.touchGrantLocked(entry.id, s.now()); err != nil {
		storeError(w, err)
		return nil
	}
	return account
}

func (s *Server) finishCreate(w http.ResponseWriter, predecessor *account, thumb [32]byte, id string, authority []byte, name string) {
	from := ""
	if predecessor != nil {
		from = predecessor.id
		predecessor.mu.Lock()
		if existing := s.store.get(id); existing != nil {
			predecessor.mu.Unlock()
			s.idempotentStaging(w, predecessor, existing, thumb, id, authority)
			return
		}
		if !predecessor.freezeCovers(s.now(), thumb, id) {
			predecessor.mu.Unlock()
			fail(w, http.StatusForbidden, "forbidden")
			return
		}
		created, err := s.store.create(id, authority, from, s.now())
		predecessor.mu.Unlock()
		if errors.Is(err, errExists) {
			if existing := s.store.get(id); existing != nil {
				s.idempotentStaging(w, predecessor, existing, thumb, id, authority)
				return
			}
			storeError(w, err)
			return
		}
		s.finishNewAccount(w, created, err, name, thumb)
		return
	}
	if existing := s.store.get(id); existing != nil {
		s.idempotentCreate(w, existing, authority)
		return
	}
	created, err := s.store.create(id, authority, from, s.now())
	if errors.Is(err, errExists) {
		if existing := s.store.get(id); existing != nil {
			s.idempotentCreate(w, existing, authority)
			return
		}
		storeError(w, err)
		return
	}
	s.finishNewAccount(w, created, err, name, thumb)
}

func (s *Server) finishNewAccount(w http.ResponseWriter, created *account, err error, name string, thumb [32]byte) {
	if err != nil {
		storeError(w, err)
		return
	}
	created.mu.Lock()
	issued, err := created.issueGrantLocked(s.store, name, kindApp, scopeAccount, "", thumb, s.now(), false)
	if err != nil {
		_ = s.store.remove(created)
		created.mu.Unlock()
		if errors.Is(err, errFull) {
			slowDown(w, time.Minute)
			return
		}
		storeError(w, err)
		return
	}
	created.mu.Unlock()
	respond(w, http.StatusCreated, issued)
}

func (s *Server) idempotentStaging(w http.ResponseWriter, predecessor, existing *account, thumb [32]byte, successor string, authority []byte) {
	unlock := lockBoth(predecessor, existing)
	defer unlock()
	if !predecessor.freezeCovers(s.now(), thumb, successor) {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if existing.state.Predecessor != predecessor.id || !bytes.Equal(existing.state.AuthorityKey, authority) {
		fail(w, http.StatusConflict, "exists")
		return
	}
	w.WriteHeader(http.StatusOK)
}

func (s *Server) idempotentCreate(w http.ResponseWriter, existing *account, authority []byte) {
	existing.mu.Lock()
	same := bytes.Equal(existing.state.AuthorityKey, authority)
	existing.mu.Unlock()
	if !same {
		fail(w, http.StatusConflict, "exists")
		return
	}
	w.WriteHeader(http.StatusOK)
}

func (a *account) freezeCovers(now time.Time, thumb [32]byte, successor string) bool {
	if !now.Before(a.state.FrozenUntil) || len(a.state.FreezeThumb) != x25519KeySize {
		return false
	}
	if subtle.ConstantTimeCompare(a.state.FreezeThumb, thumb[:]) != 1 {
		return false
	}
	return slices.Contains(a.state.FreezeSuccessors, successor)
}

func (s *Server) freezeAccount(w http.ResponseWriter, r *http.Request, a *account, thumb [32]byte) {
	body, ok := decodeJSON[struct {
		Successor string `json:"successor"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	if !validID(body.Successor) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if body.Successor == a.id {
		fail(w, http.StatusConflict, "exists")
		return
	}
	other := s.store.get(body.Successor)
	var unlock func()
	if other != nil {
		unlock = lockBoth(a, other)
	} else {
		a.mu.Lock()
		unlock = a.mu.Unlock
	}
	defer unlock()
	now := s.now()
	if err := a.check(now, false); err != nil {
		storeError(w, err)
		return
	}
	inForce := now.Before(a.state.FrozenUntil)
	if inForce {
		if len(a.state.FreezeThumb) != x25519KeySize || subtle.ConstantTimeCompare(a.state.FreezeThumb, thumb[:]) != 1 {
			fail(w, http.StatusForbidden, "forbidden")
			return
		}
	}
	if other != nil && s.store.get(other.id) == other && other.state.Predecessor != a.id {
		fail(w, http.StatusConflict, "exists")
		return
	}
	state := a.state
	if !inForce {
		state.FreezeStart = now
		state.FreezeThumb = append([]byte(nil), thumb[:]...)
		state.FreezeSuccessors = nil
	}
	if !slices.Contains(state.FreezeSuccessors, body.Successor) {
		if len(state.FreezeSuccessors) >= maxFreezeSuccessors {
			slowDown(w, time.Minute)
			return
		}
		state.FreezeSuccessors = append(state.FreezeSuccessors, body.Successor)
	}
	until := now.Add(freezeTime)
	limit := state.FreezeStart.Add(freezeAttempt)
	if until.After(limit) {
		until = limit
	}
	state.FrozenUntil = until
	if err := a.saveState(state); err != nil {
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

type moveConflict struct {
	Error    string `json:"error"`
	Position uint64 `json:"position"`
}

func (a *account) newestPosition() uint64 {
	if len(a.byPosition) == 0 {
		return 0
	}
	return a.byPosition[len(a.byPosition)-1].Position
}

func (a *account) hasAccountMarker() bool {
	_, ok := a.entry(recordKey{Collection: "account", ID: accountMarkerID})
	return ok
}

func (s *Server) linkedSuccessor(source, dest *account, thumb [32]byte, now time.Time) bool {
	return source.freezeCovers(now, thumb, dest.id) && dest.state.Predecessor == source.id && dest.liveGrantForThumb(thumb, now)
}

func (s *Server) moveAccount(w http.ResponseWriter, r *http.Request, a *account, thumb [32]byte) {
	body, ok := decodeJSON[struct {
		Successor string `json:"successor"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	match := r.Header.Values("If-Match")
	if !validID(body.Successor) || body.Successor == a.id || len(match) != 1 {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	expected, ok := quotedPosition(match[0])
	if !ok {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	dest := s.store.get(body.Successor)
	if dest == nil {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if delay := s.limits.account(dest.id, s.now()); delay > 0 {
		slowDown(w, delay)
		return
	}
	unlock := lockBoth(a, dest)
	now := s.now()
	if err := a.check(now, false); err != nil {
		unlock()
		storeError(w, err)
		return
	}
	if a.purging || dest.purging || s.store.get(dest.id) != dest {
		unlock()
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if !s.linkedSuccessor(a, dest, thumb, now) {
		unlock()
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if !dest.hasAccountMarker() {
		unlock()
		fail(w, http.StatusConflict, "not-ready")
		return
	}
	if newest := a.newestPosition(); newest != expected {
		unlock()
		respond(w, http.StatusPreconditionFailed, moveConflict{Error: "conflict", Position: newest})
		return
	}
	if err := dest.check(now, true); err != nil {
		unlock()
		storeError(w, err)
		return
	}
	state := a.state
	state.MovedAt = now
	state.Successor = dest.id
	if err := a.saveState(state); err != nil {
		unlock()
		storeError(w, err)
		return
	}
	grantErr := a.endGrantsLocked()
	s.revokeOIDCAccount(a.id)
	notifyIDs, cleanupErr := s.store.cleanMovedAccountLocked(a)
	var activationErr error
	if dest.state.Predecessor != "" {
		activated := dest.state
		activated.Predecessor = ""
		activationErr = dest.saveState(activated)
	}
	a.notify()
	unlock()

	s.notifyLibraryMembers(notifyIDs)
	if err := errors.Join(grantErr, cleanupErr, activationErr); err != nil {
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
