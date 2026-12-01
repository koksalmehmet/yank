// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	libraryFormat            = 2
	maxLibrariesPerAccount   = 32
	maxLibraryMembers        = 64
	maxLibrarySnippets       = 1024
	maxLibraryInvites        = 16
	maxLibraryMetaBytes      = 4 << 10
	librarySnippetHeaderSize = 64
	libraryInviteLifetime    = 7 * 24 * time.Hour
	libraryClosedRetention   = 30 * 24 * time.Hour
)

type libraryMember struct {
	AccountID   string    `json:"accountId"`
	JoinedAt    time.Time `json:"joinedAt"`
	JoinedEpoch uint64    `json:"joinedEpoch"`
	InviteID    string    `json:"inviteId,omitempty"`
	Record      string    `json:"record,omitempty"`
	Tag         string    `json:"tag,omitempty"`
}

type librarySeal struct {
	Enc        string `json:"enc"`
	Ciphertext string `json:"ciphertext"`
}

type storedLibrary struct {
	Version          int             `json:"version"`
	Format           int             `json:"format"`
	Owner            string          `json:"owner"`
	Epoch            uint64          `json:"epoch"`
	Position         uint64          `json:"position"`
	Generation       string          `json:"generation,omitempty"`
	MetaSalt         string          `json:"metaSalt"`
	MetaCiphertext   string          `json:"metaCiphertext"`
	R                string          `json:"r,omitempty"`
	Members          []libraryMember `json:"members"`
	RekeyRequired    bool            `json:"rekeyRequired,omitempty"`
	InviteGeneration uint64          `json:"inviteGeneration,omitempty"`
	ClosesAt         int64           `json:"closesAt,omitempty"`
}

type storedInvite struct {
	Version    int       `json:"version"`
	Format     int       `json:"format"`
	LibraryID  string    `json:"libraryId"`
	Epoch      uint64    `json:"epoch"`
	R          string    `json:"r"`
	Generation uint64    `json:"generation,omitempty"`
	ExpiresAt  time.Time `json:"expiresAt"`
}

type librarySnippetEntry struct {
	ID       string
	Position uint64
	Epoch    uint64
	size     int64
}

type librarySnippetView struct {
	ID         string `json:"id"`
	Position   uint64 `json:"position"`
	Epoch      uint64 `json:"epoch"`
	Salt       string `json:"salt"`
	Ciphertext string `json:"ciphertext"`
}

type libraryMemberView struct {
	AccountID string `json:"accountId"`
	JoinedAt  int64  `json:"joinedAt"`
	InviteID  string `json:"inviteId,omitempty"`
	Record    string `json:"record,omitempty"`
	Tag       string `json:"tag,omitempty"`
}

type librarySummaryView struct {
	ID             string              `json:"id"`
	Format         int                 `json:"format"`
	Owner          string              `json:"owner"`
	Epoch          uint64              `json:"epoch"`
	Position       uint64              `json:"position"`
	MetaSalt       string              `json:"metaSalt"`
	MetaCiphertext string              `json:"metaCiphertext"`
	Members        []libraryMemberView `json:"members"`
	R              string              `json:"r,omitempty"`
	ParentR        string              `json:"parentR,omitempty"`
	KeyBox         *librarySeal        `json:"keyBox,omitempty"`
	Activation     *librarySeal        `json:"activation,omitempty"`
	RekeyRequired  bool                `json:"rekeyRequired,omitempty"`
	Closed         bool                `json:"closed,omitempty"`
	ClosesAt       int64               `json:"closesAt,omitempty"`
}

type libraryChangesPage struct {
	Epoch          uint64               `json:"epoch"`
	Position       uint64               `json:"position"`
	MetaSalt       string               `json:"metaSalt"`
	MetaCiphertext string               `json:"metaCiphertext"`
	R              string               `json:"r,omitempty"`
	ParentR        string               `json:"parentR,omitempty"`
	KeyBox         *librarySeal         `json:"keyBox,omitempty"`
	Activation     *librarySeal         `json:"activation,omitempty"`
	Snippets       []librarySnippetView `json:"snippets"`
	Next           uint64               `json:"next"`
	More           bool                 `json:"more"`
}

type libraryInviteEntry struct {
	id         string
	epoch      uint64
	r          string
	generation uint64
	expiresAt  time.Time
}

type sharedLibrary struct {
	id  string
	dir string

	mu          sync.Mutex
	state       storedLibrary
	byID        []librarySnippetEntry
	byPosition  []librarySnippetEntry
	invites     []libraryInviteEntry
	rotations   map[string]libraryRotation
	parents     map[string]string
	keyBoxes    map[string]librarySeal
	activations map[string]librarySeal
	deleted     bool
	failed      bool
}

func compareLibSnippetID(a, b librarySnippetEntry) int { return strings.Compare(a.ID, b.ID) }

func compareLibSnippetPos(a, b librarySnippetEntry) int {
	switch {
	case a.Position < b.Position:
		return -1
	case a.Position > b.Position:
		return 1
	default:
		return 0
	}
}

func compareLibInvite(a, b libraryInviteEntry) int { return strings.Compare(a.id, b.id) }

func (s *diskStore) librariesRoot() string { return filepath.Join(s.root, "libraries") }

func (s *diskStore) loadLibraries() error {
	dir := s.librariesRoot()
	info, err := os.Stat(dir)
	if errors.Is(err, os.ErrNotExist) {
		if err := os.Mkdir(dir, 0700); err != nil && !errors.Is(err, os.ErrExist) {
			return err
		}
		return syncDirectory(s.root)
	}
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return errDisk
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, tempPrefix) || strings.HasPrefix(name, purgePrefix) {
			if err := os.RemoveAll(filepath.Join(dir, name)); err != nil {
				return err
			}
			continue
		}
		if !entry.IsDir() || !validID(name) {
			continue
		}
		lib, err := loadSharedLibrary(dir, name)
		if err != nil {
			return err
		}
		if lib == nil {
			continue
		}
		s.libraries[name] = lib
		for _, member := range lib.state.Members {
			if member.InviteID != "" {
				s.invites[member.InviteID] = lib.id
			}
		}
		for _, inv := range lib.invites {
			s.invites[inv.id] = lib.id
		}
	}
	return syncDirectory(dir)
}

