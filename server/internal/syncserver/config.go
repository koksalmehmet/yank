// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	json "encoding/json/v2"
	"errors"
	"io"
	"math"
	"net"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

const (
	maxConfigBytes         = 64 << 10
	maxEnrolTokenBytes     = 4096
	maxLongPollSeconds     = 300
	maxRelayTimeoutSeconds = 300
)

type Config struct {
	Addr              string            `json:"addr"`
	DataDir           string            `json:"dataDir"`
	EnrolToken        string            `json:"enrolToken"`
	TLSCertFile       string            `json:"tlsCertFile"`
	TLSKeyFile        string            `json:"tlsKeyFile"`
	RelayURL          string            `json:"relayURL"`
	MaxRecordBytes    int64             `json:"maxRecordBytes"`
	MaxFileBytes      int64             `json:"maxFileBytes"`
	AccountQuotaBytes int64             `json:"accountQuotaBytes"`
	MaxJSONBytes      int64             `json:"maxJSONBytes"`
	PairingBytes      int64             `json:"pairingBytes"`
	MaxWaitSeconds    int               `json:"maxWaitSeconds"`
	MaxPageSize       int               `json:"maxPageSize"`
	PairingIDs        int               `json:"pairingIDs"`
	IPRate            float64           `json:"ipRate"`
	AccountRate       float64           `json:"accountRate"`
	IPBurst           int               `json:"ipBurst"`
	AccountBurst      int               `json:"accountBurst"`
	TrustedProxies    []string          `json:"trustedProxies"`
	WebOrigins        []string          `json:"webOrigins"`
	PublicAddress     string            `json:"publicAddress"`
	WebClientAddress  string            `json:"webClientAddress"`
	InviteNetwork     string            `json:"-"`
	InviteHeaders     map[string]string `json:"inviteHeaders"`
	OIDCIssuer        string            `json:"oidcIssuer"`
	OIDCClientID      string            `json:"oidcClientID"`
	OIDCAllowed       []string          `json:"oidcAllowed"`
	OIDCGateApps      bool              `json:"oidcGateApps"`
	RelayTimeout      time.Duration     `json:"-"`
}

func DefaultConfig() Config {
	return Config{
		Addr:              "127.0.0.1:8080",
		DataDir:           "./data",
		MaxRecordBytes:    1 << 20,
		MaxFileBytes:      256 << 20,
		AccountQuotaBytes: 10 << 30,
		MaxJSONBytes:      64 << 10,
		PairingBytes:      8 << 20,
		MaxWaitSeconds:    30,
		MaxPageSize:       100,
		PairingIDs:        1024,
		IPRate:            20,
		AccountRate:       10,
		IPBurst:           60,
		AccountBurst:      40,
		RelayTimeout:      5 * time.Second,
	}
}

// LoadPrivateConfig uses only one-time invitations. The legacy reusable
// enrollment token is generated afresh and never shown or stored.
func LoadPrivateConfig() (Config, error) {
	unused, err := NewInviteToken()
	if err != nil {
		return Config{}, err
	}
	return loadConfig(func(key string) (string, bool) {
		if key == "YANK_SYNC_ENROL_TOKEN" {
			return unused, true
		}
		return os.LookupEnv(key)
	})
}

func LoadConfig() (Config, error) {
	return loadConfig(os.LookupEnv)
}

