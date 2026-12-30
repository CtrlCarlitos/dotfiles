# Remote Access

`dot remote` (scripts/remote-access.sh on Linux, macOS, and inside WSL;
scripts/remote-access.ps1 on the Windows host) sets up, reports on, and
repairs the machine-local plumbing for private remote access: Tailscale
provides connectivity, SSH/RDP provide remote access, tmux provides session
persistence, and a Cloudflare tunnel gated by Cloudflare Access is the
optional browser path (a hostname may instead be declared public, for a site
preview that is never an agent backend). The scripts configure the host; provider-side steps
stay manual. This guide is the map between the two.

## 1. Scope and non-goals

Keep development-agent backends private: use a tailnet or a local console,
never a public route.
No Caddy, code-server, Tailscale Funnel, or public agent backends.
Do not provide an external route to an agent backend.

Identities, credentials, tunnel definitions, SSH keys, and tailnet ACL values
belong on the machine or in the provider dashboard, never in this repository.

Install-only package groups never configure anything: `remote_access`
installs the Tailscale and cloudflared clients only; `remote_access_server`
installs OpenSSH-server prerequisites only.

## 2. Policy for agent web services

Agent web services (OpenCode and similar backends) stay private:

- They MUST bind to loopback (127.0.0.1) in their own environment and never
  be router-forwarded or reachable without authentication. Ports must not
  collide across environments: a Windows listener wins WSL2 localhost
  forwarding on the same port.
- They MUST retain their application authentication — the
  `OPENCODE_SERVER_PASSWORD` stays set even when only the tailnet can reach
  the port.
- An OpenCode listener may ride Tailscale Serve or a Cloudflare tunnel only behind Cloudflare Access.