func snippetsDirName(generation string) (string, bool) {
	if generation == "" {
		return "snippets", true
	}
	suffix, ok := strings.CutPrefix(generation, "snippets-")
	if !ok || suffix == "" {
		return "", false
	}
	epoch, err := strconv.ParseUint(suffix, 10, 64)
	if err != nil || epoch == 0 || strconv.FormatUint(epoch, 10) != suffix {
		return "", false
	}
	return generation, true
}

func (l *sharedLibrary) snippetsDir() string {
	name, ok := snippetsDirName(l.state.Generation)
	if !ok {
		return filepath.Join(l.dir, "snippets")
	}
	return filepath.Join(l.dir, name)
}

func cleanLibraryDir(dir, activeSnippets string) error {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := entry.Name()
		isTemp := strings.HasPrefix(name, tempPrefix) || strings.HasPrefix(name, purgePrefix)
		isStaleGen := name != activeSnippets && (name == "snippets" || strings.HasPrefix(name, "snippets-"))
		if isTemp || isStaleGen {
			if err := os.RemoveAll(filepath.Join(dir, name)); err != nil {
				return err
			}
		}
	}
	return syncDirectory(dir)
}

func loadSharedLibrary(root, id string) (*sharedLibrary, error) {
	dir := filepath.Join(root, id)
	var state storedLibrary
	if err := readStoredJSON(filepath.Join(dir, "library.json"), 1<<20, &state); err != nil {
		return nil, err
	}
	if state.Format != libraryFormat {
		return nil, nil
	}
	activeSnippets, genOK := snippetsDirName(state.Generation)
	if state.Version != storageVersion || !validID(state.Owner) || state.Epoch == 0 || !genOK ||
		!validLibraryMetadata(state.MetaSalt, state.MetaCiphertext) {
		return nil, errors.New("invalid library metadata")
	}
	if err := cleanLibraryDir(dir, activeSnippets); err != nil {
		return nil, err
	}
	lib := &sharedLibrary{id: id, dir: dir, state: state}
	if err := lib.loadSnippets(); err != nil {
		return nil, err
	}
	if err := lib.loadInvites(); err != nil {
		return nil, err
	}
	if err := lib.loadRotations(); err != nil {
		return nil, err
	}
	return lib, nil
}

