// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json/jsontext"
	jsonv2 "encoding/json/v2"
	"errors"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
)

const (
	libraryRotationFileLimit = 1 << 20
	libraryGCMTagSize        = 16
	libraryBoxCiphertextSize = paddingStep + libraryGCMTagSize
)

type libraryRotation struct {
	Epoch   uint64 `json:"epoch"`
	R       string `json:"r"`
	ParentR string `json:"parentR"`
}

type storedLibraryRotation struct {
	libraryRotation
	Outcome librarySummaryView     `json:"outcome"`
	Boxes   map[string]librarySeal `json:"boxes"`
}

type libraryRotationRequest struct {
	ExpectedEpoch    uint64                 `json:"expectedEpoch"`
	ExpectedPosition *uint64                `json:"expectedPosition"`
	ExpectedMembers  []string               `json:"expectedMembers"`
	RemoveMembers    []string               `json:"removeMembers"`
	ParentR          string                 `json:"parentR"`
	R                string                 `json:"r"`
	Epoch            uint64                 `json:"epoch"`
	MetaSalt         string                 `json:"metaSalt"`
	MetaCiphertext   string                 `json:"metaCiphertext"`
	KeyBoxes         map[string]librarySeal `json:"keyBoxes"`
	Snippets         []struct {
		ID         string `json:"id"`
		Salt       string `json:"salt"`
		Ciphertext string `json:"ciphertext"`
	} `json:"snippets"`
}

type decodedLibrarySnippet struct {
	id         string
	salt       []byte
	ciphertext []byte
}

type libraryHistoryEntry struct {
	Kind    string `json:"kind"`
	Epoch   uint64 `json:"epoch"`
	R       string `json:"r"`
	ParentR string `json:"parentR"`
	librarySeal
}

func validLibraryCheckpoint(text string) bool {
	raw, ok := decodeBinary(text)
	return ok && len(raw) == sha256.Size
}

func validLibraryCiphertext(ciphertext []byte) bool {
	return len(ciphertext) != 0 && ciphertext[0] == libraryFormat
}

func validLibraryMetadata(salt, ciphertext string) bool {
	saltBytes, saltOK := decodeBinary(salt)
	ct, ctOK := decodeBinary(ciphertext)
	return saltOK && len(saltBytes) == 32 && ctOK && len(ct) <= maxLibraryMetaBytes && validLibraryCiphertext(ct)
}

func validLibrarySeal(seal librarySeal, ciphertextSize int) bool {
	enc, encOK := decodeBinary(seal.Enc)
	ct, ctOK := decodeBinary(seal.Ciphertext)
	return encOK && len(enc) == x25519KeySize && ctOK && len(ct) == ciphertextSize
}

func libraryConflict(w http.ResponseWriter, state storedLibrary) {
	respond(w, http.StatusPreconditionFailed, struct {
		Error    string `json:"error"`
		Epoch    uint64 `json:"epoch"`
		Position uint64 `json:"position"`
	}{"conflict", state.Epoch, state.Position})
}

func (l *sharedLibrary) rotationPath(epoch uint64) string {
	return filepath.Join(l.dir, "rotations", strconv.FormatUint(epoch, 10))
}

func (l *sharedLibrary) activationPath(epoch uint64) string {
	return filepath.Join(l.dir, "rotations", "activations-"+strconv.FormatUint(epoch, 10))
}

func (l *sharedLibrary) readRotation(epoch uint64) (storedLibraryRotation, error) {
	var rotation storedLibraryRotation
	err := readStoredJSON(l.rotationPath(epoch), libraryRotationFileLimit, &rotation)
	return rotation, err
}

func (l *sharedLibrary) readActivations(epoch uint64) (map[string]librarySeal, error) {
	var activations map[string]librarySeal
	err := readStoredJSON(l.activationPath(epoch), libraryRotationFileLimit, &activations)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	return activations, err
}

