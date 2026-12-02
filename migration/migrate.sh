#!/usr/bin/env bash
# =============================================================================
#  Marzban zero-downtime server move
#
#  Run on the OLD server as root. It reaches the NEW server over SSH.
#
#    bash migrate.sh check      read-only checks, changes nothing
#    bash migrate.sh prepare    copy everything to the new server and start a
#                               test copy there (old server is not touched;
#                               safe to run as many times as you like)
#    bash migrate.sh cutover    the real move (see README)
#    bash migrate.sh status     forwarding rules and traffic counters
#    bash migrate.sh rollback   undo the cutover (only right after it!)
#
#  Settings (environment variables):
#    OLD_IP=62.238.102.201  NEW_IP=167.233.17.38  NEW_SSH_PORT=22
#    DRAIN_MINUTES=10   minutes the old Xray keeps serving its already open
#                       connections after the cutover (0 = stop it at once)
#    UPDATE_HOSTS=1     rewrite OLD_IP -> NEW_IP in Marzban host addresses
#    EXTRA_PORTS=""     more ports to forward, e.g. "2096 3000-3010/udp"
# =============================================================================
set -Eeuo pipefail

OLD_IP="${OLD_IP:-62.238.102.201}"
NEW_IP="${NEW_IP:-167.233.17.38}"
NEW_SSH_PORT="${NEW_SSH_PORT:-22}"
NEW_SSH_USER="${NEW_SSH_USER:-root}"
DRAIN_MINUTES="${DRAIN_MINUTES:-10}"
UPDATE_HOSTS="${UPDATE_HOSTS:-1}"
EXTRA_PORTS="${EXTRA_PORTS:-}"
APP_DIR="${APP_DIR:-/opt/marzban}"
DATA_DIR="${DATA_DIR:-/var/lib/marzban}"
STATE_DIR="${STATE_DIR:-/root/marzban-migration}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-120}"

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
REMOTE_SELF="$STATE_DIR/migrate.sh"
FWD_BIN=/usr/local/sbin/nexra-forward
FWD_CONF=/etc/nexra-forward.conf
FWD_UNIT=/etc/systemd/system/nexra-forward.service

