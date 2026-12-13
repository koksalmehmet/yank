package cloudflare

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
)

// ProvisionScopes is the OAuth scope set for creating a tunnel and DNS route.
const ProvisionScopes = TunnelScopes + " zone.read dns.write"

type dnsZone struct {
	ID      string  `json:"id"`
	Name    string  `json:"name"`
	Status  string  `json:"status"`
	Paused  bool    `json:"paused"`
	Account account `json:"account"`
}

type dnsRecord struct {
	Name    string `json:"name"`
	Type    string `json:"type"`
	Content string `json:"content"`
	Proxied bool   `json:"proxied"`
}

func provisionTunnel(ctx context.Context, token, domain string) (connector, error) {
	zone, err := findProvisionZone(ctx, token, domain)
	if err != nil {
		return connector{}, err
	}
	host := resourceName + "." + domain
	tunnelsPath := "/accounts/" + zone.Account.ID + "/cfd_tunnel"
	dnsPath := "/zones/" + zone.ID + "/dns_records"
	tunnels, err := listTunnels(ctx, token, tunnelsPath)
	if err != nil {
		return connector{}, err
	}
	var tunnel namedTunnel
	for _, candidate := range tunnels {
		if candidate.Name != resourceName {
			continue
		}
		if tunnel.ID != "" || !tunnelID.MatchString(candidate.ID) || !candidate.remotelyManaged() {
			return connector{}, errors.New("the Cloudflare account must have at most one yank-sync tunnel, managed remotely")
		}
		tunnel = candidate
	}

	records, err := list[dnsRecord](ctx, token, dnsPath, url.Values{"name.exact": {host}}, "check the Yank hostname in Cloudflare DNS")
	if err != nil {
		return connector{}, fmt.Errorf("grant Yank DNS write access to the selected Cloudflare zone: %w", err)
	}
	if len(records) > 0 && (len(records) != 1 || tunnel.ID == "" || !records[0].routesTunnel(host, tunnel.ID)) {
		return connector{}, fmt.Errorf("a Cloudflare DNS record already uses %s; choose a zone with an available yank-sync hostname", host)
	}

	if tunnel.ID == "" {
		tunnel, err = createTunnel(ctx, token, tunnelsPath, host)
		if err != nil {
			return connector{}, err
		}
	}
	path := tunnelsPath + "/" + tunnel.ID
	var config tunnelConfig
	if err := get(ctx, token, path+"/configurations", nil, "read the Yank Cloudflare Tunnel configuration", &config); err != nil {
		return connector{}, err
	}
	if currentHost, err := configuredOrigin(config); err != nil || currentHost != host {
		return connector{}, fmt.Errorf("the dedicated yank-sync tunnel must route only %s to Yank at %s and return 404 otherwise", host, tunnelOrigin)
	}
	result, err := connectorCredential(ctx, token, path, host)
	if err != nil {
		return connector{}, err
	}
	if len(records) == 0 {
		record := dnsRecord{Name: host, Type: "CNAME", Content: tunnel.ID + ".cfargotunnel.com", Proxied: true}
		if _, err := writeAPI[dnsRecord](ctx, token, http.MethodPost, dnsPath, "create the Yank Cloudflare DNS record", record); err != nil {
			return connector{}, err
		}
	}
	return result, nil
}

func findProvisionZone(ctx context.Context, token, domain string) (dnsZone, error) {
	zones, err := list[dnsZone](ctx, token, "/zones", url.Values{"name": {domain}, "status": {"active"}}, "find the selected Cloudflare DNS zone")
	if err != nil {
		return dnsZone{}, fmt.Errorf("grant Yank zone read access to the selected Cloudflare zone: %w", err)
	}
	var zone dnsZone
	for _, candidate := range zones {
		if !strings.EqualFold(candidate.Name, domain) || candidate.Status != "active" || candidate.Paused {
			continue
		}
		if zone.ID != "" || !accountID.MatchString(candidate.ID) || !accountID.MatchString(candidate.Account.ID) {
			return dnsZone{}, errors.New("Cloudflare did not identify a unique account and zone for YANK_CLOUDFLARE_DOMAIN")
		}
		zone = candidate
	}
	if zone.ID == "" {
		return dnsZone{}, errors.New("YANK_CLOUDFLARE_DOMAIN must be an active, unpaused DNS zone in the authorized Cloudflare account")
	}
	return zone, nil
}

func (record dnsRecord) routesTunnel(host, id string) bool {
	return strings.EqualFold(strings.TrimSuffix(record.Name, "."), host) && record.Type == "CNAME" && record.Proxied &&
		strings.EqualFold(strings.TrimSuffix(record.Content, "."), id+".cfargotunnel.com")
}

func createTunnel(ctx context.Context, token, path, host string) (namedTunnel, error) {
	request := struct {
		Name         string `json:"name"`
		ConfigSource string `json:"config_src"`
	}{Name: resourceName, ConfigSource: "cloudflare"}
	tunnel, err := writeAPI[namedTunnel](ctx, token, http.MethodPost, path, "create the Yank Cloudflare Tunnel", request)
	if err != nil {
		return namedTunnel{}, err
	}
	if !tunnelID.MatchString(tunnel.ID) || tunnel.Name != resourceName {
		return namedTunnel{}, errors.New("Cloudflare returned an invalid newly created Yank tunnel")
	}

	type ingressRule struct {
		Hostname string `json:"hostname,omitempty"`
		Service  string `json:"service"`
	}
	body := struct {
		Config struct {
			Ingress []ingressRule `json:"ingress"`
		} `json:"config"`
	}{}
	body.Config.Ingress = []ingressRule{{Hostname: host, Service: tunnelOrigin}, {Service: "http_status:404"}}
	_, err = writeAPI[tunnelConfig](ctx, token, http.MethodPut, path+"/"+tunnel.ID+"/configurations", "configure the new Yank Cloudflare Tunnel", body)
	if err != nil {
		return namedTunnel{}, fmt.Errorf("Cloudflare created the tunnel but could not confirm its configuration: %w", err)
	}
	return tunnel, nil
}

func writeAPI[T any](ctx context.Context, token, method, path, operation string, payload any) (T, error) {
	var envelope response[T]
	body, err := json.Marshal(payload)
	if err != nil {
		return envelope.Result, fmt.Errorf("could not prepare request to %s", operation)
	}
	err = requestAPI(ctx, token, method, path, nil, body, operation, &envelope)
	return envelope.Result, err
}