func (l *sharedLibrary) loadRotations() error {
	dir := filepath.Join(l.dir, "rotations")
	if err := cleanTemps(dir); err != nil {
		return err
	}
	// The next rotation may have reached disk before its library state was committed.
	if l.state.Epoch < ^uint64(0) {
		if err := discardTemp(l.rotationPath(l.state.Epoch + 1)); err != nil {
			return err
		}
		if err := syncDirectory(dir); err != nil {
			return err
		}
	}
	l.rotations = make(map[string]libraryRotation)
	l.parents = make(map[string]string)
	var previousR string
	for epoch := uint64(1); epoch < l.state.Epoch; {
		epoch++
		rotation, err := l.readRotation(epoch)
		if err != nil {
			return err
		}
		if rotation.Epoch != epoch || !validLibraryCheckpoint(rotation.R) ||
			!validLibraryCheckpoint(rotation.ParentR) || rotation.R == rotation.ParentR ||
			previousR != "" && rotation.ParentR != previousR || l.rotations[rotation.R].Epoch != 0 ||
			l.parents[rotation.ParentR] != "" || l.parents[rotation.R] != "" {
			return errors.New("invalid stored library rotation")
		}
		l.rotations[rotation.R] = rotation.libraryRotation
		l.parents[rotation.ParentR] = rotation.R
		previousR = rotation.R
		if epoch == l.state.Epoch {
			l.keyBoxes = rotation.Boxes
			l.activations, err = l.readActivations(epoch)
			if err != nil {
				return err
			}
		}
	}
	if previousR != l.state.R {
		return errors.New("invalid stored library checkpoint")
	}
	return nil
}

func libraryMemberSet(ids []string) (map[string]struct{}, bool) {
	if ids == nil || len(ids) > maxLibraryMembers {
		return nil, false
	}
	set := make(map[string]struct{}, len(ids))
	for _, id := range ids {
		if _, duplicate := set[id]; duplicate || !validID(id) {
			return nil, false
		}
		set[id] = struct{}{}
	}
	return set, true
}

func sameMemberSet(members []libraryMember, expected map[string]struct{}) bool {
	if len(members) != len(expected) {
		return false
	}
	for _, member := range members {
		if _, ok := expected[member.AccountID]; !ok {
			return false
		}
	}
	return true
}

func (s *Server) rotateLibrary(w http.ResponseWriter, r *http.Request, a *account, libraryID string) {
	if !validID(libraryID) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	limit := max(s.cfg.MaxJSONBytes, min(int64(maxLibrarySnippets)*s.cfg.MaxRecordBytes, shareBodyLimit(s.cfg.MaxFileBytes)))
	raw, ok := readBody(w, r, limit)
	if !ok {
		return
	}
	outcome, notifyIDs, ok := s.commitLibraryRotation(w, a, libraryID, raw)
	if !ok {
		return
	}
	if len(notifyIDs) != 0 {
		s.notifyLibraryMembers(notifyIDs)
	}
	respond(w, http.StatusOK, outcome)
}

