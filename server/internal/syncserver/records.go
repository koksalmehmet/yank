// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"errors"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"
)

const maxFeedBytes = 8 << 20

type recordConflict struct {
	Error  string  `json:"error"`
	Record *record `json:"record"`
}

type positionResponse struct {
	Position uint64 `json:"position"`
}

type changePage struct {
	Records   []record `json:"records"`
	Next      uint64   `json:"next"`
	More      bool     `json:"more"`
	Inbox     int      `json:"inbox"`
	Libraries uint64   `json:"libraries"`
}

type recordPage struct {
	Records []recordEntry `json:"records"`
	Next    string        `json:"next"`
	More    bool          `json:"more"`
}

func (s *Server) getRecord(w http.ResponseWriter, r *http.Request, a *account, key recordKey) {
	if !validCollection(key.Collection) || !validID(key.ID) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	err := a.check(s.now(), false)
	entry, found := a.entry(key)
	var value record
	if err == nil && found {
		value, err = a.readRecord(entry)
	}
	a.mu.Unlock()

	switch {
	case err != nil:
		storeError(w, err)
	case !found:
		fail(w, http.StatusNotFound, "not-found")
	default:
		respond(w, http.StatusOK, value)
	}
}

func (s *Server) putRecord(w http.ResponseWriter, r *http.Request, a *account, key recordKey) {
	salt, saltOK := decodeBinary(r.Header.Get("Yank-Salt"))
	position, conditionOK := precondition(r.Header)
	if !validCollection(key.Collection) || !validID(key.ID) || !saltOK || len(salt) != 32 || !conditionOK {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	ciphertext, ok := readBody(w, r, s.cfg.MaxRecordBytes)
	if !ok {
		return
	}
	accepted, conflict, err := s.commitRecord(a, key, position, salt, ciphertext)
	switch {
	case err != nil:
		storeError(w, err)
	case accepted == 0:
		respond(w, http.StatusPreconditionFailed, recordConflict{"conflict", conflict})
	default:
		respond(w, http.StatusOK, positionResponse{accepted})
	}
}

func precondition(headers http.Header) (uint64, bool) {
	create, update := headers.Values("If-None-Match"), headers.Values("If-Match")
	if len(create) == 1 && create[0] == "*" && len(update) == 0 {
		return 0, true
	}
	if len(create) != 0 || len(update) != 1 {
		return 0, false
	}
	position, ok := quotedPosition(update[0])
	return position, ok && position != 0
}

func quotedPosition(tag string) (uint64, bool) {
	if len(tag) < 3 || tag[0] != '"' || tag[len(tag)-1] != '"' {
		return 0, false
	}
	tag = tag[1 : len(tag)-1]
	position, err := strconv.ParseUint(tag, 10, 64)
	return position, err == nil && strconv.FormatUint(position, 10) == tag
}

func (s *Server) commitRecord(a *account, key recordKey, position uint64, salt, ciphertext []byte) (uint64, *record, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), true); err != nil {
		return 0, nil, err
	}
	entry, found := a.entry(key)
	if entry.Position != position {
		if !found {
			return 0, nil, nil
		}
		value, err := a.readRecord(entry)
		return 0, &value, err
	}
	accepted, err := a.writeRecord(key, salt, ciphertext, s.cfg.AccountQuotaBytes)
	return accepted, nil, err
}

