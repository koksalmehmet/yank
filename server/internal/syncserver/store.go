// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
)

const (
	storageVersion        = 1
	accountStorageVersion = 2
	accountMarkerID       = "00000000000000000000000000000000"
	recordHeaderSize      = 56
	freezeTime            = time.Hour
	freezeAttempt         = 24 * time.Hour
	maxFreezeSuccessors   = 64
	movedRetention        = 30 * 24 * time.Hour
	stagedRetention       = 7 * 24 * time.Hour
	tempPrefix            = ".tmp-"
	purgePrefix           = ".purge-"
)

var (
	errExists = errors.New("already exists")
	errQuota  = errors.New("account quota exceeded")
	errFrozen = errors.New("account frozen")
	errDisk   = errors.New("account storage unavailable")
)

type accountState struct {
	Version          int              `json:"version"`
	AuthorityKey     []byte           `json:"authorityKey"`
	Position         uint64           `json:"position"`
	FrozenUntil      time.Time        `json:"frozenUntil,omitzero"`
	FreezeStart      time.Time        `json:"freezeStart,omitzero"`
	FreezeThumb      []byte           `json:"freezeThumb,omitempty"`
	FreezeSuccessors []string         `json:"freezeSuccessors,omitempty"`
	MovedAt          time.Time        `json:"movedAt,omitzero"`
	Successor        string           `json:"successor,omitempty"`
	Predecessor      string           `json:"predecessor,omitempty"`
	CreatedAt        time.Time        `json:"createdAt,omitzero"`
	InboxKey         []byte           `json:"inboxKey,omitempty"`
	Gated            bool             `json:"gated,omitempty"`
	Devices          []approvedDevice `json:"devices,omitempty"`
	// Epoch counts key rotations; Recovery is the recovery data of the current epoch.
	Epoch    int             `json:"epoch,omitempty"`
	Recovery *recoveryRecord `json:"recovery,omitempty"`
	// RecoverySetAt is when the recovery data was last set: at account creation, a rotation or a replacement.
	RecoverySetAt time.Time `json:"recoverySetAt,omitzero"`
}

type movedError struct{ successor string }

func (movedError) Error() string { return "account moved" }

type recordKey struct {
	Collection string `json:"collection"`
	ID         string `json:"id"`
}

func (k recordKey) cursor() string   { return k.Collection + "/" + k.ID }
func (k recordKey) filename() string { return k.Collection + "_" + k.ID }

type recordEntry struct {
	recordKey
	Position uint64 `json:"position"`
	size     int64
}

type record struct {
	recordEntry
	Salt       string `json:"salt"`
	Ciphertext string `json:"ciphertext"`
}

type account struct {
	id  string
	dir string

	mu          sync.Mutex
	state       accountState
	failed      bool
	purging     bool
	moveCleaned bool
	used        int64
	byKey       []recordEntry
	byPosition  []recordEntry
	inbox       []inboxEntry
	tokens      []tokenEntry
	shares      []shareEntry
	grants      []grantEntry
	passkeys    []passkeyEntry
	libraryRev  uint64
	changed     chan struct{}
}

type diskStore struct {
	root         string
	mu           sync.RWMutex
	accounts     map[string]*account
	indexMu      sync.Mutex
	tokens       map[[32]byte]tokenLoc
	shares       map[string]string
	passkeys     map[string]passkeyLoc
	grantRefresh map[[32]byte]grantLoc
	grantAccess  map[[32]byte]grantLoc
	libMu        sync.RWMutex
	libraries    map[string]*sharedLibrary
	invites      map[string]string
}

