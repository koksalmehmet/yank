// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"crypto/subtle"
	"errors"
	"net/http"
	"slices"
	"time"
)

// deviceRecoveryDelay is how long a device that proves it holds the account seed waits before a
// gated account admits it. Any approved device can deny it in that time.
const deviceRecoveryDelay = 24 * time.Hour

// approvedDevice is a device key that an existing device admitted to the account. Once an account
// is gated, the authority sign-in issues a grant only to an approved key, so a removed device
// that still knows the seed cannot sign in again with a key of its own.
type approvedDevice struct {
	ID         string    `json:"id"`
	Thumb      [32]byte  `json:"thumb"`
	Name       string    `json:"name"`
	Kind       string    `json:"kind"`
	ApprovedAt time.Time `json:"approvedAt"`
	// Ref is the SHA-256 of the pairing request that admitted the device, as unpadded base64url. The
	// device's own entry in the encrypted device list carries the same hash.
	Ref string `json:"ref,omitempty"`
}

// pendingDevice is a device that signed in with the account seed on a gated account and waits to
// be admitted or denied.
type pendingDevice struct {
	ID          string    `json:"id"`
	Thumb       [32]byte  `json:"thumb"`
	Name        string    `json:"name"`
	Kind        string    `json:"kind"`
	RequestedAt time.Time `json:"requestedAt"`
}

type devicePendingResponse struct {
	Error       string `json:"error"`
	AvailableAt int64  `json:"availableAt"`
}

type approveDeviceRequest struct {
	Thumbprint  string `json:"thumbprint"`
	Name        string `json:"name"`
	Kind        string `json:"kind"`
	RequestHash string `json:"requestHash,omitempty"`
}

type deviceView struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Kind       string `json:"kind"`
	CreatedAt  int64  `json:"createdAt"`
	LastUsedAt int64  `json:"lastUsedAt"`
	Current    bool   `json:"current"`
	// Pending marks a device that waits to be admitted. AvailableAt is when the server admits it.
	Pending     bool   `json:"pending,omitempty"`
	AvailableAt int64  `json:"availableAt,omitempty"`
	RequestHash string `json:"requestHash,omitempty"`
}

type deviceList struct {
	Gated   bool         `json:"gated"`
	Devices []deviceView `json:"devices"`
}

func (a *account) deviceByThumb(thumb [32]byte) (int, bool) {
	for i, device := range a.state.Devices {
		if subtle.ConstantTimeCompare(device.Thumb[:], thumb[:]) == 1 {
			return i, true
		}
	}
	return 0, false
}

func (a *account) pendingByThumb(thumb [32]byte) (int, bool) {
	for i, device := range a.state.Pending {
		if subtle.ConstantTimeCompare(device.Thumb[:], thumb[:]) == 1 {
			return i, true
		}
	}
	return 0, false
}

func (a *account) pendingByID(id string) (int, bool) {
	for i, device := range a.state.Pending {
		if device.ID == id {
			return i, true
		}
	}
	return 0, false
}

// withoutPending returns the pending list without the entry for this key.
func (a *account) withoutPending(thumb [32]byte) []pendingDevice {
	kept := make([]pendingDevice, 0, len(a.state.Pending))
	for _, device := range a.state.Pending {
		if subtle.ConstantTimeCompare(device.Thumb[:], thumb[:]) != 1 {
			kept = append(kept, device)
		}
	}
	return kept
}

func (a *account) deviceByID(id string) (int, bool) {
	for i, device := range a.state.Devices {
		if device.ID == id {
			return i, true
		}
	}
	return 0, false
}

// deviceApproved reports whether this key may sign in. An account that is not gated admits every key.
func (a *account) deviceApproved(thumb [32]byte) bool {
	if !a.state.Gated {
		return true
	}
	_, ok := a.deviceByThumb(thumb)
	return ok
}

