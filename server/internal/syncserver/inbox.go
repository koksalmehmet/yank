// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"io"
	"io/fs"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

var (
	errFull            = errors.New("full")
	errNoInbox         = errors.New("no inbox key")
	errInboxKeyChanged = errors.New("inbox key changed")
)

type tokenLoc struct {
	account string
	id      string
}

type tokenEntry struct {
	id       string
	name     string
	kind     string
	hash     [32]byte
	created  time.Time
	lastUsed time.Time
}

type inboxEntry struct {
	id       string
	received time.Time
	size     int64
}

type storedToken struct {
	Version  int       `json:"version"`
	Name     string    `json:"name"`
	Kind     string    `json:"kind"`
	Hash     [32]byte  `json:"hash"`
	Created  time.Time `json:"created"`
	LastUsed time.Time `json:"lastUsed,omitzero"`
}

type inboxAttachment struct {
	Name string `json:"name"`
	Mime string `json:"mime"`
	Data string `json:"data"`
}

type inboxDocument struct {
	V           int               `json:"v"`
	Text        string            `json:"text"`
	Title       string            `json:"title,omitempty"`
	Sender      string            `json:"sender,omitempty"`
	Source      string            `json:"source"`
	Kind        string            `json:"kind"`
	ReceivedAt  int64             `json:"receivedAt"`
	Attachments []inboxAttachment `json:"attachments,omitempty"`
}

type tokenView struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Kind     string `json:"kind"`
	Created  int64  `json:"created"`
	LastUsed int64  `json:"lastUsed,omitempty"`
}

type inboxView struct {
	ID         string `json:"id"`
	Enc        string `json:"enc"`
	Ciphertext string `json:"ciphertext"`
	ReceivedAt int64  `json:"receivedAt"`
	Source     string `json:"source,omitempty"`
	Kind       string `json:"kind,omitempty"`
}

type sealedInboxPost struct {
	ID         string  `json:"id"`
	InboxKey   string  `json:"inboxKey"`
	InboxXWing *string `json:"inboxXWing,omitempty"`
	Enc        string  `json:"enc"`
	Ciphertext string  `json:"ciphertext"`
}

type inboxPage struct {
	Items []inboxView `json:"items"`
	Next  string      `json:"next"`
	More  bool        `json:"more"`
}

type tokenPage struct {
	Tokens []tokenView `json:"tokens"`
}

func compareInbox(a, b inboxEntry) int { return strings.Compare(a.id, b.id) }

func compareToken(a, b tokenEntry) int { return strings.Compare(a.id, b.id) }

func (a *account) loadInbox() error {
	dir, err := a.childDir("inbox")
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
			return errors.New("invalid stored inbox item")
		}
		path := filepath.Join(dir, entry.Name())
		headerLen, err := inboxFileHeaderLen(path, info.Size())
		if err != nil {
			return err
		}
		header, err := readPrefix(path, headerLen)
		if err != nil {
			return err
		}
		received, _, _, _, _, err := inboxStoredMeta(header)
		if err != nil {
			return err
		}
		a.inbox = append(a.inbox, inboxEntry{entry.Name(), received, info.Size()})
		a.used += info.Size()
	}
	slices.SortFunc(a.inbox, compareInbox)
	for i := 1; i < len(a.inbox); i++ {
		if a.inbox[i-1].id == a.inbox[i].id {
			return errors.New("repeated stored inbox item")
		}
	}
	return nil
}

func (a *account) loadTokens() error {
	dir, err := a.childDir("tokens")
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
			return errors.New("invalid stored inbox token")
		}
		var stored storedToken
		if err := readStoredJSON(filepath.Join(dir, entry.Name()), metadataFileLimit, &stored); err != nil {
			return err
		}
		if stored.Version != storageVersion || !validName(stored.Name) || !validKind(stored.Kind) || stored.Created.IsZero() {
			return errors.New("invalid stored inbox token")
		}
		a.tokens = append(a.tokens, tokenEntry{
			id: entry.Name(), name: stored.Name, kind: stored.Kind, hash: stored.Hash,
			created: stored.Created, lastUsed: stored.LastUsed,
		})
	}
	slices.SortFunc(a.tokens, compareToken)
	for i := 1; i < len(a.tokens); i++ {
		if a.tokens[i-1].id == a.tokens[i].id {
			return errors.New("repeated stored inbox token")
		}
	}
	return nil
}

