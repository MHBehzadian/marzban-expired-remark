#!/usr/bin/env bash
# Read-only inventory of a server before moving it. Changes nothing.
# Secrets (tokens, passwords, keys) are masked so the report can be shared.
#   bash audit.sh            -> prints the report and saves it in /root/server-audit-*.txt
OLD_IP="${OLD_IP:-62.238.102.201}"
OUT="/root/server-audit-$(date +%F-%H%M).txt"
APP_DIR="${APP_DIR:-/opt/marzban}"

mask() { sed -E \
    -e 's/((TOKEN|PASS|PASSWORD|SECRET|KEY|PWD|API_KEY|PRIVATE)[A-Z_]*[[:space:]]*[=:][[:space:]]*)["'"'"']?[^"'"'"'[:space:]]+["'"'"']?/\1***/Ig' \
    -e 's#(://[^:/@[:space:]]+:)[^@[:space:]]+@#\1***@#g' \
    -e 's/("(privateKey|password|id|secret)"[[:space:]]*:[[:space:]]*")[^"]+"/\1***"/g' \
    -e 's/[0-9]{8,10}:[A-Za-z0-9_-]{30,}/***bot-token***/g'; }
sec() { printf '\n######## %s\n' "$*"; }
run() { timeout 20 bash -c "$*" 2>&1 | mask; }

