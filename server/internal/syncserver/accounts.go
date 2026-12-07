// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"errors"
	"net/http"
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
	accountID := fields["account"]
	if len(enrol) == 0 {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	sum := sha256.Sum256([]byte(enrol[0]))
	if subtle.ConstantTimeCompare(sum[:], s.enrolHash[:]) != 1 && !s.enrolInvites.redeem(enrol[0], accountID, s.now()) {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	s.finishCreate(w, proof.thumb, accountID, authority, fields["name"])
}

func (s *Server) finishCreate(w http.ResponseWriter, thumb [32]byte, id string, authority []byte, name string) {
	if existing := s.store.get(id); existing != nil {
		s.idempotentCreate(w, existing, authority)
		return
	}
	created, err := s.store.create(id, authority, "", s.now())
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