func openStore(root string) (*diskStore, error) {
	root, err := filepath.Abs(root)
	if err != nil {
		return nil, err
	}
	if err := makeDataDir(root); err != nil {
		return nil, err
	}
	if err := syncDirectory(root); err != nil {
		return nil, err
	}
	store := &diskStore{
		root: root, accounts: make(map[string]*account),
		tokens: make(map[[32]byte]tokenLoc), shares: make(map[string]string),
		passkeys: make(map[string]passkeyLoc), grantRefresh: make(map[[32]byte]grantLoc),
		grantAccess: make(map[[32]byte]grantLoc),
		libraries:   make(map[string]*sharedLibrary), invites: make(map[string]string),
	}
	entries, err := os.ReadDir(root)
	if err != nil {
		return nil, err
	}
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, tempPrefix) || strings.HasPrefix(name, purgePrefix) {
			if err := os.RemoveAll(filepath.Join(root, name)); err != nil {
				return nil, err
			}
			continue
		}
		if !entry.IsDir() || !validID(name) {
			continue
		}
		account, err := loadAccount(store, name)
		if err != nil {
			return nil, err
		}
		store.accounts[name] = account
	}
	if err := store.loadLibraries(); err != nil {
		return nil, err
	}
	for _, account := range store.accounts {
		if !account.state.MovedAt.IsZero() {
			if _, err := store.cleanMovedAccountLocked(account); err != nil {
				return nil, err
			}
		}
		if err := store.adopt(account); err != nil {
			return nil, err
		}
	}
	return store, syncDirectory(root)
}

func makeDataDir(path string) error {
	info, err := os.Stat(path)
	if err == nil {
		if !info.IsDir() {
			return errDisk
		}
		return nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	parent := filepath.Dir(path)
	if err := makeDataDir(parent); err != nil {
		return err
	}
	if err := os.Mkdir(path, 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return err
	}
	return syncDirectory(parent)
}

func loadAccount(store *diskStore, id string) (*account, error) {
	dir := filepath.Join(store.root, id)
	if err := cleanTemps(dir); err != nil {
		return nil, err
	}
	data, err := os.ReadFile(filepath.Join(dir, "account.json"))
	if err != nil {
		return nil, err
	}
	var state accountState
	if err := json.Unmarshal(data, &state); err != nil {
		return nil, errors.New("invalid account metadata")
	}
	if state.Version > 0 && state.Version < accountStorageVersion {
		return nil, fmt.Errorf("account storage version %d cannot be loaded; this server requires version %d and does not migrate stored accounts", state.Version, accountStorageVersion)
	}
	if state.Version != accountStorageVersion || !validAccountState(state) {
		return nil, errors.New("invalid account metadata")
	}
	a := &account{id: id, dir: dir, state: state, changed: make(chan struct{})}
	if err := a.loadRecords(); err != nil {
		return nil, err
	}
	if err := a.loadFiles(); err != nil {
		return nil, err
	}
	if err := a.loadInbox(); err != nil {
		return nil, err
	}
	if err := a.loadTokens(); err != nil {
		return nil, err
	}
	if err := a.loadShares(); err != nil {
		return nil, err
	}
	if err := a.loadPasskeys(); err != nil {
		return nil, err
	}
	if err := a.loadGrants(); err != nil {
		return nil, err
	}
	if err := a.pruneOrphanPasskeyGrants(store); err != nil {
		return nil, err
	}
	return a, nil
}

func validAccountState(state accountState) bool {
	if len(state.AuthorityKey) != x25519KeySize || !acceptableInboxKey(state.AuthorityKey) {
		return false
	}
	if len(state.InboxKey) != 0 {
		rec, ok := storedInboxRecord(state.InboxKey)
		rec.clear()
		if !ok {
			return false
		}
	}
	freezeSet := !state.FrozenUntil.IsZero() || !state.FreezeStart.IsZero() || len(state.FreezeThumb) != 0 || len(state.FreezeSuccessors) != 0
	if !freezeSet {
		return true
	}
	if len(state.FreezeThumb) != x25519KeySize || state.FreezeStart.IsZero() {
		return false
	}
	for _, id := range state.FreezeSuccessors {
		if !validID(id) {
			return false
		}
	}
	return true
}

func (a *account) childDir(name string) (string, error) {
	path := filepath.Join(a.dir, name)
	info, err := os.Stat(path)
	if errors.Is(err, os.ErrNotExist) {
		if err := os.Mkdir(path, 0700); err != nil && !errors.Is(err, os.ErrExist) {
			return "", err
		}
		if err := syncDirectory(a.dir); err != nil {
			return "", err
		}
	} else if err != nil {
		return "", err
	} else if !info.IsDir() {
		return "", errDisk
	}
	if err := cleanTemps(path); err != nil {
		return "", err
	}
	return path, nil
}

func cleanTemps(dir string) error {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), tempPrefix) {
			if err := os.Remove(filepath.Join(dir, entry.Name())); err != nil {
				return err
			}
		}
	}
	return syncDirectory(dir)
}

