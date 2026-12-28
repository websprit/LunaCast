# Invitation-only meetings on a Linux VM

[简体中文](README.zh-CN.md) · [Browser guide](../../docs/meeting-guide.md)

Use one SFU worker and one local invitation database. Nginx serves the browser client and forwards only four paths. The issuer and the SFU run as different system users. The Ed25519 seed stays with the issuer. No containers are required on the VM.

## Operating a meeting

Run these commands over an authenticated SSH session on the VM. Replace the example IDs with fresh identifiers using 1–32 letters, digits, `_` or `-`. A room lasts four hours by default. Choose 120–86400 seconds with `--lifetime`.

```sh
sudo lunacast-meeting create standup_01
sudo lunacast-meeting invite standup_01 alice --role presenter
sudo lunacast-meeting invite standup_01 bob --role viewer
sudo lunacast-meeting status standup_01
```

1. `create` prints the room media key once. Each `invite` prints one personal code. Keep these values out of transcripts, URLs, tickets and logs. The database retains their hashes. The code is a bearer credential that also authorizes renewals. Anyone with a copy can act as that member until revocation or expiry.

2. Invite everyone before the first successful ticket seals a protected roster. Send `https://meet.example.com/meeting.html?room=standup_01` and each assigned UID to the intended person. Deliver each personal code privately and the media key through a separate authenticated channel. Enter both in the page. The copy button includes only the room ID.

3. A viewer receives media only. A presenter can publish camera, microphone and screen under their own UID. Neither role controls the SFU. The portal grants no recorder, bot, hidden participant or administrator capabilities. Recording by participants outside the application remains possible.

4. The browser requests a fresh authorization before each ticket expires, then reconnects with the new session. Expect a short gap. Microphone and camera choices persist. Restart screen sharing manually. Missing or incorrect media keys stop the official page before device capture. The SFU checks the signed track policy but cannot attest to encryption by a modified client.

```sh
sudo lunacast-meeting revoke standup_01 alice
sudo lunacast-meeting status standup_01
sudo lunacast-meeting sync
```

**Removing a member ends a protected meeting for everyone.** Start a new room and send its independent key and new codes only to the remaining people. Use the same procedure after a key loss or role change. Past recipients may keep previously received material. To end a meeting normally, use `sudo lunacast-meeting close ROOM`. With explicit `create ROOM --transport-only` the SFU can read the media and a single member can be removed without ending the session.

Revocation commits the signing denial first. The local CLI then requests a durable SFU kick. A nonzero exit or a nonzero `pendingKicks` means old sessions might still be active. Stop sharing sensitive material, restore service and retry `sync` until acknowledged. Existing tickets last at most 600 seconds plus 30 seconds of clock tolerance. Direct SFU admin calls alone do not change membership. Use this CLI for removals.

## One-time installation on Ubuntu

Build from a checkout with submodules on a matching Linux architecture. The target needs Python 3.10+, `python3-venv`, Nginx, OpenSSL and systemd. Install the application from a trusted directory. These examples assume the repository root and Ubuntu's `www-data` Nginx group.

```sh
git submodule update --init --recursive
moon build --target native --release cmd/lunacast
./scripts/build_web_wasm.sh
sudo useradd --system --user-group --no-create-home --home-dir /var/lib/lunacast --shell /usr/sbin/nologin lunacast
sudo useradd --system --user-group --no-create-home --home-dir /var/lib/lunacast-issuer --shell /usr/sbin/nologin lunacast-issuer
sudo install -d -m 0700 -o lunacast -g lunacast /var/lib/lunacast
sudo install -d -m 0700 -o lunacast-issuer -g lunacast-issuer /var/lib/lunacast-issuer
sudo install -d -m 0750 -o root -g lunacast /etc/lunacast /etc/lunacast/secrets
sudo install -d -m 0750 -o root -g lunacast-issuer /etc/lunacast-issuer
sudo install -d -m 0755 /srv/lunacast/web /opt/lunacast-issuer
sudo install -m 0755 _build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe /usr/local/bin/lunacast
sudo install -m 0644 web/meeting.html web/lunacast_wasm.wasm web/audio*.js web/camera*.js web/e2ee_crypto.js web/key*.js web/luna*.js web/meeting*.js web/sliding_fec.js web/video_reorder.js /srv/lunacast/web/
sudo install -m 0644 deploy/meeting/issuer.py /opt/lunacast-issuer/
sudo install -m 0755 deploy/meeting/manage.py /opt/lunacast-issuer/
sudo ln -s /opt/lunacast-issuer/manage.py /usr/local/sbin/lunacast-meeting
sudo python3 -m venv /opt/lunacast-issuer/venv
sudo /opt/lunacast-issuer/venv/bin/pip install --only-binary=:all: gunicorn==27.0.1
```

