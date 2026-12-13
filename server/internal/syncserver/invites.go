// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	enrolInviteDir       = "enrol-invites"
	enrolInviteTokenSize = 24
	maxInviteLifetime    = 30 * 24 * time.Hour
	usedInviteRetention  = 7 * 24 * time.Hour
	inviteFileLimit      = 4 << 10
	maxInviteHeaders     = 8
	maxInviteHeaderValue = 1024
)

var errInviteExpiry = errors.New("an invite lasts between one second and 30 days")

// forbiddenInviteHeaders are headers the sync protocol or the HTTP stack owns.
var forbiddenInviteHeaders = map[string]struct{}{
	"Yank-Local-Session": {}, "Authorization": {}, "Dpop": {}, "Host": {}, "Origin": {}, "Content-Length": {},
	"Content-Type": {}, "Connection": {}, "Transfer-Encoding": {}, "Cookie": {},
}

type enrolInvite struct {
	Expires time.Time `json:"expires"`
}

type usedEnrolInvite struct {
	Account string    `json:"account"`
	UsedAt  time.Time `json:"usedAt"`
}

// inviteStore holds single-use enrolment invites. It keeps only the SHA-256 of each token, so a
// copy of the disk cannot be used to create an account.
type inviteStore struct {
	mu  sync.Mutex
	dir string
}

func openInviteStore(root string) (*inviteStore, error) {
	absolute, err := filepath.Abs(root)
	if err != nil {
		return nil, err
	}
	dir := filepath.Join(absolute, enrolInviteDir)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	return &inviteStore{dir: dir}, nil
}

func inviteName(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}

// NewInviteToken returns a fresh random enrolment token as unpadded base64url.
func NewInviteToken() (string, error) {
	return randomToken(enrolInviteTokenSize)
}

func (i *inviteStore) create(token string, expires time.Time) error {
	i.mu.Lock()
	defer i.mu.Unlock()
	return writeJSON(filepath.Join(i.dir, inviteName(token)), enrolInvite{Expires: expires})
}

// redeem claims the invite for one account. The same token with the same account succeeds again,
// so an account creation whose answer was lost can be repeated.
func (i *inviteStore) redeem(token, account string, now time.Time) bool {
	if token == "" {
		return false
	}
	name := inviteName(token)
	livePath := filepath.Join(i.dir, name)
	usedPath := livePath + ".used"
	i.mu.Lock()
	defer i.mu.Unlock()

	var used usedEnrolInvite
	if err := readStoredJSON(usedPath, inviteFileLimit, &used); err == nil {
		return used.Account == account
	}
	var live enrolInvite
	if err := readStoredJSON(livePath, inviteFileLimit, &live); err != nil || !now.Before(live.Expires) {
		return false
	}
	if err := writeJSON(usedPath, usedEnrolInvite{Account: account, UsedAt: now}); err != nil {
		return false
	}
	return os.Remove(livePath) == nil
}

func (i *inviteStore) sweep(now time.Time) error {
	i.mu.Lock()
	defer i.mu.Unlock()
	entries, err := os.ReadDir(i.dir)
	if err != nil {
		return err
	}
	var failure error
	for _, entry := range entries {
		path := filepath.Join(i.dir, entry.Name())
		if strings.HasSuffix(entry.Name(), ".used") {
			var used usedEnrolInvite
			if err := readStoredJSON(path, inviteFileLimit, &used); err != nil || now.Sub(used.UsedAt) > usedInviteRetention {
				failure = errors.Join(failure, os.Remove(path))
			}
			continue
		}
		var live enrolInvite
		if err := readStoredJSON(path, inviteFileLimit, &live); err != nil || !now.Before(live.Expires) {
			failure = errors.Join(failure, os.Remove(path))
		}
	}
	return failure
}

func validateInviteHeaders(headers map[string]string) error {
	if len(headers) > maxInviteHeaders {
		return errors.New("inviteHeaders may hold at most 8 headers")
	}
	for name, value := range headers {
		canonical := canonicalHeaderName(name)
		if canonical == "" {
			return errors.New("inviteHeaders names must be 1 to 64 letters, digits and hyphens")
		}
		if _, forbidden := forbiddenInviteHeaders[canonical]; forbidden || strings.HasPrefix(canonical, "Yank-") {
			return errors.New("inviteHeaders may not set " + name)
		}
		if value == "" || len(value) > maxInviteHeaderValue ||
			strings.IndexFunc(value, func(r rune) bool { return r < ' ' || r > '~' }) >= 0 {
			return errors.New("inviteHeaders values must be 1 to 1024 visible ASCII characters")
		}
	}
	return nil
}

// canonicalHeaderName returns the canonical spelling of a header name, or "" when the name has
// characters outside letters, digits and hyphens.
func canonicalHeaderName(name string) string {
	if name == "" || len(name) > 64 {
		return ""
	}
	var out strings.Builder
	upper := true
	for _, r := range name {
		switch {
		case r == '-':
			upper = true
			out.WriteRune(r)
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9':
			if upper {
				out.WriteString(strings.ToUpper(string(r)))
			} else {
				out.WriteString(strings.ToLower(string(r)))
			}
			upper = false
		default:
			return ""
		}
	}
	return out.String()
}

// InviteLink builds the single-use invite link a server owner sends to the first device. The
// payload after # never reaches a server or a proxy log.
func InviteLink(cfg Config, token string) (string, error) {
	address, err := configuredPublicAddress(cfg)
	if err != nil {
		return "", err
	}
	if address == "" {
		return "", errors.New("set publicAddress so the link can name this server")
	}
	web, err := cfg.webClientOrigin()
	if err != nil {
		return "", err
	}
	return encodeInviteLink(address, inviteLinkPayload{Version: 1, Token: token, Network: cfg.InviteNetwork, Web: web, Headers: cfg.InviteHeaders})
}

// CreateInvite stores a new single-use enrolment token that works for the given time and
// returns the invite link that carries it.
func CreateInvite(cfg Config, lifetime time.Duration, now time.Time) (string, error) {
	if lifetime < time.Second || lifetime > maxInviteLifetime {
		return "", errInviteExpiry
	}
	store, err := openInviteStore(cfg.DataDir)
	if err != nil {
		return "", err
	}
	token, err := NewInviteToken()
	if err != nil {
		return "", err
	}
	link, err := InviteLink(cfg, token)
	if err != nil {
		return "", err
	}
	if err := store.create(token, now.Add(lifetime)); err != nil {
		return "", err
	}
	return link, nil
}
