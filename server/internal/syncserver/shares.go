// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"encoding/binary"
	"errors"
	"io"
	"io/fs"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

const shareLifetime = 30 * 24 * time.Hour

type shareEntry struct {
	id      string
	expires time.Time
	oneView bool
	size    int64
}

type shareView struct {
	ID        string `json:"id"`
	ExpiresAt int64  `json:"expiresAt"`
	OneView   bool   `json:"oneView"`
}

type sharePage struct {
	Shares []shareView `json:"shares"`
	Next   string      `json:"next"`
	More   bool        `json:"more"`
}

type sharePublic struct {
	ExpiresAt  int64  `json:"expiresAt"`
	OneView    bool   `json:"oneView"`
	Ciphertext string `json:"ciphertext,omitempty"`
}

func compareShare(a, b shareEntry) int { return strings.Compare(a.id, b.id) }

func (a *account) loadShares() error {
	dir, err := a.childDir("shares")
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
		if !validID(entry.Name()) || !info.Mode().IsRegular() || info.Size() <= shareHeaderSize {
			return errors.New("invalid stored share")
		}
		header, err := readPrefix(filepath.Join(dir, entry.Name()), shareHeaderSize)
		if err != nil {
			return err
		}
		if binary.BigEndian.Uint64(header[:8]) != storageVersion || header[16] > 1 {
			return errors.New("invalid stored share")
		}
		sec := int64(binary.BigEndian.Uint64(header[8:16]))
		if sec < 0 {
			return errors.New("invalid stored share")
		}
		a.shares = append(a.shares, shareEntry{
			id: entry.Name(), expires: time.Unix(sec, 0).UTC(), oneView: header[16] == 1, size: info.Size(),
		})
		a.used += info.Size()
	}
	slices.SortFunc(a.shares, compareShare)
	for i := 1; i < len(a.shares); i++ {
		if a.shares[i-1].id == a.shares[i].id {
			return errors.New("repeated stored share")
		}
	}
	return nil
}

func (a *account) shareByID(id string) (shareEntry, bool) {
	index, ok := slices.BinarySearchFunc(a.shares, shareEntry{id: id}, compareShare)
	if !ok {
		return shareEntry{}, false
	}
	return a.shares[index], true
}

func shareBodyLimit(maxFile int64) int64 {
	if maxFile <= 0 {
		return 0
	}
	enc := maxFile / 3 * 4
	if maxFile%3 != 0 {
		enc += 4
	}
	const overhead = 1024
	if enc > math.MaxInt64-overhead {
		return math.MaxInt64
	}
	return enc + overhead
}