// approveLocked adds or renames the approved device for a key. The caller holds a.mu.
func (a *account) approveLocked(thumb [32]byte, name, kind, ref string, now time.Time) error {
	state := a.state
	state.Devices = slices.Clone(a.state.Devices)
	state.Pending = a.withoutPending(thumb)
	if index, ok := a.deviceByThumb(thumb); ok {
		state.Devices[index].Name = name
		state.Devices[index].Kind = kind
		if ref != "" {
			state.Devices[index].Ref = ref
		}
		return a.saveState(state)
	}
	if len(state.Devices) >= maxGrants {
		return errFull
	}
	id, err := freshID(func(id string) bool {
		_, taken := a.deviceByID(id)
		return taken
	})
	if err != nil {
		return err
	}
	state.Devices = append(state.Devices, approvedDevice{ID: id, Thumb: thumb, Name: name, Kind: kind, ApprovedAt: now, Ref: ref})
	return a.saveState(state)
}

// gateLocked turns the approval requirement on and admits every key that holds a live grant, so
// turning it on shuts out nobody who is signed in. The caller holds a.mu.
func (a *account) gateLocked(now time.Time) error {
	for _, grant := range a.grants {
		if !grant.refreshLive(now) {
			continue
		}
		if _, ok := a.deviceByThumb(grant.thumb); ok {
			continue
		}
		if err := a.approveLocked(grant.thumb, grant.name, grant.kind, "", grant.created); err != nil {
			return err
		}
	}
	if a.state.Gated {
		return nil
	}
	state := a.state
	state.Gated = true
	return a.saveState(state)
}

// recoverLocked handles a sign-in with the account seed from a key no device approved. The seed
// proof already passed, so this is either a new device of the person who lost every device or a
// device that was removed and still holds the seed; the server cannot tell them apart, so it makes
// the device wait and lets any approved device deny it. It reports whether the device is admitted
// now, and when it will be. The caller holds a.mu.
func (a *account) recoverLocked(thumb [32]byte, name, kind string, now time.Time) (admitted bool, availableAt time.Time, err error) {
	if index, ok := a.pendingByThumb(thumb); ok {
		availableAt = a.state.Pending[index].RequestedAt.Add(deviceRecoveryDelay)
		if now.Before(availableAt) {
			return false, availableAt, nil
		}
		return true, availableAt, a.approveLocked(thumb, name, kind, "", now)
	}
	if len(a.state.Pending) >= maxGrants {
		return false, time.Time{}, errFull
	}
	id, err := freshID(func(id string) bool {
		_, taken := a.pendingByID(id)
		return taken
	})
	if err != nil {
		return false, time.Time{}, err
	}
	state := a.state
	state.Pending = append(slices.Clone(a.state.Pending),
		pendingDevice{ID: id, Thumb: thumb, Name: name, Kind: kind, RequestedAt: now})
	if err := a.saveState(state); err != nil {
		return false, time.Time{}, err
	}
	return false, now.Add(deviceRecoveryDelay), nil
}

func validThumbprint(text string) ([32]byte, bool) {
	var thumb [32]byte
	raw, ok := decodeFixed(text, len(thumb))
	if !ok {
		return thumb, false
	}
	copy(thumb[:], raw)
	return thumb, true
}

