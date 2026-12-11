// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"crypto/subtle"
	"encoding/hex"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"sync"
)

const (
	recoveryDir         = "recovery"
	recoveryHandleSize  = 16
	recoveryFileLimit   = 1 << 10
	maxRecoveryBlob     = 1 << 10
	maxWrapBytes        = 1 << 9
	maxChainKeys        = 16
	maxEpoch            = math.MaxInt32
	wrapKeySize         = 32
	deviceMacSize       = 32
	recoveryFetchWindow = "recovery-fetch"
)

// recoveryRecord is what the server holds to let a person with the recovery key back in: the
// handle derived from that key, the public recovery authority key, the public recovery seal key that every
// rotation seals the new key chain to, a mac of those three under the account's data key, and the key chain
// sealed to the seal key. The server cannot open the blob or make the mac. All of it changes at a rotation, which
// brings a new recovery key, and at a replacement.
type recoveryRecord struct {
	Handle  []byte `json:"handle"`
	Key     []byte `json:"key"`
	SealKey []byte `json:"sealKey"`
	Mac     []byte `json:"mac"`
	Blob    []byte `json:"blob"`
}

// deviceWrap is the whole key chain of the new epoch wrapped for one device, with the entry of the device that
// wrapped it, which the receiver checks against the mac made with its own newest data key.
type deviceWrap struct {
	Epoch   int        `json:"epoch"`
	Sender  wrapSender `json:"sender"`
	Wrapped []byte     `json:"wrapped"`
}

// wrapSender is the entry of the device that made a wrap. Macs holds the mac of that entry under the data key of
// each epoch, oldest first, so a receiver that missed rotations can check the one for the epoch it knows.
type wrapSender struct {
	Thumb   []byte   `json:"thumb"`
	WrapKey []byte   `json:"wrapKey"`
	Macs    [][]byte `json:"macs"`
	Name    string   `json:"name"`
	Kind    string   `json:"kind"`
}

type wrapSenderBody struct {
	Thumbprint string   `json:"thumbprint"`
	WrapKey    string   `json:"wrapKey"`
	Macs       []string `json:"macs"`
	Name       string   `json:"name"`
	Kind       string   `json:"kind"`
}

type recoveryBody struct {
	Handle  string `json:"handle"`
	Key     string `json:"key"`
	SealKey string `json:"sealKey"`
	Mac     string `json:"mac"`
	Blob    string `json:"blob"`
}

type rotateWrapBody struct {
	ID      string `json:"id"`
	WrapKey string `json:"wrapKey"`
	Mac     string `json:"mac"`
	Wrapped string `json:"wrapped"`
}

type rotateRequest struct {
	From      int                `json:"from"`
	To        int                `json:"to"`
	Remove    string             `json:"remove"`
	Authority string             `json:"authority"`
	Recovery  recoveryBody       `json:"recovery"`

	// Sender is the entry of the rotating device, which every wrap carries to its receiver.
	Sender wrapSenderBody   `json:"sender"`
	Wraps  []rotateWrapBody `json:"wraps"`
	Drop   []string         `json:"drop"`
}

type setRecoveryRequest = recoveryBody

// replaceRecoveryRequest is new recovery data plus the epoch of the chain it seals, so a device that missed a
// rotation cannot put an old chain back.
type replaceRecoveryRequest struct {
	Handle  string `json:"handle"`
	Key     string `json:"key"`
	SealKey string `json:"sealKey"`
	Mac     string `json:"mac"`
	Blob    string `json:"blob"`
	Epoch   *int   `json:"epoch"`
}

type wrapKeyRequest struct {
	WrapKey string `json:"wrapKey"`
	Mac     string `json:"mac"`
	// Ref names the device in the encrypted device list. It is kept only if the device has none yet.
	Ref string `json:"ref,omitempty"`
}

type recoveryFetchRequest struct {
	Handle string `json:"handle"`
}

type recoveryFetchResponse struct {
	Account string `json:"account"`
	Epoch   int    `json:"epoch"`
	Blob    string `json:"blob"`
}

type selfWrapResponse struct {
	Epoch   int            `json:"epoch"`
	Sender  wrapSenderBody `json:"sender"`
	Wrapped string         `json:"wrapped"`
}