{
sec "SYSTEM"
run 'hostname; cat /etc/os-release | head -2; uptime; nproc; free -h | head -2; df -h -x tmpfs -x overlay | head'
run 'ip -br addr'

sec "LISTENING PORTS (program per port)"
run 'ss -Htulpn | awk "{print \$1, \$5, \$7}" | sort -u'

sec "DOCKER CONTAINERS"
run 'docker ps -a --format "{{.Names}} | {{.Image}} | {{.Status}} | project={{.Label \"com.docker.compose.project\"}} dir={{.Label \"com.docker.compose.project.working_dir\"}}"'
sec "DOCKER BIND MOUNTS"
run 'for c in $(docker ps -q); do echo "$(docker inspect -f "{{.Name}}" $c): $(docker inspect -f "{{range .Mounts}}{{.Source}}->{{.Destination}} {{end}}" $c)"; done'

sec "SYSTEMD SERVICES (running, non-system) + TIMERS"
run 'systemctl list-units --type=service --state=running --no-legend --plain | awk "{print \$1}" | grep -vE "^(systemd-|dbus|cron|ssh|rsyslog|getty|serial-getty|polkit|unattended|networkd|multipathd|udisks|ModemManager|snapd|packagekit|qemu-guest|chrony|irqbalance|user@|containerd|docker)"'
run 'ls /etc/systemd/system/*.service 2>/dev/null'
run 'systemctl list-timers --no-legend --all | awk "{print \$(NF-1), \$NF}"'

sec "CRON"
run 'crontab -l; ls -la /etc/cron.d; cat /etc/cron.d/* 2>/dev/null | grep -v "^#"'

sec "FOLDERS"
run 'ls -la /opt /root; du -sh /opt/* /var/lib/marzban /var/lib/mysql 2>/dev/null'
run 'ls -la /usr/local/bin /usr/local/sbin'

sec "MARZBAN"
run "cat $APP_DIR/docker-compose.yml"
run "grep -vE '^[[:space:]]*(#|$)' $APP_DIR/.env"
run 'ls -la /var/lib/marzban /var/lib/marzban/templates 2>/dev/null; ls -la '"$APP_DIR"
MZ=$(docker ps -q --filter label=com.docker.compose.service=marzban | head -1)
if [ -n "$MZ" ]; then
    run "docker inspect -f '{{.Config.Image}} {{.Image}}' $MZ"
    docker exec -i "$MZ" python3 - <<'PY' 2>&1 | mask
import os, sys, json
os.chdir("/code"); sys.path.insert(0, "/code")
import config as C, commentjson
from sqlalchemy import create_engine, text
print("DB:", C.SQLALCHEMY_DATABASE_URL.split("://")[0], "| API:", C.UVICORN_HOST, C.UVICORN_PORT, "ssl" if C.UVICORN_SSL_CERTFILE else "no-ssl", "uds=" + str(C.UVICORN_UDS))
cfg = commentjson.loads(open(C.XRAY_JSON).read())
for ib in cfg.get("inbounds", []):
    ss = ib.get("streamSettings") or {}
    print("inbound:", ib.get("tag"), "|", ib.get("protocol"), "| listen", ib.get("listen", "0.0.0.0"), "| port", ib.get("port"), "|", ss.get("network"), ss.get("security"))
for ob in cfg.get("outbounds", []):
    print("outbound:", ob.get("tag"), ob.get("protocol"))
e = create_engine(C.SQLALCHEMY_DATABASE_URL)
with e.connect() as c:
    for row in c.execute(text("SELECT status, COUNT(*) FROM users GROUP BY status")): print("users:", tuple(row))
    for row in c.execute(text("SELECT username, is_sudo FROM admins")): print("admin:", tuple(row))
    try:
        for row in c.execute(text("SELECT name, address, port, api_port, status FROM nodes")): print("node:", tuple(row))
    except Exception as ex: print("nodes: -", ex)
    for row in c.execute(text("SELECT inbound_tag, remark, address, port, sni, host FROM hosts")): print("host:", tuple(row))
PY
fi

sec "MYSQL / MARIADB DATABASES"
run 'command -v mysql >/dev/null && mysql -N -e "SELECT table_schema, ROUND(SUM(data_length+index_length)/1048576,1) FROM information_schema.tables GROUP BY table_schema"'

sec "NGINX / CADDY / HAPROXY"
run 'nginx -T 2>/dev/null | grep -E "server_name|listen|proxy_pass|ssl_certificate |root " | sort | uniq -c | sort -rn | head -60'
run 'ls /etc/caddy /etc/haproxy 2>/dev/null; grep -vE "^\s*#" /etc/haproxy/haproxy.cfg 2>/dev/null | head -60'

sec "CERTIFICATES"
run 'ls /etc/letsencrypt/live 2>/dev/null; ls /root/.acme.sh 2>/dev/null; for f in $(find /var/lib/marzban /etc/letsencrypt/live /root/.acme.sh -name "*.crt" -o -name "*.pem" -o -name "*.cer" 2>/dev/null | grep -viE "key|chain|ca\.|privkey" | head -20); do echo "$f: $(openssl x509 -noout -subject -enddate -in $f 2>/dev/null | tr "\n" " ")"; done'

sec "OTHER PANELS / TUNNELS (backhaul, x-ui, hector, gost, rathole, wireguard...)"
run 'ps -eo pid,comm,args | grep -iE "backhaul|x-ui|xui|hect|gost|rathole|realm|haproxy|wg-|wireguard|udp2raw|nexra|mirza|php-fpm|node |python" | grep -v grep | cut -c1-200'
run 'for f in $(ls /root/backhaul*/*.toml /opt/backhaul*/*.toml /root/*.toml /etc/backhaul/*.toml 2>/dev/null); do echo "== $f"; cat "$f"; done'
run 'ls -d /usr/local/x-ui /etc/x-ui /opt/*hect* /root/*hect* 2>/dev/null'

sec "NEXRA PROJECTS"
run 'ls -d /opt/whale-panel /opt/nexra-* /etc/nexrabot /var/lib/nexrabot /opt/telegram-automation /var/www/html/* 2>/dev/null'
run 'systemctl list-units --all --no-legend --plain | grep -iE "nexra|mirza|bot" | awk "{print \$1, \$3, \$4}"'

sec "FIREWALL / KERNEL"
run 'ufw status 2>/dev/null | head -40'
run 'iptables -S | grep -v -- "-A DOCKER" | head -40; iptables -t nat -S | grep -vE "DOCKER" | head -20'
run 'sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv4.ip_forward; cat /etc/sysctl.conf /etc/sysctl.d/*.conf 2>/dev/null | grep -vE "^\s*(#|;|$)"'

sec "DOMAINS -> IP (does DNS point at this server?)"
DOMS=$( { grep -hoE "https?://[a-zA-Z0-9.-]+\.[a-z]{2,}" "$APP_DIR/.env" 2>/dev/null; nginx -T 2>/dev/null | grep -oE "server_name[^;]+" | sed "s/server_name//"; ls /etc/letsencrypt/live 2>/dev/null; } | sed -E 's#https?://##' | tr ' ' '\n' | grep -E "\.[a-z]{2,}$" | grep -v "^_" | sort -u)
for d in $DOMS; do a=$(getent ahostsv4 "$d" | awk '{print $1}' | sort -u | tr '\n' ' '); echo "$d -> ${a:-?} $([ "${a%% *}" = "$OLD_IP" ] && echo '(this server)')"; done
} | tee "$OUT"
echo; echo "saved: $OUT  (secrets are masked; send this file)"
