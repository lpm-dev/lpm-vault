#!/bin/bash
set -euo pipefail

SIGN_HELPERS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
VAULT_ROOT="$(cd "$SIGN_HELPERS_DIR/.." && pwd -P)"

sign_helpers() {
	local app="$1" identity="$2" timestamp="$3"
	local agent_profile="${4:-}"
	local agent_app="$app/Contents/Library/LoginItems/LPM Vault Agent.app"
	local relay_xpc="$agent_app/Contents/XPCServices/LPM Vault Relay.xpc"

	[ -d "$agent_app" ] || { echo "Missing embedded helper app: $agent_app" >&2; return 1; }
	[ -d "$relay_xpc" ] || { echo "Missing embedded relay XPC service: $relay_xpc" >&2; return 1; }

	if [ "$identity" != "-" ]; then
		[ -n "$agent_profile" ] && [ -f "$agent_profile" ] || {
			echo "Missing Agent provisioning profile for Developer ID signing: $agent_profile" >&2
			return 1
		}
		cp "$agent_profile" "$agent_app/Contents/embedded.provisionprofile"
	elif [ -n "$agent_profile" ]; then
		[ -f "$agent_profile" ] || { echo "Missing Agent provisioning profile: $agent_profile" >&2; return 1; }
		cp "$agent_profile" "$agent_app/Contents/embedded.provisionprofile"
	fi

	bash "$SIGN_HELPERS_DIR/with-apple-service-retry.sh" codesign --force --options runtime "$timestamp" \
		--entitlements "$VAULT_ROOT/LPMVaultRelay.entitlements" \
		--sign "$identity" "$relay_xpc"

	bash "$SIGN_HELPERS_DIR/with-apple-service-retry.sh" codesign --force --options runtime "$timestamp" \
		--entitlements "$VAULT_ROOT/LPMVaultAgent.entitlements" \
		--sign "$identity" "$agent_app"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	sign_helpers "$@"
fi