func readPrefix(path string, n int) ([]byte, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	buf := make([]byte, n)
	if _, err := io.ReadFull(file, buf); err != nil {
		return nil, errors.New("invalid stored file")
	}
	return buf, nil
}

func (a *account) inboxByID(id string) (inboxEntry, bool) {
	index, ok := slices.BinarySearchFunc(a.inbox, inboxEntry{id: id}, compareInbox)
	if !ok {
		return inboxEntry{}, false
	}
	return a.inbox[index], true
}

func (a *account) tokenByID(id string) (tokenEntry, bool) {
	index, ok := slices.BinarySearchFunc(a.tokens, tokenEntry{id: id}, compareToken)
	if !ok {
		return tokenEntry{}, false
	}
	return a.tokens[index], true
}

func (a *account) saveToken(entry tokenEntry) error {
	return writeJSON(filepath.Join(a.dir, "tokens", entry.id), storedToken{
		Version: storageVersion, Name: entry.name, Kind: entry.kind, Hash: entry.hash,
		Created: entry.created, LastUsed: entry.lastUsed,
	})
}

func freshID(taken func(string) bool) (string, error) {
	for range 8 {
		id, err := randomID()
		if err != nil {
			return "", err
		}
		if !taken(id) {
			return id, nil
		}
	}
	return "", errDisk
}

func contentType(header string) (string, bool) {
	if header == "" {
		return "", false
	}
	media, params, err := mime.ParseMediaType(header)
	if err != nil {
		return "", false
	}
	if charset, ok := params["charset"]; ok && !strings.EqualFold(charset, "utf-8") && !strings.EqualFold(charset, "us-ascii") {
		return "", false
	}
	return strings.ToLower(media), true
}

func (s *Server) authorizeInbox(w http.ResponseWriter, r *http.Request, kind string) (*account, tokenEntry, bool) {
	if s.blockSignIn(w, r) {
		return nil, tokenEntry{}, false
	}
	hash, valid := bearerHash(r.Header.Get("Authorization"))
	if !valid {
		s.failSignIn(w, r)
		return nil, tokenEntry{}, false
	}
	loc, ok := s.store.findToken(hash)
	a := (*account)(nil)
	if ok {
		a = s.store.get(loc.account)
	}
	if a == nil {
		s.failSignIn(w, r)
		return nil, tokenEntry{}, false
	}
	a.mu.Lock()
	token, found := a.tokenByID(loc.id)
	match := found && subtle.ConstantTimeCompare(token.hash[:], hash[:]) == 1 && (kind == "" || token.kind == kind)
	var err error
	if match {
		err = a.check(s.now(), false)
	}
	a.mu.Unlock()
	if !match {
		s.failSignIn(w, r)
		return nil, tokenEntry{}, false
	}
	if err != nil {
		storeError(w, err)
		return nil, tokenEntry{}, false
	}
	return a, token, true
}

func (s *Server) getInboxKey(w http.ResponseWriter, a *account) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), false); err != nil {
		storeError(w, err)
		return
	}
	record, ok := storedInboxRecord(a.state.InboxKey)
	if !ok {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	defer record.clear()
	respond(w, http.StatusOK, struct {
		Record string `json:"record"`
	}{Record: binaryEncoding.EncodeToString(record.raw)})
}

