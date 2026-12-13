package cloudflare

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

const (
	// TunnelScopes is the OAuth scope set for connecting a dedicated tunnel.
	// Cloudflare requires Tunnel Write to read the connector credential.
	TunnelScopes = "account-settings.read argotunnel.write"

	tunnelOrigin      = "http://127.0.0.1:8080"
	connectorState    = "connector.json"
	connectorTimeout  = 45 * time.Second
	connectorInterval = time.Second
	connectorRetry    = 2 * time.Second
	connectorGrace    = 5 * time.Second
	maxConnectorToken = 4096
)

type connector struct {
	Host  string `json:"host"`
	Token string `json:"token"`
}

// RunTunnel joins a dedicated remotely managed yank-sync tunnel, provisioning
// one during enrollment when YANK_CLOUDFLARE_DOMAIN names a Cloudflare zone.
// The caller must run it in an isolated environment with an authenticated Yank
// origin. The provider account remains trusted to administer the tunnel.
func RunTunnel(ctx context.Context, dir, clientID, cloudflaredPath string, signIn func(string) error, ready func(string) error) error {
	if dir == "" || !filepath.IsAbs(cloudflaredPath) || ready == nil {
		return errors.New("Cloudflare Tunnel needs a state directory, a bundled cloudflared path, and a readiness handler")
	}
	configDir, err := filepath.Abs(filepath.Join(dir, "cloudflare"))
	if err != nil {
		return errors.New("could not resolve the Cloudflare connector state directory")
	}
	if err := os.MkdirAll(configDir, 0700); err != nil {
		return errors.New("could not create the Cloudflare connector state directory")
	}
	info, err := os.Lstat(configDir)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0077 != 0 {
		return errors.New("Cloudflare connector state needs a private directory")
	}
	config, err := loadConnector(configDir)
	if errors.Is(err, os.ErrNotExist) {
		config, err = enrollConnector(ctx, clientID, signIn)
		if err == nil {
			err = saveConnector(configDir, config)
		}
	}
	if err != nil {
		return err
	}

	// Initial ingress stays closed until Cloudflare delivers its configuration.
	startup, err := os.CreateTemp(configDir, "startup-*.yml")
	if err != nil {
		return errors.New("could not create the Cloudflare connector startup configuration")
	}
	defer os.Remove(startup.Name())
	_, writeErr := io.WriteString(startup, "ingress:\n  - service: http_status:404\nwarp-routing:\n  enabled: false\n")
	if closeErr := startup.Close(); writeErr != nil || closeErr != nil {
		return errors.New("could not write the Cloudflare connector startup configuration")
	}

	reported := false
	for ctx.Err() == nil {
		retry, err := runConnector(ctx, cloudflaredPath, startup.Name(), config, func() error {
			if reported {
				return nil
			}
			if err := ready(config.Host); err != nil {
				return err
			}
			reported = true
			return nil
		})
		if !retry {
			return err
		}
		timer := time.NewTimer(connectorRetry)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
		}
	}
	return ctx.Err()
}

