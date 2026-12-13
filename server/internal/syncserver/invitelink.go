// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package syncserver

import (
	json "encoding/json/v2"
	"net/url"
	"strings"
)

const inviteLinkVersion = 1

// inviteLinkPayload is the JSON object the link carries after the #.
type inviteLinkPayload struct {
	Version int               `json:"v"`
	Token   string            `json:"t"`
	Network string            `json:"n,omitempty"`
	Web     string            `json:"w,omitempty"`
	Headers map[string]string `json:"h,omitempty"`
}

func encodeInviteLink(address string, payload inviteLinkPayload) (string, error) {
	payload.Version = inviteLinkVersion
	data, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	return shortServerAddress(address) + "/invite#" + binaryEncoding.EncodeToString(data), nil
}

// shortServerAddress drops the port from a canonical server address when it is the scheme's default.
func shortServerAddress(address string) string {
	parsed, err := url.Parse(address)
	if err != nil {
		return address
	}
	port := parsed.Port()
	if (parsed.Scheme == "https" && port == "443") || (parsed.Scheme == "http" && port == "80") {
		host := parsed.Hostname()
		if strings.Contains(host, ":") {
			host = "[" + host + "]"
		}
		return parsed.Scheme + "://" + host
	}
	return address
}