func loadConfig(lookupEnv func(string) (string, bool)) (Config, error) {
	cfg := DefaultConfig()
	relayTimeoutSeconds := int64(cfg.RelayTimeout / time.Second)

	if path, _ := lookupEnv("YANK_SYNC_CONFIG"); path != "" {
		var err error
		cfg, relayTimeoutSeconds, err = readConfigFile(path, cfg, relayTimeoutSeconds)
		if err != nil {
			return Config{}, err
		}
	}

	for name, target := range map[string]*string{
		"ADDR":               &cfg.Addr,
		"DATA_DIR":           &cfg.DataDir,
		"ENROL_TOKEN":        &cfg.EnrolToken,
		"TLS_CERT_FILE":      &cfg.TLSCertFile,
		"TLS_KEY_FILE":       &cfg.TLSKeyFile,
		"RELAY_URL":          &cfg.RelayURL,
		"OIDC_ISSUER":        &cfg.OIDCIssuer,
		"OIDC_CLIENT_ID":     &cfg.OIDCClientID,
		"PUBLIC_ADDRESS":     &cfg.PublicAddress,
		"WEB_CLIENT_ADDRESS": &cfg.WebClientAddress,
	} {
		if value, ok := lookupEnv("YANK_SYNC_" + name); ok {
			*target = value
		}
	}

	for name, target := range map[string]*int64{
		"MAX_RECORD_BYTES":      &cfg.MaxRecordBytes,
		"MAX_FILE_BYTES":        &cfg.MaxFileBytes,
		"ACCOUNT_QUOTA_BYTES":   &cfg.AccountQuotaBytes,
		"MAX_JSON_BYTES":        &cfg.MaxJSONBytes,
		"PAIRING_BYTES":         &cfg.PairingBytes,
		"RELAY_TIMEOUT_SECONDS": &relayTimeoutSeconds,
	} {
		if value, ok := lookupEnv("YANK_SYNC_" + name); ok {
			number, err := strconv.ParseInt(value, 10, 64)
			if err != nil {
				return Config{}, errors.New("YANK_SYNC_" + name + " must be an integer")
			}
			*target = number
		}
	}

	for name, target := range map[string]*int{
		"MAX_WAIT_SECONDS": &cfg.MaxWaitSeconds,
		"MAX_PAGE_SIZE":    &cfg.MaxPageSize,
		"PAIRING_IDS":      &cfg.PairingIDs,
		"IP_BURST":         &cfg.IPBurst,
		"ACCOUNT_BURST":    &cfg.AccountBurst,
	} {
		if value, ok := lookupEnv("YANK_SYNC_" + name); ok {
			number, err := strconv.Atoi(value)
			if err != nil {
				return Config{}, errors.New("YANK_SYNC_" + name + " must be an integer")
			}
			*target = number
		}
	}

	for name, target := range map[string]*float64{
		"IP_RATE":      &cfg.IPRate,
		"ACCOUNT_RATE": &cfg.AccountRate,
	} {
		if value, ok := lookupEnv("YANK_SYNC_" + name); ok {
			number, err := strconv.ParseFloat(value, 64)
			if err != nil {
				return Config{}, errors.New("YANK_SYNC_" + name + " must be a number")
			}
			*target = number
		}
	}

	if proxies, ok := lookupEnv("YANK_SYNC_TRUSTED_PROXIES"); ok {
		cfg.TrustedProxies = nil
		if proxies != "" {
			for _, proxy := range strings.Split(proxies, ",") {
				cfg.TrustedProxies = append(cfg.TrustedProxies, strings.TrimSpace(proxy))
			}
		}
	}

	if origins, ok := lookupEnv("YANK_SYNC_WEB_ORIGINS"); ok {
		cfg.WebOrigins = nil
		if strings.TrimSpace(origins) != "" {
			for _, origin := range strings.Split(origins, ",") {
				cfg.WebOrigins = append(cfg.WebOrigins, strings.TrimSpace(origin))
			}
		}
	}

	if value, ok := lookupEnv("YANK_SYNC_OIDC_GATE_APPS"); ok {
		parsed, err := parseConfigBool(value)
		if err != nil {
			return Config{}, errors.New("YANK_SYNC_OIDC_GATE_APPS must be true or false")
		}
		cfg.OIDCGateApps = parsed
	}

	if allowed, ok := lookupEnv("YANK_SYNC_OIDC_ALLOWED"); ok {
		cfg.OIDCAllowed = nil
		if allowed != "" {
			for _, entry := range strings.Split(allowed, ",") {
				cfg.OIDCAllowed = append(cfg.OIDCAllowed, strings.TrimSpace(entry))
			}
		}
	}

	if relayTimeoutSeconds < 1 || relayTimeoutSeconds > maxRelayTimeoutSeconds {
		return Config{}, errors.New("relayTimeoutSeconds must be between 1 and 300")
	}
	cfg.RelayTimeout = time.Duration(relayTimeoutSeconds) * time.Second
	if err := cfg.Validate(); err != nil {
		return Config{}, err
	}
	return cfg, nil
}

func readConfigFile(path string, defaults Config, relayTimeoutSeconds int64) (Config, int64, error) {
	file, err := os.Open(path)
	if err != nil {
		return Config{}, 0, errors.New("cannot open YANK_SYNC_CONFIG")
	}
	defer file.Close()

	data, err := io.ReadAll(io.LimitReader(file, maxConfigBytes+1))
	if err != nil {
		return Config{}, 0, errors.New("cannot read YANK_SYNC_CONFIG")
	}
	if len(data) > maxConfigBytes {
		return Config{}, 0, errors.New("YANK_SYNC_CONFIG exceeds 64 KiB")
	}

	options := &struct {
		Config
		RelayTimeoutSeconds int64 `json:"relayTimeoutSeconds"`
	}{Config: defaults, RelayTimeoutSeconds: relayTimeoutSeconds}
	if err := json.Unmarshal(data, &options, json.RejectUnknownMembers(true)); err != nil || options == nil {
		return Config{}, 0, errors.New("YANK_SYNC_CONFIG must be a JSON object with known settings and valid types")
	}
	return options.Config, options.RelayTimeoutSeconds, nil
}