func (s *Server) putInboxKey(w http.ResponseWriter, r *http.Request, a *account) {
	body, ok := decodeJSON[struct {
		Record string `json:"record"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	raw, good := decodeBinary(body.Record)
	rec, parsed := parseInboxRecord(raw)
	clear(raw)
	if !good || !parsed {
		rec.clear()
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), true); err != nil {
		rec.clear()
		storeError(w, err)
		return
	}
	if current, has := storedInboxRecord(a.state.InboxKey); has {
		downgrade := len(current.xwing) > 0 && len(rec.xwing) == 0 &&
			subtle.ConstantTimeCompare(current.x25519, rec.x25519) == 1
		current.clear()
		if downgrade {
			rec.clear()
			fail(w, http.StatusConflict, "inbox-key-downgrade")
			return
		}
	}
	state := a.state
	state.InboxKey = rec.raw
	clear(rec.x25519)
	clear(rec.xwing)
	if err := a.saveState(state); err != nil {
		clear(state.InboxKey)
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) createInboxToken(w http.ResponseWriter, r *http.Request, a *account) {
	body, ok := decodeJSON[struct {
		Name string `json:"name"`
		Kind string `json:"kind"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	if !validName(body.Name) || !validKind(body.Kind) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now().UTC()
	if err := a.check(now, true); err != nil {
		storeError(w, err)
		return
	}
	if len(a.tokens) >= maxTokens {
		slowDown(w, time.Minute)
		return
	}
	secret, hash, err := newSecret()
	if err != nil {
		storeError(w, err)
		return
	}
	id, err := freshID(func(id string) bool {
		_, taken := a.tokenByID(id)
		return taken
	})
	if err != nil {
		storeError(w, err)
		return
	}
	entry := tokenEntry{id: id, name: body.Name, kind: body.Kind, hash: hash, created: now}
	if err := a.saveToken(entry); err != nil {
		a.failed = true
		a.notify()
		storeError(w, err)
		return
	}
	if !s.store.bindToken(hash, tokenLoc{account: a.id, id: id}) {
		if removeErr := os.Remove(filepath.Join(a.dir, "tokens", id)); removeErr != nil {
			a.failed = true
			a.notify()
		}
		storeError(w, errDisk)
		return
	}
	index, _ := slices.BinarySearchFunc(a.tokens, entry, compareToken)
	a.tokens = slices.Insert(a.tokens, index, entry)
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusCreated, struct {
		ID    string `json:"id"`
		Token string `json:"token"`
	}{id, secret})
}

func (s *Server) listInboxTokens(w http.ResponseWriter, r *http.Request, a *account) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), false); err != nil {
		storeError(w, err)
		return
	}
	page := tokenPage{Tokens: []tokenView{}}
	for _, token := range a.tokens {
		view := tokenView{ID: token.id, Name: token.name, Kind: token.kind, Created: token.created.Unix()}
		if !token.lastUsed.IsZero() {
			view.LastUsed = token.lastUsed.Unix()
		}
		page.Tokens = append(page.Tokens, view)
	}
	respond(w, http.StatusOK, page)
}

