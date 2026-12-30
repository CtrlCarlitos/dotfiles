#!/usr/bin/env bash
# remote_tunnel contract (#541): scripts/remote_tunnel.py, the ingress adapter
# both `dot remote` twins call. Executed, not grepped:
#   check    an entry is declared public or Access-protected, never neither or
#            both; an access table needs team and aud, each a value that
#            renders as a bare YAML scalar
#   access-check  (#420) each Access-protected entry's rule in a config.yml
#            makes cloudflared require its token (required, teamName,
#            audTag); a missing rule or another team's FAILs naming the entry
#   add      writes one entry into a scratch chezmoi.toml; a second identical
#            add changes nothing (exit 3, file byte-identical); a different one
#            is refused; --public or the Access flags are required; the origin
#            must be on 127.0.0.1; a public origin must be http(s), must
#            answer (or --origin-down) and must not send X-Requires-Access: 1,
#            and check FAILs one that does; the result survives `chezmoi init`'s own
#            emitter (emit-toml-table) unchanged
#   remove   deletes only the record that points at this tunnel through a fake
#            Cloudflare API (token from a fake cert.pem), then the entry; a
#            refused delete still removes the entry and exits 1 naming the
#            dashboard step; a second remove is a no-op
#   secrets  no output carries the API token
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo_root/tests/lib.sh"

python="$(command -v python3 || command -v python || true)"
[ -n "$python" ] || skip "python3 not installed"
"$python" -c 'import tomllib' 2>/dev/null || skip "python 3.11+ (tomllib) not installed"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/remote-tunnel-XXXXXX")"
server_pid=''
origin_pids=''
# shellcheck disable=SC2086  # origin_pids is a word list
trap '[ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null; [ -z "$origin_pids" ] || kill $origin_pids 2>/dev/null; rm -rf "$scratch"' EXIT
if command -v cygpath >/dev/null 2>&1; then scratch="$(cygpath -m "$scratch")"; fi
helper="$repo_root/scripts/remote_tunnel.py"
tunnel_id='6ff42ae2-765d-4adf-8684-a115a1b92d95'
token='tok-SECRET-DO-NOT-PRINT-0123456789'
# Never the operator's cert.pem or the real API, even before the fake one starts.
export RA_CF_CERT="$scratch/no-cert.pem" RA_CF_API_BASE="http://127.0.0.1:9"

# effective JSON = the scratch TOML's [data.remote_access], as `chezmoi data` would give it
effective() {
    "$python" -c 'import json,sys,tomllib; print(json.dumps(tomllib.load(open(sys.argv[1],"rb")).get("data",{}).get("remote_access",{})))' "$1"
}
run() { # run CONFIG ARGS... -> stdout+stderr in $out, exit in $rc
    rc=0
    out="$(effective "$1" | "$python" "$helper" "${@:2}" 2>&1)" || rc=$?
}
expect_rc() { [ "$rc" -eq "$1" ] && pass || fail "$2: expected exit $1, got $rc (out: $out)"; }
expect_out() { grep -Fq -- "$1" <<<"$out" && pass || fail "$2: missing '$1' (out: $out)"; }

# Fake loopback origins for the public check: one open, one that asks for
# Cloudflare Access (X-Requires-Access: 1, also on its 404), and a port where
# nothing listens.
cat >"$scratch/origin.py" <<'EOF'
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
wants_access = sys.argv[1] == "access"
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200 if self.path == "/" else 404)
        if wants_access: self.send_header("X-Requires-Access", "1")
        self.send_header("Content-Length", "0"); self.end_headers()
s = HTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
EOF
start_origin() { # start_origin KIND; not in $(...): the pid must reach the trap
    "$python" "$scratch/origin.py" "$1" >"$scratch/origin-$1.port" 2>/dev/null &
    origin_pids="$origin_pids $!"
    for _ in $(seq 1 50); do [ -s "$scratch/origin-$1.port" ] && break; sleep 0.1; done
}
start_origin open
start_origin access
open_url="http://127.0.0.1:$(tr -d '\r\n' <"$scratch/origin-open.port")"
access_url="http://127.0.0.1:$(tr -d '\r\n' <"$scratch/origin-access.port")"
down_url="http://127.0.0.1:$("$python" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"