func (cfg Config) Validate() error {
	_, port, err := net.SplitHostPort(cfg.Addr)
	if err != nil {
		return errors.New("addr must be a host and numeric port")
	}
	if _, err := strconv.ParseUint(port, 10, 16); err != nil {
		return errors.New("addr must be a host and numeric port")
	}
	if strings.TrimSpace(cfg.DataDir) == "" {
		return errors.New("dataDir is required")
	}
	if len(cfg.EnrolToken) == 0 || len(cfg.EnrolToken) > maxEnrolTokenBytes ||
		strings.IndexFunc(cfg.EnrolToken, func(r rune) bool { return r < '!' || r > '~' }) >= 0 {
		return errors.New("enrolToken must contain 1 to 4096 visible ASCII characters without spaces")
	}
	if (cfg.TLSCertFile == "") != (cfg.TLSKeyFile == "") {
		return errors.New("tlsCertFile and tlsKeyFile must be set together")
	}
	if cfg.RelayURL != "" {
		relay, err := url.Parse(cfg.RelayURL)
		if err != nil || (relay.Scheme != "https" && relay.Scheme != "http") || relay.Hostname() == "" ||
			relay.User != nil || relay.ForceQuery || relay.RawQuery != "" || strings.Contains(cfg.RelayURL, "#") {
			return errors.New("relayURL must be an HTTP or HTTPS base URL without credentials, query or fragment")
		}
		if port := relay.Port(); port != "" {
			if number, err := strconv.ParseUint(port, 10, 16); err != nil || number == 0 {
				return errors.New("relayURL has an invalid port")
			}
		}
	}
	for name, value := range map[string]int64{
		"maxRecordBytes":    cfg.MaxRecordBytes,
		"maxFileBytes":      cfg.MaxFileBytes,
		"accountQuotaBytes": cfg.AccountQuotaBytes,
		"maxJSONBytes":      cfg.MaxJSONBytes,
		"pairingBytes":      cfg.PairingBytes,
	} {
		if value <= 0 || value == math.MaxInt64 {
			return errors.New(name + " must be positive and smaller than the maximum signed 64-bit integer")
		}
	}
	if cfg.MaxWaitSeconds < 0 || cfg.MaxWaitSeconds > maxLongPollSeconds {
		return errors.New("maxWaitSeconds must be between 0 and 300")
	}
	if cfg.MaxPageSize < 1 || cfg.PairingIDs < 1 || cfg.IPBurst < 1 || cfg.AccountBurst < 1 {
		return errors.New("maxPageSize, pairingIDs, ipBurst and accountBurst must be positive")
	}
	if !positiveFinite(cfg.IPRate) || !positiveFinite(cfg.AccountRate) {
		return errors.New("ipRate and accountRate must be finite positive numbers")
	}
	if cfg.RelayTimeout <= 0 || cfg.RelayTimeout > maxRelayTimeoutSeconds*time.Second {
		return errors.New("relay timeout must be greater than zero and at most 300 seconds")
	}
	for _, proxy := range cfg.TrustedProxies {
		if addr, err := netip.ParseAddr(proxy); err == nil && addr.Zone() == "" {
			continue
		}
		if _, err := netip.ParsePrefix(proxy); err != nil {
			return errors.New("trustedProxies must contain only IP addresses or CIDRs")
		}
	}
	seenOrigins := make(map[string]struct{}, len(cfg.WebOrigins))
	for _, rawOrigin := range cfg.WebOrigins {
		policy, err := parseWebOrigin(rawOrigin)
		if err != nil {
			return err
		}
		if _, dup := seenOrigins[policy.origin]; dup {
			return errors.New("webOrigins must not contain duplicate origins")
		}
		seenOrigins[policy.origin] = struct{}{}
	}
	if cfg.OIDCEnabled() {
		if len(cfg.WebOrigins) == 0 {
			return errors.New("webOrigins is required when OIDC is enabled")
		}
		issuer, err := url.Parse(cfg.OIDCIssuer)
		if err != nil || (issuer.Scheme != "https" && issuer.Scheme != "http") || issuer.Hostname() == "" ||
			issuer.User != nil || issuer.ForceQuery || issuer.RawQuery != "" || strings.Contains(cfg.OIDCIssuer, "#") {
			return errors.New("oidcIssuer must be an HTTPS or loopback HTTP URL without credentials, query or fragment")
		}
		if issuer.Scheme == "http" && !isLoopbackHost(issuer.Hostname()) {
			return errors.New("oidcIssuer must use HTTPS except on loopback addresses")
		}
		if port := issuer.Port(); port != "" {
			if number, err := strconv.ParseUint(port, 10, 16); err != nil || number == 0 {
				return errors.New("oidcIssuer has an invalid port")
			}
		}
		if strings.TrimSpace(cfg.OIDCClientID) == "" {
			return errors.New("oidcClientID is required when OIDC is enabled")
		}
		if _, _, err := parseOIDCAllowList(cfg.OIDCAllowed); err != nil {
			return err
		}
	}
	if cfg.OIDCGateApps && !cfg.OIDCEnabled() {
		return errors.New("oidcGateApps requires OIDC to be enabled")
	}
	if _, err := configuredPublicAddress(cfg); err != nil {
		return err
	}
	if _, err := cfg.webClientOrigin(); err != nil {
		return err
	}
	return validateInviteHeaders(cfg.InviteHeaders)
}