type recoveryPointer struct {
	Account string `json:"account"`
}

// recoveryIndex maps a recovery handle to its account, so a device that holds only the recovery
// key can find the blob. The handle is a hash of the recovery key, so a copy of the disk gives no way back in.
type recoveryIndex struct {
	mu  sync.Mutex
	dir string
}

func openRecoveryIndex(root string) (*recoveryIndex, error) {
	absolute, err := filepath.Abs(root)
	if err != nil {
		return nil, err
	}
	dir := filepath.Join(absolute, recoveryDir)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	return &recoveryIndex{dir: dir}, nil
}

func (i *recoveryIndex) path(handle []byte) string {
	return filepath.Join(i.dir, hex.EncodeToString(handle))
}

func (i *recoveryIndex) set(handle []byte, account string) error {
	i.mu.Lock()
	defer i.mu.Unlock()
	return writeJSON(i.path(handle), recoveryPointer{Account: account})
}

func (i *recoveryIndex) remove(handle []byte) error {
	i.mu.Lock()
	defer i.mu.Unlock()
	if err := os.Remove(i.path(handle)); err != nil && !os.IsNotExist(err) {
		return err
	}
	return nil
}

func (i *recoveryIndex) lookup(handle []byte) (string, bool) {
	i.mu.Lock()
	defer i.mu.Unlock()
	var pointer recoveryPointer
	if err := readStoredJSON(i.path(handle), recoveryFileLimit, &pointer); err != nil {
		return "", false
	}
	return pointer.Account, true
}

func encodeOptional(raw []byte) string {
	if len(raw) == 0 {
		return ""
	}
	return binaryEncoding.EncodeToString(raw)
}

// decodeWrapPair reads an optional wrap key and its mac. Both are present or both are absent.
func decodeWrapPair(wrapKey, mac string) ([]byte, []byte, bool) {
	if wrapKey == "" && mac == "" {
		return nil, nil, true
	}
	key, keyOK := decodeFixed(wrapKey, wrapKeySize)
	tag, tagOK := decodeFixed(mac, deviceMacSize)
	return key, tag, keyOK && tagOK && acceptableInboxKey(key)
}

func decodeRecovery(body recoveryBody) (*recoveryRecord, bool) {
	handle, handleOK := decodeFixed(body.Handle, recoveryHandleSize)
	key, keyOK := decodeFixed(body.Key, x25519KeySize)
	sealKey, sealKeyOK := decodeFixed(body.SealKey, x25519KeySize)
	tag, tagOK := decodeFixed(body.Mac, deviceMacSize)
	blob, blobOK := decodeBinary(body.Blob)
	if !handleOK || !keyOK || !sealKeyOK || !tagOK || !blobOK || !acceptableInboxKey(key) || !acceptableInboxKey(sealKey) ||
		len(blob) == 0 || len(blob) > maxRecoveryBlob {
		return nil, false
	}
	return &recoveryRecord{Handle: handle, Key: key, SealKey: sealKey, Mac: tag, Blob: blob}, true
}

func decodeSender(body wrapSenderBody) (wrapSender, bool) {
	thumb, thumbOK := decodeFixed(body.Thumbprint, 32)
	key, keyOK := decodeFixed(body.WrapKey, wrapKeySize)
	macs := make([][]byte, 0, len(body.Macs))
	macsOK := len(body.Macs) > 0 && len(body.Macs) < maxChainKeys
	for _, text := range body.Macs {
		tag, tagOK := decodeFixed(text, deviceMacSize)
		macsOK = macsOK && tagOK
		macs = append(macs, tag)
	}
	return wrapSender{Thumb: thumb, WrapKey: key, Macs: macs, Name: body.Name, Kind: body.Kind},
		thumbOK && keyOK && macsOK && validName(body.Name) && (body.Kind == kindApp || body.Kind == kindBrowser)
}

func encodeAll(values [][]byte) []string {
	texts := make([]string, 0, len(values))
	for _, value := range values {
		texts = append(texts, binaryEncoding.EncodeToString(value))
	}
	return texts
}