cfg="$scratch/chezmoi.toml"
cat >"$cfg" <<EOF
[data]
  name = "fixture"

[data.remote_access]
  enabled = true

[data.remote_access.tunnel]
  id = "$tunnel_id"

[data.remote_access.tunnel.ingress.agent]
  hostname = "agent.example.com"
  service  = "http://127.0.0.1:4096"

[data.remote_access.tunnel.ingress.agent.access]
  team = "example-team"
  aud  = "aud-0000"
EOF

# --- check -----------------------------------------------------------------------
run "$cfg" check
expect_rc 0 "check: an Access-declared entry passes"
expect_out 'OK	agent (agent.example.com): Access-protected (team example-team)' "check: Access names its team"
printf '%s' '{"tunnel":{"ingress":{"a":{"hostname":"a.example.com","access":{"team":"t: x","aud":"a"}}}}}' >"$scratch/malformed.json"
rc=0; out="$("$python" "$helper" check <"$scratch/malformed.json" 2>&1)" || rc=$?
expect_rc 1 "check: a team that would change config.yml's shape is a FAIL"
expect_out 'access team is not a valid value' "check: names the malformed field"

# --- access-check (#420) -----------------------------------------------------------
access_json='{"tunnel":{"ingress":{"agent":{"hostname":"agent.example.com","service":"http://127.0.0.1:4096","access":{"team":"example-team","aud":"aud-0000"}},"site":{"hostname":"site.example.com","service":"http://127.0.0.1:8100","public":true}}}}'
rule() { # rule TEAM AUD -> a config.yml in render's shape; TEAM empty drops the access block
    printf 'tunnel: %s\ncredentials-file: x.json\n\ningress:\n' "$tunnel_id"
    printf '  - hostname: agent.example.com\n    service: http://127.0.0.1:4096\n'
    [ -z "$1" ] || printf '    originRequest:\n      access:\n        required: true\n        teamName: %s\n        audTag:\n          - %s\n' "$1" "$2"
    printf '  - hostname: site.example.com\n    service: http://127.0.0.1:8100\n  - service: http_status:404\n'
}
access_check() { rc=0; out="$(printf '%s' "$access_json" | "$python" "$helper" access-check --config-file "$scratch/rule.yml" 2>&1)" || rc=$?; }
rule example-team aud-0000 >"$scratch/rule.yml"; access_check
expect_rc 0 "access-check: the rendered rule passes"
expect_out 'OK	tunnel validate: access - agent (agent.example.com): cloudflared requires its Access token' "access-check: names the enforced entry"
grep -Fq 'site.example.com' <<<"$out" && fail "access-check: a public entry is not its business ($out)" || pass
rule '' '' >"$scratch/rule.yml"; access_check
expect_rc 1 "access-check: an Access entry without the rule is a FAIL"
expect_out 'FAIL	tunnel validate: access - agent (agent.example.com) is Access-protected, but its rule does not make cloudflared require the Access token' "access-check: names the open entry"
rule other-team aud-0000 >"$scratch/rule.yml"; access_check
expect_rc 1 "access-check: another team's rule is a FAIL"
rule example-team aud-9999 >"$scratch/rule.yml"; access_check
expect_rc 1 "access-check: another application's audience tag is a FAIL"
expect_out "the rule's team or audience tag differs from its access table" "access-check: names the mismatch"
rule example-team aud-0000 | sed 's/required: true/required: false/' >"$scratch/rule.yml"; access_check
expect_rc 1 "access-check: required: false is a FAIL"
rc=0; out="$(printf '%s' "$access_json" | "$python" "$helper" access-check --config-file "$scratch/absent.yml" 2>&1)" || rc=$?
expect_rc 1 "access-check: an unreadable config is a FAIL"
rc=0; out="$(printf '%s' '{"tunnel":{"ingress":{"s":{"hostname":"s.example.com","public":true}}}}' | "$python" "$helper" access-check --config-file "$scratch/absent.yml" 2>&1)" || rc=$?
expect_rc 0 "access-check: nothing Access-protected, nothing to read"
rc=0; out="$(printf '%s' '{"tunnel":{"ingress":{"ssh":{"hostname":"ssh.example.com","service":"ssh://127.0.0.1:22","access":{"team":"t","aud":"a"}}}}}' | "$python" "$helper" access-check --config-file "$scratch/absent.yml" 2>&1)" || rc=$?
expect_rc 0 "access-check: an Access-protected ssh entry needs no rule"
expect_out "WARN	tunnel validate: access - ssh (ssh.example.com): not a website, so cloudflared does not check its Access token" "access-check: names the edge-only guard"
printf '%s' '{"tunnel":{"ingress":{"a":{"hostname":"a.example.com","service":"http://127.0.0.1:1"}}}}' >"$scratch/neither.json"
rc=0; out="$("$python" "$helper" check <"$scratch/neither.json" 2>&1)" || rc=$?
expect_rc 1 "check: neither public nor Access is a FAIL"
expect_out 'FAIL	a (a.example.com): neither declared public nor Access-protected' "check: names the neither case"
printf '%s' '{"tunnel":{"ingress":{"a":{"hostname":"a.example.com","public":true,"access":{"team":"t","aud":"x"}}}}}' >"$scratch/both.json"
rc=0; out="$("$python" "$helper" check <"$scratch/both.json" 2>&1)" || rc=$?
expect_rc 1 "check: both public and Access is a FAIL"
printf '%s' '{"tunnel":{"ingress":{"a":{"hostname":"a.example.com","access":{"team":"t"}}}}}' >"$scratch/incomplete.json"
rc=0; out="$("$python" "$helper" check <"$scratch/incomplete.json" 2>&1)" || rc=$?
expect_rc 1 "check: an access table without aud is a FAIL"
expect_out 'missing aud' "check: names the missing Access field"
printf '{"tunnel":{"ingress":{"p":{"hostname":"p.example.com","service":"%s","public":true}}}}' "$access_url" >"$scratch/wants.json"
rc=0; out="$("$python" "$helper" check <"$scratch/wants.json" 2>&1)" || rc=$?
expect_rc 1 "check: a public entry whose origin asks for Access is a FAIL"
expect_out 'X-Requires-Access' "check: names the header"
printf '{"tunnel":{"ingress":{"p":{"hostname":"p.example.com","service":"%s","public":true}}}}' "$open_url" >"$scratch/open.json"
rc=0; out="$("$python" "$helper" check <"$scratch/open.json" 2>&1)" || rc=$?
expect_rc 0 "check: a public entry with an open origin passes"
printf '{"tunnel":{"ingress":{"p":{"hostname":"p.example.com","service":"%s","public":true}}}}' "$down_url" >"$scratch/down.json"
rc=0; out="$("$python" "$helper" check <"$scratch/down.json" 2>&1)" || rc=$?
expect_rc 0 "check: a public entry whose origin is down only warns"
expect_out 'WARN' "check: the down origin is a WARN"

