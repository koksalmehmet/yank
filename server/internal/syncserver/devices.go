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

// approvedDevice is a device key that an existing device admitted to the account. Once an account
// is gated, the authority sign-in issues a grant only to an approved key, so a removed device
// that still knows the seed cannot sign in again with a key of its own.
type approvedDevice struct {
	ID         string    `json:"id"`
	Thumb      [32]byte  `json:"thumb"`
	Name       string    `json:"name"`
	Kind       string    `json:"kind"`
	ApprovedAt time.Time `json:"approvedAt"`
}

type approveDeviceRequest struct {
	Thumbprint string `json:"thumbprint"`
	Name       string `json:"name"`
	Kind       string `json:"kind"`
}

type deviceView struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Kind       string `json:"kind"`
	CreatedAt  int64  `json:"createdAt"`
	LastUsedAt int64  `json:"lastUsedAt"`
	Current    bool   `json:"current"`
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
func (a *account) approveLocked(thumb [32]byte, name, kind string, now time.Time) error {
	state := a.state
	state.Devices = slices.Clone(a.state.Devices)
	if index, ok := a.deviceByThumb(thumb); ok {
		state.Devices[index].Name = name
		state.Devices[index].Kind = kind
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
	state.Devices = append(state.Devices, approvedDevice{ID: id, Thumb: thumb, Name: name, Kind: kind, ApprovedAt: now})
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
		if err := a.approveLocked(grant.thumb, grant.name, grant.kind, grant.created); err != nil {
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
	a.mu.Lock()
	defer a.mu.Unlock()
	now := s.now()
	if err := a.check(now, true); err != nil {
		storeError(w, err)
		return
	}
	if err := a.approveLocked(thumb, input.Name, input.Kind, now); err != nil {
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
			Current: subtle.ConstantTimeCompare(device.Thumb[:], c.grant.thumb[:]) == 1,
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
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusOK, page)
}

// removeDevice ends one device: its grant and tokens, its passkey and its approval. Every other
// device keeps its key and its grant.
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
