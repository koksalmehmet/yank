package cloudflare

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/koksalmehmet/yank/server/internal/mesh"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	apiBase          = "https://api.cloudflare.com/client/v4"
	resourceName     = "yank-sync"
	discoveryTimeout = 45 * time.Second
	maxResponseBytes = 8 << 20
	maxPages         = 100
	workerNotFound   = 10007
	workersDisabled  = 10015
)

var (
	accountID = regexp.MustCompile(`^[0-9a-f]{32}$`)
	tunnelID  = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	dnsLabel  = regexp.MustCompile(`^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$`)
	peerID    = regexp.MustCompile(`^yank-sync-[0-9a-f]{32}$`)
)

// Only custom hostnames need Tunnel discovery. Standard Worker links can
// be checked against the account's Worker subdomain using metadata alone.
func discover(ctx context.Context, clientID, host string, signIn func(string) error) ([]string, error) {
	workerOnly := isWorkerHost(host)
	scopes := Scopes
	if workerOnly {
		scopes = workerScopes
	}
	token, err := authorize(ctx, clientID, scopes, signIn)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, discoveryTimeout)
	defer cancel()

	accounts, err := list[account](ctx, token, "/accounts", nil, "list Cloudflare accounts")
	if err != nil {
		return nil, err
	}
	var hosts []string
	var lookupError error
	for _, account := range accounts {
		if !accountID.MatchString(account.ID) {
			lookupError = errors.Join(lookupError, errors.New("Cloudflare returned an invalid account ID"))
			continue
		}
		accountPath := "/accounts/" + account.ID
		if workerOnly {
			origin, err := workerOrigin(ctx, token, accountPath)
			if origin != "" {
				hosts = append(hosts, origin)
			}
			lookupError = errors.Join(lookupError, err)
			continue
		}
		tunnels, tunnelErr := tunnelHosts(ctx, token, accountPath)
		workers, workerErr := workerHosts(ctx, token, accountPath)
		hosts = append(hosts, tunnels...)
		hosts = append(hosts, workers...)
		lookupError = errors.Join(lookupError, tunnelErr, workerErr)
	}
	slices.Sort(hosts)
	return slices.Compact(hosts), lookupError
}

type account struct {
	ID string `json:"id"`
}

type namedTunnel struct {
	ID           string `json:"id"`
	Name         string `json:"name"`
	ConfigSource string `json:"config_src"`
	RemoteConfig bool   `json:"remote_config"`
}

func listTunnels(ctx context.Context, token, path string) ([]namedTunnel, error) {
	return list[namedTunnel](ctx, token, path, url.Values{"name": {resourceName}, "is_deleted": {"false"}}, "list Cloudflare Tunnels")
}

func (t namedTunnel) remotelyManaged() bool {
	return t.ConfigSource == "cloudflare" || (t.ConfigSource == "" && t.RemoteConfig)
}

type tunnelConfig struct {
	Version int `json:"version"`
	Config  struct {
		Ingress []struct {
			Hostname      string              `json:"hostname"`
			Path          string              `json:"path"`
			Service       string              `json:"service"`
			OriginRequest tunnelOriginRequest `json:"originRequest"`
		} `json:"ingress"`
		WarpRouting struct {
			Enabled bool `json:"enabled"`
		} `json:"warp-routing"`
		OriginRequest tunnelOriginRequest `json:"originRequest"`
	} `json:"config"`
}

type tunnelOriginRequest struct {
	BastionMode bool   `json:"bastionMode"`
	ProxyType   string `json:"proxyType"`
}