# --- add ---------------------------------------------------------------------------
before="$(cat "$cfg")"
run "$cfg" add preview --hostname preview.example.com --service http://127.0.0.1:8100 --config "$cfg"
expect_rc 1 "add: without --public or Access flags is refused"
expect_out 'never neither' "add: the refusal names the rule"
[ "$(cat "$cfg")" = "$before" ] && pass || fail "add: a refused add must not touch chezmoi.toml"
run "$cfg" add preview --hostname preview.example.com --service http://192.168.1.5:8100 --public --config "$cfg"
expect_rc 1 "add: a non-loopback origin is refused"
run "$cfg" add 'bad name' --hostname preview.example.com --service "$open_url" --public --config "$cfg"
expect_rc 1 "add: an invalid name is refused"
run "$cfg" add preview --hostname agent.example.com --service "$open_url" --public --config "$cfg"
expect_rc 1 "add: a hostname already declared under another name is refused"

# The origin check: a public entry must not front an app that wants Access.
run "$cfg" add preview --hostname preview.example.com --service "$access_url" --public --config "$cfg"
expect_rc 1 "add: a public entry whose origin sends X-Requires-Access is refused"
expect_out 'X-Requires-Access' "add: the refusal names the header"
run "$cfg" add preview --hostname preview.example.com --service "$down_url" --public --config "$cfg"
expect_rc 1 "add: a public entry whose origin does not answer is refused"
expect_out '--origin-down' "add: the refusal names the override"
run "$cfg" add preview --hostname preview.example.com --service ssh://127.0.0.1:22 --public --config "$cfg"
expect_rc 1 "add: a public entry must be a web origin"
[ "$(cat "$cfg")" = "$before" ] && pass || fail "add: refused origin checks must not touch chezmoi.toml"
cp "$cfg" "$scratch/later.toml"
run "$scratch/later.toml" add later --hostname later.example.com --service "$down_url" --public --origin-down --config "$scratch/later.toml"
expect_rc 0 "add: --origin-down writes a public entry whose origin is not running yet"
expect_out 'WARN' "add: --origin-down still warns"