Generate independent secrets on the VM once. The following commands refuse to overwrite files. Keep the signing key off the SFU account and keep the administrative credential off the issuer account. Store encrypted backups of both state directories and the keys.

```sh
sudo bash -eu <<'SETUP'
umask 077
set -C
openssl rand -hex 32 > /etc/lunacast-issuer/seed
chown lunacast-issuer:lunacast-issuer /etc/lunacast-issuer/seed
chmod 0400 /etc/lunacast-issuer/seed
cd /etc/lunacast/secrets
openssl rand -hex 32 > cluster-secret
openssl rand -hex 32 > cert-seed
openssl rand -hex 32 > admin-token
openssl rand -hex 32 > metrics-token
runuser -u lunacast-issuer -- /usr/local/bin/lunacast token --print-ed25519-pub --secret-file=/etc/lunacast-issuer/seed > auth-jwt-ed25519-pub
chown root:lunacast cluster-secret cert-seed admin-token metrics-token auth-jwt-ed25519-pub
chmod 0640 cluster-secret cert-seed admin-token metrics-token auth-jwt-ed25519-pub
SETUP
sudo -u lunacast /usr/bin/python3 -B /opt/lunacast-issuer/manage.py init-journal /var/lib/lunacast/revocations.log
sudo lunacast-meeting init --max-rooms 4 --max-members 8
```

## HTTPS and systemd

Replace every `meet.example.com` in the site, ACME and both service files with a single canonical hostname or the VM's stable public IPv4 address. Use the same HTTPS origin for the page, allowed origin and issuer. The audience is `https://HOST:4433/moq`. Adjust both sets of limits together. The sample below uses the small VM settings. The general templates use 32 rooms, 32 members per room and 256 connections.

Expose TCP 443 for HTTPS and WSS and UDP 4433 for WebTransport. TCP 80 is needed only for HTTP-01 challenges. Keep access to ports 8080 and 8443 local. Leave mesh, gossip, databases and the example portal closed. Check effective cloud rules and host filters for both IPv4 and IPv6, including any other sites and the SSH management path. Use upstream UDP and handshake protection and monitor traffic costs.