A tunnel hostname is one of two kinds, and its entry says which (see
[section 10](#10-dot-remote-tunnel-render-validate-add-remove-and-service)):
Access-protected, the kind every agent web service uses, or declared public,
for a site preview shown to people who have no account, such as a client
looking at a website under development. A public entry is never an agent
backend.

Windows and WSL instances are separate backends; each declares its own
`environment` and port under `[data.remote_access.services]` (example ports:
4096 windows, 4097 wsl). Remove an exposure when it is no longer needed:
`tailscale serve off` on the serving machine.

Manual start of a private listener and its private mapping:

```bash
OPENCODE_SERVER_PASSWORD='<machine-local secret>' opencode web --hostname 127.0.0.1 --port 4096
tailscale serve --https=443 http://127.0.0.1:4096
```

## 3. Native phone and browser agent paths

Use each vendor's authenticated remote-control path rather than exposing its
backend:

- **Claude Remote Control:** pair and approve the device through Claude's
  native remote-control flow.
- **Codex Remote:** use the paired Mac or Windows ChatGPT desktop bridge; keep
  its pairing and account state on those devices.
- **Antigravity Remote Control:** use the session-scoped remote-control flow
  and revoke the session when it is no longer needed.
- **Universal fallback:** run work in tmux and connect through private SSH.

Vendor pairing, tokens, and session approvals must not be copied into
dotfiles or shared configuration.

## 4. Manual provider actions (never scripted)

`dot remote` checks for these and prints `ACTION REQUIRED` when missing; it
never automates provider authentication:

- Enroll the machine in the tailnet (`tailscale up` or the GUI login), and
  review the tailnet ACL that limits approved devices and ports.
- `cloudflared tunnel login`, then `cloudflared tunnel create <name>` — the
  resulting credential file `~/.cloudflared/<tunnel-id>.json` is machine-local
  and is never committed.
- `cf auth login` signs in the Cloudflare CLI, `cf`, which the `remote_access`
  group installs (#531). Its credentials stay in `cf`'s own store; a token for
  unattended use (`CLOUDFLARE_API_TOKEN`) belongs in machine-local data
  (`docs/secrets.md`), never in tracked files. Reaching the Cloudflare API from
  a guarded agent session stays an operator egress grant.
- Create one Cloudflare Access application and allow policy per
  Access-protected hostname, with MFA enforced by your identity provider. Its
  team name (the part before `.cloudflareaccess.com`) and audience tag (AUD)
  go into the hostname's `access` table. For a website, cloudflared then
  refuses every request without a valid token for that application, so the
  name stays closed even before the application exists or when it is wrong
  (section 10).
- Run `dot remote tunnel service` elevated once the tunnel exists (section
  10). Elevation stays with you: unelevated, it prints the one elevated
  command and exits.
- On the Windows host the installer's own post-install notes cover the same
  two steps, but only while they are still true: `[Post-Install] Tailscale is
  not connected` (when `tailscale status` fails; `remote_access` group) and
  `[Post-Install] The SSH server (sshd) is not running` (when the `sshd`
  service is not `Running`; `remote_access_server` group). A probe that cannot
  tell (tool missing, command failed or hung) prints the note rather than
  hiding it. Connected and running machines see neither.
- macOS: enable Remote Login and Screen Sharing by hand — `dot remote`
  verifies their state but never flips it.

## 5. `dot remote setup`

Idempotent configure for the running host: already-correct state is verified,
not rewritten, and a second run makes zero mutations. Missing prerequisites
are reported, never installed.

- **Windows:** sshd Automatic + running; its login shell (see
  [SSH login shell](#ssh-login-shell-windows)); the `OpenSSH-Tailscale` (:22),
  `WSL-SSH-Tailscale` (:2222), and `RemoteDesktop-Tailscale` (:3389) rules
  scoped to the Tailscale interface and tailnet address space; Remote Desktop
  when `rdp.enabled`; optional Windows-side WSL port forwarding;
  Tailscale Serve mappings from `services.*`; and `tunnel render`.
- **Linux:** sshd; a tailnet-scoped firewall; xrdp installed through the
  system package manager only when a desktop environment is detected and
  `rdp.enabled`; Tailscale Serve mappings; `tunnel render`.
- **macOS:** Remote Login / Screen Sharing verification only; Tailscale Serve
  mappings; `tunnel render`.

```bash
dot remote setup
```

Setup ends with the staged-flow reminder: verify key login from another
device, then run `dot remote harden-ssh`.

## 6. `dot remote status`

Read-only doctor; always exit 0. One section per area — Tailscale, SSH, RDP,
WSL, Tailscale Serve, Cloudflare, Applications, tmux — with verified /
manual-action / FAIL markers. FAIL lines name what `fix` would repair; WARN
lines name the manual action. Never prints secrets.

### The tunnel, layer by layer

With a tunnel id set, the Cloudflare section reports each layer on its own
line. Each failure names its own fix. A check that could not run says "not
checked" and why; it is never shown as OK.

| Layer | OK | FAIL, and its fix |
|---|---|---|
| `zone` | active | pending: the nameservers to set at your registrar |
| `record HOST` | a CNAME to this tunnel | missing: `cloudflared tunnel route dns`; pointing elsewhere: the dashboard record |
| `connector` | N connections | none: `dot remote tunnel service`, elevated |
| `origin NAME` | something answers on its loopback port | nothing answers: start the app |
| `dns HOST` | (no line: it resolves here) | resolves publicly but not here: the local cache; in neither: the record is not there yet |
| `public HOST` | the HTTP answer | 530 / error 1033: the tunnel is unreachable; 502 / 504: the origin behind it |
| `access HOST` | the redirect to the team's sign-in | 200: open, create the Access application; the origin's `X-Requires-Access: 1` in the answer: reached without a sign-in, stop the app; another team's sign-in: `access.team`; anything else: closed, but nobody can sign in |

- **Zone and records** are read through the Cloudflare API with the token in
  `~/.cloudflared/cert.pem`. That token covers one zone, so a hostname in
  another zone is "not checked", not missing.
- **Connector** is what Cloudflare reports (`cloudflared tunnel info`), not
  whether a process runs.
- **dns** compares this machine's resolver with a public one (Cloudflare's
  DNS-over-HTTPS). A name the public resolver knows but this machine does not
  is a stale negative answer in a local cache, often the router's.
- **public** fetches only entries declared public.
- **access** asks each Access-protected name once, with no token and no
  redirect followed. Cloudflare's edge answers before the tunnel or the
  origin, so the redirect to `https://<team>.cloudflareaccess.com/cdn-cgi/access/login/...`
  is what a guarded name gives. Whether a permitted identity gets in stays
  your check: sign in once.

After a public name answers, `status` adds hints. They are ○ lines, never a
FAIL, and each says what it saw:

- **cache HOST.** Up to five same-host static files the page links (images,
  CSS, scripts, fonts) are fetched. When Cloudflare serves any of them from its
  cache (`cf-cache-status: HIT`), the line names how many and the one held
  longest (its `Age`). Cloudflare caches static files by address, so a file
  replaced under the same name stays old at the edge until the cache lets it
  go. Give the new file a new address, or add a query such as `?v=2` to the
  links. Purging needs an API token with the Cache Purge permission, which
  stays the operator's: the tunnel certificate's token cannot purge (401).
- **public http://HOST.** The plain-http address is fetched once. A redirect
  to https is OK; an answer without one names the zone setting Always Use
  HTTPS (SSL/TLS > Edge Certificates).
- **email-decode.** A page carrying Cloudflare's email-decode script is
  rewritten by Email Address Obfuscation (Scrape Shield): every address in the
  HTML is replaced and decoded in the browser by Cloudflare's script.
- **zone setting.** Always Use HTTPS and Email Address Obfuscation are asked of
  the Cloudflare API. The tunnel certificate's token cannot read zone settings
  (403). `status` then asks the Cloudflare CLI, `cf` (#531), when it is
  installed and signed in (`cf auth login`): the line says "read with cf",
  and a setting that is not clean names the `cf zones settings edit` command
  that fixes it, for you to run. Without `cf`, or when it cannot answer, both
  say "not checked" with the reason and the dashboard path. `status` only
  reads; changing a zone setting stays yours.

What the tunnel certificate's token can do, as found on a real zone: create a
DNS record (`cloudflared tunnel route dns`), read the zone (pending or active,
its nameservers), list the zone's DNS records and read `tunnel info`
connections. It cannot purge the cache (401), read or change zone settings
(403), or list Access applications (403).

`tunnel add` and `tunnel remove` flush this machine's DNS cache after a
record changes: `ipconfig /flushdns` on Windows, `resolvectl flush-caches` on
Linux with systemd-resolved. Windows lets only an elevated terminal flush, and
Linux may refuse an unprivileged one, so an unelevated `add` warns instead;
`tunnel service`, which runs elevated, flushes again once the connector is
connected. A router's resolver keeps its answer until the TTL ends.

## 7. `dot remote fix`

Repairs deterministic machine-local state only. Per platform:

- **Windows:** restart sshd and restore its `Automatic` startup mode;
  re-ensure the Tailscale-scoped firewall rules for the capabilities the
  config declares (`OpenSSH-Tailscale` :22 when `ssh.enabled`,
  `RemoteDesktop-Tailscale` :3389 when `rdp.enabled`, `WSL-SSH-Tailscale`
  :2222 when `wsl.enabled` — behind the same authenticated-Tailscale gate
  as setup); reconcile the WSL portproxy when `wsl.enabled`; restart the
  cloudflared service when it is registered but not running (never
  installed by fix); re-apply configured Tailscale Serve mappings
  (auth-gated); re-render the local tunnel config.
- **Linux:** restart sshd and restore its startup mode; restart the
  cloudflared service when the systemd unit exists but is not running
  (read-only `systemctl list-unit-files` existence check); re-apply
  configured Tailscale Serve mappings (auth-gated); re-render the local
  tunnel config. The tailnet-scoped firewall stays a verify-only path
  owned by setup, and the :2222 portproxy is Windows-owned — fix prints
  the pointer to `dot remote wsl-reconcile` on the Windows host.
- **macOS:** the Serve and tunnel repairs only — Remote Login, Screen
  Sharing, and service restarts stay manual.

It never signs in to Tailscale, touches Access policies, weakens SSH auth,
disables a security control, or exposes a new service. On an already-healthy
host fix records zero mutations — every repair verifies current state first.

## 8. `dot remote harden-ssh`

Flips the target sshd to key-only (`PasswordAuthentication no`). Two guards:
it refuses unless the target's authorized_keys state holds at least one login
key, and it refuses without `--confirmed` — you attest that key login was
tested from another device.

## 9. `dot remote wsl-reconcile`

Windows-only. The reconcile-not-hardcode pattern: query the current WSL IPv4,
inspect the managed :2222 portproxy rule, compare, no-op when correct, replace
only the managed rule when stale or missing, verify the WSL SSH target, and
report PASS / WARN / FAIL.

`dot remote wsl-reconcile --install-task` registers the elevated logon
Scheduled Task `dotfiles-wsl-reconcile`, which re-runs the reconcile on every
logon (WSL IPs change across reboots). Idempotent, and not required by
default — the default workflow reconciles on demand with `dot remote
wsl-reconcile` or `dot remote fix`.

### Config gates the plumbing reads

All of these live in your machine-local `~/.config/chezmoi/chezmoi.toml`
(never committed), next to `services`, `tunnel` and `login_keys`:

```toml
[data.remote_access.wsl]
enabled = true    # Windows-side portproxy/firewall/logon reconciliation only

[data.remote_access.ssh]
enabled = true
login_keys = ["id_phone", "id_laptop"]
```

With `wsl.enabled` absent or false, the WSL arm degrades to a WARN naming the
manual action instead of touching the distro.

### SSH login shell (Windows)

An SSH login to the Windows host opens the newest PowerShell 7+ instead of
`cmd.exe`. `setup`, `fix` and `dot remote ssh-shell` point sshd's
`HKLM:\SOFTWARE\OpenSSH` `DefaultShell` at the highest
`%ProgramFiles%\PowerShell\<major>\pwsh.exe` (previews skipped), and `dot
upgrade` runs `dot remote ssh-shell --follow` after its winget sweep, so a
new major (`...\PowerShell\8\`) is picked up. `--follow` only retargets a
value this manages; it never sets an unset one.

- The per-user Store package (MSIX, under `WindowsApps`) is never chosen:
  sshd cannot reliably start it. It is also winget's default installer for
  `Microsoft.PowerShell`; the catalog takes the machine-wide MSI with
  `--scope machine --installer-type wix`. To move a Store copy, from an
  elevated Windows PowerShell (`powershell.exe`, not pwsh):
  `winget uninstall --id Microsoft.PowerShell --exact`, then
  `winget install --id Microsoft.PowerShell --exact --source winget --scope machine --installer-type wix`,
  then `dot remote ssh-shell`.
- A `DefaultShell` outside `%ProgramFiles%\PowerShell` is your custom shell
  and is left alone.
- A managed value whose `pwsh.exe` is gone, with no other major installed, is
  removed (logins fall back to `cmd.exe`): sshd refuses every login while
  `DefaultShell` names a missing file.

## 10. `dot remote tunnel` render, validate, add, remove and service

`tunnel render` writes the machine-local cloudflared `config.yml` from
`[data.remote_access.tunnel]`: one ingress pair per declared
hostname/service, the terminal `http_status:404` always appended, credentials
referenced by path only. `tunnel validate` parses an existing config: every
`http://` origin must be loopback, the last ingress entry must be
`http_status:404`, and no token material may appear inline.

```yaml
tunnel: <machine-local-tunnel-id>
credentials-file: /home/<user>/.cloudflared/<machine-local-tunnel-id>.json
ingress:
  - hostname: <machine-local-hostname>
    service: http://127.0.0.1:4096
  - service: http_status:404
```

### Adding and removing a hostname

With the tunnel created and its id set under `[data.remote_access.tunnel]`,
one command declares a hostname:

```sh
dot remote tunnel add preview --hostname <hostname> --service http://127.0.0.1:8100 --public
dot remote tunnel add staff --hostname <hostname> --service http://127.0.0.1:4096 \
    --access-team <Access team name> --access-aud <Access application audience tag>
dot remote tunnel remove preview
```

`tunnel add` writes the entry into your chezmoi.toml (a backup is kept beside
it; a concurrent edit is refused), creates the DNS record with `cloudflared
tunnel route dns`, re-renders and validates `config.yml`. The origin must be
`scheme://127.0.0.1:PORT`. Running the same `add` again changes nothing: no
write, no DNS call unless the record is missing, no render. The same name with
other settings is refused; remove it first.

`tunnel remove` deletes the hostname's DNS record, then the entry, then
re-renders. cloudflared cannot delete records, so this goes through the
Cloudflare API with the token cloudflared stored in `~/.cloudflared/cert.pem`
at `cloudflared tunnel login` (the token is read, never printed). Only a
`CNAME` that points at this tunnel is deleted. When the API refuses or cannot
be reached, the entry is still removed and the command exits 1, naming the
dashboard step (DNS > Records > the hostname).

A cloudflared service already registered reads its own copy of the config, so
`add` and `remove` say when it still has to be refreshed: run `dot remote
tunnel service` again.

### Running the connector as a service

The service does not run as you. On Windows it runs as SYSTEM and reads the
system profile (`C:\Windows\System32\config\systemprofile\.cloudflared`); on
Linux it runs as root and reads `/etc/cloudflared`. `login`, `create` and
`render` all write to your own `~/.cloudflared`. A service installed with a
bare `cloudflared service install` therefore finds no config: it shows as
running with zero tunnel connections.

```sh
dot remote tunnel service          # unelevated: render, validate, print the elevated command
sudo bash <repo>/scripts/remote-access.sh tunnel service    # Linux, elevated
dot remote tunnel service          # Windows, from a PowerShell run as administrator
```

The elevated run follows Cloudflare's own Windows procedure, and does the same
on Linux:

1. It copies `cert.pem`, `<tunnel-id>.json` and the rendered `config.yml` into
   the service's directory. The copied config's `credentials-file` points at
   the copied credentials. On Linux the cert and the credentials are `0600`.
   Files already identical are not rewritten.
2. It registers the service if it is missing (`cloudflared service install`).
   On Windows it then sets the service command line (the `ImagePath` under
   `HKLM\SYSTEM\CurrentControlSet\Services\cloudflared`) to `cloudflared.exe
   --config <system profile>\config.yml tunnel run`. On Linux a unit that
   reads another config is a FAIL that names the fix. Either way the service
   is set to start at boot.
3. It restarts the service when anything changed, or when it is not running
   or not connected. On Windows a stop stuck in `STOP_PENDING` is ended.
4. It asks Cloudflare (`cloudflared tunnel info`, with the copied cert) how
   many connections the tunnel has, for up to 30 seconds. It is OK only when
   there is at least one. A healthy service with nothing to copy is verified,
   not restarted.

macOS is not covered: register cloudflared there by hand.

### Public or Access-protected, never neither

Each entry declares its kind:

```toml
[data.remote_access.tunnel.ingress.staff]
  hostname = "<hostname>"
  service  = "http://127.0.0.1:4096"

[data.remote_access.tunnel.ingress.staff.access]
  team = "<Access team name>"
  aud  = "<Access application audience tag>"

[data.remote_access.tunnel.ingress.preview]
  hostname = "<hostname>"
  service  = "http://127.0.0.1:8100"
  public   = true
```

`status` FAILs an entry that has neither, or both, or an `access` table
without `team` and `aud`, and `tunnel add` refuses a name without `--public`
or the two Access flags. `fix` never adds a hostname.

**The token check (#420).** For an Access-protected website (`http://` or
`https://` service), `tunnel render` writes Cloudflare's "Protect with Access"
rule into its ingress entry:

```yaml
  - hostname: <hostname>
    service: http://127.0.0.1:8101
    originRequest:
      access:
        required: true
        teamName: <Access team name>
        audTag:
          - <Access application audience tag>
```

cloudflared then checks the `Cf-Access-Jwt-Assertion` token on every request
(its signature against the team's keys, and the application's audience tag)
before it proxies, and refuses a request without one. A missing Access
application, a wrong audience tag or a request that skips Access never reaches
the origin, so the order of the steps stops mattering: the name fails closed.
`tunnel validate` (also run by `add`, `remove` and `service`) FAILs an
Access-protected website whose rule is missing or names another team or
audience tag, and `status` says the same line for the config on disk.
Cloudflare documents the check for HTTP requests only, so an Access-protected
`ssh://`, `rdp://` or `tcp://` entry gets no rule; `status` names it as
guarded at the edge alone. The team name and audience tag land in config.yml
as plain values, so `tunnel add` refuses anything but letters, digits and
hyphens in them.

The order that keeps a sign-in preview closed: create the Access application
for exactly the hostname, then `tunnel add` with the two Access flags, then
`tunnel service`, elevated. Then run `status`: the `access` line must show the
redirect to your team's sign-in.

A public entry must be a website, and its origin is asked once. `tunnel add
--public` sends one GET to the `service` URL and follows no redirects. It
refuses a non-http(s) service, and it refuses an origin that answers with
`X-Requires-Access: 1`: an app that sends that header has sign-in and must be
protected by Access. An origin that does not answer is refused too, because
its kind cannot be checked. When the app is simply not running yet, pass
`--origin-down` to declare it anyway, with a warning. `status` asks again on
every run. It FAILs a public entry whose origin sends the header, and WARNs
when that origin does not answer.

Set the application's own base URL (its configured site address) to the public
name. Sharing tags come from the application, not from the tunnel: with an old
base URL, the canonical link and `og:image` keep naming the old address, so
link previews show no picture and the canonical points at a dead name, while
`og:url` follows the request and looks right.

**Migration:** an entry written before this has neither field. Add the
`access` table (its Access application's team name and audience tag), or
`public = true` if the hostname really is a public site preview. Until then
`status` FAILs it; nothing is removed or disabled.

## 11. tmux session persistence

Attach-or-create is the durable pattern; take over a session stuck to a dead
client:

```bash
tmux new-session -A -s main   # attach to "main" or create it
tmux attach -d                # detach other clients and take over
```

The operator guide for durable agent sessions across desk and phone
(canonical keys, handoff, recovery): [Remote Agent Sessions](remote-agent-sessions.md).

`[[data.ssh_hosts]]` entries with `tmux = true` make the Windows Terminal SSH
tab re-attach to session "main" (or a named session) on connect; see
[Secrets & SSH Hosts](secrets.md#ssh-hosts-datassh_hosts) and the
[Tmux Guide](tmux.md).

## 12. Login keys (authoritative local contract)

Each receiving OS declares existing public-key names in its own config:

```toml
[data.remote_access]
enabled = true

[data.remote_access.ssh]
enabled = true
login_keys = ["id_phone", "id_laptop"]

[data.remote_access.rdp]
enabled = true
```

Each name refers to `~/.ssh/<name>.pub`. No private key is required on the
receiving host. There is no key generation, `targets`, or old-schema fallback.
Outgoing Git/server identities and `dot ssh-fingerprints` remain separate.

```sh
dot remote keys status             # read-only comparison
dot remote keys sync               # add declared keys, revoke undeclared keys
dot remote keys remove id_phone    # edit local TOML and reconcile authorization
```

Setup and fix invoke the same reconciliation when SSH provisioning is enabled.
A missing list or invalid/missing desired public file is an error, before any
key change. An explicit `login_keys = []` revokes all authorization entries.
This includes manually installed keys: there is no unmanaged-key exception.
Existing restrictions/options on retained identities survive, and changing a
comment does not create duplicate authorization.

Windows administrator accounts use the shared
`%ProgramData%/ssh/administrators_authorized_keys`; other Windows accounts and
Unix hosts use the login user's `~/.ssh/authorized_keys`. The administrator
contract governs that entire shared file. Setup, status and hardening select
the same file. Custom SSH authorization routing must be reviewed explicitly.

Before replacement, the writer keeps a `.remote-backup-<unique-id>` beside the
original file. Removal validates the remaining list even when the removed key's
public file is gone. It updates TOML as well as authorization so fix cannot add
the key back. Sync binds its effective key list to a local configuration snapshot
and rechecks it before replacement. Concurrent edits are rejected. A failed
removal attempts to restore both files when their contents still match this
operation's writes; external edits are preserved and partial recovery is reported
with both backup paths. This is not a cross-file atomic transaction. Retain the backups until client login
has been verified. Source key files and agent identities are never deleted.
Revocation affects new logins, not established sessions.

Migration: remove the old `[[data.remote_access.login_keys]]` tables and
OS-specific SSH/RDP toggles; add the sections above. Run status, then explicitly
sync/setup, and verify login from another device before key-only hardening.
For cm03, use `login_keys = ["id_newcmelgar"]` and keep direct WSL incoming access
disabled. Another distro may opt into its own local configuration; Windows
forwarding does not install keys or enable that distro's SSH daemon.

## 13. SSH host aliases

Placeholders only — real values live in the machine-local chezmoi.toml and
render into `~/.ssh/config` on apply (see
[Config Example](chezmoi.toml.example)):

```toml
[[data.ssh_hosts]]
  name     = "dev-win"
  hostname = "<windows-tailscale-ip-or-magicdns>"
  user     = "<account>"
  identity = "id_<machine-local-key-name>"
  os       = "windows"

[[data.ssh_hosts]]
  name     = "dev-wsl"
  hostname = "<windows-tailscale-ip-or-magicdns>"
  port     = 2222                       # the WSL portproxy on the Windows host
  user     = "<account>"
  identity = "id_<machine-local-key-name>"
  tmux     = true
```

`dev-win` reaches **Windows :22**; `dev-wsl` rides the Windows portproxy at
**WSL :2222**, never the WSL IP directly.

## 14. GUI paths

| Capability | Port | Scope |
|---|---|---|
| Windows Remote Desktop | 3389 | Tailscale-scoped rule (`RemoteDesktop-Tailscale`) + ACLs |
| Linux xrdp | 3389 | desktop-detected hosts only (`rdp.enabled`); same tailnet scope |
| macOS Screen Sharing (VNC) | 5900 | recovery only; manual enable; over the tailnet |

RDP is for GUI work or WSL recovery; prefer SSH + tmux otherwise. Use a
normal account; for rare UAC work use a local RDP session, never
Administrator SSH or agent forwarding.

## 15. Elevation

Interactive, passworded `sudo` on Unix; user-scope installs on Windows where
possible. Never root or Administrator SSH, generic `NOPASSWD`, or agent
forwarding.

## 16. Operations

Keep credentials and keys machine-local. Rotate dedicated login keys, review
tailnet ACLs and service logs, revoke vendor remote sessions, and check that
unattended hosts still have their expected power, network, disk, and recovery
path. Remove Tailscale Serve mappings and Cloudflare hostname ingress
(`dot remote tunnel remove NAME`) when they are no longer needed.
