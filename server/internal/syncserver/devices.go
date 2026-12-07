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
	// Ref is the SHA-256 of the pairing request that admitted the device, as unpadded base64url. The
	// device's own entry in the encrypted device list carries the same hash.
	Ref string `json:"ref,omitempty"`
	// WrapKey is the device's long-term X25519 public key and Mac the approving device's mac over it, which
	// the server cannot compute. A rotation wraps the new key to WrapKey. Wrap is the pending delivery.
	WrapKey []byte      `json:"wrapKey,omitempty"`
	Mac     []byte      `json:"mac,omitempty"`
	Wrap    *deviceWrap `json:"wrap,omitempty"`
}

// approval is what an approving device says about the device it admits.
type approval struct {
	// ID is the id of a new entry. It is the id of the device's grant, so a device keeps one id from its first
	// sign-in on. Empty for a device that has not signed in yet, which gets a fresh one.
	ID, Name, Kind, Ref string
	WrapKey, Mac        []byte
}

type approveDeviceRequest struct {
	Thumbprint  string `json:"thumbprint"`
	Name        string `json:"name"`
	Kind        string `json:"kind"`
	RequestHash string `json:"requestHash,omitempty"`
	WrapKey     string `json:"wrapKey,omitempty"`
	Mac         string `json:"mac,omitempty"`
}

type deviceView struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Kind       string `json:"kind"`
	CreatedAt  int64  `json:"createdAt"`
	LastUsedAt int64  `json:"lastUsedAt"`
	// LastSeenAt is the last authenticated request of the device, in seconds, written at most once an hour.
	LastSeenAt  int64  `json:"lastSeenAt"`
	Current     bool   `json:"current"`
	RequestHash string `json:"requestHash,omitempty"`
	Thumbprint  string `json:"thumbprint,omitempty"`
	WrapKey     string `json:"wrapKey,omitempty"`
	Mac         string `json:"mac,omitempty"`
	// WrapPending is true while the device has not collected its wrap of the newest key.
	WrapPending bool `json:"wrapPending,omitempty"`
}

type deviceList struct {
	Gated bool `json:"gated"`
	// Epoch counts key rotations. Recovery is true once the account has a recovery key of its own.
	Epoch    int  `json:"epoch"`
	Recovery bool `json:"recovery"`
	// RecoverySetAt is when the recovery key was last set, in seconds; absent for an account without one.
	RecoverySetAt int64 `json:"recoverySetAt,omitempty"`
	// RecoveryData lets a rotating device check the recovery seal key against its mac and seal the new chain to it.
	RecoveryData *recoveryView `json:"recoveryData,omitempty"`
	Devices      []deviceView  `json:"devices"`
}

type recoveryView struct {
	Handle  string `json:"handle"`
	Key     string `json:"key"`
	SealKey string `json:"sealKey"`
	Mac     string `json:"mac"`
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

// gateEnforced reports whether sign-in needs an approved key. The gate counts only once the account has
// a recovery key of its own, so that an account whose only recovery key is its account key can still be
// recovered from a new device.
func (a *account) gateEnforced() bool {
	return a.state.Gated && a.state.Recovery != nil
}

// deviceApproved reports whether this key may sign in. An account without an enforced gate admits every key.
func (a *account) deviceApproved(thumb [32]byte) bool {
	if !a.gateEnforced() {
		return true
	}
	_, ok := a.deviceByThumb(thumb)
	return ok
}

// approveLocked adds or renames the approved device for a key. The caller holds a.mu.
func (a *account) approveLocked(thumb [32]byte, ap approval, now time.Time) error {
	state := a.state
	state.Devices = slices.Clone(a.state.Devices)
	if index, ok := a.deviceByThumb(thumb); ok {
		state.Devices[index].Name = ap.Name
		state.Devices[index].Kind = ap.Kind
		if ap.Ref != "" {
			state.Devices[index].Ref = ap.Ref
		}
		if ap.WrapKey != nil {
			state.Devices[index].WrapKey = ap.WrapKey
			state.Devices[index].Mac = ap.Mac
		}
		return a.saveState(state)
	}
	if len(state.Devices) >= maxGrants {
		return errFull
	}
	id := ap.ID
	if _, taken := a.deviceByID(id); id == "" || taken {
		fresh, err := freshID(func(id string) bool {
			_, taken := a.deviceByID(id)
			return taken
		})
		if err != nil {
			return err
		}
		id = fresh
	}
	state.Devices = append(state.Devices, approvedDevice{ID: id, Thumb: thumb, Name: ap.Name, Kind: ap.Kind, ApprovedAt: now, Ref: ap.Ref, WrapKey: ap.WrapKey, Mac: ap.Mac})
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
		if err := a.approveLocked(grant.thumb, approval{ID: grant.id, Name: grant.name, Kind: grant.kind}, grant.created); err != nil {
			return err
		}
	}
	if err := a.bindUnboundPasskeys(now); err != nil {
		return err
	}
	if a.state.Gated {
		return nil
	}
	state := a.state
	state.Gated = true
	return a.saveState(state)
}

