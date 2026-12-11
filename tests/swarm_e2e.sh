#!/usr/bin/env bash
# `cowshed proxy adopt` through real SSH on a throwaway server (Docker in Docker) in
# Swarm mode: a Traefik 2 stack service set up by its flags, its overlay network taking
# no plain container, and another stack's site behind it. Then a Cowshed app deployed
# beside that site.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SSH_PORT=12227
NAME=cowshed-e2e-swarm
WORK=$(mktemp -d)
cleanup() {
	docker rm -f "$NAME" >/dev/null 2>&1 || true
	docker images --format '{{.Repository}}:{{.Tag}}' e2e-swarmapp | xargs -r docker rmi >/dev/null 2>&1 || true
	rm -rf "$WORK"
}
trap cleanup EXIT

(cd "$ROOT" && zig build)
docker build -q -t cowshed-e2e-server "$ROOT/tests/server" >/dev/null
ssh-keygen -q -t ed25519 -N '' -f "$WORK/key"
mkdir "$WORK/bin"
cat > "$WORK/bin/ssh" <<WRAP
#!/bin/sh
exec /usr/bin/ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ControlPath=$WORK/cm "\$@"
WRAP
chmod +x "$WORK/bin/ssh"
export PATH="$WORK/bin:$PATH"
export XDG_CACHE_HOME="$WORK/cache"
export XDG_STATE_HOME="$WORK/state" # Logs of this run, not the user's

# Traefik 2's Docker client speaks API 1.24: a Docker that still takes it, as on the
# servers where such a Traefik runs.
docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --privileged --name "$NAME" -p "127.0.0.1:$SSH_PORT:22" -e DOCKER_TLS_CERTDIR= -e DOCKER_MIN_API_VERSION=1.24 cowshed-e2e-server >/dev/null
for _ in $(seq 60); do
	docker exec "$NAME" docker version >/dev/null 2>&1 && break
	sleep 1
done
docker exec -i "$NAME" sh -c "mkdir -p /root/.ssh && chmod 700 /root/.ssh && cat > /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys" < "$WORK/key.pub"

inside() { docker exec "$NAME" "$@"; }
fail() { echo "FAILED: $*"; exit 1; }

inside docker swarm init --advertise-addr 127.0.0.1 >/dev/null
inside docker network create --driver overlay network_public >/dev/null
docker exec -i "$NAME" sh -c 'mkdir -p /opt/stacks && cat > /opt/stacks/traefik.yml' <<'YAML'
# The owner's stack
version: "3.7"
services:
  traefik:
    image: traefik:2.11.2
    command:
      - "--api.dashboard=true"
      - "--providers.docker.swarmMode=true"
      - "--providers.docker.endpoint=unix:///var/run/docker.sock"
      - "--providers.docker.exposedbydefault=false"
      - "--providers.docker.network=network_public"
      - "--entrypoints.web.address=:80"
      - "--entrypoints.web.http.redirections.entryPoint.to=websecure"
      - "--entrypoints.web.http.redirections.entryPoint.scheme=https"
      - "--entrypoints.websecure.address=:443"
      - "--certificatesresolvers.letsencryptresolver.acme.httpchallenge=true"
      - "--certificatesresolvers.letsencryptresolver.acme.httpchallenge.entrypoint=web"
      - "--certificatesresolvers.letsencryptresolver.acme.caserver=https://127.0.0.1:14000/dir"
      - "--certificatesresolvers.letsencryptresolver.acme.email=flag-secret@b.example"
      - "--certificatesresolvers.letsencryptresolver.acme.storage=/etc/traefik/letsencrypt/acme.json"
    ports:
      - {target: 80, published: 80, mode: host}
      - {target: 443, published: 443, mode: host}
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - certificates:/etc/traefik/letsencrypt
    networks: [network_public]
volumes:
  certificates:
networks:
  network_public:
    external: true
YAML
docker exec -i "$NAME" sh -c 'cat > /opt/stacks/site.yml' <<'YAML'
version: "3.7"
services:
  site:
    image: traefik/whoami
    networks: [network_public]
    deploy:
      labels:
        - "traefik.enable=true"
        - "traefik.http.routers.site.rule=Host(`site.example`)"
        - "traefik.http.routers.site.entrypoints=websecure"
        - "traefik.http.routers.site.tls.certresolver=letsencryptresolver"
        - "traefik.http.services.site.loadbalancer.server.port=80"
networks:
  network_public:
    external: true