func (a *account) loadRecords() error {
	dir := filepath.Join(a.dir, "records")
	if err := cleanTemps(dir); err != nil {
		return err
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		collection, id, found := strings.Cut(entry.Name(), "_")
		if !found || !validCollection(collection) || !validID(id) {
			return errors.New("invalid stored record name")
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return errors.New("invalid stored record type")
		}
		f, err := os.Open(filepath.Join(dir, entry.Name()))
		if err != nil {
			return err
		}
		var header [recordHeaderSize]byte
		_, readErr := io.ReadFull(f, header[:])
		if err := errors.Join(readErr, f.Close()); err != nil {
			return fmt.Errorf("read committed record header: %w", err)
		}
		position := binary.BigEndian.Uint64(header[8:16])
		if !validRecordHeader(header[:], info.Size(), position) || position == 0 || position > a.state.Position {
			return errors.New("invalid stored record header")
		}
		item := recordEntry{recordKey: recordKey{collection, id}, Position: position, size: info.Size()}
		a.byKey = append(a.byKey, item)
		a.used += item.size
	}
	slices.SortFunc(a.byKey, compareKeys)
	a.byPosition = slices.Clone(a.byKey)
	slices.SortFunc(a.byPosition, comparePositions)
	for i := 1; i < len(a.byPosition); i++ {
		if a.byPosition[i-1].Position == a.byPosition[i].Position {
			return errors.New("repeated stored position")
		}
	}
	return nil
}

func (a *account) loadFiles() error {
	dir := filepath.Join(a.dir, "files")
	if err := cleanTemps(dir); err != nil {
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
			return errors.New("invalid stored file")
		}
		a.used += info.Size()
	}
	return nil
}

func (s *diskStore) get(id string) *account {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.accounts[id]
}

func (s *diskStore) create(id string, authority []byte, predecessor string, now time.Time) (created *account, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.accounts[id] != nil {
		return nil, errExists
	}
	dir, err := os.MkdirTemp(s.root, tempPrefix)
	if err != nil {
		return nil, err
	}
	defer func() { err = errors.Join(err, os.RemoveAll(dir)) }()

	for _, name := range []string{"records", "files", "inbox", "tokens", "shares", "grants", "passkeys"} {
		child := filepath.Join(dir, name)
		if err := os.Mkdir(child, 0700); err != nil {
			return nil, err
		}
		if err := syncDirectory(child); err != nil {
			return nil, err
		}
	}
	state := accountState{
		Version: accountStorageVersion, AuthorityKey: append([]byte(nil), authority...),
		Predecessor: predecessor, CreatedAt: now,
	}
	if err := writeState(dir, state); err != nil {
		return nil, err
	}
	final := filepath.Join(s.root, id)
	if err := os.Rename(dir, final); err != nil {
		return nil, err
	}
	a := &account{id: id, dir: final, state: state, changed: make(chan struct{})}
	s.accounts[id] = a
	if err := syncDirectory(s.root); err != nil {
		a.failed = true
		return a, err
	}
	return a, nil
}