func (s *Server) createShare(w http.ResponseWriter, r *http.Request, a *account) {
	limit := shareBodyLimit(s.cfg.MaxFileBytes)
	a.mu.Lock()
	now := s.now()
	err := a.check(now, true)
	if err == nil {
		err = s.store.expireShares(a, now)
	}
	full := err == nil && len(a.shares) >= maxShares
	a.mu.Unlock()
	if err != nil {
		storeError(w, err)
		return
	}
	if full {
		slowDown(w, time.Minute)
		return
	}
	if r.ContentLength > limit {
		fail(w, http.StatusRequestEntityTooLarge, "too-large")
		return
	}
	select {
	case s.uploads <- struct{}{}:
		defer func() { <-s.uploads }()
	default:
		slowDown(w, time.Second)
		return
	}
	body, ok := decodeJSON[struct {
		ID         string `json:"id"`
		Ciphertext string `json:"ciphertext"`
		ExpiresAt  int64  `json:"expiresAt"`
		OneView    *bool  `json:"oneView"`
	}](w, r, limit)
	if !ok {
		return
	}
	raw, good := decodeBinary(body.Ciphertext)
	if good && int64(len(raw)) > s.cfg.MaxFileBytes {
		clear(raw)
		fail(w, http.StatusRequestEntityTooLarge, "too-large")
		return
	}
	expires := time.Unix(body.ExpiresAt, 0).UTC()
	now = s.now()
	if !validID(body.ID) || !good || len(raw) == 0 ||
		body.OneView == nil || !expires.After(now) || expires.After(now.Add(shareLifetime)) {
		clear(raw)
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	defer clear(raw)
	a.mu.Lock()
	defer a.mu.Unlock()
	if err = a.check(now, true); err != nil {
		storeError(w, err)
		return
	}
	if err = s.store.expireShares(a, now); err != nil {
		storeError(w, err)
		return
	}
	if _, found := a.shareByID(body.ID); found {
		fail(w, http.StatusConflict, "exists")
		return
	}
	if owner, taken := s.store.findShare(body.ID); taken && owner != a.id {
		fail(w, http.StatusConflict, "exists")
		return
	}
	if len(a.shares) >= maxShares {
		slowDown(w, time.Minute)
		return
	}
	entry := shareEntry{id: body.ID, expires: expires, oneView: *body.OneView, size: int64(shareHeaderSize + len(raw))}
	if entry.size > s.cfg.AccountQuotaBytes-a.used {
		storeError(w, errQuota)
		return
	}
	if err := a.writeShare(entry, raw); err != nil {
		if errors.Is(err, errExists) {
			fail(w, http.StatusConflict, "exists")
			return
		}
		storeError(w, err)
		return
	}
	if err := s.finishShare(a, entry); err != nil {
		if errors.Is(err, errExists) {
			fail(w, http.StatusConflict, "exists")
			return
		}
		storeError(w, err)
		return
	}
	respond(w, http.StatusCreated, struct {
		ID string `json:"id"`
	}{entry.id})
}

func (a *account) writeShare(entry shareEntry, ciphertext []byte) error {
	var header [shareHeaderSize]byte
	binary.BigEndian.PutUint64(header[:8], storageVersion)
	binary.BigEndian.PutUint64(header[8:16], uint64(entry.expires.Unix()))
	if entry.oneView {
		header[16] = 1
	}
	path := filepath.Join(a.dir, "shares", entry.id)
	err := writeAtomic(path, func(w io.Writer) error {
		if _, err := w.Write(header[:]); err != nil {
			return err
		}
		_, err := w.Write(ciphertext)
		return err
	})
	if err != nil {
		a.failed = true
		a.notify()
		return err
	}
	return nil
}

func (s *Server) finishShare(a *account, entry shareEntry) error {
	if !s.store.bindShare(entry.id, a.id) {
		path := filepath.Join(a.dir, "shares", entry.id)
		if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
			a.failed = true
			a.notify()
			return err
		}
		if err := syncDirectory(filepath.Dir(path)); err != nil {
			a.failed = true
			a.notify()
			return err
		}
		return errExists
	}
	index, _ := slices.BinarySearchFunc(a.shares, entry, compareShare)
	a.shares = slices.Insert(a.shares, index, entry)
	a.used += entry.size
	return nil
}

func (s *Server) listShares(w http.ResponseWriter, r *http.Request, a *account) {
	query, ok := parseQuery(r, "after", "limit")
	after := query.Get("after")
	limit, limitOK := s.pageLimit(query)
	if !ok || !limitOK || after != "" && !validID(after) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	if err := a.check(now, false); err != nil {
		storeError(w, err)
		return
	}
	live := make([]shareEntry, 0, len(a.shares))
	for _, entry := range a.shares {
		if now.Before(entry.expires) {
			live = append(live, entry)
		}
	}
	page := sharePage{Shares: []shareView{}, Next: after}
	index := 0
	if after != "" {
		var found bool
		index, found = slices.BinarySearchFunc(live, shareEntry{id: after}, compareShare)
		if found {
			index++
		}
	}
	end := index + min(len(live)-index, limit)
	for _, entry := range live[index:end] {
		page.Shares = append(page.Shares, shareView{entry.id, entry.expires.Unix(), entry.oneView})
	}
	if end > index {
		page.Next = live[end-1].id
	}
	page.More = end < len(live)
	respond(w, http.StatusOK, page)
}