func enrollConnector(ctx context.Context, clientID string, signIn func(string) error) (connector, error) {
	domain := strings.TrimSpace(os.Getenv("YANK_CLOUDFLARE_DOMAIN"))
	scopes := TunnelScopes
	if domain != "" {
		domain = strings.ToLower(strings.TrimSuffix(domain, "."))
		if len(appendHostname(nil, domain)) != 1 || len(appendHostname(nil, resourceName+"."+domain)) != 1 {
			return connector{}, errors.New("YANK_CLOUDFLARE_DOMAIN must be a Cloudflare DNS zone name, such as example.com")
		}
		scopes = ProvisionScopes
	}
	if clientID == "" {
		clientID = serverClientID
	}
	token, err := authorize(ctx, clientID, scopes, signIn)
	if err != nil {
		return connector{}, err
	}
	ctx, cancel := context.WithTimeout(ctx, discoveryTimeout)
	defer cancel()
	if domain != "" {
		return provisionTunnel(ctx, token, domain)
	}
	accounts, err := list[account](ctx, token, "/accounts", nil, "list Cloudflare accounts")
	if err != nil {
		return connector{}, err
	}
	var path string
	for _, account := range accounts {
		if !accountID.MatchString(account.ID) {
			return connector{}, errors.New("Cloudflare returned an invalid account ID")
		}
		tunnelsPath := "/accounts/" + account.ID + "/cfd_tunnel"
		tunnels, err := listTunnels(ctx, token, tunnelsPath)
		if err != nil {
			return connector{}, err
		}
		for _, tunnel := range tunnels {
			if tunnel.Name != resourceName || !tunnel.remotelyManaged() {
				continue
			}
			if !tunnelID.MatchString(tunnel.ID) {
				return connector{}, errors.New("Cloudflare returned an invalid tunnel ID")
			}
			if path != "" {
				return connector{}, errors.New("multiple remotely managed yank-sync tunnels found; authorize only the Cloudflare account with the dedicated Yank tunnel")
			}
			path = tunnelsPath + "/" + tunnel.ID
		}
	}
	if path == "" {
		return connector{}, errors.New("no remotely managed yank-sync tunnel found in the authorized Cloudflare account")
	}
	var config tunnelConfig
	if err := get(ctx, token, path+"/configurations", nil, "read the Yank Cloudflare Tunnel configuration", &config); err != nil {
		return connector{}, err
	}
	host, err := configuredOrigin(config)
	if err != nil {
		return connector{}, err
	}
	return connectorCredential(ctx, token, path, host)
}

func connectorCredential(ctx context.Context, token, path, host string) (connector, error) {
	result := connector{Host: host}
	if err := get(ctx, token, path+"/token", nil, "retrieve the Yank Cloudflare connector credential", &result.Token); err != nil {
		return connector{}, err
	}
	if !result.valid() {
		return connector{}, errors.New("Cloudflare returned an invalid connector credential")
	}
	return result, nil
}

func configuredOrigin(config tunnelConfig) (string, error) {
	ingress := config.Config.Ingress
	request := config.Config.OriginRequest
	if len(ingress) != 2 || config.Config.WarpRouting.Enabled || request.BastionMode || request.ProxyType != "" {
		return "", errors.New("the dedicated Cloudflare Tunnel must have one Yank hostname and a 404 fallback, with private network routing disabled")
	}
	route, fallback := ingress[0], ingress[1]
	host := appendHostname(nil, route.Hostname)
	if len(host) != 1 || route.Path != "" || route.Service != tunnelOrigin ||
		route.OriginRequest.BastionMode || route.OriginRequest.ProxyType != "" ||
		fallback.Hostname != "" || fallback.Path != "" || fallback.Service != "http_status:404" {
		return "", errors.New("the dedicated Cloudflare Tunnel must route its only hostname to http://127.0.0.1:8080 and answer 404 for every other request")
	}
	return host[0], nil
}

func (config connector) valid() bool {
	host := appendHostname(nil, config.Host)
	return len(host) == 1 && host[0] == config.Host &&
		config.Token != "" && len(config.Token) <= maxConnectorToken &&
		!strings.ContainsAny(config.Token, " \r\n\t\x00")
}

func loadConnector(dir string) (connector, error) {
	path := filepath.Join(dir, connectorState)
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return connector{}, err
	}
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
		return connector{}, errors.New("Cloudflare connector state needs a private file")
	}
	file, err := os.Open(path)
	if err != nil {
		return connector{}, errors.New("could not read Cloudflare connector state")
	}
	defer file.Close()
	var config connector
	if err := json.NewDecoder(io.LimitReader(file, 2*maxConnectorToken)).Decode(&config); err != nil || !config.valid() {
		return connector{}, errors.New("Cloudflare connector state is invalid")
	}
	return config, nil
}

func saveConnector(dir string, config connector) error {
	file, err := os.CreateTemp(dir, "connector-*.json")
	if err != nil {
		return errors.New("could not create private Cloudflare connector state")
	}
	defer os.Remove(file.Name())
	writeErr := json.NewEncoder(file).Encode(config)
	syncErr := file.Sync()
	closeErr := file.Close()
	if writeErr != nil || syncErr != nil || closeErr != nil {
		return errors.New("could not write private Cloudflare connector state")
	}
	if err := os.Link(file.Name(), filepath.Join(dir, connectorState)); err != nil {
		return errors.New("could not save Cloudflare connector state without replacing an existing credential")
	}
	return nil
}