func (s *diskStore) cleanMovedAccountLocked(a *account) ([]string, error) {
	if a.moveCleaned {
		return nil, nil
	}
	// MovedAt persists before cleanup starts, allowing startup or maintenance to finish it.
	passkeyErr := s.clearMovedAccountPasskeysLocked(a)
	notifyIDs, libraryErr := s.detachMovedAccountLibraries(a.id, a.state.MovedAt)
	err := errors.Join(passkeyErr, libraryErr)
	a.moveCleaned = err == nil
	return notifyIDs, err
}

func (s *diskStore) purge(now time.Time) ([]string, error) {
	s.mu.RLock()
	accounts := make([]*account, 0, len(s.accounts))
	for _, a := range s.accounts {
		accounts = append(accounts, a)
	}
	s.mu.RUnlock()

	var notifyIDs []string
	var failures error
	for _, a := range accounts {
		a.mu.Lock()
		var cleanupErr error
		if !a.state.MovedAt.IsZero() {
			var ids []string
			ids, cleanupErr = s.cleanMovedAccountLocked(a)
			notifyIDs = append(notifyIDs, ids...)
			failures = errors.Join(failures, cleanupErr)
		}
		if cleanupErr == nil && !a.state.MovedAt.IsZero() && !now.Before(a.state.MovedAt.Add(movedRetention)) {
			failures = errors.Join(failures, s.remove(a))
		} else {
			failures = errors.Join(failures, s.expireLocked(a, now))
		}
		predecessor := a.state.Predecessor
		a.mu.Unlock()
		if predecessor != "" {
			failures = errors.Join(failures, s.settleStaged(a, predecessor, now))
		}
	}
	ids, err := s.purgeLibraries(now)
	return append(notifyIDs, ids...), errors.Join(failures, err)
}

func (s *diskStore) settleStaged(a *account, predecessor string, now time.Time) error {
	p := s.get(predecessor)
	if p == nil {
		a.mu.Lock()
		defer a.mu.Unlock()
		return s.remove(a)
	}
	defer lockBoth(a, p)()
	switch {
	case a.state.Predecessor == "":
		return nil
	case p.state.Successor == a.id:
		state := a.state
		state.Predecessor = ""
		return a.saveState(state)
	case p.state.Successor != "" || !now.Before(a.state.CreatedAt.Add(stagedRetention)):
		return s.remove(a)
	}
	return nil
}

func (s *diskStore) remove(a *account) error {
	if s.get(a.id) != a {
		return nil
	}
	purging := filepath.Join(s.root, purgePrefix+a.id)
	if !a.purging {
		if err := os.Rename(a.dir, purging); err != nil {
			return err
		}
		a.purging = true
	}
	if err := syncDirectory(s.root); err != nil {
		return err
	}
	if err := errors.Join(os.RemoveAll(purging), syncDirectory(s.root)); err != nil {
		return err
	}
	s.mu.Lock()
	delete(s.accounts, a.id)
	s.mu.Unlock()
	s.dropIndex(a.id)
	return nil
}

func (a *account) check(now time.Time, write bool) error {
	if !a.state.MovedAt.IsZero() {
		return movedError{a.state.Successor}
	}
	if a.failed {
		return errDisk
	}
	if write && now.Before(a.state.FrozenUntil) {
		return errFrozen
	}
	return nil
}

func lockBoth(a, b *account) func() {
	if a == b {
		a.mu.Lock()
		return a.mu.Unlock
	}
	if a.id > b.id {
		a, b = b, a
	}
	a.mu.Lock()
	b.mu.Lock()
	return func() {
		b.mu.Unlock()
		a.mu.Unlock()
	}
}

func (a *account) saveState(state accountState) error {
	if err := writeState(a.dir, state); err != nil {
		a.failed = true
		a.notify()
		return err
	}
	a.state = state
	return nil
}

func (a *account) notify() {
	close(a.changed)
	a.changed = make(chan struct{})
}

func writeState(dir string, state accountState) error {
	return writeJSON(filepath.Join(dir, "account.json"), state)
}

func writeJSON(path string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	return writeAtomic(path, func(w io.Writer) error {
		_, err := w.Write(data)
		return err
	})
}

