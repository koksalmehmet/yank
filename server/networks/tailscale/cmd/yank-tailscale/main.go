// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	"github.com/koksalmehmet/yank/server/internal/mesh"
	"github.com/koksalmehmet/yank/server/networks/tailscale"
)

func main() { mesh.Main(tailscale.Provider) }