func (s *Server) deleteShare(w http.ResponseWriter, r *http.Request, a *account, id string) {
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	if err := a.check(now, true); err != nil {
		storeError(w, err)
		return
	}
	entry, found := a.shareByID(id)
	if !found || !now.Before(entry.expires) {
		if found {
			if err := s.removeShare(a, entry); err != nil {
				storeError(w, err)
				return
			}
		}
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	if err := s.removeShare(a, entry); err != nil {
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) publicShare(w http.ResponseWriter, r *http.Request, id string, open bool) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	if !withoutBody(w, r) {
		return
	}
	if delay := s.limits.shares.take(s.limits.address(r), s.now()); delay > 0 {
		slowDown(w, delay)
		return
	}
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	owner, ok := s.store.findShare(id)
	var a *account
	if ok {
		a = s.store.get(owner)
	}
	if a == nil {
		if ok {
			s.store.unbindShare(id, owner)
		}
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	expires, oneView, ciphertext, err := s.readShare(a, id, open)
	if err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			fail(w, http.StatusNotFound, "not-found")
			return
		}
		storeError(w, err)
		return
	}
	defer clear(ciphertext)
	if open {
		respond(w, http.StatusOK, struct {
			Ciphertext string `json:"ciphertext"`
		}{binaryEncoding.EncodeToString(ciphertext)})
		return
	}
	body := sharePublic{ExpiresAt: expires, OneView: oneView}
	if !oneView {
		body.Ciphertext = binaryEncoding.EncodeToString(ciphertext)
	}
	respond(w, http.StatusOK, body)
}

func (s *Server) readShare(a *account, id string, open bool) (int64, bool, []byte, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	if err := a.check(now, false); err != nil {
		var moved movedError
		if errors.As(err, &moved) {
			return 0, false, nil, fs.ErrNotExist
		}
		return 0, false, nil, err
	}
	entry, found := a.shareByID(id)
	if !found || !now.Before(entry.expires) {
		if found {
			if err := s.removeShare(a, entry); err != nil {
				return 0, false, nil, err
			}
		}
		return 0, false, nil, fs.ErrNotExist
	}
	if !open && entry.oneView {
		return entry.expires.Unix(), true, nil, nil
	}
	ciphertext, err := shareCiphertext(filepath.Join(a.dir, "shares", entry.id), entry.size)
	if err != nil {
		return 0, false, nil, err
	}
	if open && entry.oneView {
		if err := s.removeShare(a, entry); err != nil {
			clear(ciphertext)
			return 0, false, nil, err
		}
	}
	return entry.expires.Unix(), entry.oneView, ciphertext, nil
}

func shareCiphertext(path string, size int64) ([]byte, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	defer clear(raw)
	if int64(len(raw)) != size || len(raw) <= shareHeaderSize || binary.BigEndian.Uint64(raw[:8]) != storageVersion {
		return nil, errors.New("invalid stored share")
	}
	return bytesClone(raw[shareHeaderSize:]), nil
}

func bytesClone(in []byte) []byte {
	out := make([]byte, len(in))
	copy(out, in)
	return out
}

func (s *Server) removeShare(a *account, entry shareEntry) error {
	index, ok := slices.BinarySearchFunc(a.shares, entry, compareShare)
	if !ok {
		return fs.ErrNotExist
	}
	if err := deleteShareFile(a, entry); err != nil {
		return err
	}
	s.store.unbindShare(entry.id, a.id)
	a.shares = slices.Delete(a.shares, index, index+1)
	return nil
}

func deleteShareFile(a *account, entry shareEntry) error {
	path := filepath.Join(a.dir, "shares", entry.id)
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	if info.Size() != entry.size {
		a.failed = true
		return errDisk
	}
	if err := os.Remove(path); err != nil {
		return err
	}
	if err := syncDirectory(filepath.Dir(path)); err != nil {
		a.failed = true
		a.notify()
		return err
	}
	a.used -= info.Size()
	return nil
}

func (s *diskStore) expireShares(a *account, now time.Time) error {
	var errs error
	kept := make([]shareEntry, 0, len(a.shares))
	for _, entry := range a.shares {
		if now.Before(entry.expires) {
			kept = append(kept, entry)
			continue
		}
		if err := deleteShareFile(a, entry); err != nil {
			kept = append(kept, entry)
			errs = errors.Join(errs, err)
			continue
		}
		s.unbindShare(entry.id, a.id)
	}
	a.shares = kept
	return errs
}

func (s *diskStore) expireLocked(a *account, now time.Time) error {
	return errors.Join(a.expireGrants(s, now), s.expireShares(a, now))
}