func (s *Server) commitLibraryRotation(w http.ResponseWriter, a *account, libraryID string, raw []byte) (librarySummaryView, []string, bool) {
	var empty librarySummaryView
	lib, unlock := s.lockLibraryForWrite(w, a, libraryID)
	if lib == nil {
		return empty, nil, false
	}
	defer unlock()
	ownerID := a.id
	if !lib.checkAccess(w, s.now(), ownerID, true) {
		return empty, nil, false
	}
	if lib.state.Owner != ownerID {
		fail(w, http.StatusForbidden, "forbidden")
		return empty, nil, false
	}
	if lib.failed {
		storeError(w, errDisk)
		return empty, nil, false
	}
	var identity struct {
		R             string         `json:"r"`
		ParentR       jsontext.Value `json:"parentR"`
		ExpectedEpoch jsontext.Value `json:"expectedEpoch"`
	}
	if err := jsonv2.Unmarshal(raw, &identity); err != nil || !validLibraryCheckpoint(identity.R) {
		fail(w, http.StatusBadRequest, "bad-request")
		return empty, nil, false
	}
	r := identity.R
	if previous, ok := lib.rotations[r]; ok {
		rotation, err := lib.readRotation(previous.Epoch)
		if err != nil {
			storeError(w, err)
			return empty, nil, false
		}
		// Populate parentR from the checkpoint for stored outcomes that omit it.
		rotation.Outcome.ParentR = previous.ParentR
		return rotation.Outcome, nil, true
	}
	var parentR string
	if err := jsonv2.Unmarshal(identity.ParentR, &parentR); err != nil ||
		!validLibraryCheckpoint(parentR) || r == parentR {
		fail(w, http.StatusBadRequest, "bad-request")
		return empty, nil, false
	}
	var expectedEpoch uint64
	if err := jsonv2.Unmarshal(identity.ExpectedEpoch, &expectedEpoch); err != nil || expectedEpoch == 0 {
		fail(w, http.StatusBadRequest, "bad-request")
		return empty, nil, false
	}
	state := lib.state
	if expectedEpoch > 1 && parentR != state.R {
		libraryConflict(w, state)
		return empty, nil, false
	}
	if lib.parents[parentR] != "" {
		fail(w, http.StatusConflict, "rotation")
		return empty, nil, false
	}
	var body libraryRotationRequest
	if err := jsonv2.Unmarshal(raw, &body, jsonv2.RejectUnknownMembers(true)); err != nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return empty, nil, false
	}
	expected, expectedOK := libraryMemberSet(body.ExpectedMembers)
	if !expectedOK || body.ExpectedPosition == nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return empty, nil, false
	}
	if state.Epoch != expectedEpoch || state.Position != *body.ExpectedPosition || !sameMemberSet(state.Members, expected) {
		libraryConflict(w, state)
		return empty, nil, false
	}
	if lib.parents[r] != "" || body.Epoch == 0 || body.Epoch != expectedEpoch+1 ||
		!validLibraryMetadata(body.MetaSalt, body.MetaCiphertext) {
		fail(w, http.StatusBadRequest, "bad-request")
		return empty, nil, false
	}

	survivors, survivorsOK := rotationSurvivors(state, expected, body)
	snippets, snippetsOK := lib.rotationSnippets(body, s.cfg.MaxRecordBytes)
	if !survivorsOK || !snippetsOK {
		fail(w, http.StatusBadRequest, "bad-request")
		return empty, nil, false
	}

	oldGenPath := lib.snippetsDir()
	notifyIDs := lib.memberIDs()
	gen, position, entries, err := lib.stageRotationSnippets(body.Epoch, snippets)
	if err != nil {
		storeError(w, err)
		return empty, nil, false
	}
	previousMembers := state.Members
	state.Epoch = body.Epoch
	state.Position = position
	state.Generation = gen
	state.MetaSalt = body.MetaSalt
	state.MetaCiphertext = body.MetaCiphertext
	state.R = r
	state.Members = survivors
	state.RekeyRequired = false

	checkpoint := libraryRotation{Epoch: state.Epoch, R: r, ParentR: parentR}
	outcome := summarizeLibrary(lib.id, state, checkpoint.ParentR, ownerID, body.KeyBoxes, nil)
	rotation := storedLibraryRotation{libraryRotation: checkpoint, Outcome: outcome, Boxes: body.KeyBoxes}
	if err := writeJSON(lib.rotationPath(state.Epoch), rotation); err != nil {
		storeError(w, err)
		return empty, nil, false
	}
	// The state file is the commit point. Once its rename has been attempted, both generations
	// must survive until restart if fsync fails and the durable state is uncertain.
	if err := lib.saveState(state); err != nil {
		storeError(w, err)
		return empty, nil, false
	}

	lib.rotations[r] = checkpoint
	lib.parents[checkpoint.ParentR] = r
	lib.keyBoxes = body.KeyBoxes
	lib.activations = nil
	lib.byPosition = slices.Clone(entries)
	slices.SortFunc(entries, compareLibSnippetID)
	lib.byID = entries
	s.store.unindexDepartedInvites(lib, previousMembers)
	if err := s.store.pruneLibraryInvitesLocked(lib, s.now()); err != nil {
		s.logger.Printf("library rotation invite cleanup failed for library=%s: %v", lib.id, err)
	}
	if err := errors.Join(os.RemoveAll(oldGenPath), syncDirectory(lib.dir)); err != nil {
		s.logger.Printf("library rotation generation cleanup failed for library=%s: %v", lib.id, err)
	}
	return outcome, notifyIDs, true
}