Set `HOST` first. The following example uses a public IP and [Certbot with the short-lived profile](https://letsencrypt.org/2026/03/11/shorter-certs-certbot). Use Certbot 5.4+ with webroot support, keep the ACME path available and configure a renewal timer. For a DNS name use `-d "$HOST"` instead of the IP and short-lived options. Keep existing unrelated sites intact.

```sh
HOST=192.0.2.10  # Replace this documentation address
sudo install -d -m 0755 /var/www/letsencrypt/.well-known/acme-challenge
sed "s/meet\.example\.com/$HOST/g" deploy/meeting/acme.conf | sudo tee /etc/nginx/sites-available/lunacast-acme >/dev/null
sudo ln -s /etc/nginx/sites-available/lunacast-acme /etc/nginx/sites-enabled/lunacast-acme
sudo nginx -t && sudo systemctl reload nginx
sudo certbot certonly --preferred-profile shortlived --ip-address "$HOST" --webroot -w /var/www/letsencrypt --dry-run
sudo certbot certonly --preferred-profile shortlived --ip-address "$HOST" --webroot -w /var/www/letsencrypt --deploy-hook '/usr/sbin/nginx -t && /usr/bin/systemctl reload nginx'
sudo certbot renew --cert-name "$HOST" --dry-run --run-deploy-hooks
```

Install the services and load the HTTPS site after both local upstreams are ready. If this host has an existing/default TLS site, check the certificate served to clients without SNI before relying on an IP address. On an IPv4-only host remove the IPv6 listen directive if unnecessary.

```sh
sudo install -m 0600 deploy/systemd/lunacast.env.example /etc/lunacast/lunacast.env
sed -e "s/meet\.example\.com/$HOST/g" -e 's/--max-rooms-per-node=32/--max-rooms-per-node=4/' -e 's/--max-participants-per-room=32/--max-participants-per-room=8/' -e 's/--max-client-connections=256/--max-client-connections=32/' deploy/systemd/lunacast.service | sudo tee /etc/systemd/system/lunacast.service >/dev/null
sed "s/meet\.example\.com/$HOST/g" deploy/meeting/lunacast-issuer.service | sudo tee /etc/systemd/system/lunacast-issuer.service >/dev/null
sed "s/meet\.example\.com/$HOST/g" deploy/meeting/nginx.conf | sudo tee /etc/nginx/sites-available/lunacast >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable --now lunacast.service lunacast-issuer.service
curl -fsS http://127.0.0.1:8080/readyz
sudo -u www-data curl -fsS --unix-socket /run/lunacast-issuer/api.sock -H "Host: $HOST" -H "X-Forwarded-Proto: https" http://localhost/api/config
sudo ln -s /etc/nginx/sites-available/lunacast /etc/nginx/sites-enabled/lunacast
sudo nginx -t && sudo systemctl reload nginx
curl -fsS "https://$HOST/api/config"
curl -fsS "https://$HOST/certificate.sha256"
```

## Sharing port 443 under `/meeting/`

On a trusted shared site, add `Environment=MEETING_PATH_PREFIX=/meeting` to the issuer unit and restart the issuer. Keep `MEETING_ORIGIN=https://HOST`, the SFU origin and the JWT issuer unchanged. The default prefix is empty. A path separates routes but shares the browser origin with other applications on the host.

Redirect `/meeting` to `/meeting/`, serve `meeting.html` there and serve its relative JS and Wasm files under the same prefix. In the existing HTTPS server, prefix the four exact Nginx locations in [nginx.conf](nginx.conf) with `/meeting`. Keep their upstream paths, method restrictions, Origin checks, rate limits and security headers. Reject other paths under `/meeting/`. Apply these routes to every HTTPS and HTTP/3 frontend for this host. Leave the existing site's root and API routes unchanged.

Check `https://HOST/meeting/api/config` for `adminUrl=https://HOST/meeting`, `wsUrl=wss://HOST/meeting/ws` and `wtUrl=https://HOST:4433/moq`. To test [two SFUs](../../docs/meeting-guide.md#two-sfus-in-one-meeting), give both test participants presenter invitations and add `--peer-site https://SECOND_HOST/meeting/ --both-presenters` to the Chrome command below. The test requires encrypted audio and video in both directions.

## Verification, recovery and upgrades

- Expect `development=false` and `requiresAccessCode=true`. Test a private room with two disposable invitations and then close it. The only proxy routes are `/api/config`, `/api/token`, `/certificate.sha256` and `/ws`. Admin routes must stay unavailable on the public host. Send `/metrics` requests locally using only the separate metrics credential. Do not put credentials on command lines or enable request body logging.

- To verify removal during a call, use a disposable protected room with `alice` as presenter and `bob` as viewer. On a trusted workstation with Chrome, run `python3 scripts/e2e_chrome_invites.py --site "https://$HOST" --room "$ROOM" --mode wt --wait-for-revocation`. Verify the HTTPS destination first. Pipe the three outputs of create, invite alice and invite bob directly from SSH to standard input, one line each. At `CHROME_READY_FOR_REVOCATION`, run `sudo lunacast-meeting revoke "$ROOM" alice` in a second SSH session with the same room ID within 40 seconds. Expect both browsers to disconnect and both invitation renewals to return 403. Always check the room status and close it if the test was interrupted.

- The issuer checks the database and native signing runtime on worker startup. Linux MoonBit initializes an IPv4 interface lookup socket. `PrivateNetwork`, `IPAddressDeny=any` and `SocketBindDeny=any` restrict networking while the worker binds its filesystem Unix socket. Keep the unit's filesystem restrictions and passwordless system accounts.

- Back up SQLite consistently and preserve the append-only journal. Alert on pending kicks, signing failures, certificate expiry, and journal growth well before the 64 MiB cap. Missing or corrupt state must be investigated. Do not initialize over prior state or restore an older snapshot under the same verification key. Retain all floors through the last affected token expiry and clock tolerance. For state loss, stop issuance, drain, rotate signing trust and reissue invitations into new rooms.

- Upgrade the SFU, issuer, page and Wasm together. Reissue legacy JWTs with matching `iss`, `aud`, `nbf` and `exp`. Use new environment-specific signing keys. An IP change needs a new certificate and synchronized origins. A single VM has no failover. Do not load-balance independent standalone nodes as one room.