YAML
inside docker stack deploy --detach=true -q -c /opt/stacks/traefik.yml traefik >/dev/null
inside docker stack deploy --detach=true -q -c /opt/stacks/site.yml site >/dev/null
site() { inside curl -sk -o /dev/null -w '%{http_code}' --resolve site.example:443:127.0.0.1 https://site.example/ || true; }
for _ in $(seq 120); do [ "$(site)" = 200 ] && break; sleep 1; done
[ "$(site)" = 200 ] || fail "the site does not answer before anything"
if inside docker run --rm --network network_public traefik/whoami >/dev/null 2>&1; then fail "the stack's network takes a plain container: not the case under test"; fi

APP="$WORK/app"
mkdir -p "$APP/config"
cp "$ROOT/tests/app/app.py" "$ROOT/tests/app/Dockerfile" "$APP/"
echo one > "$APP/version.txt"
cat > "$APP/config/deploy.yml" <<YAML
service: swarmapp
image: e2e-swarmapp
servers:
  - 127.0.0.1
ssh:
  user: root
  port: $SSH_PORT
  keys:
    - $WORK/key
proxy:
  host: app.example
  app_port: 8000
  ssl: true
deploy_timeout: 8
drain_timeout: 2
YAML
git -C "$APP" init -q
git -C "$APP" config user.email e2e@example.com
git -C "$APP" config user.name e2e-tester
git -C "$APP" add -A
git -C "$APP" commit -qm one
cowshed() { (cd "$APP" && "$ROOT/zig-out/bin/cowshed" "$@"); }
spec() { inside docker service inspect --format '{{.Version.Index}}' traefik_traefik; }
site_spec() { inside docker service inspect --format '{{.Version.Index}}' site_site; }
traefik_id() { inside docker ps -q --filter name=traefik_traefik; }

echo "== setup and deploy stop, and say what to do"
if cowshed setup > "$WORK/out"; then cat "$WORK/out"; fail "setup should have stopped"; fi
grep -q "cowshed proxy adopt" "$WORK/out" || { cat "$WORK/out"; fail "setup did not name the way out"; }

before_spec=$(spec)
before_site=$(site_spec)

echo "== the plan: says it all, changes nothing"
cowshed proxy adopt | tee "$WORK/out"
grep -q "Swarm service \`traefik_traefik\`" "$WORK/out" || fail "it did not see the Swarm service"
grep -q "Run it again with" "$WORK/out" || fail "no plan"
grep -q "router site@docker is enabled" "$WORK/out" || fail "the plan does not name the site's router"
grep -q "site.example answers" "$WORK/out" || fail "the plan does not name the site"
if grep -q flag-secret "$WORK/out"; then fail "it showed the flags' values"; fi
[ "$before_spec" = "$(spec)" ] || fail "the plan changed the service"
inside docker network inspect cowshed >/dev/null 2>&1 && fail "the plan made the network"
inside test ! -e /root/.cowshed/traefik-routes || fail "the plan made a folder"

echo "== with --yes, under traffic"
inside sh -c 'nohup sh -c "while [ ! -e /tmp/stop ]; do c=\$(curl -sk -o /dev/null --max-time 1 -w \"%{http_code}\" --resolve site.example:443:127.0.0.1 https://site.example/) || c=000; echo \"\$(date +%s) \$c\" >> /tmp/codes; sleep 0.1; done" >/dev/null 2>&1 &'
sleep 2
cowshed proxy adopt --yes | tee "$WORK/out"
inside touch /tmp/stop
sleep 1
grep -q "^adopted:" "$WORK/out" || fail "not adopted"
grep -q "^check: site.example answers" "$WORK/out" || fail "the check was not shown"
if grep -q flag-secret "$WORK/out"; then fail "it showed the flags' values"; fi
[ "$(inside docker network inspect --format '{{.Driver}} {{.Attachable}}' cowshed)" = "overlay true" ] || fail "no attachable overlay network"
inside docker exec "$(traefik_id)" wget -qO- http://127.0.0.1:8080/api/version >/dev/null || fail "the API does not answer inside"
if inside docker run --rm --network cowshed alpine wget -qO- -T 3 "http://$(traefik_id):8080/api/version" >/dev/null 2>&1; then fail "a neighbour reads the API"; fi
out_codes=$(inside sh -c 'grep -cv " 200$" /tmp/codes || true')
echo "the site missed $out_codes of its checks, 0.1 s apart"
[ "$(site)" = 200 ] || fail "the site does not answer after"
[ "$before_site" = "$(site_spec)" ] || fail "the site's service was changed"
[ "$(inside sh -c 'stat -c %a /root/.cowshed/backups/traefik-*')" = 700 ] || fail "the backup is readable by others"
inside sh -c 'grep -q traefik_traefik /root/.cowshed/backups/traefik-*/service.json' || fail "the spec was not backed up"
inside grep -q "adopted Swarm service traefik_traefik" /root/.cowshed/audit-traefik.log || fail "not in the audit"

echo "== again: nothing to do"
after_spec=$(spec)
cowshed proxy adopt --yes | tee "$WORK/out"
grep -q "nothing to do" "$WORK/out" || fail "it did more"
[ "$after_spec" = "$(spec)" ] || fail "it touched Traefik again"

echo "== a Cowshed app beside the site"
cowshed setup --dry-run | tee "$WORK/out"
grep -q "network cowshed, routes /cowshed-routes" "$WORK/out" || fail "setup does not see the folder and the network"
cowshed setup >/dev/null
cowshed deploy > "$WORK/out" || { cat "$WORK/out"; fail "the deploy failed"; }
grep -q "traffic goes to" "$WORK/out" || { cat "$WORK/out"; fail "the switch was not confirmed"; }
app() { inside curl -sk --resolve app.example:443:127.0.0.1 https://app.example/ || true; }
[ "$(app)" = one ] || fail "the new app does not answer"

echo "== a second version, switched with the site still up"
echo two > "$APP/version.txt"
git -C "$APP" commit -qam two
cowshed deploy > "$WORK/out" || { cat "$WORK/out"; fail "the second deploy failed"; }
[ "$(app)" = two ] || fail "the second version does not answer"
[ "$(site)" = 200 ] || fail "the site stopped answering"
[ "$after_spec" = "$(spec)" ] || fail "a deploy touched Traefik"

echo "== the stack deployed again by its owner keeps what adopt added? no: says so"
inside docker stack deploy --detach=false -q -c /opt/stacks/traefik.yml traefik >/dev/null 2>&1 || true
for _ in $(seq 60); do [ "$(site)" = 200 ] && break; sleep 1; done
cowshed setup --dry-run > "$WORK/out" 2>&1 || true
grep -q "cowshed proxy adopt" "$WORK/out" || { cat "$WORK/out"; fail "after the owner's redeploy, setup does not say to adopt again"; }

echo "e2e passed"