func rotationSurvivors(state storedLibrary, expected map[string]struct{}, body libraryRotationRequest) ([]libraryMember, bool) {
	removed, ok := libraryMemberSet(body.RemoveMembers)
	if !ok || len(body.KeyBoxes) != len(expected)-len(removed) {
		return nil, false
	}
	for id := range removed {
		if _, exists := expected[id]; !exists || id == state.Owner {
			return nil, false
		}
	}
	members := make([]libraryMember, 0, len(body.KeyBoxes))
	for _, member := range state.Members {
		if _, remove := removed[member.AccountID]; remove {
			continue
		}
		box := body.KeyBoxes[member.AccountID]
		if !validLibrarySeal(box, libraryBoxCiphertextSize) {
			return nil, false
		}
		members = append(members, member)
	}
	return members, true
}

func (l *sharedLibrary) rotationSnippets(body libraryRotationRequest, maxRecordBytes int64) ([]decodedLibrarySnippet, bool) {
	if body.Snippets == nil || len(body.Snippets) > maxLibrarySnippets {
		return nil, false
	}
	decoded := make([]decodedLibrarySnippet, 0, len(body.Snippets))
	seen := make(map[string]struct{}, len(body.Snippets))
	for _, snippet := range body.Snippets {
		if _, duplicate := seen[snippet.ID]; duplicate || !validID(snippet.ID) {
			return nil, false
		}
		salt, saltOK := decodeBinary(snippet.Salt)
		ct, ctOK := decodeBinary(snippet.Ciphertext)
		if !saltOK || len(salt) != 32 || !ctOK || int64(len(ct)) > maxRecordBytes || !validLibraryCiphertext(ct) {
			return nil, false
		}
		seen[snippet.ID] = struct{}{}
		decoded = append(decoded, decodedLibrarySnippet{snippet.ID, salt, ct})
	}
	for _, existing := range l.byID {
		if _, kept := seen[existing.ID]; !kept {
			return nil, false
		}
	}
	return decoded, true
}

func (l *sharedLibrary) stageRotationSnippets(epoch uint64, snippets []decodedLibrarySnippet) (generation string, position uint64, entries []librarySnippetEntry, err error) {
	dir, err := os.MkdirTemp(l.dir, tempPrefix)
	if err != nil {
		return "", 0, nil, err
	}
	defer func() { err = errors.Join(err, os.RemoveAll(dir)) }()

	entries = make([]librarySnippetEntry, 0, len(snippets))
	position = l.state.Position
	for _, snippet := range snippets {
		position++
		if position == 0 {
			return "", 0, nil, errDisk
		}
		entry := librarySnippetEntry{
			ID:       snippet.id,
			Position: position,
			Epoch:    epoch,
			size:     librarySnippetHeaderSize + int64(len(snippet.ciphertext)),
		}
		if err := writeStagedSnippetFile(dir, entry, snippet.salt, snippet.ciphertext); err != nil {
			return "", 0, nil, err
		}
		entries = append(entries, entry)
	}
	if err := syncDirectory(dir); err != nil {
		return "", 0, nil, err
	}
	generation = "snippets-" + strconv.FormatUint(epoch, 10)
	path := filepath.Join(l.dir, generation)
	if err := os.RemoveAll(path); err != nil {
		return "", 0, nil, err
	}
	if err := os.Rename(dir, path); err != nil {
		return "", 0, nil, err
	}
	if err := syncDirectory(l.dir); err != nil {
		return "", 0, nil, err
	}
	return generation, position, entries, nil
}