func readStoredJSON(path string, limit int64, dest any) error {
	_, err := readStoredJSONWithSize(path, limit, dest)
	return err
}

func readStoredJSONWithSize(path string, limit int64, dest any) (int64, error) {
	file, err := os.Open(path)
	if err != nil {
		return 0, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil {
		return 0, err
	}
	if int64(len(data)) > limit {
		return int64(len(data)), errors.New("invalid stored file")
	}
	if err := json.Unmarshal(data, dest); err != nil {
		return int64(len(data)), errors.New("invalid stored file")
	}
	return int64(len(data)), nil
}

func (s *diskStore) adopt(a *account) error {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	for _, token := range a.tokens {
		loc := tokenLoc{account: a.id, id: token.id}
		if old, ok := s.tokens[token.hash]; ok && old != loc {
			return errors.New("repeated inbox token")
		}
		s.tokens[token.hash] = loc
	}
	for _, share := range a.shares {
		if owner, ok := s.shares[share.id]; ok && owner != a.id {
			return errors.New("repeated share")
		}
		s.shares[share.id] = a.id
	}
	if a.state.MovedAt.IsZero() {
		for _, pk := range a.passkeys {
			loc := passkeyLoc{account: a.id, id: pk.id}
			if old, ok := s.passkeys[pk.credentialID]; ok && old != loc {
				return errors.New("repeated passkey")
			}
			s.passkeys[pk.credentialID] = loc
		}
	}
	for _, grant := range a.grants {
		loc := grantLoc{account: a.id, id: grant.id}
		if old, ok := s.grantRefresh[grant.refresh]; ok && old != loc {
			return errors.New("repeated grant")
		}
		s.grantRefresh[grant.refresh] = loc
		for _, access := range grant.access {
			if old, ok := s.grantAccess[access.hash]; ok && old != loc {
				return errors.New("repeated grant")
			}
			s.grantAccess[access.hash] = loc
		}
	}
	return nil
}

func (s *diskStore) dropIndex(accountID string) {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	for hash, loc := range s.tokens {
		if loc.account == accountID {
			delete(s.tokens, hash)
		}
	}
	for id, owner := range s.shares {
		if owner == accountID {
			delete(s.shares, id)
		}
	}
	for credID, loc := range s.passkeys {
		if loc.account == accountID {
			delete(s.passkeys, credID)
		}
	}
	for hash, loc := range s.grantRefresh {
		if loc.account == accountID {
			delete(s.grantRefresh, hash)
		}
	}
	for hash, loc := range s.grantAccess {
		if loc.account == accountID {
			delete(s.grantAccess, hash)
		}
	}
}

func (s *diskStore) findToken(hash [32]byte) (tokenLoc, bool) {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	loc, ok := s.tokens[hash]
	return loc, ok
}

func (s *diskStore) bindToken(hash [32]byte, loc tokenLoc) bool {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	if _, ok := s.tokens[hash]; ok {
		return false
	}
	s.tokens[hash] = loc
	return true
}

func (s *diskStore) unbindToken(hash [32]byte, loc tokenLoc) {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	if s.tokens[hash] == loc {
		delete(s.tokens, hash)
	}
}

func (s *diskStore) findShare(id string) (string, bool) {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	owner, ok := s.shares[id]
	return owner, ok
}

func (s *diskStore) bindShare(id, accountID string) bool {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	if owner, ok := s.shares[id]; ok && owner != accountID {
		return false
	}
	s.shares[id] = accountID
	return true
}

func (s *diskStore) unbindShare(id, accountID string) {
	s.indexMu.Lock()
	defer s.indexMu.Unlock()
	if s.shares[id] == accountID {
		delete(s.shares, id)
	}
}

func writeAtomic(path string, write func(io.Writer) error) (err error) {
	f, err := os.CreateTemp(filepath.Dir(path), tempPrefix)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, discardTemp(f.Name())) }()
	if err := write(f); err != nil {
		return errors.Join(err, f.Close())
	}
	return publishTemp(f, path)
}