func runConnector(ctx context.Context, executable, startup string, config connector, ready func() error) (bool, error) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return false, errors.New("could not select a local cloudflared metrics port")
	}
	address := listener.Addr().String()
	if err := listener.Close(); err != nil {
		return false, errors.New("could not release the local cloudflared metrics port")
	}
	child, cancel := context.WithCancel(ctx)
	defer cancel()
	command := exec.CommandContext(child, executable, "tunnel", "--config", startup, "--no-autoupdate",
		"--metrics", address, "--grace-period", connectorGrace.String(), "run", "--token-file", "/dev/fd/3")
	// Avoid reading ambient cloudflared configuration or credentials.
	command.Env = []string{}
	command.Cancel = func() error { return command.Process.Signal(os.Interrupt) }
	command.WaitDelay = connectorGrace + 2*time.Second
	reader, writer, err := os.Pipe()
	if err != nil {
		return false, errors.New("could not open a private cloudflared credential pipe")
	}
	defer reader.Close()
	_, writeErr := io.WriteString(writer, config.Token)
	closeErr := writer.Close()
	if writeErr != nil || closeErr != nil {
		return false, errors.New("could not pass the connector credential privately to cloudflared")
	}
	command.ExtraFiles = []*os.File{reader}
	if err := command.Start(); err != nil {
		return false, errors.New("could not start the bundled cloudflared connector")
	}
	reader.Close()
	done := make(chan struct{})
	go func() {
		command.Wait()
		close(done)
	}()
	defer func() {
		cancel()
		<-done
	}()

	timeout := time.NewTimer(connectorTimeout)
	defer timeout.Stop()
	tick := time.NewTicker(connectorInterval)
	defer tick.Stop()
	connected := false
	for {
		select {
		case <-ctx.Done():
			return false, ctx.Err()
		case <-done:
			return connected, errors.New("cloudflared exited before it could connect to the Yank Cloudflare Tunnel")
		case <-timeout.C:
			return false, errors.New("cloudflared could not confirm the Yank Cloudflare Tunnel configuration and connection")
		case <-tick.C:
			active, err := activeConnector(ctx, address)
			if err != nil {
				if connected {
					return false, err
				}
				continue
			}
			if active.Version < 0 {
				continue
			}
			host, err := configuredOrigin(active)
			if err != nil {
				return false, err
			}
			if host != config.Host {
				return false, errors.New("the Cloudflare Tunnel hostname changed after enrollment")
			}
			if !connected && connectorReady(ctx, address) {
				if err := ready(); err != nil {
					return false, err
				}
				timeout.Stop()
				connected = true
			}
		}
	}
}

var connectorHTTP = &http.Client{
	Transport:     &http.Transport{},
	Timeout:       connectorInterval,
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

func activeConnector(ctx context.Context, address string) (tunnelConfig, error) {
	config := tunnelConfig{Version: -1}
	response, err := connectorRequest(ctx, address, "/config")
	if err != nil {
		return config, err
	}
	defer response.Body.Close()
	if err := json.NewDecoder(io.LimitReader(response.Body, maxResponseBytes)).Decode(&config); err != nil {
		return config, errors.New("cloudflared returned an invalid active tunnel configuration")
	}
	return config, nil
}

func connectorReady(ctx context.Context, address string) bool {
	response, err := connectorRequest(ctx, address, "/ready")
	if err != nil {
		return false
	}
	response.Body.Close()
	return true
}

func connectorRequest(ctx context.Context, address, path string) (*http.Response, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+address+path, nil)
	if err != nil {
		return nil, errors.New("could not prepare the cloudflared status request")
	}
	response, err := connectorHTTP.Do(request)
	if err != nil {
		return nil, errors.New("cloudflared's local status endpoint is unavailable")
	}
	if response.StatusCode != http.StatusOK {
		response.Body.Close()
		return nil, fmt.Errorf("cloudflared's local status endpoint returned HTTP %d", response.StatusCode)
	}
	return response, nil
}