// setRecovery stores the first recovery data of an account that does not have any, so a new
// account can have a recovery key of its own from the start. It also turns the gate on, which admits every key
// that holds a live grant: from then on a key that only knows the account key, such as a device removed before
// this, cannot sign in.
func (s *Server) setRecovery(w http.ResponseWriter, r *http.Request, a *account) {
	input, ok := decodeJSON[setRecoveryRequest](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	record, valid := decodeRecovery(input)
	if !valid {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), true); err != nil {
		storeError(w, err)
		return
	}
	if a.state.Recovery != nil || !s.recoveryHandleFree(record.Handle, a.id) {
		fail(w, http.StatusConflict, "exists")
		return
	}
	if err := a.gateOnceLocked(s.now()); err != nil {
		storeError(w, err)
		return
	}
	if err := s.recoveries.set(record.Handle, a.id); err != nil {
		storeError(w, err)
		return
	}
	state := a.state
	state.Recovery = record
	state.RecoverySetAt = s.now()
	if err := a.saveState(state); err != nil {
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// replaceRecovery swaps the recovery data for new data made with a new recovery key. The account key does not change.
func (s *Server) replaceRecovery(w http.ResponseWriter, r *http.Request, a *account) {
	input, ok := decodeJSON[replaceRecoveryRequest](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	record, valid := decodeRecovery(recoveryBody{Handle: input.Handle, Key: input.Key, SealKey: input.SealKey, Mac: input.Mac,
		Blob: input.Blob})
	if !valid || input.Epoch == nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), true); err != nil {
		storeError(w, err)
		return
	}
	previous := a.state.Recovery
	if previous == nil {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	if *input.Epoch != a.state.Epoch {
		fail(w, http.StatusConflict, "epoch-mismatch")
		return
	}
	if !s.recoveryHandleFree(record.Handle, a.id) {
		fail(w, http.StatusConflict, "exists")
		return
	}
	if err := s.recoveries.set(record.Handle, a.id); err != nil {
		storeError(w, err)
		return
	}
	state := a.state
	state.Recovery = record
	state.RecoverySetAt = s.now()
	if err := a.saveState(state); err != nil {
		storeError(w, err)
		return
	}
	if subtle.ConstantTimeCompare(previous.Handle, record.Handle) != 1 {
		if err := s.recoveries.remove(previous.Handle); err != nil {
			s.logger.Print("recovery index cleanup failed")
		}
	}
	w.WriteHeader(http.StatusNoContent)
}

// recoveryFetch answers a device that holds the recovery key with the blob it can open.
func (s *Server) recoveryFetch(w http.ResponseWriter, r *http.Request) {
	input, ok := decodeJSON[recoveryFetchRequest](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	handle, valid := decodeFixed(input.Handle, recoveryHandleSize)
	if !valid {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if retry := s.limits.client(recoveryFetchWindow+s.limits.address(r), s.now()); retry > 0 {
		slowDown(w, retry)
		return
	}
	id, found := s.recoveries.lookup(handle)
	var a *account
	if found {
		a = s.store.get(id)
	}
	if a == nil {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	record := a.state.Recovery
	if record == nil || subtle.ConstantTimeCompare(record.Handle, handle) != 1 {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusOK, recoveryFetchResponse{Account: a.id, Epoch: a.state.Epoch, Blob: binaryEncoding.EncodeToString(record.Blob)})
}

// setWrapKey records the caller's own wrap key and its mac.
func (s *Server) setWrapKey(w http.ResponseWriter, r *http.Request, c caller) {
	input, ok := decodeJSON[wrapKeyRequest](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	key, tag, valid := decodeWrapPair(input.WrapKey, input.Mac)
	if _, refOK := decodeFixed(input.Ref, 32); !valid || key == nil || (input.Ref != "" && !refOK) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a := c.account
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	if err := a.check(now, true); err != nil {
		storeError(w, err)
		return
	}
	if _, approved := a.deviceByThumb(c.grant.thumb); !approved && a.gateEnforced() {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	// The device keeps the name and kind its approver vouched for, because the mac covers them.
	entry := approval{ID: c.grant.id, Name: c.grant.name, Kind: c.grant.kind, Ref: input.Ref, WrapKey: key, Mac: tag}
	if index, approved := a.deviceByThumb(c.grant.thumb); approved {
		entry.Name, entry.Kind = a.state.Devices[index].Name, a.state.Devices[index].Kind
		if a.state.Devices[index].Ref != "" {
			entry.Ref = ""
		}
	}
	if err := a.approveLocked(c.grant.thumb, entry, now); err != nil {
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// selfWrap answers the caller with the key chain entry that a rotation wrapped for it.
func (s *Server) selfWrap(w http.ResponseWriter, c caller) {
	a := c.account
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), false); err != nil {
		storeError(w, err)
		return
	}
	index, approved := a.deviceByThumb(c.grant.thumb)
	if !approved || a.state.Devices[index].Wrap == nil {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	wrap := a.state.Devices[index].Wrap
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusOK, selfWrapResponse{Epoch: wrap.Epoch, Wrapped: binaryEncoding.EncodeToString(wrap.Wrapped), Sender: wrapSenderBody{
		Thumbprint: binaryEncoding.EncodeToString(wrap.Sender.Thumb), WrapKey: binaryEncoding.EncodeToString(wrap.Sender.WrapKey),
		Macs: encodeAll(wrap.Sender.Macs), Name: wrap.Sender.Name, Kind: wrap.Sender.Kind,
	}})
}

// ackWrap deletes the caller's delivered wrap.
func (s *Server) ackWrap(w http.ResponseWriter, c caller) {
	a := c.account
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.check(s.now(), true); err != nil {
		storeError(w, err)
		return
	}
	index, approved := a.deviceByThumb(c.grant.thumb)
	if !approved {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	if a.state.Devices[index].Wrap != nil {
		state := a.state
		state.Devices = slices.Clone(a.state.Devices)
		state.Devices[index].Wrap = nil
		if err := a.saveState(state); err != nil {
			storeError(w, err)
			return
		}
	}
	w.WriteHeader(http.StatusNoContent)
}

// rotate switches the account to the next key epoch in one step: the authority key, the recovery
// blob and each remaining device's wrap change together, and the removed and dropped devices end.
// The removing device names every approved device exactly once, so no device is left without
// either a wrap or an end.
func (s *Server) rotate(w http.ResponseWriter, r *http.Request, c caller) {
	input, ok := decodeJSON[rotateRequest](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	authority, authorityOK := decodeFixed(input.Authority, x25519KeySize)
	recovery, recoveryOK := decodeRecovery(input.Recovery)
	sender, senderOK := decodeSender(input.Sender)
	if !authorityOK || !acceptableInboxKey(authority) || !recoveryOK || !senderOK || len(input.Wraps) > maxGrants ||
		len(input.Drop) > maxGrants {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	a := c.account
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	if err := a.check(now, true); err != nil {
		storeError(w, err)
		return
	}
	current := a.state.Recovery
	if current == nil {
		fail(w, http.StatusConflict, "recovery-required")
		return
	}
	if input.From != a.state.Epoch || input.To != input.From+1 || input.To > maxEpoch {
		fail(w, http.StatusConflict, "epoch-mismatch")
		return
	}
	if err := a.gateLocked(now); err != nil {
		storeError(w, err)
		return
	}
	if len(sender.Macs) != min(input.To+1, maxChainKeys)-1 {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	callerIndex, callerOK := a.deviceByThumb(c.grant.thumb)
	if !callerOK {
		fail(w, http.StatusForbidden, "forbidden")
		return
	}
	callerID := a.state.Devices[callerIndex].ID
	if input.Remove == callerID {
		fail(w, http.StatusConflict, "current-device")
		return
	}
	plan, planOK := s.planRotation(a, input, sender, callerID)
	if !planOK {
		fail(w, http.StatusConflict, "devices-mismatch")
		return
	}
	if plan == nil {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	// Every rotation removes a device, and a removed device may still hold the recovery key, so a rotation always
	// brings a new one: its handle and keys must differ from the current ones.
	if subtle.ConstantTimeCompare(recovery.Handle, current.Handle) == 1 || subtle.ConstantTimeCompare(recovery.Key, current.Key) == 1 ||
		subtle.ConstantTimeCompare(recovery.SealKey, current.SealKey) == 1 {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if !s.recoveryHandleFree(recovery.Handle, a.id) {
		fail(w, http.StatusConflict, "exists")
		return
	}
	state := a.state
	state.Epoch = input.To
	state.AuthorityKey = authority
	state.Recovery = recovery
	state.RecoverySetAt = now
	state.Devices = make([]approvedDevice, 0, len(a.state.Devices))
	var ended [][32]byte
	for _, device := range a.state.Devices {
		if _, leaves := plan.ends[device.ID]; leaves {
			ended = append(ended, device.Thumb)
			continue
		}
		device.WrapKey, device.Mac, device.Wrap = plan.keys[device.ID], plan.macs[device.ID], plan.wraps[device.ID]
		state.Devices = append(state.Devices, device)
	}
	// The removed devices lose their grants and passkeys before the new epoch is saved. A failure in between
	// leaves the old epoch in place, so the same request can be sent again, and never leaves a removed device signed in.
	for _, thumb := range ended {
		if err := s.revokeDeviceAccessLocked(a, thumb); err != nil {
			storeError(w, err)
			return
		}
	}
	// The new handle is indexed before the state is saved. A save that fails leaves an index entry that recovery
	// ignores, because a fetch also compares the handle with the account's current recovery data.
	if err := s.recoveries.set(recovery.Handle, a.id); err != nil {
		storeError(w, err)
		return
	}
	if err := a.saveState(state); err != nil {
		if cleanup := s.recoveries.remove(recovery.Handle); cleanup != nil {
			s.logger.Print("recovery index cleanup failed")
		}
		storeError(w, err)
		return
	}
	if err := s.recoveries.remove(current.Handle); err != nil {
		s.logger.Print("recovery index cleanup failed")
	}
	w.WriteHeader(http.StatusNoContent)
}

// recoveryHandleFree reports whether a recovery handle is unused or already points at this account.
func (s *Server) recoveryHandleFree(handle []byte, accountID string) bool {
	owner, taken := s.recoveries.lookup(handle)
	return !taken || owner == accountID
}

type rotationPlan struct {
	ends  map[string]struct{}
	keys  map[string][]byte
	macs  map[string][]byte
	wraps map[string]*deviceWrap
}

// planRotation checks that the request names every approved device exactly once, as the caller, as
// removed, as dropped or with a wrap, and returns what each device ends up with. It returns a nil
// plan with true when a field is malformed, and false when the named devices differ from the approved ones.
func (s *Server) planRotation(a *account, input rotateRequest, sender wrapSender, callerID string) (*rotationPlan, bool) {
	plan := &rotationPlan{
		ends: map[string]struct{}{}, keys: map[string][]byte{}, macs: map[string][]byte{}, wraps: map[string]*deviceWrap{},
	}
	named := map[string]struct{}{callerID: {}}
	mark := func(id string) bool {
		if _, again := named[id]; again {
			return false
		}
		named[id] = struct{}{}
		return true
	}
	if input.Remove != "" {
		if !mark(input.Remove) {
			return nil, false
		}
		plan.ends[input.Remove] = struct{}{}
	}
	for _, id := range input.Drop {
		if !mark(id) {
			return nil, false
		}
		plan.ends[id] = struct{}{}
	}
	for _, wrap := range input.Wraps {
		key, mac, valid := decodeWrapPair(wrap.WrapKey, wrap.Mac)
		wrapped, wrappedOK := decodeBinary(wrap.Wrapped)
		isCaller := wrap.ID == callerID
		if !valid || key == nil || !wrappedOK || len(wrapped) > maxWrapBytes || (isCaller && len(wrapped) != 0) ||
			(!isCaller && len(wrapped) == 0) {
			return nil, true
		}
		if !isCaller && !mark(wrap.ID) {
			return nil, false
		}
		plan.keys[wrap.ID], plan.macs[wrap.ID] = key, mac
		if !isCaller {
			plan.wraps[wrap.ID] = &deviceWrap{Epoch: input.To, Sender: sender, Wrapped: wrapped}
		}
	}
	if _, wrappedCaller := plan.keys[callerID]; !wrappedCaller {
		return nil, true
	}
	if len(named) != len(a.state.Devices) {
		return nil, false
	}
	for _, device := range a.state.Devices {
		if _, listed := named[device.ID]; !listed {
			return nil, false
		}
	}
	return plan, true
}