func tunnelHosts(ctx context.Context, token, accountPath string) ([]string, error) {
	path := accountPath + "/cfd_tunnel"
	tunnels, err := listTunnels(ctx, token, path)
	if err != nil {
		return nil, err
	}

	var hosts []string
	var lookupError error
	for _, tunnel := range tunnels {
		if tunnel.Name != resourceName || !tunnel.remotelyManaged() {
			continue
		}
		if !tunnelID.MatchString(tunnel.ID) {
			lookupError = errors.Join(lookupError, errors.New("Cloudflare returned an invalid tunnel ID"))
			continue
		}
		var config tunnelConfig
		err := get(ctx, token, path+"/"+tunnel.ID+"/configurations", nil, "read the Cloudflare Tunnel configuration", &config)
		if err != nil {
			lookupError = errors.Join(lookupError, err)
			continue
		}
		for _, rule := range config.Config.Ingress {
			if rule.Path != "" || (!strings.HasPrefix(rule.Service, "http://") && !strings.HasPrefix(rule.Service, "https://")) {
				continue
			}
			hosts = appendHostname(hosts, rule.Hostname)
		}
	}
	return hosts, lookupError
}

func workerOrigin(ctx context.Context, token, accountPath string) (string, error) {
	var worker struct {
		Name      string `json:"name"`
		Subdomain struct {
			Enabled bool   `json:"enabled"`
			URL     string `json:"url"`
		} `json:"subdomain"`
	}
	err := get(ctx, token, accountPath+"/workers/workers/"+resourceName, nil, "find the Yank Cloudflare Worker", &worker)
	if err != nil {
		var apiErr *responseError
		if errors.As(err, &apiErr) && (apiErr.status == http.StatusNotFound || apiErr.code == workerNotFound || apiErr.code == workersDisabled) {
			return "", nil
		}
		return "", err
	}
	if worker.Name != resourceName {
		return "", nil
	}

	if worker.Subdomain.Enabled {
		address, err := url.Parse(worker.Subdomain.URL)
		if err == nil && address.Scheme == "https" && address.User == nil &&
			(address.Path == "" || address.Path == "/") && !address.ForceQuery &&
			address.RawQuery == "" && address.Fragment == "" && isWorkerHost(address.Host) {
			return address.Host, nil
		}
	}
	return "", nil
}

func isWorkerHost(host string) bool {
	subdomain, found := strings.CutPrefix(host, resourceName+".")
	name, suffix := strings.CutSuffix(subdomain, ".workers.dev")
	return found && suffix && dnsLabel.MatchString(name)
}

func workerHosts(ctx context.Context, token, accountPath string) ([]string, error) {
	origin, err := workerOrigin(ctx, token, accountPath)
	if err != nil {
		return nil, err
	}
	var hosts []string
	if origin != "" {
		hosts = append(hosts, origin)
	}
	domains, err := list[struct {
		Enabled  bool   `json:"enabled"`
		Hostname string `json:"hostname"`
		Service  string `json:"service"`
	}](ctx, token, accountPath+"/workers/domains", url.Values{"service": {resourceName}}, "list the Yank Worker's custom domains")
	for _, domain := range domains {
		if domain.Enabled && domain.Service == resourceName {
			hosts = appendHostname(hosts, domain.Hostname)
		}
	}
	return hosts, err
}

func appendHostname(hosts []string, candidate string) []string {
	host := strings.ToLower(strings.TrimSuffix(candidate, "."))
	if len(host) > 253 || !strings.Contains(host, ".") || net.ParseIP(host) != nil {
		return hosts
	}
	for label := range strings.SplitSeq(host, ".") {
		if !dnsLabel.MatchString(label) || peerID.MatchString(label) {
			return hosts
		}
	}
	if strings.HasSuffix(host, ".localhost") || strings.HasSuffix(host, ".local") || strings.HasSuffix(host, ".home.arpa") {
		return hosts
	}
	return append(hosts, host)
}

type response[T any] struct {
	Success bool `json:"success"`
	Result  T    `json:"result"`
	Errors  []struct {
		Code int `json:"code"`
	} `json:"errors"`
	Page struct {
		PerPage    int `json:"per_page"`
		TotalCount int `json:"total_count"`
		TotalPages int `json:"total_pages"`
	} `json:"result_info"`
}