func (l *sharedLibrary) loadSnippets() error {
	dir := l.snippetsDir()
	if err := cleanTemps(dir); err != nil {
		return err
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		id := entry.Name()
		if !validID(id) {
			return errors.New("invalid stored library snippet")
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() || info.Size() <= librarySnippetHeaderSize {
			return errors.New("invalid stored library snippet")
		}
		header, err := readPrefix(filepath.Join(dir, id), librarySnippetHeaderSize+1)
		if err != nil {
			return err
		}
		pos := binary.BigEndian.Uint64(header[8:16])
		epoch := binary.BigEndian.Uint64(header[16:24])
		if !validLibSnippetHeader(header, info.Size(), pos, epoch) || header[librarySnippetHeaderSize] != libraryFormat ||
			pos == 0 || pos > l.state.Position || epoch != l.state.Epoch {
			return errors.New("invalid stored library snippet header")
		}
		item := librarySnippetEntry{ID: id, Position: pos, Epoch: epoch, size: info.Size()}
		l.byID = append(l.byID, item)
	}
	slices.SortFunc(l.byID, compareLibSnippetID)
	l.byPosition = slices.Clone(l.byID)
	slices.SortFunc(l.byPosition, compareLibSnippetPos)
	for i := 1; i < len(l.byPosition); i++ {
		if l.byPosition[i-1].Position == l.byPosition[i].Position {
			return errors.New("repeated stored library snippet position")
		}
	}
	return nil
}

func (l *sharedLibrary) loadInvites() error {
	dir := filepath.Join(l.dir, "invites")
	if err := cleanTemps(dir); err != nil {
		return err
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	removedStale := false
	for _, entry := range entries {
		id := entry.Name()
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if !validID(id) || !info.Mode().IsRegular() {
			return errors.New("invalid stored library invite")
		}
		var stored storedInvite
		if err := readStoredJSON(filepath.Join(dir, id), metadataFileLimit, &stored); err != nil {
			return err
		}
		if stored.Format != libraryFormat {
			continue
		}
		if stored.Version != storageVersion || stored.LibraryID != l.id || stored.Epoch == 0 ||
			!validLibraryCheckpoint(stored.R) || stored.ExpiresAt.IsZero() {
			return errors.New("invalid stored library invite")
		}
		inv := libraryInviteEntry{id: id, epoch: stored.Epoch, r: stored.R,
			generation: stored.Generation, expiresAt: stored.ExpiresAt}
		if !l.keepInvite(inv) || l.consumedInvite(id) {
			if err := os.Remove(filepath.Join(dir, id)); err != nil && !errors.Is(err, fs.ErrNotExist) {
				return err
			}
			removedStale = true
			continue
		}
		l.invites = append(l.invites, inv)
	}
	if removedStale {
		if err := syncDirectory(dir); err != nil {
			return err
		}
	}
	slices.SortFunc(l.invites, compareLibInvite)
	return nil
}

func validLibSnippetHeader(header []byte, size int64, pos, epoch uint64) bool {
	return len(header) >= librarySnippetHeaderSize && size >= librarySnippetHeaderSize &&
		binary.BigEndian.Uint64(header[:8]) == storageVersion &&
		binary.BigEndian.Uint64(header[8:16]) == pos &&
		binary.BigEndian.Uint64(header[16:24]) == epoch &&
		binary.BigEndian.Uint64(header[24:32]) == uint64(size-librarySnippetHeaderSize)
}

func (l *sharedLibrary) saveState(state storedLibrary) error {
	if err := writeJSON(filepath.Join(l.dir, "library.json"), state); err != nil {
		l.failed = true
		return err
	}
	l.state = state
	return nil
}

func (l *sharedLibrary) inviteLive(inv libraryInviteEntry, now time.Time) bool {
	return now.Before(inv.expiresAt) && l.inviteCurrent(inv)
}

func (l *sharedLibrary) inviteCurrent(inv libraryInviteEntry) bool {
	return inv.epoch == l.state.Epoch && inv.generation == l.state.InviteGeneration
}

func (l *sharedLibrary) keepInvite(inv libraryInviteEntry) bool {
	return l.state.ClosesAt == 0 && l.inviteCurrent(inv)
}

func (l *sharedLibrary) consumedInvite(id string) bool {
	return slices.ContainsFunc(l.state.Members, func(member libraryMember) bool {
		return member.InviteID == id
	})
}

func (l *sharedLibrary) expired(now time.Time) bool {
	return l.state.ClosesAt != 0 && now.Unix() >= l.state.ClosesAt
}

func (l *sharedLibrary) checkAccess(w http.ResponseWriter, now time.Time, memberID string, requiresOpen bool) bool {
	switch {
	case l.deleted || l.expired(now) || memberID != "" && !l.isMember(memberID):
		fail(w, http.StatusNotFound, "not-found")
	case requiresOpen && l.state.ClosesAt != 0:
		fail(w, http.StatusConflict, "library-closed")
	default:
		return true
	}
	return false
}

func (l *sharedLibrary) isMember(accountID string) bool {
	_, ok := l.member(accountID)
	return ok
}

func (l *sharedLibrary) member(accountID string) (libraryMember, bool) {
	for _, member := range l.state.Members {
		if member.AccountID == accountID {
			return member, true
		}
	}
	return libraryMember{}, false
}

func (l *sharedLibrary) memberIDs() []string {
	ids := make([]string, len(l.state.Members))
	for i, m := range l.state.Members {
		ids[i] = m.AccountID
	}
	return ids
}

func (l *sharedLibrary) snippetByID(id string) (librarySnippetEntry, bool) {
	idx, ok := slices.BinarySearchFunc(l.byID, librarySnippetEntry{ID: id}, compareLibSnippetID)
	if !ok {
		return librarySnippetEntry{}, false
	}
	return l.byID[idx], true
}

func (l *sharedLibrary) readSnippet(entry librarySnippetEntry) (librarySnippetView, error) {
	raw, err := os.ReadFile(filepath.Join(l.snippetsDir(), entry.ID))
	if err != nil {
		return librarySnippetView{}, err
	}
	if int64(len(raw)) != entry.size || !validLibSnippetHeader(raw, entry.size, entry.Position, entry.Epoch) {
		return librarySnippetView{}, errors.New("invalid stored library snippet")
	}
	return librarySnippetView{
		ID:         entry.ID,
		Position:   entry.Position,
		Epoch:      entry.Epoch,
		Salt:       binaryEncoding.EncodeToString(raw[32:librarySnippetHeaderSize]),
		Ciphertext: binaryEncoding.EncodeToString(raw[librarySnippetHeaderSize:]),
	}, nil
}

func (l *sharedLibrary) writeSnippet(id string, salt, ciphertext []byte) (uint64, error) {
	candidate := librarySnippetEntry{
		ID:       id,
		Position: l.state.Position + 1,
		Epoch:    l.state.Epoch,
		size:     librarySnippetHeaderSize + int64(len(ciphertext)),
	}
	if candidate.Position == 0 {
		return 0, errDisk
	}
	idx, existing := slices.BinarySearchFunc(l.byID, candidate, compareLibSnippetID)
	if !existing && len(l.byID) >= maxLibrarySnippets {
		return 0, errFull
	}
	state := l.state
	state.Position = candidate.Position
	if err := l.saveState(state); err != nil {
		return 0, err
	}
	if err := l.writeSnippetFile(candidate, salt, ciphertext); err != nil {
		l.failed = true
		return 0, err
	}
	if existing {
		old, _ := slices.BinarySearchFunc(l.byPosition, l.byID[idx], compareLibSnippetPos)
		l.byPosition = slices.Delete(l.byPosition, old, old+1)
		l.byID[idx] = candidate
	} else {
		l.byID = slices.Insert(l.byID, idx, candidate)
	}
	l.byPosition = append(l.byPosition, candidate)
	return candidate.Position, nil
}

func snippetHeader(entry librarySnippetEntry, salt []byte, ciphertextLen int) [librarySnippetHeaderSize]byte {
	var header [librarySnippetHeaderSize]byte
	binary.BigEndian.PutUint64(header[:8], storageVersion)
	binary.BigEndian.PutUint64(header[8:16], entry.Position)
	binary.BigEndian.PutUint64(header[16:24], entry.Epoch)
	binary.BigEndian.PutUint64(header[24:32], uint64(ciphertextLen))
	copy(header[32:], salt)
	return header
}

func (l *sharedLibrary) writeSnippetFile(entry librarySnippetEntry, salt, ciphertext []byte) error {
	header := snippetHeader(entry, salt, len(ciphertext))
	return writeAtomic(filepath.Join(l.snippetsDir(), entry.ID), func(w io.Writer) error {
		_, err := io.Copy(w, io.MultiReader(bytes.NewReader(header[:]), bytes.NewReader(ciphertext)))
		return err
	})
}

func writeStagedSnippetFile(dir string, entry librarySnippetEntry, salt, ciphertext []byte) (err error) {
	header := snippetHeader(entry, salt, len(ciphertext))
	f, err := os.OpenFile(filepath.Join(dir, entry.ID), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	defer func() {
		if closeErr := f.Close(); closeErr != nil && !errors.Is(closeErr, os.ErrClosed) {
			err = errors.Join(err, closeErr)
		}
	}()
	if _, err := io.Copy(f, io.MultiReader(bytes.NewReader(header[:]), bytes.NewReader(ciphertext))); err != nil {
		return err
	}
	return f.Sync()
}

func (s *diskStore) getLibrary(id string) *sharedLibrary {
	s.libMu.RLock()
	defer s.libMu.RUnlock()
	return s.libraries[id]
}

func (s *diskStore) allLibraries() []*sharedLibrary {
	s.libMu.RLock()
	defer s.libMu.RUnlock()
	out := make([]*sharedLibrary, 0, len(s.libraries))
	for _, lib := range s.libraries {
		out = append(out, lib)
	}
	return out
}

func (s *diskStore) countAccountLibraries(accountID string, now time.Time) int {
	libs := s.allLibraries()
	count := 0
	for _, lib := range libs {
		lib.mu.Lock()
		if !lib.deleted && !lib.expired(now) && lib.isMember(accountID) {
			count++
		}
		lib.mu.Unlock()
	}
	return count
}

func (s *diskStore) purgeLibraries(now time.Time) ([]string, error) {
	var notifyIDs []string
	var errs error
	for _, lib := range s.allLibraries() {
		lib.mu.Lock()
		switch {
		case lib.deleted:
		case lib.expired(now):
			errs = errors.Join(errs, s.removeLibraryLocked(lib))
			if lib.deleted {
				notifyIDs = append(notifyIDs, lib.memberIDs()...)
			}
		default:
			errs = errors.Join(errs, s.pruneLibraryInvitesLocked(lib, now))
		}
		lib.mu.Unlock()
	}
	return notifyIDs, errs
}

func (s *diskStore) pruneLibraryInvitesLocked(lib *sharedLibrary, now time.Time) error {
	var errs error
	var removedIDs []string
	kept := lib.invites[:0]
	dir := filepath.Join(lib.dir, "invites")
	for _, inv := range lib.invites {
		if now.Before(inv.expiresAt) && lib.keepInvite(inv) {
			kept = append(kept, inv)
			continue
		}
		if err := os.Remove(filepath.Join(dir, inv.id)); err != nil && !errors.Is(err, fs.ErrNotExist) {
			kept = append(kept, inv)
			errs = errors.Join(errs, err)
			continue
		}
		removedIDs = append(removedIDs, inv.id)
	}
	lib.invites = kept
	if len(removedIDs) > 0 {
		errs = errors.Join(errs, syncDirectory(dir))
		s.libMu.Lock()
		for _, id := range removedIDs {
			if s.invites[id] == lib.id {
				delete(s.invites, id)
			}
		}
		s.libMu.Unlock()
	}
	return errs
}

func (s *Server) notifyLibraryMembers(memberIDs []string) {
	seen := make(map[string]struct{}, len(memberIDs))
	for _, id := range memberIDs {
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		acc := s.store.get(id)
		if acc == nil {
			continue
		}
		acc.mu.Lock()
		acc.libraryRev++
		acc.notify()
		acc.mu.Unlock()
	}
}

func (s *Server) buildLibrarySummary(lib *sharedLibrary, viewerID string) (librarySummaryView, bool) {
	lib.mu.Lock()
	defer lib.mu.Unlock()
	if lib.deleted || lib.expired(s.now()) || !lib.isMember(viewerID) {
		return librarySummaryView{}, false
	}
	view := summarizeLibrary(lib.id, lib.state, lib.rotations[lib.state.R].ParentR, viewerID, nil, nil)
	view.KeyBox, view.Activation = lib.currentSeals(viewerID)
	return view, true
}

func summarizeLibrary(id string, state storedLibrary, parentR, viewerID string, boxes, activations map[string]librarySeal) librarySummaryView {
	isOwner := state.Owner == viewerID
	members := make([]libraryMemberView, len(state.Members))
	for i, member := range state.Members {
		view := libraryMemberView{AccountID: member.AccountID, JoinedAt: member.JoinedAt.Unix()}
		if isOwner {
			view.InviteID = member.InviteID
			view.Record = member.Record
			view.Tag = member.Tag
		}
		members[i] = view
	}
	return librarySummaryView{
		ID:             id,
		Format:         state.Format,
		Owner:          state.Owner,
		Epoch:          state.Epoch,
		Position:       state.Position,
		MetaSalt:       state.MetaSalt,
		MetaCiphertext: state.MetaCiphertext,
		Members:        members,
		R:              state.R,
		ParentR:        parentR,
		KeyBox:         librarySealFor(boxes, viewerID),
		Activation:     librarySealFor(activations, viewerID),
		RekeyRequired:  isOwner && state.RekeyRequired,
		Closed:         state.ClosesAt != 0,
		ClosesAt:       state.ClosesAt,
	}
}

func librarySealFor(seals map[string]librarySeal, memberID string) *librarySeal {
	if seal, ok := seals[memberID]; ok {
		return &seal
	}
	return nil
}

// The latest rotation can predate a current membership if an account left and rejoined.
func (l *sharedLibrary) currentSeals(memberID string) (box, activation *librarySeal) {
	if member, ok := l.member(memberID); ok && member.JoinedEpoch < l.state.Epoch {
		return librarySealFor(l.keyBoxes, memberID), librarySealFor(l.activations, memberID)
	}
	return nil, nil
}

func (state storedLibrary) withoutMember(accountID string) storedLibrary {
	state.Members = slices.DeleteFunc(slices.Clone(state.Members), func(member libraryMember) bool {
		return member.AccountID == accountID
	})
	if state.ClosesAt == 0 {
		state.RekeyRequired = true
		state.InviteGeneration++
	}
	return state
}

func (s *diskStore) detachMovedAccountLibraries(accountID string, movedAt time.Time) ([]string, error) {
	var notifyIDs []string
	var errs error
	for _, lib := range s.allLibraries() {
		lib.mu.Lock()
		ids, err := s.detachMovedAccountLibraryLocked(lib, accountID, movedAt)
		lib.mu.Unlock()
		notifyIDs = append(notifyIDs, ids...)
		errs = errors.Join(errs, err)
	}
	return notifyIDs, errs
}

func (s *diskStore) detachMovedAccountLibraryLocked(lib *sharedLibrary, accountID string, movedAt time.Time) ([]string, error) {
	if lib.deleted || !lib.isMember(accountID) {
		return nil, nil
	}
	state := lib.state
	previousMembers := state.Members
	if state.Owner == accountID {
		if state.ClosesAt == 0 {
			// Commit the deadline and the final snippet generation under the snippet write lock.
			state.ClosesAt = movedAt.Add(libraryClosedRetention).Unix()
		}
		state.InviteGeneration++
		if state.InviteGeneration == 0 {
			return nil, errDisk
		}
	}
	state = state.withoutMember(accountID)
	if lib.failed || state.ClosesAt == 0 && state.InviteGeneration == 0 {
		return nil, errDisk
	}
	members := lib.memberIDs()
	if err := lib.saveState(state); err != nil {
		return nil, err
	}
	s.unindexDepartedInvites(lib, previousMembers)
	return members, s.pruneLibraryInvitesLocked(lib, movedAt)
}

// Account moves take the account lock before library locks. Keep both until the write commits.
func (s *Server) lockLibraryForWrite(w http.ResponseWriter, a *account, id string) (*sharedLibrary, func()) {
	a.mu.Lock()
	if err := a.check(s.now(), true); err != nil {
		a.mu.Unlock()
		storeError(w, err)
		return nil, nil
	}
	lib := s.store.getLibrary(id)
	if lib == nil {
		a.mu.Unlock()
		fail(w, http.StatusNotFound, "not-found")
		return nil, nil
	}
	lib.mu.Lock()
	return lib, func() {
		lib.mu.Unlock()
		a.mu.Unlock()
	}
}

func checkCanJoinLibraryLocked(a *account, now time.Time) error {
	if err := a.check(now, true); err != nil {
		return err
	}
	if a.state.Predecessor != "" {
		return errNotReady
	}
	return nil
}

func (s *Server) createLibrary(w http.ResponseWriter, r *http.Request, a *account) {
	body, ok := decodeJSON[struct {
		ID             string `json:"id"`
		Format         int    `json:"format"`
		MetaSalt       string `json:"metaSalt"`
		MetaCiphertext string `json:"metaCiphertext"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	if !validID(body.ID) || body.Format != libraryFormat || !validLibraryMetadata(body.MetaSalt, body.MetaCiphertext) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	now := s.now().UTC()
	a.mu.Lock()
	if err := checkCanJoinLibraryLocked(a, now); err != nil {
		a.mu.Unlock()
		storeError(w, err)
		return
	}
	if s.store.countAccountLibraries(a.id, now) >= maxLibrariesPerAccount {
		a.mu.Unlock()
		slowDown(w, time.Minute)
		return
	}
	lib, err := s.store.createLibrary(body.ID, a.id, body.MetaSalt, body.MetaCiphertext, now)
	a.mu.Unlock()
	if err != nil {
		storeError(w, err)
		return
	}
	s.notifyLibraryMembers([]string{a.id})
	summary, ok := s.buildLibrarySummary(lib, a.id)
	if !ok {
		storeError(w, errDisk)
		return
	}
	respond(w, http.StatusCreated, summary)
}

func (s *diskStore) createLibrary(id, owner, metaSalt, metaCiphertext string, now time.Time) (lib *sharedLibrary, err error) {
	s.libMu.Lock()
	defer s.libMu.Unlock()
	if s.libraries[id] != nil {
		return nil, errExists
	}
	root := s.librariesRoot()
	final := filepath.Join(root, id)
	if _, err := os.Lstat(final); err == nil {
		return nil, errExists
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	dir, err := os.MkdirTemp(root, tempPrefix)
	if err != nil {
		return nil, err
	}
	defer func() { err = errors.Join(err, os.RemoveAll(dir)) }()
	for _, sub := range []string{"snippets", "invites", "rotations"} {
		child := filepath.Join(dir, sub)
		if err := os.Mkdir(child, 0700); err != nil {
			return nil, err
		}
		if err := syncDirectory(child); err != nil {
			return nil, err
		}
	}
	state := storedLibrary{
		Version:        storageVersion,
		Format:         libraryFormat,
		Owner:          owner,
		Epoch:          1,
		Position:       0,
		MetaSalt:       metaSalt,
		MetaCiphertext: metaCiphertext,
		Members:        []libraryMember{{AccountID: owner, JoinedAt: now, JoinedEpoch: 1}},
	}
	if err := writeJSON(filepath.Join(dir, "library.json"), state); err != nil {
		return nil, err
	}
	if err := os.Rename(dir, final); err != nil {
		return nil, err
	}
	if err := syncDirectory(root); err != nil {
		return nil, err
	}
	lib = &sharedLibrary{id: id, dir: final, state: state, rotations: make(map[string]libraryRotation), parents: make(map[string]string)}
	s.libraries[id] = lib
	return lib, nil
}

func (s *Server) listLibraries(w http.ResponseWriter, r *http.Request, a *account) {
	libs := s.store.allLibraries()
	out := make([]librarySummaryView, 0)
	for _, lib := range libs {
		if view, ok := s.buildLibrarySummary(lib, a.id); ok {
			out = append(out, view)
		}
	}
	slices.SortFunc(out, func(x, y librarySummaryView) int { return strings.Compare(x.ID, y.ID) })
	respond(w, http.StatusOK, struct {
		Libraries []librarySummaryView `json:"libraries"`
	}{Libraries: out})
}

func (s *Server) getLibrary(w http.ResponseWriter, r *http.Request, a *account, id string) {
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	lib := s.store.getLibrary(id)
	if lib == nil {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	view, ok := s.buildLibrarySummary(lib, a.id)
	if !ok {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	respond(w, http.StatusOK, view)
}

func (s *Server) deleteLibrary(w http.ResponseWriter, r *http.Request, a *account, id string) {
	if !validID(id) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	lib, unlock := s.lockLibraryForWrite(w, a, id)
	if lib == nil {
		return
	}
	if !lib.checkAccess(w, s.now(), a.id, true) {
		unlock()
		return
	}
	if lib.state.Owner != a.id {
		unlock()
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if lib.failed {
		unlock()
		storeError(w, errDisk)
		return
	}
	members := lib.memberIDs()
	err := s.store.removeLibraryLocked(lib)
	deleted := lib.deleted
	unlock()
	if !deleted {
		storeError(w, err)
		return
	}
	if err != nil {
		s.logger.Printf("library removal cleanup failed for library=%s: %v", lib.id, err)
	}
	s.notifyLibraryMembers(members)
	w.WriteHeader(http.StatusNoContent)
}

func (s *diskStore) removeLibraryLocked(lib *sharedLibrary) error {
	root := s.librariesRoot()
	purging := filepath.Join(root, purgePrefix+lib.id)
	if err := os.Rename(lib.dir, purging); err != nil {
		return err
	}
	lib.deleted = true
	err := errors.Join(syncDirectory(root), os.RemoveAll(purging), syncDirectory(root))

	s.libMu.Lock()
	delete(s.libraries, lib.id)
	for _, inv := range lib.invites {
		delete(s.invites, inv.id)
	}
	for _, member := range lib.state.Members {
		if member.InviteID != "" {
			delete(s.invites, member.InviteID)
		}
	}
	s.libMu.Unlock()
	return err
}

func (s *diskStore) unindexDepartedInvites(lib *sharedLibrary, previousMembers []libraryMember) {
	s.libMu.Lock()
	defer s.libMu.Unlock()
	for _, member := range previousMembers {
		if member.InviteID != "" && !lib.isMember(member.AccountID) {
			delete(s.invites, member.InviteID)
		}
	}
}

func (s *Server) createLibraryInvite(w http.ResponseWriter, r *http.Request, a *account, libraryID string) {
	if !validID(libraryID) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	body, ok := decodeJSON[struct {
		ExpiresAt     int64  `json:"expiresAt"`
		ExpectedEpoch uint64 `json:"expectedEpoch"`
		R             string `json:"r"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	now := s.now().UTC()
	expires := time.Unix(body.ExpiresAt, 0).UTC()
	if !expires.After(now) || expires.After(now.Add(libraryInviteLifetime)) || body.ExpectedEpoch == 0 ||
		!validLibraryCheckpoint(body.R) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	lib, unlock := s.lockLibraryForWrite(w, a, libraryID)
	if lib == nil {
		return
	}
	defer unlock()
	if !lib.checkAccess(w, s.now(), a.id, true) {
		return
	}
	if lib.state.Owner != a.id {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if lib.failed {
		storeError(w, errDisk)
		return
	}
	if lib.state.RekeyRequired {
		fail(w, http.StatusConflict, "rekey-required")
		return
	}
	if lib.state.Epoch != body.ExpectedEpoch {
		libraryConflict(w, lib.state)
		return
	}
	if lib.state.R != "" && body.R != lib.state.R {
		fail(w, http.StatusConflict, "rotation")
		return
	}
	liveCount := 0
	for _, inv := range lib.invites {
		if lib.inviteLive(inv, now) {
			liveCount++
		}
	}
	if liveCount >= maxLibraryInvites {
		slowDown(w, time.Minute)
		return
	}

	// Reserve the invite ID across libraries while publishing its file.
	s.store.libMu.Lock()
	inviteID, err := freshID(func(candidate string) bool { return s.store.invites[candidate] != "" })
	if err == nil {
		s.store.invites[inviteID] = lib.id
	}
	s.store.libMu.Unlock()
	if err != nil {
		storeError(w, err)
		return
	}

	entry := libraryInviteEntry{
		id: inviteID, epoch: lib.state.Epoch, r: body.R,
		generation: lib.state.InviteGeneration, expiresAt: expires,
	}
	if err := writeJSON(filepath.Join(lib.dir, "invites", inviteID), storedInvite{
		Version: storageVersion, Format: libraryFormat, LibraryID: lib.id, Epoch: entry.epoch,
		R: entry.r, Generation: entry.generation, ExpiresAt: expires,
	}); err != nil {
		// If rename succeeded before fsync failed, only a restart can resolve the file safely.
		lib.failed = true
		s.store.libMu.Lock()
		delete(s.store.invites, inviteID)
		s.store.libMu.Unlock()
		storeError(w, err)
		return
	}
	idx, _ := slices.BinarySearchFunc(lib.invites, entry, compareLibInvite)
	lib.invites = slices.Insert(lib.invites, idx, entry)

	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusCreated, struct {
		ID        string `json:"id"`
		ExpiresAt int64  `json:"expiresAt"`
		Epoch     uint64 `json:"epoch"`
		R         string `json:"r"`
	}{inviteID, expires.Unix(), entry.epoch, entry.r})
}

func (s *diskStore) libraryForInvite(inviteID string) *sharedLibrary {
	s.libMu.RLock()
	defer s.libMu.RUnlock()
	return s.libraries[s.invites[inviteID]]
}

func (s *Server) previewLibraryInvite(w http.ResponseWriter, r *http.Request, a *account, inviteID string) {
	if !validID(inviteID) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	lib := s.store.libraryForInvite(inviteID)
	if lib == nil {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	lib.mu.Lock()
	defer lib.mu.Unlock()
	now := s.now().UTC()
	if !lib.checkAccess(w, now, "", false) {
		return
	}
	idx, found := slices.BinarySearchFunc(lib.invites, libraryInviteEntry{id: inviteID}, compareLibInvite)
	if !found || !lib.inviteLive(lib.invites[idx], now) {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	if lib.state.ClosesAt != 0 && !lib.checkAccess(w, now, a.id, true) {
		return
	}
	if lib.failed {
		storeError(w, errDisk)
		return
	}
	if lib.isMember(a.id) {
		fail(w, http.StatusConflict, "exists")
		return
	}
	inv := lib.invites[idx]
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusOK, struct {
		LibraryID      string `json:"libraryId"`
		Format         int    `json:"format"`
		Owner          string `json:"owner"`
		Epoch          uint64 `json:"epoch"`
		R              string `json:"r"`
		MetaSalt       string `json:"metaSalt"`
		MetaCiphertext string `json:"metaCiphertext"`
		ExpiresAt      int64  `json:"expiresAt"`
	}{lib.id, lib.state.Format, lib.state.Owner, inv.epoch, inv.r, lib.state.MetaSalt, lib.state.MetaCiphertext, inv.expiresAt.Unix()})
}

type libraryInviteAcceptance struct {
	ExpectedEpoch uint64 `json:"expectedEpoch"`
	Record        string `json:"record"`
	Tag           string `json:"tag"`
}

func (s *Server) acceptLibraryInvite(w http.ResponseWriter, r *http.Request, a *account, inviteID string) {
	if !validID(inviteID) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	body, ok := decodeJSON[libraryInviteAcceptance](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	summary, members := s.redeemLibraryInvite(w, a, inviteID, body)
	if members == nil {
		return
	}
	s.notifyLibraryMembers(members)
	respond(w, http.StatusOK, summary)
}

func (s *Server) redeemLibraryInvite(w http.ResponseWriter, a *account, inviteID string, body libraryInviteAcceptance) (librarySummaryView, []string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now().UTC()
	if err := checkCanJoinLibraryLocked(a, now); err != nil {
		storeError(w, err)
		return librarySummaryView{}, nil
	}
	atCapacity := s.store.countAccountLibraries(a.id, now) >= maxLibrariesPerAccount
	lib := s.store.libraryForInvite(inviteID)
	if lib == nil {
		fail(w, http.StatusNotFound, "not-found")
		return librarySummaryView{}, nil
	}

	lib.mu.Lock()
	defer lib.mu.Unlock()
	now = s.now().UTC()
	if !lib.checkAccess(w, now, "", false) {
		return librarySummaryView{}, nil
	}
	idx, found := slices.BinarySearchFunc(lib.invites, libraryInviteEntry{id: inviteID}, compareLibInvite)
	member, alreadyMember := lib.member(a.id)
	if !found {
		if alreadyMember && member.InviteID == inviteID {
			fail(w, http.StatusConflict, "exists")
		} else {
			fail(w, http.StatusNotFound, "not-found")
		}
		return librarySummaryView{}, nil
	}
	invite := lib.invites[idx]
	if !now.Before(invite.expiresAt) || invite.epoch != lib.state.Epoch {
		fail(w, http.StatusNotFound, "not-found")
		return librarySummaryView{}, nil
	}
	if lib.state.ClosesAt != 0 {
		fail(w, http.StatusConflict, "library-closed")
		return librarySummaryView{}, nil
	}
	if lib.failed {
		storeError(w, errDisk)
		return librarySummaryView{}, nil
	}
	if lib.state.RekeyRequired {
		fail(w, http.StatusConflict, "rekey-required")
		return librarySummaryView{}, nil
	}
	if !lib.inviteCurrent(invite) {
		fail(w, http.StatusNotFound, "not-found")
		return librarySummaryView{}, nil
	}
	raw, encoded := decodeBinary(body.Record)
	record, parsed := parseInboxRecord(raw)
	record.clear()
	if body.ExpectedEpoch == 0 || !encoded || !parsed || !validLibraryCheckpoint(body.Tag) {
		fail(w, http.StatusBadRequest, "bad-request")
		return librarySummaryView{}, nil
	}
	if lib.state.Epoch != body.ExpectedEpoch {
		libraryConflict(w, lib.state)
		return librarySummaryView{}, nil
	}
	if alreadyMember {
		fail(w, http.StatusConflict, "exists")
		return librarySummaryView{}, nil
	}
	if atCapacity || len(lib.state.Members) >= maxLibraryMembers {
		slowDown(w, time.Minute)
		return librarySummaryView{}, nil
	}
	state := lib.state
	state.Members = append(slices.Clone(state.Members), libraryMember{
		AccountID: a.id, JoinedAt: now, JoinedEpoch: state.Epoch, InviteID: inviteID, Record: body.Record, Tag: body.Tag,
	})
	// The committed membership consumes the invite even if file cleanup is interrupted.
	if err := lib.saveState(state); err != nil {
		storeError(w, err)
		return librarySummaryView{}, nil
	}
	lib.invites = slices.Delete(lib.invites, idx, idx+1)
	dir := filepath.Join(lib.dir, "invites")
	if err := os.Remove(filepath.Join(dir, inviteID)); err != nil && !errors.Is(err, fs.ErrNotExist) {
		lib.failed = true
		s.logger.Printf("library invite cleanup failed for library=%s: %v", lib.id, err)
	} else if err := syncDirectory(dir); err != nil {
		lib.failed = true
		s.logger.Printf("library invite directory sync failed for library=%s: %v", lib.id, err)
	}
	return summarizeLibrary(lib.id, state, lib.rotations[state.R].ParentR, a.id, nil, nil), lib.memberIDs()
}

func (s *Server) leaveLibrary(w http.ResponseWriter, r *http.Request, a *account, libraryID, memberID string) {
	if !validID(libraryID) || !validID(memberID) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	lib, unlock := s.lockLibraryForWrite(w, a, libraryID)
	if lib == nil {
		return
	}
	if !lib.checkAccess(w, s.now(), a.id, false) {
		unlock()
		return
	}
	if memberID != a.id || lib.state.Owner == a.id {
		unlock()
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	if lib.failed {
		unlock()
		storeError(w, errDisk)
		return
	}
	notifyIDs := lib.memberIDs()
	previousMembers := lib.state.Members
	state := lib.state.withoutMember(a.id)
	if state.ClosesAt == 0 && state.InviteGeneration == 0 {
		unlock()
		storeError(w, errDisk)
		return
	}
	if err := lib.saveState(state); err != nil {
		unlock()
		storeError(w, err)
		return
	}
	s.store.unindexDepartedInvites(lib, previousMembers)
	if err := s.store.pruneLibraryInvitesLocked(lib, s.now()); err != nil {
		s.logger.Printf("library leave invite cleanup failed for library=%s: %v", lib.id, err)
	}
	unlock()

	s.notifyLibraryMembers(notifyIDs)
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) libraryChanges(w http.ResponseWriter, r *http.Request, a *account, libraryID string) {
	if !validID(libraryID) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	query, ok := parseQuery(r, "after", "limit")
	after, afterOK := number(query, "after", 0)
	limit, limitOK := s.pageLimit(query)
	if !ok || !afterOK || !limitOK {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	lib := s.store.getLibrary(libraryID)
	if lib == nil {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	lib.mu.Lock()
	defer lib.mu.Unlock()
	if !lib.checkAccess(w, s.now(), a.id, false) {
		return
	}
	if lib.failed {
		storeError(w, errDisk)
		return
	}
	box, activation := lib.currentSeals(a.id)
	page := libraryChangesPage{
		Epoch:          lib.state.Epoch,
		Position:       lib.state.Position,
		MetaSalt:       lib.state.MetaSalt,
		MetaCiphertext: lib.state.MetaCiphertext,
		R:              lib.state.R,
		ParentR:        lib.rotations[lib.state.R].ParentR,
		KeyBox:         box,
		Activation:     activation,
		Snippets:       []librarySnippetView{},
		Next:           after,
	}
	idx, found := slices.BinarySearchFunc(lib.byPosition, librarySnippetEntry{Position: after}, compareLibSnippetPos)
	if found {
		idx++
	}
	var size int64
	for _, entry := range lib.byPosition[idx:] {
		if len(page.Snippets) == limit || len(page.Snippets) > 0 && size+entry.size > maxFeedBytes {
			page.More = true
			break
		}
		view, err := lib.readSnippet(entry)
		if err != nil {
			storeError(w, err)
			return
		}
		page.Snippets = append(page.Snippets, view)
		page.Next = entry.Position
		size += entry.size
	}
	respond(w, http.StatusOK, page)
}

func (s *Server) getLibrarySnippet(w http.ResponseWriter, r *http.Request, a *account, libraryID, snippetID string) {
	if !validID(libraryID) || !validID(snippetID) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	lib := s.store.getLibrary(libraryID)
	if lib == nil {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	lib.mu.Lock()
	defer lib.mu.Unlock()
	if !lib.checkAccess(w, s.now(), a.id, false) {
		return
	}
	if lib.failed {
		storeError(w, errDisk)
		return
	}
	entry, found := lib.snippetByID(snippetID)
	if !found {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	view, err := lib.readSnippet(entry)
	if err != nil {
		storeError(w, err)
		return
	}
	respond(w, http.StatusOK, view)
}

func (s *Server) putLibrarySnippet(w http.ResponseWriter, r *http.Request, a *account, libraryID, snippetID string) {
	if !validID(libraryID) || !validID(snippetID) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	salt, saltOK := decodeBinary(r.Header.Get("Yank-Salt"))
	epoch, epochErr := strconv.ParseUint(r.Header.Get("Yank-Epoch"), 10, 64)
	position, condOK := precondition(r.Header)
	if !saltOK || len(salt) != 32 || epochErr != nil || epoch == 0 || !condOK {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	ciphertext, ok := readBody(w, r, s.cfg.MaxRecordBytes)
	if !ok {
		return
	}
	if !validLibraryCiphertext(ciphertext) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	lib, unlock := s.lockLibraryForWrite(w, a, libraryID)
	if lib == nil {
		return
	}
	if !lib.checkAccess(w, s.now(), a.id, true) {
		unlock()
		return
	}
	if lib.failed {
		unlock()
		storeError(w, errDisk)
		return
	}
	if lib.state.RekeyRequired {
		unlock()
		fail(w, http.StatusConflict, "rekey-required")
		return
	}
	entry, found := lib.snippetByID(snippetID)
	if lib.state.Epoch != epoch || entry.Position != position {
		var current *librarySnippetView
		if found {
			view, err := lib.readSnippet(entry)
			if err != nil {
				unlock()
				storeError(w, err)
				return
			}
			current = &view
		}
		currentEpoch := lib.state.Epoch
		unlock()
		respond(w, http.StatusPreconditionFailed, struct {
			Error   string              `json:"error"`
			Epoch   uint64              `json:"epoch"`
			Snippet *librarySnippetView `json:"snippet"`
		}{"conflict", currentEpoch, current})
		return
	}
	accepted, err := lib.writeSnippet(snippetID, salt, ciphertext)
	if err != nil {
		unlock()
		if errors.Is(err, errFull) {
			slowDown(w, time.Minute)
			return
		}
		storeError(w, err)
		return
	}
	members := lib.memberIDs()
	currentEpoch := lib.state.Epoch
	unlock()

	s.notifyLibraryMembers(members)
	respond(w, http.StatusOK, struct {
		Position uint64 `json:"position"`
		Epoch    uint64 `json:"epoch"`
	}{accepted, currentEpoch})
}

func matchLibraryRoute(method, urlPath string) (route, bool) {
	if urlPath == "/v1/libraries" {
		switch method {
		case http.MethodPost:
			return route{name: "create-library"}, true
		case http.MethodGet:
			return route{name: "list-libraries"}, true
		}
		return route{name: "unknown"}, true
	}
	rest, found := strings.CutPrefix(urlPath, "/v1/libraries/")
	if !found || rest == "" {
		return route{}, false
	}
	if afterInv, ok := strings.CutPrefix(rest, "invites/"); ok {
		if afterInv != "" && !strings.Contains(afterInv, "/") && method == http.MethodGet {
			return route{name: "preview-library-invite", key: recordKey{ID: afterInv}}, true
		}
		if inviteID, ok := strings.CutSuffix(afterInv, "/accept"); ok && inviteID != "" && !strings.Contains(inviteID, "/") && method == http.MethodPost {
			return route{name: "accept-library-invite", key: recordKey{ID: inviteID}}, true
		}
		return route{name: "unknown"}, true
	}
	libID, tail, hasTail := strings.Cut(rest, "/")
	if libID == "" {
		return route{name: "unknown"}, true
	}
	if !hasTail {
		switch method {
		case http.MethodGet:
			return route{name: "get-library", key: recordKey{ID: libID}}, true
		case http.MethodDelete:
			return route{name: "delete-library", key: recordKey{ID: libID}}, true
		}
		return route{name: "unknown"}, true
	}
	switch {
	case tail == "invites" && method == http.MethodPost:
		return route{name: "create-library-invite", key: recordKey{ID: libID}}, true
	case tail == "rotate" && method == http.MethodPost:
		return route{name: "rotate-library", key: recordKey{ID: libID}}, true
	case tail == "activations" && method == http.MethodPost:
		return route{name: "activate-library", key: recordKey{ID: libID}}, true
	case tail == "history" && method == http.MethodGet:
		return route{name: "library-history", key: recordKey{ID: libID}}, true
	case tail == "changes" && method == http.MethodGet:
		return route{name: "library-changes", key: recordKey{ID: libID}}, true
	}
	if rotationID, ok := strings.CutPrefix(tail, "rotations/"); ok && rotationID != "" && !strings.Contains(rotationID, "/") && method == http.MethodGet {
		return route{name: "get-library-rotation", key: recordKey{Collection: libID, ID: rotationID}}, true
	}
	if memberID, ok := strings.CutPrefix(tail, "members/"); ok && memberID != "" && !strings.Contains(memberID, "/") && method == http.MethodDelete {
		return route{name: "leave-library", key: recordKey{Collection: libID, ID: memberID}}, true
	}
	if snippetID, ok := strings.CutPrefix(tail, "snippets/"); ok && snippetID != "" && !strings.Contains(snippetID, "/") {
		switch method {
		case http.MethodGet:
			return route{name: "get-library-snippet", key: recordKey{Collection: libID, ID: snippetID}}, true
		case http.MethodPut:
			return route{name: "put-library-snippet", key: recordKey{Collection: libID, ID: snippetID}}, true
		}
	}
	return route{name: "unknown"}, true
}
