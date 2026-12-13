// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package cloudflare

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/koksalmehmet/yank/server/internal/mesh"
)

// Only the explicit first-device action needs KV access. Ordinary discovery
// and Tunnel sign-in never request it. The OAuth grant stays in this process.
const setupScopes = "account-settings.read workers-scripts.metadata_read workers-kv-storage.read"

func firstDevice(ctx context.Context, events *json.Encoder, clientID string) error {
	token, err := authorize(ctx, clientID, setupScopes, func(link string) error {
		return events.Encode(map[string]string{"signIn": link})
	})
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, discoveryTimeout)
	defer cancel()
	accounts, err := list[account](ctx, token, "/accounts", nil, "list Cloudflare accounts")
	if err != nil {
		return err
	}

	var path, host string
	for _, account := range accounts {
		if !accountID.MatchString(account.ID) {
			return errors.New("invalid Cloudflare account")
		}
		accountPath := "/accounts/" + account.ID
		origin, err := workerOrigin(ctx, token, accountPath)
		if err != nil {
			return err
		}
		if origin == "" {
			continue
		}
		if host != "" {
			return events.Encode(map[string]string{"error": "multiple"})
		}
		path, host = accountPath, origin
	}
	if host == "" {
		return events.Encode(map[string]string{"error": "notFound"})
	}

	// Resolve the actual binding. A similarly named namespace may belong to
	// a different Worker, and neither a link nor a web page chooses the ID.
	var settings struct {
		Bindings []struct {
			Name      string `json:"name"`
			Type      string `json:"type"`
			Namespace string `json:"namespace_id"`
		} `json:"bindings"`
	}
	if err := get(ctx, token, path+"/workers/scripts/"+resourceName+"/settings", nil, "find Yank setup storage", &settings); err != nil {
		return err
	}
	for _, binding := range settings.Bindings {
		if binding.Name != "YANK_SETUP" || binding.Type != "kv_namespace" || !namespaceID.MatchString(binding.Namespace) {
			continue
		}
		transport := &http.Transport{}
		defer transport.CloseIdleConnections()
		if err := mesh.CheckServer(ctx, transport, host); err != nil {
			return err
		}
		link, err := setupLink(ctx, token, path+"/storage/kv/namespaces/"+binding.Namespace+"/values/First%20device", host)
		if err != nil {
			return err
		}
		if link != "" {
			return events.Encode(map[string]string{"host": host, "invite": link})
		}
		break
	}
	return events.Encode(map[string]string{"error": "noInvite"})
}

var namespaceID = regexp.MustCompile(`^(?:[a-f0-9]{32}|[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12})$`)

func setupLink(ctx context.Context, token, path, host string) (string, error) {
	// Visit the same public page the owner would open after deploying. It
	// provisions the invitation if needed but never returns it to a visitor.
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://"+host+"/", nil)
	if err != nil {
		return "", err
	}
	res, err := httpClient.Do(req)
	if err != nil {
		return "", errors.New("could not open the Yank Worker")
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return "", errors.New("Yank setup unavailable")
	}

	// A newly issued KV value can take a moment to become visible.
	for _, delay := range []time.Duration{0, time.Second, 3 * time.Second} {
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(delay):
		}
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, apiBase+path, nil)
		if err != nil {
			return "", err
		}
		request.Header.Set("Authorization", "Bearer "+token)
		response, err := httpClient.Do(request)
		if err != nil {
			return "", errors.New("could not read Yank setup")
		}
		if response.StatusCode == http.StatusNotFound {
			response.Body.Close()
			continue
		}
		defer response.Body.Close()
		if response.StatusCode != http.StatusOK {
			return "", errors.New("Cloudflare did not allow Yank setup")
		}
		body, err := io.ReadAll(io.LimitReader(response.Body, 1024))
		if err != nil || len(body) >= 1024 {
			return "", errors.New("invalid Yank setup")
		}
		return workerInvite(string(body), host)
	}
	return "", nil
}

// Accept only a first-device token for the exact Worker found through the
// account API. Rebuild the link without any extra headers or other settings.
func workerInvite(link, host string) (string, error) {
	prefix := "https://" + host + "/invite#"
	encoded, ok := strings.CutPrefix(link, prefix)
	payload, err := base64.RawURLEncoding.DecodeString(encoded)
	var invite struct {
		Version int    `json:"v"`
		Token   string `json:"t"`
	}
	if !ok || err != nil || json.Unmarshal(payload, &invite) != nil || invite.Version != 1 {
		return "", errors.New("invalid Yank invitation")
	}
	token, err := base64.RawURLEncoding.Strict().DecodeString(invite.Token)
	if err != nil || len(token) != 24 || len(invite.Token) != 32 {
		return "", errors.New("invalid Yank invitation")
	}
	data, err := json.Marshal(invite)
	if err != nil {
		return "", err
	}
	return prefix + base64.RawURLEncoding.EncodeToString(data), nil
}