run "$cfg" add preview --hostname preview.example.com --service "$open_url" --public --config "$cfg"
expect_rc 0 "add: a public entry is written"
"$python" -c '
import sys, tomllib
d = tomllib.load(open(sys.argv[1], "rb"))["data"]
e = d["remote_access"]["tunnel"]["ingress"]["preview"]
assert e == {"hostname": "preview.example.com", "service": sys.argv[2], "public": True}, e
assert d["remote_access"]["tunnel"]["ingress"]["agent"]["access"]["aud"] == "aud-0000"
assert d["name"] == "fixture"
' "$cfg" "$open_url" && pass || fail "add: the entry and every other value must parse as expected"
ls "$scratch"/chezmoi.toml.remote-backup-* >/dev/null 2>&1 && pass || fail "add: a backup of chezmoi.toml must be kept"

after_first="$(cat "$cfg")"
run "$cfg" add preview --hostname preview.example.com --service "$open_url" --public --config "$cfg"
expect_rc 3 "add: a second identical add changes nothing"
[ "$(cat "$cfg")" = "$after_first" ] && pass || fail "add: a second identical add must leave chezmoi.toml byte-identical"
run "$cfg" add preview --hostname preview.example.com --service http://127.0.0.1:8101 --public --config "$cfg"
expect_rc 1 "add: the same name with other settings is refused"
expect_out 'dot remote tunnel remove preview' "add: the refusal names the remove command"

before="$(cat "$cfg")"
run "$cfg" add staff --hostname staff.example.com --service https://127.0.0.1:8443 --access-team 'T1.example' --access-aud a1 --config "$cfg"
expect_rc 1 "add: a team that is not a team name is refused"
expect_out 'before .cloudflareaccess.com' "add: the refusal says what a team name is"
run "$cfg" add staff --hostname staff.example.com --service https://127.0.0.1:8443 --access-team t1 --access-aud 'a1 #x' --config "$cfg"
expect_rc 1 "add: an audience tag that is not one is refused"
[ "$(cat "$cfg")" = "$before" ] && pass || fail "add: a refused Access add must not touch chezmoi.toml"
run "$cfg" add staff --hostname staff.example.com --service https://127.0.0.1:8443 --access-team t1 --access-aud a1 --config "$cfg"
expect_rc 0 "add: an Access-protected entry is written"
run "$cfg" check
expect_rc 0 "check: the added entries pass the rule"

