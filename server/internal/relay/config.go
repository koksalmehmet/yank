// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package relay

import (
	"fmt"
	"net/netip"
	"os"
	"strconv"
	"strings"
)

type Config struct {
	ListenAddr string
	dataDir    string
	teamID     string
	keyID      string
	topic      string
	keyPath    string
	proxies    []netip.Prefix
	limits     limits
}

func LoadConfig() (Config, error) {
	var config Config
	for _, setting := range []struct {
		name  string
		value *string
	}{
		{"YANK_RELAY_LISTEN_ADDR", &config.ListenAddr},
		{"YANK_RELAY_DATA_DIR", &config.dataDir},
		{"YANK_RELAY_APNS_TEAM_ID", &config.teamID},
		{"YANK_RELAY_APNS_KEY_ID", &config.keyID},
		{"YANK_RELAY_APNS_TOPIC", &config.topic},
		{"YANK_RELAY_APNS_KEY_FILE", &config.keyPath},
	} {
		*setting.value = os.Getenv(setting.name)
		if strings.TrimSpace(*setting.value) == "" {
			return Config{}, fmt.Errorf("%s is required", setting.name)
		}
	}
	for _, setting := range []struct {
		name         string
		value        *int
		defaultLimit int
	}{
		{"YANK_RELAY_CLIP_PER_HOUR", &config.limits.clip, 60},
		{"YANK_RELAY_WAKE_PER_HOUR", &config.limits.wake, 3},
		{"YANK_RELAY_ADDRESS_PER_HOUR", &config.limits.address, 300},
		{"YANK_RELAY_GLOBAL_PER_HOUR", &config.limits.global, 10000},
	} {
		*setting.value = setting.defaultLimit
		if raw, exists := os.LookupEnv(setting.name); exists {
			value, err := strconv.Atoi(raw)
			if err != nil || value < 1 {
				return Config{}, fmt.Errorf("%s must be a positive integer", setting.name)
			}
			*setting.value = value
		}
	}
	const proxySetting = "YANK_RELAY_TRUSTED_PROXIES"
	if raw := strings.TrimSpace(os.Getenv(proxySetting)); raw != "" {
		for proxy := range strings.SplitSeq(raw, ",") {
			proxy = strings.TrimSpace(proxy)
			if addr, err := netip.ParseAddr(proxy); err == nil && addr.Zone() == "" {
				addr = addr.Unmap()
				config.proxies = append(config.proxies, netip.PrefixFrom(addr, addr.BitLen()))
				continue
			}
			prefix, err := netip.ParsePrefix(proxy)
			if err != nil || prefix.Addr().Is4In6() {
				return Config{}, fmt.Errorf("%s must contain IP addresses or CIDR ranges", proxySetting)
			}
			config.proxies = append(config.proxies, prefix.Masked())
		}
	}
	return config, nil
}