// webClientOrigin is the canonical origin of the configured web client, or "" when none is set.
func (cfg Config) webClientOrigin() (string, error) {
	if strings.TrimSpace(cfg.WebClientAddress) == "" {
		return "", nil
	}
	policy, err := parseWebOrigin(cfg.WebClientAddress)
	if err != nil {
		return "", errors.New("webClientAddress must be an HTTPS or loopback HTTP origin without path, credentials, query or fragment")
	}
	return policy.origin, nil
}

func parseConfigBool(value string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "1", "true":
		return true, nil
	case "0", "false":
		return false, nil
	default:
		return false, errors.New("invalid boolean")
	}
}

type webOriginPolicy struct {
	origin string
	rpID   string
}

func parseWebOrigin(raw string) (webOriginPolicy, error) {
	trimmed := strings.TrimSpace(raw)
	parsed, err := url.Parse(trimmed)
	if err != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") || parsed.Hostname() == "" ||
		parsed.User != nil || parsed.Path != "" || parsed.ForceQuery || parsed.RawQuery != "" || strings.Contains(trimmed, "#") {
		return webOriginPolicy{}, errors.New("webOrigins entries must be HTTPS or loopback HTTP origins without path, credentials, query or fragment")
	}
	host := strings.ToLower(parsed.Hostname())
	if parsed.Scheme == "http" && !isLoopbackHost(host) {
		return webOriginPolicy{}, errors.New("webOrigins entries must use HTTPS except on loopback addresses")
	}
	port := parsed.Port()
	if port != "" {
		if number, err := strconv.ParseUint(port, 10, 16); err != nil || number == 0 {
			return webOriginPolicy{}, errors.New("webOrigins entry has an invalid port")
		}
	}
	canonicalPort := port
	if (parsed.Scheme == "https" && canonicalPort == "443") || (parsed.Scheme == "http" && canonicalPort == "80") {
		canonicalPort = ""
	}
	originHost := host
	if strings.Contains(host, ":") {
		originHost = "[" + host + "]"
	}
	if canonicalPort != "" {
		originHost += ":" + canonicalPort
	}
	return webOriginPolicy{
		origin: parsed.Scheme + "://" + originHost,
		rpID:   host,
	}, nil
}

func (cfg Config) OIDCEnabled() bool {
	return cfg.OIDCIssuer != "" || cfg.OIDCClientID != "" || len(cfg.OIDCAllowed) > 0
}

func isLoopbackHost(host string) bool {
	trimmed := strings.ToLower(strings.TrimPrefix(strings.TrimSuffix(host, "]"), "["))
	return trimmed == "localhost" || trimmed == "127.0.0.1" || trimmed == "::1"
}

func normalizeHostName(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	host := trimmed
	if h, _, err := net.SplitHostPort(trimmed); err == nil {
		host = h
	} else if strings.HasPrefix(trimmed, "[") && strings.HasSuffix(trimmed, "]") {
		host = strings.TrimSuffix(strings.TrimPrefix(trimmed, "["), "]")
	}
	return strings.ToLower(strings.TrimRight(host, "."))
}

func hostCoveredByRPID(apiHost, rpID string) bool {
	api := normalizeHostName(apiHost)
	rp := normalizeHostName(rpID)
	if api == "" || rp == "" {
		return false
	}
	return api == rp || strings.HasSuffix(api, "."+rp)
}

func positiveFinite(value float64) bool {
	return value > 0 && !math.IsInf(value, 1)
}