# The effective data must match the local file; a config from elsewhere is refused.
rc=0
out="$(printf '{"tunnel":{"id":"other"}}' | "$python" "$helper" add x --hostname x.example.com --service http://127.0.0.1:1 --public --config "$cfg" 2>&1)" || rc=$?
expect_rc 1 "add: effective data that differs from chezmoi.toml is refused"

# `chezmoi init` writes [data.remote_access] back through emit-toml-table: the
# new keys (public, the access table) must come back unchanged.
if command -v chezmoi >/dev/null 2>&1; then
    tmpl="$scratch/emit.tmpl"
    # Both defines open the file, before its first non-define block.
    { awk '/^\{\{\/\* Detect environment \*\/\}\}/{exit} {print}' "$repo_root/.chezmoi.toml.tmpl"
      printf '%s\n' '{{- template "emit-toml-table" (dict "path" "data.remote_access" "table" .remote_access "depth" 0 "aot" false) }}'
    } >"$tmpl"
    if grep -q 'define "toml-value"' "$tmpl"; then
        : >"$scratch/empty.toml"
        emitted="$(chezmoi execute-template --config "$scratch/empty.toml" --override-data "$(effective "$cfg" | "$python" -c 'import json,sys; print(json.dumps({"remote_access": json.load(sys.stdin)}))')" <"$tmpl" 2>&1)" || emitted=""
        printf '[data]\n%s\n' "$emitted" >"$scratch/emitted.toml"
        "$python" -c '
import sys, tomllib
a = tomllib.load(open(sys.argv[1], "rb"))["data"]["remote_access"]
b = tomllib.load(open(sys.argv[2], "rb"))["data"]["remote_access"]
assert a == b, (a, b)
' "$cfg" "$scratch/emitted.toml" && pass || fail "init round-trip: emit-toml-table must keep public and the access table (got: $emitted)"
    else
        skip_part "init round-trip: toml-value template not found"
    fi
else
    skip_part "init round-trip: chezmoi not installed"
fi

# --- remove, against a fake Cloudflare API -------------------------------------------
cat >"$scratch/fake_api.py" <<'EOF'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
log, mode_file, token, tunnel = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
records = {"r-ours": {"id": "r-ours", "type": "CNAME", "name": "preview.example.com", "content": tunnel + ".cfargotunnel.com"},
           "r-other": {"id": "r-other", "type": "A", "name": "other.example.com", "content": "192.0.2.1"}}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, body):
        data = json.dumps(body).encode(); self.send_response(code)
        self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(data)))
        self.end_headers(); self.wfile.write(data)
    def handle_one(self):
        with open(log, "a") as f: f.write(f"{self.command} {self.path}\n")
        if self.headers.get("Authorization") != "Bearer " + token: return self.reply(401, {})
        mode = open(mode_file).read().strip()
        if self.command == "GET" and self.path.startswith("/zones/zone-1/dns_records?"):
            name = self.path.split("name=", 1)[1].split("&")[0]
            return self.reply(200, {"result": [r for r in records.values() if r["name"] == name]})
        if self.command == "DELETE" and self.path.startswith("/zones/zone-1/dns_records/"):
            if mode == "forbid-delete": return self.reply(403, {})
            records.pop(self.path.rsplit("/", 1)[1], None); return self.reply(200, {"result": {}})
        self.reply(404, {})
    do_GET = do_DELETE = handle_one
s = HTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
EOF
printf 'normal\n' >"$scratch/mode"
: >"$scratch/api.log"
"$python" "$scratch/fake_api.py" "$scratch/api.log" "$scratch/mode" "$token" "$tunnel_id" >"$scratch/port" &
server_pid=$!
for _ in $(seq 1 50); do [ -s "$scratch/port" ] && break; sleep 0.1; done
port="$(tr -d '\r\n' <"$scratch/port")"
[ -n "$port" ] || { fail "fake API did not start"; finish; }
export RA_CF_API_BASE="http://127.0.0.1:$port"
blob="$("$python" -c 'import base64,json,sys; print(base64.b64encode(json.dumps({"zoneID":"zone-1","accountID":"acct","apiToken":sys.argv[1]}).encode()).decode())' "$token")"
printf -- '-----BEGIN ARGO TUNNEL TOKEN-----\n%s\n-----END ARGO TUNNEL TOKEN-----\n' "$blob" >"$scratch/cert.pem"
export RA_CF_CERT="$scratch/cert.pem"