func (s *Server) approveDevice(w http.ResponseWriter, r *http.Request, a *account) {
	input, ok := decodeJSON[approveDeviceRequest](w, r, s.cfg.MaxJSONBytes)
	if !ok {
		return
	}
	thumb, thumbOK := validThumbprint(input.Thumbprint)
	if !thumbOK || !validName(input.Name) || (input.Kind != kindApp && input.Kind != kindBrowser) {
		fail(w, http.StatusBadRequest, "bad-request")
		return
	}
	if _, valid := decodeFixed(input.RequestHash, 32); input.RequestHash != "" && !valid {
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
	if err := a.approveLocked(thumb, input.Name, input.Kind, input.RequestHash, now); err != nil {
		if errors.Is(err, errFull) {
			slowDown(w, time.Minute)
			return
		}
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// approvePending admits a device that waits after a sign-in with the account seed, at once.
func (s *Server) approvePending(w http.ResponseWriter, a *account, id string) {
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
	index, ok := a.pendingByID(id)
	if !ok {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	device := a.state.Pending[index]
	if err := a.approveLocked(device.Thumb, device.Name, device.Kind, "", now); err != nil {
		if errors.Is(err, errFull) {
			slowDown(w, time.Minute)
			return
		}
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) gateDevices(w http.ResponseWriter, a *account) {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	if err := a.check(now, true); err != nil {
		storeError(w, err)
		return
	}
	if err := a.gateLocked(now); err != nil {
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// listDevices answers with every approved device and every signed-in client that is not approved
// (a browser that signed in with a passkey, or any client of an account that is not gated), so a
// client reads one list either way.
func (s *Server) listDevices(w http.ResponseWriter, c caller) {
	a := c.account
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	if err := a.check(now, false); err != nil {
		storeError(w, err)
		return
	}
	page := deviceList{Gated: a.state.Gated, Devices: []deviceView{}}
	listed := make(map[[32]byte]struct{}, len(a.state.Devices))
	for _, device := range a.state.Devices {
		listed[device.Thumb] = struct{}{}
		view := deviceView{
			ID: device.ID, Name: device.Name, Kind: device.Kind, CreatedAt: device.ApprovedAt.Unix(),
			RequestHash: device.Ref, Current: subtle.ConstantTimeCompare(device.Thumb[:], c.grant.thumb[:]) == 1,
		}
		if grant, ok := a.grantByThumb(device.Thumb); ok && grant.refreshLive(now) {
			view.LastUsedAt = grant.lastUsed.Unix()
		}
		page.Devices = append(page.Devices, view)
	}
	for _, grant := range a.grants {
		if _, ok := listed[grant.thumb]; ok || !grant.refreshLive(now) {
			continue
		}
		page.Devices = append(page.Devices, deviceView{
			ID: grant.id, Name: grant.name, Kind: grant.kind, CreatedAt: grant.created.Unix(),
			LastUsedAt: grant.lastUsed.Unix(), Current: grant.id == c.grant.id,
		})
	}
	for _, device := range a.state.Pending {
		page.Devices = append(page.Devices, deviceView{
			ID: device.ID, Name: device.Name, Kind: device.Kind, CreatedAt: device.RequestedAt.Unix(),
			Pending: true, AvailableAt: device.RequestedAt.Add(deviceRecoveryDelay).Unix(),
		})
	}
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusOK, page)
}

// removeDevice ends one device: its grant and tokens, its passkey and its approval. Every other
// device keeps its key and its grant. The id of a pending device denies it instead.
func (s *Server) removeDevice(w http.ResponseWriter, c caller, id string) {
	if !validID(id) {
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
	if index, ok := a.pendingByID(id); ok {
		state := a.state
		state.Pending = slices.Delete(slices.Clone(a.state.Pending), index, index+1)
		if err := a.saveState(state); err != nil {
			storeError(w, err)
			return
		}
		w.WriteHeader(http.StatusNoContent)
		return
	}
	var thumb [32]byte
	if index, ok := a.deviceByID(id); ok {
		thumb = a.state.Devices[index].Thumb
	} else if grant, ok := a.grantByID(id); ok {
		thumb = grant.thumb
	} else {
		fail(w, http.StatusNotFound, "not-found")
		return
	}
	if subtle.ConstantTimeCompare(thumb[:], c.grant.thumb[:]) == 1 {
		fail(w, http.StatusConflict, "current-device")
		return
	}
	if err := a.gateLocked(now); err != nil {
		storeError(w, err)
		return
	}
	if err := s.endDeviceLocked(a, thumb, now); err != nil {
		storeError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) endDeviceLocked(a *account, thumb [32]byte, now time.Time) error {
	if grant, ok := a.grantByThumb(thumb); ok {
		if grant.passkeyID != "" {
			if _, err := s.removePasskeyLocked(a, grant.passkeyID); err != nil {
				return err
			}
		}
		if err := a.deleteGrantLocked(s.store, grant.id, true, now); err != nil {
			return err
		}
		s.revokeOIDCThumb(a.id, thumb)
	}
	index, ok := a.deviceByThumb(thumb)
	if !ok {
		return nil
	}
	state := a.state
	state.Devices = slices.Delete(slices.Clone(a.state.Devices), index, index+1)
	return a.saveState(state)
}