// gateOnceLocked turns the gate on if it is not on yet. Later calls change nothing, so a client can repeat the
// request that sets recovery data without admitting devices that signed in since. The caller holds a.mu.
func (a *account) gateOnceLocked(now time.Time) error {
	if a.state.Gated {
		return nil
	}
	return a.gateLocked(now)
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
	wrapKey, mac, wrapOK := decodeWrapPair(input.WrapKey, input.Mac)
	if !wrapOK {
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
	if err := a.approveLocked(thumb, approval{Name: input.Name, Kind: input.Kind, Ref: input.RequestHash, WrapKey: wrapKey, Mac: mac}, now); err != nil {
		if errors.Is(err, errFull) {
			slowDown(w, time.Minute)
			return
		}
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
	page := deviceList{Gated: a.gateEnforced(), Epoch: a.state.Epoch, Recovery: a.state.Recovery != nil, Devices: []deviceView{}}
	if !a.state.RecoverySetAt.IsZero() {
		page.RecoverySetAt = a.state.RecoverySetAt.Unix()
	}
	if recovery := a.state.Recovery; recovery != nil {
		page.RecoveryData = &recoveryView{
			Handle: binaryEncoding.EncodeToString(recovery.Handle), Key: binaryEncoding.EncodeToString(recovery.Key),
			SealKey: binaryEncoding.EncodeToString(recovery.SealKey), Mac: binaryEncoding.EncodeToString(recovery.Mac),
		}
	}
	listed := make(map[[32]byte]struct{}, len(a.state.Devices))
	for _, device := range a.state.Devices {
		listed[device.Thumb] = struct{}{}
		view := deviceView{
			ID: device.ID, Name: device.Name, Kind: device.Kind, CreatedAt: device.ApprovedAt.Unix(),
			RequestHash: device.Ref, Thumbprint: binaryEncoding.EncodeToString(device.Thumb[:]),
			WrapKey: encodeOptional(device.WrapKey), Mac: encodeOptional(device.Mac), WrapPending: device.Wrap != nil, Current: subtle.ConstantTimeCompare(device.Thumb[:], c.grant.thumb[:]) == 1,
		}
		if grant, ok := a.grantByThumb(device.Thumb); ok {
			view.LastSeenAt = grant.lastUsed.Unix()
			if grant.refreshLive(now) {
				view.LastUsedAt = view.LastSeenAt
			}
		}
		page.Devices = append(page.Devices, view)
	}
	for _, grant := range a.grants {
		if _, ok := listed[grant.thumb]; ok || !grant.refreshLive(now) {
			continue
		}
		page.Devices = append(page.Devices, deviceView{
			ID: grant.id, Name: grant.name, Kind: grant.kind, CreatedAt: grant.created.Unix(),
			LastUsedAt: grant.lastUsed.Unix(), LastSeenAt: grant.lastUsed.Unix(), Current: grant.id == c.grant.id,
		})
	}
	w.Header().Set("Cache-Control", "no-store")
	respond(w, http.StatusOK, page)
}

// revokeDeviceAccessLocked ends everything that lets a device in: its grant, the passkey that grant signed in
// with, every passkey the device registered, and its single sign-on binding. It leaves the approved-device
// entry alone. The caller holds a.mu.
func (s *Server) revokeDeviceAccessLocked(a *account, thumb [32]byte) error {
	if grant, ok := a.grantByThumb(thumb); ok {
		if grant.passkeyID != "" {
			if _, err := s.removePasskeyLocked(a, grant.passkeyID); err != nil {
				return err
			}
		}
		if err := a.deleteGrantLocked(s.store, grant.id); err != nil {
			return err
		}
		s.revokeOIDCThumb(a.id, thumb)
	}
	for _, entry := range slices.Clone(a.passkeys) {
		if entry.device != thumb {
			continue
		}
		if _, err := s.removePasskeyLocked(a, entry.id); err != nil {
			return err
		}
	}
	return nil
}
