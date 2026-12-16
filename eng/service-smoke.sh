#!/usr/bin/env bash
# Smoke test of "install" as a systemd user unit (#29), for a throwaway machine such as a CI runner: it installs,
# kills and uninstalls a unit in the current user's systemd user manager. Needs a running user manager
# (on a GitHub runner: sudo loginctl enable-linger "$USER", then XDG_RUNTIME_DIR=/run/user/$(id -u)).
#
# The proxy is pointed at a relay that doesn't exist: it listens without contacting the relay until a client
# connects, which is enough to test installing, restarting and removing.
set -euo pipefail

name=hccp-smoke
port=47123
cert_port=47124
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
bin="$work/bin/HybridConnectionClientProxy"
unit="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$name.service"

step() { echo; echo "== $*"; }
fail() { echo "FAILED: $*" >&2; systemctl --user status "$name" --no-pager || true; journalctl --user -u "$name" -n 50 --no-pager || true; exit 1; }
main_pid() { systemctl --user show "$name" --property=MainPID --value; }
restarts() { systemctl --user show "$name" --property=NRestarts --value; }

step "Publish (framework-dependent single file, as released)"
dotnet publish "$root/HybridConnectionClientProxy/HybridConnectionClientProxy.csproj" --configuration Release \
	--runtime linux-x64 -p:SelfContained=false -p:PublishSingleFile=true --output "$work/bin" --verbosity quiet

mkdir "$work/config"
settings="$work/config/appsettings.$(hostname).json"

# Entra ID sign-in with a certificate (#32), on a second proxy with settings of its own: a PEM file, mode 0600,
# expiring within 30 days so the service warns. The service loads it at start, or fails with exit 2.
step "Certificate PEM file, expiring in 20 days"
pem="$work/config/hccp-smoke.pem"
openssl req -x509 -newkey rsa:2048 -nodes -days 20 -subj /CN=hccp-smoke -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
cat "$work/cert.pem" "$work/key.pem" > "$pem"
rm "$work/key.pem"
chmod 600 "$pem"

cat > "$settings" <<EOF
{ "AppSettings": { "Proxies": [
  { "Name": "smoke", "ListenPort": $port,
    "HybridConnectionString": "Endpoint=sb://example.invalid/;SharedAccessKeyName=my-rule;SharedAccessKey=ZHVtbXk=;EntityPath=e" },
  { "Name": "cert", "ListenPort": $cert_port,
    "HybridConnectionString": "Endpoint=sb://example.invalid/;EntityPath=e2",
    "EntraId": { "Method": "Certificate", "TenantId": "00000000-0000-0000-0000-00000000000a",
      "ClientId": "00000000-0000-0000-0000-000000000001", "CertificatePath": "$pem" } } ] } }
EOF

step "install"
"$bin" install --name "$name" --config "$work/config" > "$work/install.txt" || fail "install exited $?"
cat "$work/install.txt"
grep -q 'expires on' "$work/install.txt" || fail "install didn't warn of the certificate's expiry"
if grep -q 'chmod 600' "$work/install.txt"; then fail "install warned about a key file with mode 0600"; fi
[[ -f "$unit" ]] || fail "no unit file at $unit"
grep -q '^Type=notify$' "$unit" || fail "unit isn't Type=notify"
systemctl --user is-active --quiet "$name" || fail "not active after install"
ss -ltn | grep -q ":$port " || fail "not listening on $port"
ss -ltn | grep -q ":$cert_port " || fail "not listening on $cert_port (the certificate proxy)"
journalctl --user -u "$name" -n 50 --no-pager | grep -q "certificate .* expires on" || fail "no certificate expiry warning in the journal"

step "status"
"$bin" status --name "$name" | tee "$work/status.txt"
grep -q 'ActiveState: active' "$work/status.txt" || fail "status doesn't say active"

step "install again (idempotent), with the key file readable by others"
chmod 644 "$pem"
"$bin" install --name "$name" --config "$work/config" > "$work/install.txt" || fail "second install exited $?"
cat "$work/install.txt"
grep -q 'chmod 600' "$work/install.txt" || fail "install didn't warn about a key file others can read"
chmod 600 "$pem"
[[ "$(systemctl --user list-unit-files "$name.service" --no-legend | wc -l)" == 1 ]] || fail "more than one unit"

step "kill -9: restarts after about 15 s"
before="$(main_pid)"
kill -9 "$before"
sleep 22
systemctl --user is-active --quiet "$name" || fail "not active again after a crash"
after="$(main_pid)"
[[ "$after" != "$before" && "$after" != 0 ]] || fail "same or no process after a crash ($before, $after)"
(( $(restarts) >= 1 )) || fail "NRestarts didn't count the restart"
echo "restarted: $before -> $after"

step "configuration error: fails and stays failed (RestartPreventExitStatus=2)"
echo '{ "AppSettings": { "Proxies": [] } }' > "$settings"
systemctl --user restart "$name" && fail "restart with a broken configuration succeeded"
count="$(restarts)"
sleep 20
[[ "$(systemctl --user is-active "$name" || true)" == failed ]] || fail "not failed with a broken configuration"
[[ "$(restarts)" == "$count" ]] || fail "restarted a configuration error ($count -> $(restarts))"
[[ "$(systemctl --user show "$name" --property=ExecMainStatus --value)" == 2 ]] || fail "exit status wasn't 2"

step "install refuses an invalid Serilog section"
echo '{ "Serilog": { "WriteTo": [ {}, {}, { "Args": { "path": "/tmp/x-.log" } } ] }, "AppSettings": { "Proxies": [ { "ListenPort": 1, "HybridConnectionString": "Endpoint=sb://example.invalid/;SharedAccessKeyName=r;SharedAccessKey=ZHVtbXk=;EntityPath=e" } ] } }' > "$settings"
if "$bin" install --name "$name" --config "$work/config"; then fail "install accepted an invalid Serilog section"; else code=$?; fi
[[ "$code" == 2 ]] || fail "install with an invalid Serilog section exited $code, not 2"
echo '{ "AppSettings": { "Proxies": [] } }' > "$settings"

step "install refuses a configuration that can't start"
if "$bin" install --name "$name" --config "$work/config"; then fail "install accepted an empty configuration"; else code=$?; fi
[[ "$code" == 2 ]] || fail "install with a broken configuration exited $code, not 2"

step "uninstall"
"$bin" uninstall --name "$name" || fail "uninstall exited $?"
[[ ! -f "$unit" ]] || fail "unit file still there"
"$bin" status --name "$name" | grep -q 'not installed' || fail "status doesn't say not installed"
"$bin" uninstall --name "$name" || fail "second uninstall exited $?"

rm -rf "$work"
echo
echo "Service smoke test passed."