# ----------------------------------------------------------------------------
c_red()   { printf '\033[1;31m%s\033[0m\n' "$*"; }
c_green() { printf '\033[1;32m%s\033[0m\n' "$*"; }
c_yel()   { printf '\033[1;33m%s\033[0m\n' "$*"; }
step()    { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
info()    { printf '    %s\n' "$*"; }
warn()    { c_yel "    ! $*"; }
die()     { c_red "ERROR: $*"; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || die "run as root"; }

mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"

# ----------------------------------------------------------------------------
# Python run inside the Marzban container (it has Marzban's own config and
# SQLAlchemy, so it works the same for SQLite and MySQL/MariaDB).
# ----------------------------------------------------------------------------
read -r -d '' MZPY <<'PY' || true
import os, sys, re, json, base64
os.chdir("/code"); sys.path.insert(0, "/code")
import config as C
from sqlalchemy import create_engine, text
from sqlalchemy.engine import make_url

cmd = sys.argv[1]
url = make_url(C.SQLALCHEMY_DATABASE_URL)
kind = "sqlite" if url.drivername.startswith("sqlite") else (
    "mysql" if url.drivername.startswith(("mysql", "mariadb")) else url.drivername)

def engine():
    return create_engine(C.SQLALCHEMY_DATABASE_URL)

def q(sql, **kw):
    with engine().connect() as c:
        return c.execute(text(sql), kw).fetchall()

def ports_of(p):
    out = []
    if isinstance(p, int):
        out.append(str(p))
    elif isinstance(p, str):
        for part in p.split(","):
            part = part.strip()
            if re.fullmatch(r"\d+", part):
                out.append(part)
            elif re.fullmatch(r"\d+-\d+", part):
                out.append(part.replace("-", ":"))
    return out

def local_only(listen):
    if not listen:
        return False
    l = str(listen)
    return l.startswith("127.") or l in ("localhost", "::1") or l.startswith("@") or "/" in l

if cmd == "info":
    print("DB_KIND=" + kind)
    if kind == "sqlite":
        print("SQLITE_PATH=" + os.path.abspath(url.database or ""))
    else:
        print("DB_NAME=%s" % (url.database or ""))
        print("DB_USER=%s" % (url.username or ""))
        print("DB_HOST=%s" % (url.host or ""))
        print("DB_PORT=%s" % (url.port or 3306))
        print("DB_PASS_B64=" + base64.b64encode((url.password or "").encode()).decode())
    print("API_HOST=%s" % (C.UVICORN_HOST or ""))
    print("API_PORT=%s" % C.UVICORN_PORT)
    print("API_UDS=%s" % (C.UVICORN_UDS or ""))
    print("API_SSL=%s" % (1 if C.UVICORN_SSL_CERTFILE else 0))
    print("SSL_CERT=%s" % (C.UVICORN_SSL_CERTFILE or ""))
    print("SSL_KEY=%s" % (C.UVICORN_SSL_KEYFILE or ""))
    xj = os.path.abspath(C.XRAY_JSON)
    print("XRAY_JSON=" + xj)
    try:
        import commentjson as cj
        cfg = cj.loads(open(xj, encoding="utf-8").read())
    except Exception as e:
        cfg = {}
        print("WARN=cannot read %s: %s" % (xj, e))
    for ib in cfg.get("inbounds", []) or []:
        listen = ib.get("listen", "")
        pl = ports_of(ib.get("port"))
        print("INBOUND=%s|%s|%s|%s" % (ib.get("tag", ""), ib.get("protocol", ""), listen or "0.0.0.0", ",".join(pl) or str(ib.get("port"))))
        if not local_only(listen):
            for p in pl:
                print("FWD_PORT=" + p)
        for c in (((ib.get("streamSettings") or {}).get("tlsSettings") or {}).get("certificates") or []):
            for k in ("certificateFile", "keyFile"):
                if c.get(k):
                    print("CERT_FILE=" + c[k])
    try:
        for a, p, ap in q("SELECT address, port, api_port FROM nodes"):
            print("NODE=%s %s %s" % (a, p, ap))
    except Exception:
        pass
    print("USERS=%s" % q("SELECT COUNT(*) FROM users")[0][0])
    for (a,) in q("SELECT DISTINCT address FROM hosts"):
        print("HOST_ADDR=%s" % a)

elif cmd == "count":
    n, m = q("SELECT COUNT(*), COALESCE(MAX(id),0) FROM users")[0]
    print("%s %s" % (n, m))

elif cmd == "sqlite-snapshot":
    import sqlite3
    src = sqlite3.connect(os.path.abspath(url.database), timeout=60)
    dst = sqlite3.connect(sys.argv[2])
    src.backup(dst)
    ok = dst.execute("PRAGMA integrity_check").fetchone()[0]
    dst.close(); src.close()
    if ok != "ok":
        sys.exit("snapshot integrity check failed: %s" % ok)
    print("ok")

elif cmd == "update-hosts":
    old, new = sys.argv[2], sys.argv[3]
    with engine().begin() as c:
        r = c.execute(text("UPDATE hosts SET address = REPLACE(address, :o, :n) WHERE address LIKE :l"),
                      {"o": old, "n": new, "l": "%" + old + "%"})
        print(r.rowcount)
else:
    sys.exit("unknown command " + cmd)
PY

# ----------------------------------------------------------------------------
# docker compose helpers (same project name and folders on both servers)
# ----------------------------------------------------------------------------
detect_project() {
    [ -n "${PROJECT:-}" ] && return 0
    PROJECT="$(docker ps -a --filter label=com.docker.compose.service=marzban \
        --format '{{.Label "com.docker.compose.project"}}' | head -1)"
    PROJECT="${PROJECT:-marzban}"
}
dc() { docker compose -p "$PROJECT" -f "$APP_DIR/docker-compose.yml" --project-directory "$APP_DIR" "$@"; }
mz_cid() { dc ps -q marzban 2>/dev/null | head -1; }
mz_running() { local c; c="$(mz_cid)"; [ -n "$c" ] && [ "$(docker inspect -f '{{.State.Running}}' "$c")" = true ]; }
db_service() { dc config --services 2>/dev/null | grep -xE 'mysql|mariadb' | head -1 || true; }

# python helper: in the running container, or a throwaway one when stopped
mzpy() {
    local c; c="$(mz_cid)"
    if [ -n "$c" ] && mz_running; then
        printf '%s' "$MZPY" | docker exec -i "$c" python3 - "$@"
    else
        printf '%s' "$MZPY" | dc run --rm --no-deps -T --entrypoint python3 marzban - "$@"
    fi
}

load_info() {
    INFO="$(mzpy info)" || die "could not read Marzban settings from its container"
    _get() { printf '%s\n' "$INFO" | sed -n "s/^$1=//p" | head -1; }
    DB_KIND="$(_get DB_KIND)"; SQLITE_PATH="$(_get SQLITE_PATH)"
    DB_NAME="$(_get DB_NAME)"; DB_USER="$(_get DB_USER)"; DB_PASS="$(_get DB_PASS_B64 | base64 -d 2>/dev/null || true)"
    API_HOST="$(_get API_HOST)"; API_PORT="$(_get API_PORT)"; API_UDS="$(_get API_UDS)"; API_SSL="$(_get API_SSL)"
    SSL_CERT="$(_get SSL_CERT)"; SSL_KEY="$(_get SSL_KEY)"; XRAY_JSON="$(_get XRAY_JSON)"
    USERS="$(_get USERS)"
    FWD_PORTS="$( { printf '%s\n' "$INFO" | sed -n 's/^FWD_PORT=//p'; echo "$API_PORT"; for p in $EXTRA_PORTS; do echo "${p%%/*}" | tr - :; done; } | sort -u -n | tr '\n' ' ')"
    NODES="$(printf '%s\n' "$INFO" | sed -n 's/^NODE=//p')"
    CERT_FILES="$(printf '%s\n' "$INFO" | sed -n 's/^CERT_FILE=//p'; [ -n "$SSL_CERT" ] && echo "$SSL_CERT"; [ -n "$SSL_KEY" ] && echo "$SSL_KEY"; true)"
}

api_url() { # $1 = ip
    if [ "$API_SSL" = 1 ]; then echo "https://$1:$API_PORT/"; else echo "http://$1:$API_PORT/"; fi
}
http_code() { curl -sk -o /dev/null -m 5 -w '%{http_code}' "$1" 2>/dev/null || true; }

# ----------------------------------------------------------------------------
# SSH to the new server
# ----------------------------------------------------------------------------
SSH_OPTS=(-p "$NEW_SSH_PORT" -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=15
          -o ControlMaster=auto -o "ControlPath=$STATE_DIR/ssh-%C" -o ControlPersist=20m)
rsh() { ssh "${SSH_OPTS[@]}" "$NEW_SSH_USER@$NEW_IP" "$@"; }
RSYNC_SSH="ssh ${SSH_OPTS[*]}"
# run a subcommand of this same script on the new server
remote() {
    rsh "OLD_IP='$OLD_IP' NEW_IP='$NEW_IP' APP_DIR='$APP_DIR' DATA_DIR='$DATA_DIR' STATE_DIR='$STATE_DIR' HEALTH_TIMEOUT='$HEALTH_TIMEOUT' PROJECT='$PROJECT' bash '$REMOTE_SELF' _remote $*"
}

ensure_ssh() {
    if ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$NEW_SSH_USER@$NEW_IP" true 2>/dev/null; then return 0; fi
    step "Setting up SSH key access to the new server ($NEW_IP)"
    [ -f /root/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519
    info "enter the root password of the NEW server once:"
    ssh-copy-id -i /root/.ssh/id_ed25519.pub -p "$NEW_SSH_PORT" -o StrictHostKeyChecking=accept-new "$NEW_SSH_USER@$NEW_IP"
    ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$NEW_SSH_USER@$NEW_IP" true || die "SSH to $NEW_IP still fails"
}

push_self() { rsh "mkdir -p '$STATE_DIR' && chmod 700 '$STATE_DIR'"; rsync -a -e "$RSYNC_SSH" "$SELF" "$NEW_SSH_USER@$NEW_IP:$REMOTE_SELF"; }

# ----------------------------------------------------------------------------
# firewall pieces on the OLD server
# ----------------------------------------------------------------------------
ipt_chain() { # table chain parent position  -> (re)create chain and jump
    local t=$1 ch=$2 parent=$3
    iptables -t "$t" -N "$ch" 2>/dev/null || iptables -t "$t" -F "$ch"
    iptables -t "$t" -C "$parent" -j "$ch" 2>/dev/null || iptables -t "$t" -I "$parent" 1 -j "$ch"
}
ipt_drop_chain() { # table chain parent
    local t=$1 ch=$2 parent=$3
    while iptables -t "$t" -D "$parent" -j "$ch" 2>/dev/null; do :; done
    iptables -t "$t" -F "$ch" 2>/dev/null || true
    iptables -t "$t" -X "$ch" 2>/dev/null || true
}

# keep Marzban from talking to its nodes (so two panels never fight over them)
nodes_block() { # on|off
    ipt_drop_chain filter NXMIG_NODES OUTPUT
    [ "$1" = on ] || return 0
    [ -n "${NODES:-}" ] || return 0
    ipt_chain filter NXMIG_NODES OUTPUT
    while read -r addr p ap; do
        [ -n "$addr" ] || continue
        iptables -A NXMIG_NODES -d "$addr" -p tcp -m multiport --dports "$p,$ap" -j REJECT --reject-with tcp-reset \
            || warn "could not block node $addr"
    done <<<"$NODES"
}

# API freeze: new connections to the API wait (SYN dropped, clients retry),
# open keep-alive connections are reset so nothing more reaches the old DB.
freeze() { # on|off
    ipt_drop_chain raw NXMIG_FREEZE PREROUTING
    ipt_drop_chain raw NXMIG_FREEZE_OUT OUTPUT
    [ "$1" = on ] || return 0
    ipt_chain raw NXMIG_FREEZE PREROUTING
    iptables -t raw -A NXMIG_FREEZE -p tcp --dport "$API_PORT" --syn -m addrtype --dst-type LOCAL -j DROP
    ipt_chain raw NXMIG_FREEZE_OUT OUTPUT
    iptables -t raw -A NXMIG_FREEZE_OUT -p tcp --dport "$API_PORT" --syn -m addrtype --dst-type LOCAL -j DROP
    ipt_chain filter NXMIG_APIRST INPUT
    iptables -A NXMIG_APIRST -p tcp --dport "$API_PORT" -m addrtype --dst-type LOCAL -j REJECT --reject-with tcp-reset
}
apirst_off() { ipt_drop_chain filter NXMIG_APIRST INPUT; }

# ----------------------------------------------------------------------------
# the forwarder installed on the OLD server (standalone, survives reboots)
# ----------------------------------------------------------------------------
write_forwarder() {
cat >"$FWD_BIN" <<'FWD'
#!/usr/bin/env bash
# nexra-forward: sends Marzban traffic that still arrives at this (old) server
# to the new server. Connections that were already open before "apply" are not
# touched. Settings: /etc/nexra-forward.conf
set -uo pipefail
CONF=/etc/nexra-forward.conf
[ -f "$CONF" ] || { echo "missing $CONF"; exit 1; }
. "$CONF"   # NEW_IP, PORTS, API_PORT, NODES

del() { local t=$1 ch=$2 parent=$3
    while iptables -t "$t" -D "$parent" -j "$ch" 2>/dev/null; do :; done
    iptables -t "$t" -F "$ch" 2>/dev/null; iptables -t "$t" -X "$ch" 2>/dev/null; true; }
add() { local t=$1 ch=$2 parent=$3
    iptables -t "$t" -N "$ch" 2>/dev/null || iptables -t "$t" -F "$ch"
    iptables -t "$t" -C "$parent" -j "$ch" 2>/dev/null || iptables -t "$t" -I "$parent" 1 -j "$ch"; }

remove() {
    del nat NXF_PRE PREROUTING; del nat NXF_OUT OUTPUT; del nat NXF_POST POSTROUTING
    del filter NXF_FWD FORWARD; del filter NXF_IN INPUT; del filter NXF_NODES OUTPUT
    del raw NXF_LO PREROUTING
}

apply() {
    remove
    sysctl -qw net.ipv4.ip_forward=1
    sysctl -qw net.ipv4.conf.all.route_localnet=1
    add raw NXF_LO PREROUTING
    # route_localnet must never let outside packets reach 127.0.0.0/8
    iptables -t raw -A NXF_LO ! -i lo -d 127.0.0.0/8 -j DROP
    # return path first, so no connection is ever redirected without it
    add nat NXF_POST POSTROUTING
    iptables -t nat -A NXF_POST -d "$NEW_IP" -m conntrack --ctstate DNAT -j MASQUERADE
    add filter NXF_FWD FORWARD
    iptables -A NXF_FWD -d "$NEW_IP" -m conntrack --ctstate DNAT -j ACCEPT
    iptables -A NXF_FWD -s "$NEW_IP" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    add nat NXF_PRE PREROUTING
    add nat NXF_OUT OUTPUT
    for p in $PORTS; do
        for proto in tcp udp; do
            iptables -t nat -A NXF_PRE -p $proto --dport "$p" -m addrtype --dst-type LOCAL -j DNAT --to-destination "$NEW_IP"
            iptables -t nat -A NXF_OUT -p $proto --dport "$p" -m addrtype --dst-type LOCAL -j DNAT --to-destination "$NEW_IP"
        done
    done
    # an API connection that is not forwarded would reach the old Marzban: reset it
    add filter NXF_IN INPUT
    iptables -A NXF_IN -p tcp --dport "$API_PORT" -m addrtype --dst-type LOCAL -j REJECT --reject-with tcp-reset
    # the old Marzban must never reconnect to the nodes
    if [ -n "${NODES:-}" ]; then
        add filter NXF_NODES OUTPUT
        for n in $NODES; do
            iptables -A NXF_NODES -d "${n%%:*}" -p tcp -m multiport --dports "${n#*:}" -j REJECT --reject-with tcp-reset
        done
    fi
}

status() {
    echo "new server: $NEW_IP   ports: $PORTS"
    iptables -t nat -L NXF_PRE -n -v 2>/dev/null | awk 'NR<=2 || $1+0>0'
    command -v conntrack >/dev/null && echo "forwarded connections now: $(conntrack -L -d "$NEW_IP" 2>/dev/null | grep -c . || true)"
}

case "${1:-}" in
    apply) apply ;; remove) remove ;; status) status ;;
    *) echo "usage: $0 apply|remove|status"; exit 1 ;;
esac
FWD
chmod 755 "$FWD_BIN"
}

install_forwarder() {
    write_forwarder
    local nodes=""
    while read -r addr p ap; do [ -n "$addr" ] && nodes+="$addr:$p,$ap "; done <<<"${NODES:-}"
    cat >"$FWD_CONF" <<EOF
# written by marzban migrate.sh on $(date -u +%FT%TZ)
NEW_IP="$NEW_IP"
PORTS="$FWD_PORTS"
API_PORT="$API_PORT"
NODES="$nodes"
EOF
    "$FWD_BIN" apply
    printf 'net.ipv4.ip_forward=1\nnet.ipv4.conf.all.route_localnet=1\n' >/etc/sysctl.d/99-nexra-forward.conf
    if command -v systemctl >/dev/null && [ -d /run/systemd/system ]; then
        cat >"$FWD_UNIT" <<EOF
[Unit]
Description=Forward Marzban traffic from this old server to $NEW_IP
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$FWD_BIN apply
ExecStop=$FWD_BIN remove

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable -q nexra-forward
        systemctl start nexra-forward 2>/dev/null || true
    else
        warn "no systemd: run '$FWD_BIN apply' after every reboot"
    fi
}

# ----------------------------------------------------------------------------
# remote (new server) side
# ----------------------------------------------------------------------------
r_main() {
    local sub=$1; shift
    detect_project
    case "$sub" in
    stop)
        dc down --remove-orphans >/dev/null 2>&1 || true ;;
    nodes)  # on|off "addr p ap" lines on stdin
        NODES="$(cat)"; nodes_block "$1" ;;
    staging-env)  # disable telegram/webhooks so the test copy never talks to anyone
        sed -i -E 's/^([[:space:]]*(TELEGRAM_API_TOKEN|WEBHOOK_ADDRESS|DISCORD_WEBHOOK_URL)[[:space:]]*=)/#NXMIG_STAGING# \1/' "$APP_DIR/.env" ;;
    replace-ip)   # OLD_IP -> NEW_IP in .env and the Xray config
        local f n
        for f in "$APP_DIR/.env" "$1"; do
            [ -f "$f" ] || continue
            n=$(grep -c -F "$OLD_IP" "$f" || true)
            if [ "$n" -gt 0 ]; then sed -i "s/${OLD_IP//./\\.}/$NEW_IP/g" "$f"; echo "    $f: replaced $OLD_IP on $n line(s)"; fi
        done ;;
    restore-sqlite)  # $1 = uploaded snapshot, $2 = db path
        rm -f "$2" "$2-wal" "$2-shm" "$2-journal"
        mv "$1" "$2" ;;
    restore-mysql)   # dump on stdin; $1 = db service, $2 = user, $3 = b64 pass
        local svc=$1 user=$2 pass cid
        pass="$(printf '%s' "$3" | base64 -d)"
        dc up -d "$svc" >/dev/null
        cid="$(dc ps -q "$svc")"
        for _ in $(seq 1 90); do
            docker exec -e MYSQL_PWD="$pass" "$cid" sh -c 'c=$(command -v mariadb || command -v mysql); $c -u"$0" -h127.0.0.1 -e "SELECT 1"' "$user" >/dev/null 2>&1 && break
            sleep 2
        done
        gunzip | docker exec -i -e MYSQL_PWD="$pass" "$cid" sh -c 'c=$(command -v mariadb || command -v mysql); exec $c -u"$0" -h127.0.0.1' "$user" ;;
    update-hosts)
        mzpy update-hosts "$OLD_IP" "$NEW_IP" ;;
    count)
        mzpy count ;;
    start)  # $1 = api url, rest = tcp ports that must listen
        local url=$1; shift
        dc up -d >/dev/null 2>&1
        wait_healthy "$url" "$@" ;;
    check-ports)
        local p busy=""
        for p in "$@"; do ss -Hltnu "sport = :${p%%:*}" 2>/dev/null | grep -q . && busy+="${p} "; done
        echo "$busy" ;;
    *) die "unknown remote command $sub" ;;
    esac
}

wait_healthy() { # url ports...
    local url=$1; shift
    local t=0 code cid ok p
    while [ $t -lt "$HEALTH_TIMEOUT" ]; do
        sleep 3; t=$((t + 3))
        cid="$(mz_cid)"; [ -n "$cid" ] || continue
        [ "$(docker inspect -f '{{.State.Running}}' "$cid")" = true ] || continue
        code="$(http_code "$url")"
        [ -n "$code" ] && [ "$code" != 000 ] || continue
        ok=1
        for p in "$@"; do
            case "$p" in *:*) continue ;; esac
            ss -Hltn "sport = :$p" | grep -q . || { ok=0; break; }
        done
        [ $ok = 1 ] && { echo "healthy after ${t}s (HTTP $code)"; return 0; }
    done
    echo "not healthy after ${HEALTH_TIMEOUT}s"; dc logs --tail 40 marzban 2>&1 | sed 's/^/      /'
    return 1
}

# ----------------------------------------------------------------------------
# shared steps
# ----------------------------------------------------------------------------
preflight() {
    need_root
    for b in docker curl ssh rsync iptables ss base64 gzip; do
        command -v "$b" >/dev/null || {
            if [ "$b" = rsync ] && command -v apt-get >/dev/null; then apt-get install -y -qq rsync >/dev/null; else die "'$b' is missing"; fi; }
    done
    [ -f "$APP_DIR/docker-compose.yml" ] || die "$APP_DIR/docker-compose.yml not found (set APP_DIR=...)"
    [ -f "$APP_DIR/.env" ] || die "$APP_DIR/.env not found"
    detect_project
    mz_running || die "Marzban is not running on this server"
    ! command -v ip >/dev/null || ip -4 addr | grep -qF " $OLD_IP/" || warn "$OLD_IP is not on any interface here (is this really the old server?)"
    load_info
    case "$DB_KIND" in
        sqlite) case "$SQLITE_PATH" in "$DATA_DIR"/*) ;; *) die "SQLite file $SQLITE_PATH is not under $DATA_DIR";; esac ;;
        mysql)  DB_SVC="$(db_service)"; [ -n "$DB_SVC" ] || die "MySQL is not a service in $APP_DIR/docker-compose.yml (external DB: not handled, send the audit)";;
        *) die "unsupported database type: $DB_KIND" ;;
    esac
    [ -z "$API_UDS" ] || die "Marzban listens on a unix socket (behind nginx); this layout needs a manual plan - send the audit output"
    case "$API_HOST" in 127.*|localhost|::1) die "Marzban API listens only on $API_HOST (behind a reverse proxy); send the audit output";; esac
    # every forwarded tcp port must belong to Marzban/Xray here, not another program
    local p owner bad=""
    for p in $FWD_PORTS; do
        case "$p" in *:*) continue ;; esac
        owner="$(ss -Hltnp "sport = :$p" 2>/dev/null | grep -o 'users:(("[^"]*' | head -1 | sed 's/.*"//' || true)"
        case "$owner" in ""|xray|python*|uvicorn|marzban) ;; *) bad+="$p($owner) " ;; esac
    done
    [ -z "$bad" ] || die "these ports belong to other programs, not Marzban: $bad- send the audit output"
}

show_plan() {
    info "Marzban project: $PROJECT   database: $DB_KIND   users: $USERS"
    info "API: $(api_url "$OLD_IP")"
    info "ports to move/forward: $FWD_PORTS"
    if [ -n "$NODES" ]; then info "nodes: $(echo "$NODES" | awk '{printf "%s ", $1}')"; else info "nodes: none"; fi
    local hosts; hosts="$(printf '%s\n' "$INFO" | sed -n 's/^HOST_ADDR=//p' | tr '\n' ' ')"
    info "host addresses in subscriptions: $hosts"
    printf '%s\n' "$INFO" | sed -n 's/^WARN=//p' | while read -r w; do warn "$w"; done
}

sync_files() {
    local excl=(--exclude "/${SQLITE_PATH#"$DATA_DIR"/}" --exclude "/${SQLITE_PATH#"$DATA_DIR"/}-*" --exclude '.nxmig-*')
    [ "$DB_KIND" = sqlite ] || excl=(--exclude '.nxmig-*')
    rsh "mkdir -p '$APP_DIR' '$DATA_DIR'"
    rsync -aH --numeric-ids --delete -e "$RSYNC_SSH" "$APP_DIR/" "$NEW_SSH_USER@$NEW_IP:$APP_DIR/"
    rsync -aH --numeric-ids --delete "${excl[@]}" -e "$RSYNC_SSH" "$DATA_DIR/" "$NEW_SSH_USER@$NEW_IP:$DATA_DIR/"
    [ -f /usr/local/bin/marzban ] && rsync -a -e "$RSYNC_SSH" /usr/local/bin/marzban "$NEW_SSH_USER@$NEW_IP:/usr/local/bin/marzban"
    # other host files the containers use (bind mounts, certificates) outside the two folders
    local extra=() f cid
    for cid in $(dc ps -q); do
        while read -r f; do extra+=("$f"); done < <(docker inspect -f '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}|{{.Destination}}{{"\n"}}{{end}}{{end}}' "$cid" \
            | awk -F'|' '$2 != "/var/lib/mysql" && $1 != "" {print $1}')
    done
    while read -r f; do [ -n "$f" ] && extra+=("$f"); done <<<"$CERT_FILES"
    local list=()
    for f in "${extra[@]}"; do
        case "$f" in "$APP_DIR"|"$APP_DIR"/*|"$DATA_DIR"|"$DATA_DIR"/*|/var/lib/mysql*|/var/run/*|/run/*|/etc/localtime|/etc/timezone) continue ;; esac
        [ -e "$f" ] && list+=("$f")
    done
    if [ ${#list[@]} -gt 0 ]; then
        info "extra paths: ${list[*]}"
        rsync -aH --numeric-ids -R --copy-links -e "$RSYNC_SSH" "${list[@]}" "$NEW_SSH_USER@$NEW_IP:/"
    fi
}

sync_images() {
    local cid img id
    for cid in $(dc ps -aq); do
        img="$(docker inspect -f '{{.Config.Image}}' "$cid")"; id="$(docker inspect -f '{{.Image}}' "$cid")"
        if [ "$(rsh "docker image inspect -f '{{.Id}}' '$img' 2>/dev/null" || true)" = "$id" ]; then
            info "image $img already on the new server"
        else
            info "copying image $img"
            docker save "$img" | gzip -1 | rsh "gunzip | docker load" >/dev/null
        fi
    done
}

db_to_new() { # copy a consistent database snapshot to the new server
    if [ "$DB_KIND" = sqlite ]; then
        local snap="$DATA_DIR/.nxmig-snapshot.sqlite3"
        rm -f "$snap"
        mzpy sqlite-snapshot "$snap" >/dev/null
        rsync -a -e "$RSYNC_SSH" "$snap" "$NEW_SSH_USER@$NEW_IP:$DATA_DIR/.nxmig-upload.sqlite3"
        rm -f "$snap"
        remote restore-sqlite "'$DATA_DIR/.nxmig-upload.sqlite3'" "'$SQLITE_PATH'"
    else
        local cid; cid="$(dc ps -q "$DB_SVC")"
        docker exec -e MYSQL_PWD="$DB_PASS" "$cid" sh -c \
            'd=$(command -v mariadb-dump || command -v mysqldump); exec $d -u"$0" -h127.0.0.1 --single-transaction --quick --routines --triggers --add-drop-database --databases "$1"' \
            "$DB_USER" "$DB_NAME" | gzip -1 | remote restore-mysql "$DB_SVC" "'$DB_USER'" "$(printf '%s' "$DB_PASS" | base64 -w0)"
    fi
}

nodes_lines() { printf '%s\n' "${NODES:-}"; }

# ----------------------------------------------------------------------------
cmd_check() {
    step "Checking the old server"
    preflight
    show_plan
    step "Checking the new server"
    if ssh "${SSH_OPTS[@]}" -o BatchMode=yes -o ConnectTimeout=8 "$NEW_SSH_USER@$NEW_IP" true 2>/dev/null; then
        c_green "    SSH to $NEW_IP works"
        rsh 'command -v docker >/dev/null && docker --version || echo "docker: not installed yet (prepare installs it)"' | sed 's/^/    /'
    else
        warn "no key-based SSH to $NEW_IP yet (prepare will ask for its password once)"
    fi
    c_green "check finished, nothing was changed"
}

cmd_prepare() {
    step "1/7 Checks"
    preflight; show_plan
    ensure_ssh
    step "2/7 Docker and tools on the new server"
    rsh 'command -v docker >/dev/null || curl -fsSL https://get.docker.com | sh >/dev/null' || die "docker install failed on the new server"
    rsh 'command -v rsync >/dev/null && command -v curl >/dev/null || (apt-get update -qq && apt-get install -y -qq rsync curl) >/dev/null'
    rsh 'docker compose version >/dev/null' || die "docker compose plugin missing on the new server"
    push_self
    remote stop
    local busy; busy="$(remote check-ports $FWD_PORTS)"
    [ -z "$busy" ] || die "on the new server these ports are already used by something else: $busy"
    step "3/7 Copying Docker images (same exact Marzban version)"
    sync_images
    step "4/7 Copying files ($APP_DIR, $DATA_DIR, certificates, custom patches)"
    sync_files
    step "5/7 Test copy isolation: no Telegram/webhooks, no access to nodes"
    remote staging-env
    nodes_lines | remote nodes on
    remote replace-ip "'$XRAY_JSON'"
    step "6/7 Copying the database (online snapshot, old server keeps running)"
    db_to_new
    step "7/7 Starting the test copy on the new server"
    remote start "'$(api_url "$NEW_IP")'" $FWD_PORTS || die "the test copy did not start, see the log above"
    local cnt; cnt="$(remote count)"
    info "users on the new server: ${cnt%% *} (old server: $USERS)"
    date -u +%FT%TZ >"$STATE_DIR/prepared"
    c_green "
    prepare finished. The old server was not touched.
    A test copy is running on $NEW_IP (Telegram/webhooks off, nodes blocked).
    Test it: dashboard at $(api_url "$NEW_IP")dashboard/ , or take a
    config and put $NEW_IP as its address - it must connect.
    When ready: bash $SELF cutover"
}

cmd_cutover() {
    [ -f "$STATE_DIR/prepared" ] || die "run 'prepare' first"
    [ -n "${TMUX:-}${STY:-}" ] || [ "${FORCE_NO_TMUX:-0}" = 1 ] || die "run the cutover inside tmux so a dropped SSH session cannot stop it halfway:
       apt-get install -y tmux && tmux new -s move      (then run the command again)"
    trap '' HUP
    step "Checks"
    preflight; show_plan
    ensure_ssh; push_self
    echo
    c_yel "    The API will pause for about 30-60 s; VPN users stay connected."
    c_yel "    Old Xray keeps its open connections for $DRAIN_MINUTES min, new ones go to $NEW_IP."
    if [ -t 0 ]; then read -r -p "    Type YES to start the cutover: " a; [ "$a" = YES ] || die "cancelled"; fi
    local t0; t0=$(date +%s)

    step "1/7 Final file sync (new server copy is stopped first)"
    remote stop
    local busy; busy="$(remote check-ports $FWD_PORTS)"
    [ -z "$busy" ] || die "on the new server these ports are used by something else: $busy (nothing was changed)"
    sync_images
    sync_files
    nodes_lines | remote nodes on
    remote replace-ip "'$XRAY_JSON'"

    rollback_quick() {
        c_red "    something failed - restoring the old server as it was"
        remote stop || true
        nodes_lines | remote nodes on || true
        freeze off; apirst_off
        c_red "    old server is serving again, nodes were never touched, nothing was lost."
        c_red "    Fix the problem and run cutover again."
        exit 1
    }
    trap rollback_quick ERR

    step "2/7 Freezing the API on the old server (VPN keeps working)"
    freeze on
    sleep 2   # let in-flight requests finish
    local before; before="$(mzpy count)"
    info "users at freeze: ${before%% *} (max id ${before##* })"

    step "3/7 Copying the final database"
    db_to_new
    if [ "$UPDATE_HOSTS" = 1 ]; then
        local n; n="$(remote update-hosts | tail -1)"
        info "host addresses changed $OLD_IP -> $NEW_IP: $n"
    fi

    step "4/7 Starting Marzban on the new server (nodes still with the old panel)"
    remote start "'$(api_url "$NEW_IP")'" $FWD_PORTS
    local after; after="$(remote count)"
    info "users on the new server: ${after%% *} (max id ${after##* })"
    [ "$after" = "$before" ] || { c_red "    user count differs ($before vs $after)"; false; }

    step "5/7 Forwarding the old IP to the new server"
    install_forwarder          # also cuts the old panel off the nodes for good
    freeze off
    apirst_off                 # the forwarder has its own reset rule
    trap - ERR
    nodes_lines | remote nodes off   # the new panel takes the nodes over now
    local code; code="$(http_code "$(api_url "$OLD_IP")")"
    info "API through the old IP answers: HTTP $code"
    c_green "    cutover done in $(( $(date +%s) - t0 ))s - everything now runs on $NEW_IP"
    date -u +%FT%TZ >"$STATE_DIR/cutover"
    if [ -n "$NODES" ]; then
        info "waiting for the new panel to connect the nodes..."
        local addr p _ap w
        while read -r addr p _ap; do
            [ -n "$addr" ] || continue
            for w in $(seq 1 12); do
                rsh "ss -Htn state established 'dport = :$p' | grep -q ." && break
                sleep 5
            done
            if [ "$w" -lt 12 ]; then info "node $addr: connected to the new panel"
            else warn "node $addr: not connected yet - check its firewall allows $NEW_IP on ports $p,$_ap"; fi
        done <<<"$NODES"
    fi

    step "6/7 Letting open connections on the old Xray finish ($DRAIN_MINUTES min)"
    local left=$(( DRAIN_MINUTES * 60 ))
    while [ $left -gt 0 ]; do
        local open; open="$(ss -Htn state established 2>/dev/null | awk -v ports=" $FWD_PORTS " '{split($3,a,":"); if (index(ports, " " a[length(a)] " ")) n++} END{print n+0}')"
        printf '\r    %4ss left, connections still on the old Xray: %-6s' "$left" "$open"
        [ "$open" = 0 ] && break
        sleep 10; left=$((left - 10))
    done
    echo

    step "7/7 Stopping the old Marzban"
    dc down >/dev/null 2>&1 || true
    mv "$APP_DIR/docker-compose.yml" "$APP_DIR/docker-compose.yml.migrated"
    echo "Moved to $NEW_IP on $(date -u +%FT%TZ). Do NOT start Marzban here again." >"$APP_DIR/MOVED_TO_$NEW_IP.txt"
    c_green "
    All done. Marzban runs on $NEW_IP; this server forwards whatever still
    comes to $OLD_IP (service: nexra-forward). Next steps are in the README:
    DNS records, nodes firewall, bots/panel URLs, cron backups, monitoring agent."
}

cmd_status() {
    if [ -x "$FWD_BIN" ]; then "$FWD_BIN" status; else echo "forwarder not installed"; fi
    iptables -t raw -S NXMIG_FREEZE 2>/dev/null | grep -q -- -A && c_yel "API FREEZE IS ON (run: $SELF rollback)"
    true
}

cmd_rollback() {
    need_root; detect_project
    c_yel "Rollback brings Marzban back on THIS server with ITS database."
    c_yel "Users created or changed on the new server after the cutover are NOT copied back."
    if [ -t 0 ]; then read -r -p "Type YES to roll back: " a; [ "$a" = YES ] || die "cancelled"; fi
    [ -x "$FWD_BIN" ] && "$FWD_BIN" remove
    if command -v systemctl >/dev/null && [ -f "$FWD_UNIT" ]; then systemctl disable -q --now nexra-forward 2>/dev/null || true; rm -f "$FWD_UNIT"; systemctl daemon-reload; fi
    freeze off 2>/dev/null || true; apirst_off; ipt_drop_chain filter NXMIG_NODES OUTPUT
    [ -f "$APP_DIR/docker-compose.yml.migrated" ] && mv "$APP_DIR/docker-compose.yml.migrated" "$APP_DIR/docker-compose.yml"
    rm -f "$APP_DIR"/MOVED_TO_*.txt
    mz_running || dc up -d >/dev/null 2>&1
    if ssh "${SSH_OPTS[@]}" -o BatchMode=yes -o ConnectTimeout=8 "$NEW_SSH_USER@$NEW_IP" true 2>/dev/null; then push_self; remote stop; else warn "could not stop Marzban on $NEW_IP - stop it there by hand (cd $APP_DIR && docker compose down)"; fi
    rm -f "$STATE_DIR/cutover"
    c_green "rolled back: Marzban runs on this server again"
}

# ----------------------------------------------------------------------------
case "${1:-}" in
    _remote) shift; r_main "$@" ;;
    check) cmd_check ;;
    prepare) cmd_prepare 2>&1 | tee -a "$STATE_DIR/prepare-$(date +%F).log"; exit "${PIPESTATUS[0]}" ;;
    cutover) cmd_cutover 2>&1 | tee -a "$STATE_DIR/cutover-$(date +%F).log"; exit "${PIPESTATUS[0]}" ;;
    status) cmd_status ;;
    rollback) cmd_rollback ;;
    *) sed -n '2,25p' "$SELF"; exit 1 ;;
esac