func publishTemp(f *os.File, path string) error {
	if err := errors.Join(f.Sync(), f.Close()); err != nil {
		return err
	}
	if err := os.Rename(f.Name(), path); err != nil {
		return err
	}
	return syncDirectory(filepath.Dir(path))
}

func discardTemp(path string) error {
	if err := os.Remove(path); !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

func syncDirectory(path string) error {
	dir, err := os.Open(path)
	if err != nil {
		return err
	}
	return errors.Join(dir.Sync(), dir.Close())
}

func compareKeys(a, b recordEntry) int {
	if order := strings.Compare(a.Collection, b.Collection); order != 0 {
		return order
	}
	return strings.Compare(a.ID, b.ID)
}

func comparePositions(a, b recordEntry) int {
	switch {
	case a.Position < b.Position:
		return -1
	case a.Position > b.Position:
		return 1
	default:
		return 0
	}
}

func (a *account) entry(key recordKey) (recordEntry, bool) {
	index, exists := slices.BinarySearchFunc(a.byKey, recordEntry{recordKey: key}, compareKeys)
	if !exists {
		return recordEntry{}, false
	}
	return a.byKey[index], true
}

func (a *account) readRecord(entry recordEntry) (record, error) {
	raw, err := os.ReadFile(filepath.Join(a.dir, "records", entry.filename()))
	if err != nil {
		return record{}, err
	}
	if int64(len(raw)) != entry.size || !validRecordHeader(raw, entry.size, entry.Position) {
		return record{}, errors.New("invalid stored record")
	}
	return record{entry, binaryEncoding.EncodeToString(raw[24:recordHeaderSize]), binaryEncoding.EncodeToString(raw[recordHeaderSize:])}, nil
}

func validRecordHeader(raw []byte, size int64, position uint64) bool {
	return len(raw) >= recordHeaderSize && size >= recordHeaderSize &&
		binary.BigEndian.Uint64(raw[:8]) == storageVersion &&
		binary.BigEndian.Uint64(raw[8:16]) == position &&
		binary.BigEndian.Uint64(raw[16:24]) == uint64(size-recordHeaderSize)
}

func (a *account) writeRecord(key recordKey, salt, ciphertext []byte, quota int64) (uint64, error) {
	candidate := recordEntry{recordKey: key, Position: a.state.Position + 1, size: recordHeaderSize + int64(len(ciphertext))}
	index, existing := slices.BinarySearchFunc(a.byKey, candidate, compareKeys)
	used := a.used
	if existing {
		used -= a.byKey[index].size
	}
	if candidate.size > quota-used {
		return 0, errQuota
	}
	if candidate.Position == 0 {
		return 0, errDisk
	}
	state := a.state
	state.Position = candidate.Position
	// Reserve the position durably before publishing the record.
	if err := a.saveState(state); err != nil {
		return 0, err
	}
	var header [recordHeaderSize]byte
	binary.BigEndian.PutUint64(header[:8], storageVersion)
	binary.BigEndian.PutUint64(header[8:16], candidate.Position)
	binary.BigEndian.PutUint64(header[16:24], uint64(len(ciphertext)))
	copy(header[24:], salt)
	err := writeAtomic(filepath.Join(a.dir, "records", key.filename()), func(w io.Writer) error {
		_, err := io.Copy(w, io.MultiReader(bytes.NewReader(header[:]), bytes.NewReader(ciphertext)))
		return err
	})
	if err != nil {
		a.failed = true
		a.notify()
		return 0, err
	}

	if existing {
		old, _ := slices.BinarySearchFunc(a.byPosition, a.byKey[index], comparePositions)
		a.byPosition = slices.Delete(a.byPosition, old, old+1)
		a.byKey[index] = candidate
	} else {
		a.byKey = slices.Insert(a.byKey, index, candidate)
	}
	a.byPosition = append(a.byPosition, candidate)
	a.used = used + candidate.size
	a.notify()
	return candidate.Position, nil
}