func (s *Server) getLibraryRotation(w http.ResponseWriter, a *account, libraryID, rotationID string) {
	decoded, err := hex.DecodeString(rotationID)
	if !validID(libraryID) || err != nil || len(decoded) != sha256.Size || hex.EncodeToString(decoded) != rotationID {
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
	rotation, ok := lib.rotations[binaryEncoding.EncodeToString(decoded)]
	if !ok {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	respond(w, http.StatusOK, rotation)
}

func (s *Server) activateLibrary(w http.ResponseWriter, r *http.Request, a *account, libraryID string) {
	if !validID(libraryID) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	body, ok := decodeJSON[struct {
		R           string                 `json:"r"`
		Activations map[string]librarySeal `json:"activations"`
	}](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	if !validLibraryCheckpoint(body.R) || body.Activations == nil || len(body.Activations) > maxLibraryMembers {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	notifyIDs, ok := s.storeLibraryActivations(w, a, libraryID, body.R, body.Activations)
	if !ok {
		return
	}
	if len(notifyIDs) != 0 {
		s.notifyLibraryMembers(notifyIDs)
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) storeLibraryActivations(w http.ResponseWriter, a *account, libraryID, r string, submitted map[string]librarySeal) ([]string, bool) {
	lib, unlock := s.lockLibraryForWrite(w, a, libraryID)
	if lib == nil {
		return nil, false
	}
	defer unlock()
	ownerID := a.id
	if !lib.checkAccess(w, s.now(), ownerID, true) {
		return nil, false
	}
	if lib.state.Owner != ownerID {
		fail(w, http.StatusForbidden, "forbidden")
		return nil, false
	}
	if lib.failed {
		storeError(w, errDisk)
		return nil, false
	}
	rotation, known := lib.rotations[r]
	if !known {
		fail(w, http.StatusNotFound, "not-found")
		return nil, false
	}

	boxes, current := lib.keyBoxes, lib.activations
	if rotation.Epoch != lib.state.Epoch {
		record, err := lib.readRotation(rotation.Epoch)
		if err != nil {
			storeError(w, err)
			return nil, false
		}
		boxes = record.Boxes
		current, err = lib.readActivations(rotation.Epoch)
		if err != nil {
			storeError(w, err)
			return nil, false
		}
	}
	for id, activation := range submitted {
		if _, recipient := boxes[id]; !recipient || !validLibrarySeal(activation, libraryGCMTagSize) {
			fail(w, http.StatusBadRequest, "bad-request")
			return nil, false
		}
	}
	next := make(map[string]librarySeal, len(boxes))
	maps.Copy(next, current)
	for id, activation := range submitted {
		if _, exists := next[id]; !exists {
			next[id] = activation
		}
	}
	if len(next) == len(current) {
		return nil, true
	}
	if err := writeJSON(lib.activationPath(rotation.Epoch), next); err != nil {
		lib.failed = true
		storeError(w, err)
		return nil, false
	}
	if rotation.Epoch == lib.state.Epoch {
		lib.activations = next
	}
	return lib.memberIDs(), true
}

func (s *Server) libraryHistory(w http.ResponseWriter, a *account, libraryID string) {
	if !validID(libraryID) {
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
	member, _ := lib.member(a.id)
	entries := make([]libraryHistoryEntry, 0)
	for epoch := member.JoinedEpoch; epoch < lib.state.Epoch; {
		epoch++
		rotation, err := lib.readRotation(epoch)
		if err != nil {
			storeError(w, err)
			return
		}
		box, found := rotation.Boxes[a.id]
		if !found {
			storeError(w, errDisk)
			return
		}
		entries = append(entries, libraryHistoryEntry{"box", epoch, rotation.R, rotation.ParentR, box})
		activations, err := lib.readActivations(epoch)
		if err != nil {
			storeError(w, err)
			return
		}
		if activation, found := activations[a.id]; found {
			entries = append(entries, libraryHistoryEntry{"activation", epoch, rotation.R, rotation.ParentR, activation})
		}
	}
	respond(w, http.StatusOK, struct {
		Entries []libraryHistoryEntry `json:"entries"`
	}{entries})
}