func get[T any](ctx context.Context, token, path string, query url.Values, operation string, result *T) error {
	var envelope response[T]
	if err := readAPI(ctx, token, path, query, operation, &envelope); err != nil {
		return err
	}
	*result = envelope.Result
	return nil
}

func list[T any](ctx context.Context, token, path string, query url.Values, operation string) ([]T, error) {
	if query == nil {
		query = make(url.Values)
	}
	var results []T
	for page := 1; page <= maxPages; page++ {
		query.Set("page", strconv.Itoa(page))
		var envelope response[[]T]
		if err := readAPI(ctx, token, path, query, operation, &envelope); err != nil {
			return results, err
		}
		results = append(results, envelope.Result...)
		info := envelope.Page
		if len(envelope.Result) == 0 ||
			(info.TotalPages == 0 && info.PerPage*page >= info.TotalCount) ||
			(info.TotalPages > 0 && page >= info.TotalPages) {
			return results, nil
		}
	}
	return results, fmt.Errorf("could not %s within %d pages", operation, maxPages)
}

func readAPI[T any](ctx context.Context, token, path string, query url.Values, operation string, envelope *response[T]) error {
	return requestAPI(ctx, token, http.MethodGet, path, query, nil, operation, envelope)
}

func requestAPI[T any](ctx context.Context, token, method, path string, query url.Values, body []byte, operation string, envelope *response[T]) error {
	endpoint := apiBase + path
	if len(query) != 0 {
		endpoint += "?" + query.Encode()
	}
	request, err := http.NewRequestWithContext(ctx, method, endpoint, bytes.NewReader(body))
	if err != nil {
		return fmt.Errorf("could not prepare request to %s", operation)
	}
	request.Header.Set("Authorization", "Bearer "+token)
	request.Header.Set("Accept", "application/json")
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	err = readJSON(request, operation, envelope)
	if err == nil && !envelope.Success {
		failure := &responseError{operation: operation, status: http.StatusOK}
		if len(envelope.Errors) > 0 {
			failure.code = envelope.Errors[0].Code
		}
		return failure
	}
	return err
}

type responseError struct {
	operation string
	status    int
	code      int
}

func (err *responseError) Error() string {
	if err.code != 0 {
		return fmt.Sprintf("could not %s (HTTP %d, Cloudflare code %d)", err.operation, err.status, err.code)
	}
	return fmt.Sprintf("could not %s (HTTP %d)", err.operation, err.status)
}

func readJSON(request *http.Request, operation string, result any) error {
	res, err := httpClient.Do(request)
	if err != nil {
		if ctxErr := request.Context().Err(); ctxErr != nil {
			return fmt.Errorf("could not %s: %w", operation, ctxErr)
		}
		return fmt.Errorf("could not %s: Cloudflare could not be reached", operation)
	}
	defer res.Body.Close()
	decoder := json.NewDecoder(io.LimitReader(res.Body, maxResponseBytes))
	if res.StatusCode != http.StatusOK {
		failure := &responseError{operation: operation, status: res.StatusCode}
		var envelope response[json.RawMessage]
		if decoder.Decode(&envelope) == nil && len(envelope.Errors) != 0 {
			failure.code = envelope.Errors[0].Code
		}
		return failure
	}
	if err := decoder.Decode(result); err != nil {
		return fmt.Errorf("could not %s: Cloudflare sent an invalid response", operation)
	}
	return nil
}

func Start(ctx context.Context, events *json.Encoder, clientID, host string) error {
	if clientID == "" {
		clientID = deviceClientID
	}
	if host == "" {
		return firstDevice(ctx, events, clientID)
	}
	hosts, err := discover(ctx, clientID, host, func(link string) error { return events.Encode(map[string]string{"signIn": link}) })
	if !slices.Contains(hosts, host) {
		if err != nil {
			return err
		}
		return events.Encode(map[string]string{"error": "notFound"})
	}
	transport := &http.Transport{}
	defer transport.CloseIdleConnections()
	if err := mesh.CheckServer(ctx, transport, host); err != nil {
		return err
	}
	return events.Encode(map[string]string{"host": host})
}
