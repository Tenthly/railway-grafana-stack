#!/usr/bin/env bash
# Usage: usage-reporting-off.sh [repo root]. Needs docker with the compose plugin, curl, jq, and openssl.
set -euo pipefail

root=$(cd "${1:-$(dirname "$0")/..}" && pwd)
project="usage-reporting-off-$$"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/usage-reporting-off.XXXXXX")
override="$tmp/override.yml"
password=$(openssl rand -hex 16)
failures=0

compose() {
	GF_SECURITY_ADMIN_PASSWORD=$password docker compose --project-directory "$root" \
		--env-file /dev/null -p "$project" -f "$root/docker-compose.yml" -f "$override" "$@"
}

cleanup() {
	compose down -v --rmi local >/dev/null 2>&1 || true
	rm -rf "$tmp"
}
trap cleanup EXIT

fail() {
	echo "FAIL: $1" >&2
	failures=$((failures + 1))
}

wait_ready() {
	for _ in $(seq 90); do
		if curl -fsS -o /dev/null "$1" 2>/dev/null; then return 0; fi
		sleep 2
	done
	return 1
}

# The value of reporting_enabled directly under the top-level block $1.
yaml_reporting() {
	awk -v block="$1:" '
		/^[^ ]/ { on = ($1 == block) }
		on && $1 == "reporting_enabled:" { value = $2 }
		END { print value }'
}

grafana_reporting() {
	printf 'user = "admin:%s"\n' "$password" |
		curl -fsS -K - "$1/api/admin/settings" | jq -r '.analytics.reporting_enabled'
}
loki_reporting() { curl -fsS "$1/config" | yaml_reporting analytics; }
tempo_reporting() { curl -fsS "$1/status/config" | yaml_reporting usage_report; }

cat >"$override" <<'YAML'
services:
  grafana:
    ports: !override
      - "127.0.0.1::3000"
    environment:
      GF_INSTALL_PLUGINS: ""
  loki:
    ports: !override
      - "127.0.0.1::3100"
  tempo:
    ports: !override
      - "127.0.0.1::3200"
YAML

if ! compose up -d --build grafana loki tempo >"$tmp/up.log" 2>&1; then
	tail -n 20 "$tmp/up.log" >&2
	echo "FAIL: docker compose up failed" >&2
	exit 1
fi

for entry in grafana:3000:/api/health loki:3100:/ready tempo:3200:/ready; do
	IFS=: read -r service port path <<<"$entry"
	url="http://$(compose port "$service" "$port")"
	if ! wait_ready "$url$path"; then
		compose logs --tail 10 "$service" >&2 || true
		fail "$service did not become ready"
		continue
	fi
	value=$("${service}_reporting" "$url") || value="unreadable"
	if [ "$value" = false ]; then
		echo "PASS: $service is ready and its running configuration has reporting_enabled false"
	else
		fail "$service is ready but its running configuration has reporting_enabled ${value:-missing}"
	fi
done

if [ "$failures" -gt 0 ]; then
	echo "checks failed: $failures" >&2
	exit 1
fi