run "$cfg" dns-check preview
expect_rc 0 "dns-check: the tunnel's record is found"
run "$cfg" remove preview --config "$cfg"
expect_rc 0 "remove: record and entry removed"
expect_out 'preview.example.com: DNS record deleted' "remove: reports the deleted record"
grep -Fxq 'DELETE /zones/zone-1/dns_records/r-ours' "$scratch/api.log" && pass || fail "remove: must DELETE the tunnel's record (log: $(cat "$scratch/api.log"))"
grep -Fq 'r-other' "$scratch/api.log" && fail "remove: must never touch a record of another name" || pass
"$python" -c 'import sys,tomllib; assert "preview" not in tomllib.load(open(sys.argv[1],"rb"))["data"]["remote_access"]["tunnel"]["ingress"]' "$cfg" &&
    pass || fail "remove: the entry must be gone from chezmoi.toml"
run "$cfg" check
expect_rc 0 "remove: the rest of the file still parses and passes"
run "$cfg" remove preview --config "$cfg"
expect_rc 3 "remove: a second remove is a no-op"
run "$cfg" dns-check agent
expect_rc 4 "dns-check: a name with no record reports absent"

printf 'forbid-delete\n' >"$scratch/mode"
run "$cfg" add gone --hostname preview.example.com --service "$open_url" --public --config "$cfg"
expect_rc 0 "add: re-adding a removed name works"
# A fresh fake API holds the tunnel's record again, and refuses the delete.
kill "$server_pid" 2>/dev/null; wait "$server_pid" 2>/dev/null || true
: >"$scratch/port"
"$python" "$scratch/fake_api.py" "$scratch/api.log" "$scratch/mode" "$token" "$tunnel_id" >"$scratch/port" &
server_pid=$!
for _ in $(seq 1 50); do [ -s "$scratch/port" ] && break; sleep 0.1; done
port="$(tr -d '\r\n' <"$scratch/port")"
export RA_CF_API_BASE="http://127.0.0.1:$port"
run "$cfg" remove gone --config "$cfg"
expect_rc 1 "remove: a refused DNS delete exits 1"
expect_out 'DNS > Records > preview.example.com' "remove: a refused delete names the dashboard step"
"$python" -c 'import sys,tomllib; assert "gone" not in tomllib.load(open(sys.argv[1],"rb"))["data"]["remote_access"]["tunnel"]["ingress"]' "$cfg" &&
    pass || fail "remove: the entry is still removed when the record delete is refused"

run "$cfg" remove staff --config "$cfg"
expect_rc 0 "remove: a second entry goes"
run "$cfg" remove agent --config "$cfg"
expect_rc 0 "remove: the last entry goes too (no ingress table left to keep)"
"$python" -c '
import sys, tomllib
t = tomllib.load(open(sys.argv[1], "rb"))["data"]["remote_access"]["tunnel"]
assert "ingress" not in t and t["id"], t
' "$cfg" && pass || fail "remove: the last remove must leave the tunnel id and no ingress"
run "$cfg" add agent --hostname agent.example.com --service http://127.0.0.1:4096 --access-team example-team --access-aud aud-0000 --config "$cfg"
expect_rc 0 "add: an entry can be added to a tunnel with no ingress left"

RA_CF_CERT="$scratch/missing.pem" run "$cfg" dns-check agent
expect_rc 5 "dns-check: no cert.pem reports the check as unavailable"
expect_out 'not checked' "dns-check: says it did not check"

# --- secrets ---------------------------------------------------------------------------
all_out="$(cat "$scratch/api.log")"
grep -Fq "$token" <<<"$all_out$out" && fail "no output may carry the API token" || pass

finish