func (s *Server) deleteInboxToken(w http.ResponseWriter, r *http.Request, a *account, id string) {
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
	index, ok := slices.BinarySearchFunc(a.tokens, tokenEntry{id: id}, compareToken)
	if !ok {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	entry := a.tokens[index]
	path := filepath.Join(a.dir, "tokens", id)
	if err := os.Remove(path); err != nil {
		storeError(w, err)
		return
	}
	if err := syncDirectory(filepath.Dir(path)); err != nil {
		a.failed = true
		a.notify()
		storeError(w, err)
		return
	}
	s.store.unbindToken(entry.hash, tokenLoc{account: a.id, id: id})
	clear(entry.hash[:])
	a.tokens = slices.Delete(a.tokens, index, index+1)
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) postInbox(w http.ResponseWriter, r *http.Request) {
	a, token, ok := s.authorizeInbox(w, r, "")
	if !ok {
		return
	}
	if token.kind == "email" {
		s.failSignIn(w, r)
		return
	}
	if delay := s.limits.inbox.take(token.id, s.now()); delay > 0 {
		slowDown(w, delay)
		return
	}
	media, good := contentType(r.Header.Get("Content-Type"))
	if !good || media != "application/json" {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	body, ok := decodeJSON[sealedInboxPost](w, r, maxSealedInboxBody)
	if !ok {
		return
	}
	inboxKey, keyOK := decodeBinary(body.InboxKey)
	enc, encOK := decodeBinary(body.Enc)
	ciphertext, cipherOK := decodeBinary(body.Ciphertext)
	var inboxXWing []byte
	xwingOK := true
	if body.InboxXWing != nil {
		inboxXWing, xwingOK = decodeBinary(*body.InboxXWing)
	}
	defer clear(inboxKey)
	defer clear(enc)
	defer clear(ciphertext)
	defer clear(inboxXWing)
	hybrid := body.InboxXWing != nil
	wantEnc := x25519KeySize
	if hybrid {
		wantEnc = xwingEncSize
	}
	if !validID(body.ID) || !keyOK || !encOK || !cipherOK || !xwingOK ||
		len(inboxKey) != x25519KeySize || (hybrid && len(inboxXWing) != xwingPublicSize) ||
		len(enc) != wantEnc || len(ciphertext) < hpkeTagSize {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if len(ciphertext) > maxInboxCiphertext {
		fail(w, http.StatusRequestEntityTooLarge, "too-large")
		return
	}
	if err := s.acceptSealedInbox(a, token, body.ID, inboxKey, inboxXWing, enc, ciphertext, hybrid); err != nil {
		s.inboxError(w, r, err)
		return
	}
	respond(w, http.StatusCreated, struct {
		ID string `json:"id"`
	}{body.ID})
}

func (s *Server) inboxError(w http.ResponseWriter, r *http.Request, err error) {
	switch {
	case errors.Is(err, errNoInbox):
		fail(w, http.StatusNotFound, "not-found")
	case errors.Is(err, errInboxKeyChanged):
		fail(w, http.StatusConflict, "inbox-key-changed")
	case errors.Is(err, errFull):
		slowDown(w, time.Minute)
	case errors.Is(err, fs.ErrNotExist):
		s.failSignIn(w, r)
	default:
		storeError(w, err)
	}
}

func (s *Server) acceptSealedInbox(a *account, token tokenEntry, id string, inboxKey, inboxXWing, enc, ciphertext []byte, hybrid bool) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now().UTC()
	if err := a.check(now, true); err != nil {
		return err
	}
	current, found := a.tokenByID(token.id)
	if !found || subtle.ConstantTimeCompare(current.hash[:], token.hash[:]) != 1 || current.kind == "email" {
		return fs.ErrNotExist
	}
	rec, ok := storedInboxRecord(a.state.InboxKey)
	if !ok {
		return errNoInbox
	}
	defer rec.clear()
	if err := a.expireInbox(now); err != nil {
		return err
	}
	if len(a.inbox) >= maxWaitingInbox {
		return errFull
	}
	if subtle.ConstantTimeCompare(inboxKey, rec.x25519) != 1 {
		return errInboxKeyChanged
	}
	if hybrid && (len(rec.xwing) == 0 || subtle.ConstantTimeCompare(inboxXWing, rec.xwing) != 1) {
		return errInboxKeyChanged
	}
	if _, taken := a.inboxByID(id); taken {
		return errExists
	}
	if err := a.writeInbox(id, enc, ciphertext, now, current.name, current.kind, s.cfg.AccountQuotaBytes); err != nil {
		return err
	}
	if err := a.touchToken(current.id, now); err != nil {
		return err
	}
	return nil
}

func validInboxEnc(enc []byte) bool {
	return len(enc) == x25519KeySize || len(enc) == xwingEncSize
}

func (a *account) writeInbox(id string, enc, ciphertext []byte, received time.Time, source, kind string, quota int64) error {
	if !validName(source) || !validKind(kind) || received.Unix() < 0 || !validInboxEnc(enc) || len(ciphertext) < hpkeTagSize {
		return errDisk
	}
	headerLen := inboxEncHeaderSize(len(enc))
	size := int64(headerLen + len(ciphertext))
	if size > quota-a.used {
		return errQuota
	}
	header := make([]byte, headerLen)
	binary.BigEndian.PutUint64(header[:8], inboxItemEncVersion)
	binary.BigEndian.PutUint64(header[8:16], uint64(received.Unix()))
	binary.BigEndian.PutUint16(header[16:18], uint16(len(enc)))
	copy(header[inboxItemEncPrefix:inboxItemEncPrefix+len(enc)], enc)
	metaAt := inboxItemEncPrefix + len(enc)
	header[metaAt] = byte(len(source))
	copy(header[metaAt+1:metaAt+1+maxNameBytes], source)
	kindAt := metaAt + 1 + maxNameBytes
	header[kindAt] = byte(len(kind))
	copy(header[kindAt+1:kindAt+1+inboxKindFieldSize], kind)
	err := writeAtomic(filepath.Join(a.dir, "inbox", id), func(w io.Writer) error {
		_, err := io.Copy(w, io.MultiReader(bytes.NewReader(header), bytes.NewReader(ciphertext)))
		return err
	})
	if err != nil {
		a.failed = true
		a.notify()
		return err
	}
	entry := inboxEntry{id: id, received: time.Unix(received.Unix(), 0), size: size}
	index, _ := slices.BinarySearchFunc(a.inbox, entry, compareInbox)
	a.inbox = slices.Insert(a.inbox, index, entry)
	a.used += size
	a.notify()
	return nil
}

func (a *account) touchToken(id string, now time.Time) error {
	index, ok := slices.BinarySearchFunc(a.tokens, tokenEntry{id: id}, compareToken)
	if !ok {
		return fs.ErrNotExist
	}
	entry := a.tokens[index]
	entry.lastUsed = now
	if err := a.saveToken(entry); err != nil {
		return err
	}
	a.tokens[index] = entry
	return nil
}

func (s *Server) listInbox(w http.ResponseWriter, r *http.Request, a *account) {
	query, ok := parseQuery(r, "after", "limit")
	after := query.Get("after")
	limit, limitOK := s.pageLimit(query)
	if !ok || !limitOK || after != "" && !validID(after) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	page, err := s.readInbox(a, after, limit)
	if err != nil {
		storeError(w, err)
		return
	}
	respond(w, http.StatusOK, page)
}

func (s *Server) readInbox(a *account, after string, limit int) (inboxPage, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	page := inboxPage{Items: []inboxView{}, Next: after}
	if err := a.check(s.now(), false); err != nil {
		return page, err
	}
	index := 0
	if after != "" {
		var found bool
		index, found = slices.BinarySearchFunc(a.inbox, inboxEntry{id: after}, compareInbox)
		if found {
			index++
		}
	}
	var size int64
	for _, entry := range a.inbox[index:] {
		if len(page.Items) == limit || len(page.Items) > 0 && size+entry.size > maxFeedBytes {
			page.More = true
			break
		}
		view, err := a.inboxView(entry)
		if err != nil {
			return page, err
		}
		page.Items = append(page.Items, view)
		page.Next = entry.id
		size += entry.size
	}
	return page, nil
}

func (a *account) inboxView(entry inboxEntry) (inboxView, error) {
	raw, err := os.ReadFile(filepath.Join(a.dir, "inbox", entry.id))
	if err != nil {
		return inboxView{}, err
	}
	defer clear(raw)
	if int64(len(raw)) != entry.size || len(raw) < hpkeTagSize {
		return inboxView{}, errors.New("invalid stored inbox item")
	}
	received, enc, source, kind, headerLen, err := inboxStoredMeta(raw)
	if err != nil || !received.Equal(entry.received) || len(raw) < headerLen+hpkeTagSize {
		return inboxView{}, errors.New("invalid stored inbox item")
	}
	return inboxView{
		ID:         entry.id,
		Enc:        binaryEncoding.EncodeToString(enc),
		Ciphertext: binaryEncoding.EncodeToString(raw[headerLen:]),
		ReceivedAt: entry.received.Unix(),
		Source:     source,
		Kind:       kind,
	}, nil
}

func inboxEncHeaderSize(encLen int) int {
	return inboxItemEncPrefix + encLen + inboxItemMetaSize
}

func inboxFileHeaderLen(path string, size int64) (int, error) {
	invalid := errors.New("invalid stored inbox item")
	versionBuf, err := readPrefix(path, 8)
	if err != nil {
		return 0, err
	}
	switch binary.BigEndian.Uint64(versionBuf) {
	case storageVersion:
		if size < int64(legacyInboxHeader)+hpkeTagSize {
			return 0, invalid
		}
		return legacyInboxHeader, nil
	case inboxItemVersion:
		if size < int64(inboxItemHeaderSize)+hpkeTagSize {
			return 0, invalid
		}
		return inboxItemHeaderSize, nil
	case inboxItemEncVersion:
		if size < inboxItemEncPrefix {
			return 0, invalid
		}
		prefix, err := readPrefix(path, inboxItemEncPrefix)
		if err != nil {
			return 0, err
		}
		encLen := int(binary.BigEndian.Uint16(prefix[16:18]))
		if encLen != x25519KeySize && encLen != xwingEncSize {
			return 0, invalid
		}
		headerLen := inboxEncHeaderSize(encLen)
		if size < int64(headerLen)+hpkeTagSize {
			return 0, invalid
		}
		return headerLen, nil
	default:
		return 0, invalid
	}
}

func inboxStoredMeta(header []byte) (received time.Time, enc []byte, source, kind string, headerLen int, err error) {
	invalid := errors.New("invalid stored inbox item")
	if len(header) < 8 {
		return time.Time{}, nil, "", "", 0, invalid
	}
	version := binary.BigEndian.Uint64(header[:8])
	switch version {
	case storageVersion:
		if len(header) < legacyInboxHeader {
			return time.Time{}, nil, "", "", 0, invalid
		}
		sec := int64(binary.BigEndian.Uint64(header[8:16]))
		if sec < 0 {
			return time.Time{}, nil, "", "", 0, invalid
		}
		return time.Unix(sec, 0).UTC(), header[16:48], "", "", legacyInboxHeader, nil
	case inboxItemVersion:
		if len(header) < inboxItemHeaderSize {
			return time.Time{}, nil, "", "", 0, invalid
		}
		sec := int64(binary.BigEndian.Uint64(header[8:16]))
		if sec < 0 {
			return time.Time{}, nil, "", "", 0, invalid
		}
		name, kindName, ok := inboxNameKind(header[48:inboxItemHeaderSize])
		if !ok {
			return time.Time{}, nil, "", "", 0, invalid
		}
		return time.Unix(sec, 0).UTC(), header[16:48], name, kindName, inboxItemHeaderSize, nil
	case inboxItemEncVersion:
		if len(header) < inboxItemEncPrefix {
			return time.Time{}, nil, "", "", 0, invalid
		}
		sec := int64(binary.BigEndian.Uint64(header[8:16]))
		if sec < 0 {
			return time.Time{}, nil, "", "", 0, invalid
		}
		encLen := int(binary.BigEndian.Uint16(header[16:18]))
		if encLen != x25519KeySize && encLen != xwingEncSize {
			return time.Time{}, nil, "", "", 0, invalid
		}
		headerLen = inboxEncHeaderSize(encLen)
		if len(header) < headerLen {
			return time.Time{}, nil, "", "", 0, invalid
		}
		name, kindName, ok := inboxNameKind(header[inboxItemEncPrefix+encLen : headerLen])
		if !ok {
			return time.Time{}, nil, "", "", 0, invalid
		}
		return time.Unix(sec, 0).UTC(), header[inboxItemEncPrefix : inboxItemEncPrefix+encLen], name, kindName, headerLen, nil
	default:
		return time.Time{}, nil, "", "", 0, invalid
	}
}

func inboxNameKind(meta []byte) (name, kind string, ok bool) {
	if len(meta) != inboxItemMetaSize {
		return "", "", false
	}
	nameLen := int(meta[0])
	if nameLen < 1 || nameLen > maxNameBytes || !zeros(meta[1+nameLen:1+maxNameBytes]) {
		return "", "", false
	}
	kindAt := 1 + maxNameBytes
	kindLen := int(meta[kindAt])
	if kindLen < 1 || kindLen > inboxKindFieldSize || !zeros(meta[kindAt+1+kindLen:]) {
		return "", "", false
	}
	name = string(meta[1 : 1+nameLen])
	kind = string(meta[kindAt+1 : kindAt+1+kindLen])
	if !validName(name) || !validKind(kind) {
		return "", "", false
	}
	return name, kind, true
}

func zeros(b []byte) bool {
	for _, c := range b {
		if c != 0 {
			return false
		}
	}
	return true
}

func (s *Server) deleteInbox(w http.ResponseWriter, r *http.Request, a *account, id string) {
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
	if err := a.removeInbox(id); err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			fail(w, http.StatusNotFound, "not-found")
			return
		}
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// inboxMaxAge is how long an inbox item waits for a device to take it before the server drops it, so items no
// device can import never fill the inbox for good.
const inboxMaxAge = 30 * 24 * time.Hour

// expireInbox drops the items that have waited longer than inboxMaxAge. The caller holds a.mu.
func (a *account) expireInbox(now time.Time) error {
	cutoff := now.Add(-inboxMaxAge)
	var expired []string
	for _, entry := range a.inbox {
		if entry.received.Before(cutoff) {
			expired = append(expired, entry.id)
		}
	}
	for _, id := range expired {
		err := a.removeInbox(id)
		if errors.Is(err, fs.ErrNotExist) {
			// The file is already gone, so only the entry is left to drop.
			if index, found := slices.BinarySearchFunc(a.inbox, inboxEntry{id: id}, compareInbox); found {
				a.used -= a.inbox[index].size
				a.inbox = slices.Delete(a.inbox, index, index+1)
				a.notify()
			}
			continue
		}
		if err != nil {
			return err
		}
	}
	return nil
}

func (a *account) removeInbox(id string) error {
	index, ok := slices.BinarySearchFunc(a.inbox, inboxEntry{id: id}, compareInbox)
	if !ok {
		return fs.ErrNotExist
	}
	entry := a.inbox[index]
	path := filepath.Join(a.dir, "inbox", id)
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
	a.inbox = slices.Delete(a.inbox, index, index+1)
	a.notify()
	return nil
}

func bearerHash(header string) ([32]byte, bool) {
	scheme, key, found := strings.Cut(header, " ")
	if !found || !strings.EqualFold(scheme, "Bearer") || len(key) != binaryEncoding.EncodedLen(32) {
		return missingHash, false
	}
	raw, ok := decodeBinary(key)
	if !ok || len(raw) != 32 {
		return missingHash, false
	}
	return sha256.Sum256(raw), true
}