func (s *Server) changes(w http.ResponseWriter, r *http.Request, c caller) {
	query, ok := parseQuery(r, "after", "limit", "wait")
	after, afterOK := number(query, "after", 0)
	wait, waitOK := number(query, "wait", 0)
	limit, limitOK := s.pageLimit(query)
	if !ok || !afterOK || !waitOK || !limitOK {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	wait = min(wait, uint64(s.cfg.MaxWaitSeconds))
	timer := time.NewTimer(time.Duration(wait) * time.Second)
	defer timer.Stop()
	var baselineInbox int
	var baselineLibraries uint64
	var haveBaseline bool
	for {
		page, changed, err := s.readChanges(c.account, after, limit, c.grant.id)
		switch {
		case errors.Is(err, errGrantRevoked):
			failAccessToken(w)
			return
		case err != nil:
			storeError(w, err)
			return
		}
		if c.grant.kind == kindBrowser && !s.allowOIDC(w, r, oidcNeedBound, c.account.id, c.grant.thumb) {
			return
		}
		if len(page.Records) != 0 || wait == 0 ||
			(haveBaseline && (page.Inbox != baselineInbox || page.Libraries != baselineLibraries)) {
			respond(w, http.StatusOK, page)
			return
		}
		if !haveBaseline {
			baselineInbox = page.Inbox
			baselineLibraries = page.Libraries
			haveBaseline = true
		}
		select {
		case <-r.Context().Done():
			respond(w, http.StatusOK, page)
			return
		case <-timer.C:
			wait = 0
		case <-changed:
		}
	}
}

func (s *Server) readChanges(a *account, after uint64, limit int, grantID string) (changePage, <-chan struct{}, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	page := changePage{Records: []record{}, Next: after, Inbox: len(a.inbox), Libraries: a.libraryRev}
	if err := a.check(now, false); err != nil {
		return page, nil, err
	}
	if _, exists := a.grantByID(grantID); !exists {
		return page, nil, errGrantRevoked
	}
	index, found := slices.BinarySearchFunc(a.byPosition, recordEntry{Position: after}, comparePositions)
	if found {
		index++
	}
	var size int64
	for _, entry := range a.byPosition[index:] {
		if len(page.Records) == limit || len(page.Records) > 0 && size+entry.size > maxFeedBytes {
			page.More = true
			break
		}
		value, err := a.readRecord(entry)
		if err != nil {
			return page, nil, err
		}
		page.Records = append(page.Records, value)
		page.Next = entry.Position
		size += entry.size
	}
	return page, a.changed, nil
}

func (s *Server) listRecords(w http.ResponseWriter, r *http.Request, a *account) {
	query, ok := parseQuery(r, "after", "limit")
	after := query.Get("after")
	collection, id, _ := strings.Cut(after, "/")
	limit, limitOK := s.pageLimit(query)
	if !ok || !limitOK || after != "" && (!validCollection(collection) || !validID(id)) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	page, err := s.readList(a, after, limit, recordKey{collection, id})
	if err != nil {
		storeError(w, err)
		return
	}
	respond(w, http.StatusOK, page)
}

func (s *Server) readList(a *account, after string, limit int, key recordKey) (recordPage, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	page := recordPage{Records: []recordEntry{}, Next: after}
	if err := a.check(s.now(), false); err != nil {
		return page, err
	}
	var index int
	if after != "" {
		var found bool
		index, found = slices.BinarySearchFunc(a.byKey, recordEntry{recordKey: key}, compareKeys)
		if found {
			index++
		}
	}
	end := index + min(len(a.byKey)-index, limit)
	page.Records = append(page.Records, a.byKey[index:end]...)
	if end > index {
		page.Next = a.byKey[end-1].cursor()
	}
	page.More = end < len(a.byKey)
	return page, nil
}

func parseQuery(r *http.Request, allowed ...string) (url.Values, bool) {
	query, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil {
		return nil, false
	}
	for key, values := range query {
		if len(values) != 1 || !slices.Contains(allowed, key) {
			return nil, false
		}
	}
	return query, true
}

func number(query url.Values, name string, fallback uint64) (uint64, bool) {
	if !query.Has(name) {
		return fallback, true
	}
	value, err := strconv.ParseUint(query.Get(name), 10, 64)
	return value, err == nil
}

func (s *Server) pageLimit(query url.Values) (int, bool) {
	size := uint64(s.cfg.MaxPageSize)
	requested, ok := number(query, "limit", size)
	return int(min(requested, size)), ok && requested > 0
}
