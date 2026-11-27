#!/usr/bin/env bash
# DataSerwis IDS - Proxmox VE helper
# Creates an unprivileged Debian LXC and installs/configures Suricata in passive-prep mode.
# It intentionally does NOT enable packet capture, change host networking, or block traffic.

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_VERSION="1.0.1"
DEFAULT_HOSTNAME="ds-ids"
DEFAULT_BRIDGE="vmbr0"
DEFAULT_IP="192.168.88.210/24"
DEFAULT_GW="192.168.88.1"
DEFAULT_HOME_NET="192.168.88.0/24"

log()  { printf '\033[1;32m[+ ]\033[0m %s\n' "$*"; }
info() { printf '\033[1;34m[i ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[! ]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[ERR]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
DataSerwis IDS Proxmox Helper v${SCRIPT_VERSION}

Uruchom na powłoce hosta Proxmox VE jako root:
  bash ds-ids-proxmox-helper.sh

Skrypt tworzy nowy, nieuprzywilejowany kontener LXC Debian i instaluje Suricatę.
Nie zmienia konfiguracji sieci hosta, firewalla ani nie uruchamia jeszcze przechwytywania.
EOF
}

[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { usage; exit 0; }

[[ $EUID -eq 0 ]] || die "Uruchom skrypt jako root na hoście Proxmox VE."
command -v pct >/dev/null 2>&1 || die "Nie znaleziono pct. To nie wygląda na host Proxmox VE."
command -v pveam >/dev/null 2>&1 || die "Nie znaleziono pveam."
command -v pvesm >/dev/null 2>&1 || die "Nie znaleziono pvesm."
command -v pvesh >/dev/null 2>&1 || die "Nie znaleziono pvesh."
command -v python3 >/dev/null 2>&1 || die "Brakuje python3 na hoście Proxmox."

ARCH="$(dpkg --print-architecture)"
[[ "$ARCH" == "amd64" ]] || die "Ten helper przygotowano dla amd64; wykryto: $ARCH"

if ! pveversion >/dev/null 2>&1; then
  die "Nie udało się potwierdzić wersji Proxmox VE."
fi

printf '\nDataSerwis IDS – Proxmox Helper v%s\n' "$SCRIPT_VERSION"
printf '%s\n' '======================================='
warn "Skrypt utworzy NOWY kontener LXC. Nie wykonuje zmian w istniejących VM/LXC."
warn "Suricata zostanie zainstalowana, ale jej usługa NIE zostanie uruchomiona."
warn "To celowe: najpierw skonfigurujemy źródło kopii ruchu (np. TZSP), żeby nie monitorować błędnie tylko ruchu samego kontenera."
printf '\n'

# Discover available template storages and rootfs storages.
mapfile -t TEMPLATE_STORAGES < <(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}')
mapfile -t ROOTFS_STORAGES < <(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}')
(("${#TEMPLATE_STORAGES[@]}" > 0)) || die "Brak aktywnego storage z obsługą zawartości vztmpl."
(("${#ROOTFS_STORAGES[@]}" > 0)) || die "Brak aktywnego storage z obsługą rootdir dla kontenerów."

choose_storage() {
  local label="$1" preferred="$2" candidate answer
  shift 2
  local -a choices=("$@")
  local default="$preferred"
  local found=0
  for candidate in "${choices[@]}"; do [[ "$candidate" == "$default" ]] && found=1; done
  (( found == 1 )) || default="${choices[0]}"
  printf '\n%s\n' "$label" >&2
  printf 'Dostępne: %s\n' "${choices[*]}" >&2
  read -r -p "Storage [${default}]: " answer
  answer="${answer:-$default}"
  for candidate in "${choices[@]}"; do
    if [[ "$candidate" == "$answer" ]]; then SELECTED_STORAGE="$answer"; return 0; fi
  done
  die "Storage '$answer' nie jest dostępny dla: $label"
}

choose_storage "Storage na szablon LXC (vztmpl)" "local" "${TEMPLATE_STORAGES[@]}"
TEMPLATE_STORAGE="$SELECTED_STORAGE"
choose_storage "Storage na dysk kontenera (rootdir)" "local-lvm" "${ROOTFS_STORAGES[@]}"
ROOTFS_STORAGE="$SELECTED_STORAGE"

# Find newest Debian 13 template; fall back to Debian 12 only if no Debian 13 template is listed.
AVAILABLE_TEMPLATES="$(pveam available --section system 2>/dev/null || true)"
TEMPLATE="$(printf '%s\n' "$AVAILABLE_TEMPLATES" | awk -v a="$ARCH" '$2 ~ /^debian-13-standard_/ && $2 ~ ("_" a "\\.tar\\.zst$") {print $2}' | sort -V | tail -n1)"
if [[ -z "$TEMPLATE" ]]; then
  warn "Nie znaleziono szablonu Debian 13; próbuję znaleźć Debian 12."
  TEMPLATE="$(printf '%s\n' "$AVAILABLE_TEMPLATES" | awk -v a="$ARCH" '$2 ~ /^debian-12-standard_/ && $2 ~ ("_" a "\\.tar\\.zst$") {print $2}' | sort -V | tail -n1)"
fi
[[ -n "$TEMPLATE" ]] || die "Nie znaleziono szablonu Debian 13 ani Debian 12 dla $ARCH. Sprawdź: pveam available --section system"

NEXT_ID="$(pvesh get /cluster/nextid 2>/dev/null | tr -dc '0-9')"
[[ "$NEXT_ID" =~ ^[0-9]+$ ]] || NEXT_ID="210"
read -r -p "ID kontenera [${NEXT_ID}]: " CTID
CTID="${CTID:-$NEXT_ID}"
[[ "$CTID" =~ ^[0-9]{3,9}$ ]] || die "Nieprawidłowy ID kontenera: $CTID"
if pct config "$CTID" >/dev/null 2>&1; then die "CTID $CTID jest już zajęty."; fi

read -r -p "Nazwa hosta [${DEFAULT_HOSTNAME}]: " HOSTNAME
HOSTNAME="${HOSTNAME:-$DEFAULT_HOSTNAME}"
[[ "$HOSTNAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]{0,62}$ ]] || die "Nieprawidłowa nazwa hosta."

read -r -p "Bridge Proxmox [${DEFAULT_BRIDGE}]: " BRIDGE
BRIDGE="${BRIDGE:-$DEFAULT_BRIDGE}"
ip link show "$BRIDGE" >/dev/null 2>&1 || die "Bridge '$BRIDGE' nie istnieje na hoście."

read -r -p "Adres kontenera IPv4/CIDR lub 'dhcp' [${DEFAULT_IP}]: " IP_CIDR
IP_CIDR="${IP_CIDR:-$DEFAULT_IP}"
if [[ "$IP_CIDR" == "dhcp" ]]; then
  NET0="name=eth0,bridge=${BRIDGE},ip=dhcp,firewall=0"
else
  read -r -p "Brama IPv4 [${DEFAULT_GW}]: " GATEWAY
  GATEWAY="${GATEWAY:-$DEFAULT_GW}"
  python3 - "$IP_CIDR" "$GATEWAY" <<'PY'
import ipaddress, sys
try:
    interface = ipaddress.ip_interface(sys.argv[1])
    gateway = ipaddress.ip_address(sys.argv[2])
    if interface.version != 4 or gateway.version != 4:
        raise ValueError("Wymagany jest IPv4")
    if gateway not in interface.network:
        raise ValueError("Brama nie należy do podanej podsieci")
except Exception as exc:
    print(f"Nieprawidłowa konfiguracja IP: {exc}", file=sys.stderr)
    sys.exit(1)
PY
  NET0="name=eth0,bridge=${BRIDGE},ip=${IP_CIDR},gw=${GATEWAY},firewall=0"
fi

if [[ "$IP_CIDR" != "dhcp" ]]; then
  CT_IP="${IP_CIDR%/*}"
  if ping -c 1 -W 1 "$CT_IP" >/dev/null 2>&1; then
    warn "Adres $CT_IP odpowiada na ping. Upewnij się, że nie jest już używany."
    read -r -p "Kontynuować mimo to? [y/N]: " CONFIRM_IP
    [[ "$CONFIRM_IP" =~ ^[YyTt]$ ]] || die "Przerwano z powodu potencjalnego konfliktu IP."
  fi
fi

read -r -p "Liczba vCPU [4]: " CORES; CORES="${CORES:-4}"
read -r -p "RAM w MB [4096]: " RAM; RAM="${RAM:-4096}"
read -r -p "Swap w MB [512]: " SWAP; SWAP="${SWAP:-512}"
read -r -p "Dysk rootfs w GB [16]: " DISK; DISK="${DISK:-16}"
for pair in "vCPU:$CORES" "RAM:$RAM" "Swap:$SWAP" "Dysk:$DISK"; do
  value="${pair#*:}"
  [[ "$value" =~ ^[0-9]+$ ]] && (( value > 0 )) || die "Nieprawidłowa wartość ${pair/:*/}: $value"
done
(( CORES <= 32 )) || die "Dla tego helpera maksymalnie 32 vCPU."
(( RAM >= 2048 && RAM <= 131072 )) || die "RAM powinien mieścić się w zakresie 2048–131072 MB."

read -r -p "HOME_NET Suricaty [${DEFAULT_HOME_NET}]: " HOME_NET
HOME_NET="${HOME_NET:-$DEFAULT_HOME_NET}"
python3 - "$HOME_NET" <<'PY'
import ipaddress, sys
try:
    n = ipaddress.ip_network(sys.argv[1], strict=False)
    if n.version != 4:
        raise ValueError("Podaj sieć IPv4")
except Exception as exc:
    print(f"Nieprawidłowe HOME_NET: {exc}", file=sys.stderr)
    sys.exit(1)
PY

read -r -s -p "Hasło root kontenera (min. 12 znaków): " ROOT_PASS
printf '\n'
(("${#ROOT_PASS}" >= 12)) || die "Hasło musi mieć co najmniej 12 znaków."

printf '\nPodsumowanie:\n'
printf '  CTID:            %s\n' "$CTID"
printf '  Hostname:        %s\n' "$HOSTNAME"
printf '  Template:        %s\n' "$TEMPLATE"
printf '  Template storage:%s\n' " $TEMPLATE_STORAGE"
printf '  Rootfs storage:  %s\n' "$ROOTFS_STORAGE"
printf '  Bridge:          %s\n' "$BRIDGE"
printf '  Sieć:            %s\n' "$IP_CIDR"
printf '  HOME_NET:        %s\n' "$HOME_NET"
printf '  Zasoby:          %s vCPU / %s MB RAM / %s GB dysku\n' "$CORES" "$RAM" "$DISK"
printf '\n'
read -r -p "Utworzyć kontener i zainstalować Suricatę? [y/N]: " CONFIRM
[[ "$CONFIRM" =~ ^[YyTt]$ ]] || die "Anulowano przez użytkownika."

# Ensure the selected template exists locally; otherwise download it.
if ! pveam list "$TEMPLATE_STORAGE" 2>/dev/null | grep -Fq "$TEMPLATE"; then
  log "Pobieranie szablonu $TEMPLATE..."
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
else
  log "Szablon $TEMPLATE jest już dostępny lokalnie."
fi

CREATE_ARGS=(
  "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}"
  --hostname "$HOSTNAME"
  --ostype debian
  --arch "$ARCH"
  --cores "$CORES"
  --memory "$RAM"
  --swap "$SWAP"
  --rootfs "${ROOTFS_STORAGE}:${DISK}"
  --net0 "$NET0"
  --unprivileged 1
  --onboot 1
  --password "$ROOT_PASS"
  --description "DataSerwis IDS – Suricata passive sensor (no inline blocking)"
)

log "Tworzenie nieuprzywilejowanego kontenera LXC $CTID..."
pct create "${CREATE_ARGS[@]}"
ROOT_PASS=""

log "Uruchamianie kontenera..."
pct start "$CTID"

log "Oczekiwanie na system kontenera..."
for _ in $(seq 1 30); do
  if pct exec "$CTID" -- test -d /var/lib/dpkg >/dev/null 2>&1; then break; fi
  sleep 2
done

log "Instalowanie Suricaty i narzędzi..."
pct exec "$CTID" -- bash -lc 'set -e; export DEBIAN_FRONTEND=noninteractive; apt-get update; apt-get install -y --no-install-recommends ca-certificates curl jq tcpdump iproute2 python3-yaml suricata suricata-update'

# Debian may enable/start the packaged service during installation. Stop it immediately:
# this sensor must remain passive and must not capture the LXC's ordinary eth0 traffic.
pct exec "$CTID" -- bash -lc 'systemctl disable --now suricata.service >/dev/null 2>&1 || true'

log "Konfigurowanie HOME_NET, reguł ET OPEN i logowania..."
pct exec "$CTID" -- env IDS_HOME_NET="$HOME_NET" bash -s <<'IN_CONTAINER'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

python3 - "$IDS_HOME_NET" <<'PY'
from pathlib import Path
import re, sys
p = Path('/etc/suricata/suricata.yaml')
s = p.read_text()
network = sys.argv[1]
# Debian's packaged Suricata YAML nests HOME_NET under vars/address-groups,
# so the active key is indented. Ignore commented examples and require exactly one active key.
pattern = re.compile(r'(?m)^([ \\t]+)HOME_NET:[ \\t]*.*

# Verify that the Debian-packaged configuration enables EVE JSON output.
python3 - <<'PY'
import yaml
from pathlib import Path
cfg = yaml.safe_load(Path('/etc/suricata/suricata.yaml').read_text())
outputs = cfg.get('outputs', []) if isinstance(cfg, dict) else []
found = False
for item in outputs:
    if isinstance(item, dict) and isinstance(item.get('eve-log'), dict):
        eve = item['eve-log']
        if eve.get('enabled') is True and eve.get('filename', 'eve.json'):
            found = True
            break
if not found:
    raise SystemExit('EVE JSON nie jest aktywne w /etc/suricata/suricata.yaml; przerwano.')
PY

suricata-update enable-source et/open
suricata-update

# Validate the generated configuration. Do not start live capture until its source is configured.
suricata -T -c /etc/suricata/suricata.yaml

# Ensure package service stays stopped until the dedicated packet source is configured.
systemctl disable --now suricata.service >/dev/null 2>&1 || true

cat >/usr/local/sbin/ds-ids-update-rules <<'UPDATER'
#!/bin/sh
set -eu
/usr/bin/suricata-update >>/var/log/suricata/update.log 2>&1
if systemctl is-active --quiet suricata.service; then
  /usr/bin/suricatasc -c ruleset-reload-nonblocking >>/var/log/suricata/update.log 2>&1 || systemctl reload suricata.service
fi
UPDATER
chmod 0755 /usr/local/sbin/ds-ids-update-rules

cat >/etc/systemd/system/ds-ids-rules-update.service <<'UNIT'
[Unit]
Description=Update Suricata IDS rules
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ds-ids-update-rules
UNIT

cat >/etc/systemd/system/ds-ids-rules-update.timer <<'UNIT'
[Unit]
Description=Daily Suricata rules update

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNIT

systemctl daemon-reload
systemctl enable --now ds-ids-rules-update.timer

mkdir -p /var/log/suricata /var/lib/suricata/pcap-in
chown -R suricata:suricata /var/log/suricata /var/lib/suricata

printf '\nSURICATA_VERSION='; suricata --build-info | sed -n '1,2p' | tr '\n' ' '; printf '\n'
printf 'HOME_NET=%s\n' "$IDS_HOME_NET"
printf 'ET_OPEN_RULES='; test -s /var/lib/suricata/rules/suricata.rules && wc -l </var/lib/suricata/rules/suricata.rules || echo 0
printf 'CONFIG_TEST=PASS\n'
printf 'SURICATA_SERVICE='; systemctl is-active suricata.service || true
IN_CONTAINER

log "Instalacja zakończona."
cat <<EOF

============================================================
DataSerwis IDS – kontener gotowy do dalszej konfiguracji
============================================================
CTID:       $CTID
Hostname:   $HOSTNAME
Adres:      $IP_CIDR
HOME_NET:   $HOME_NET

Wejście do kontenera:
  pct enter $CTID

Kontrola konfiguracji:
  suricata -T -c /etc/suricata/suricata.yaml

Reguły ET OPEN:
  /var/lib/suricata/rules/suricata.rules

Logi (po uruchomieniu analizy):
  /var/log/suricata/eve.json
  /var/log/suricata/fast.log

Aktualizacja reguł:
  systemctl status ds-ids-rules-update.timer
  systemctl start ds-ids-rules-update.service

WAŻNE:
- Suricata jest zainstalowana i skonfigurowana, ale jej usługa pozostaje zatrzymana.
- Nie skonfigurowano jeszcze interfejsu live-capture ani odbiornika TZSP.
- Nie dodano żadnych reguł firewall, NFQUEUE, DROP ani automatycznej blacklisty.
- Kontener jest nieuprzywilejowany; do pasywnego odbioru TZSP/PCAP nie powinien wymagać
  dostępu do surowego interfejsu hosta. Etap odbioru pakietów skonfigurujemy osobno.
============================================================
EOF
)
matches = list(pattern.finditer(s))
if len(matches) != 1:
    raise SystemExit(
        f'Oczekiwano dokładnie jednego aktywnego, wciętego HOME_NET; znaleziono: {len(matches)}. '
        'Plik pozostawiono bez zmian.'
    )
backup = p.with_suffix(p.suffix + '.ds-ids.bak')
if not backup.exists():
    backup.write_text(s)
new_line = f'{matches[0].group(1)}HOME_NET: "[{network}]"'
s2 = pattern.sub(lambda m: new_line, s, count=1)
p.write_text(s2)
PY

# Verify that the Debian-packaged configuration enables EVE JSON output.
python3 - <<'PY'
import yaml
from pathlib import Path
cfg = yaml.safe_load(Path('/etc/suricata/suricata.yaml').read_text())
outputs = cfg.get('outputs', []) if isinstance(cfg, dict) else []
found = False
for item in outputs:
    if isinstance(item, dict) and isinstance(item.get('eve-log'), dict):
        eve = item['eve-log']
        if eve.get('enabled') is True and eve.get('filename', 'eve.json'):
            found = True
            break
if not found:
    raise SystemExit('EVE JSON nie jest aktywne w /etc/suricata/suricata.yaml; przerwano.')
PY

suricata-update enable-source et/open
suricata-update

# Validate the generated configuration. Do not start live capture until its source is configured.
suricata -T -c /etc/suricata/suricata.yaml

# Ensure package service stays stopped until the dedicated packet source is configured.
systemctl disable --now suricata.service >/dev/null 2>&1 || true

cat >/usr/local/sbin/ds-ids-update-rules <<'UPDATER'
#!/bin/sh
set -eu
/usr/bin/suricata-update >>/var/log/suricata/update.log 2>&1
if systemctl is-active --quiet suricata.service; then
  /usr/bin/suricatasc -c ruleset-reload-nonblocking >>/var/log/suricata/update.log 2>&1 || systemctl reload suricata.service
fi
UPDATER
chmod 0755 /usr/local/sbin/ds-ids-update-rules

cat >/etc/systemd/system/ds-ids-rules-update.service <<'UNIT'
[Unit]
Description=Update Suricata IDS rules
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ds-ids-update-rules
UNIT

cat >/etc/systemd/system/ds-ids-rules-update.timer <<'UNIT'
[Unit]
Description=Daily Suricata rules update

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNIT

systemctl daemon-reload
systemctl enable --now ds-ids-rules-update.timer

mkdir -p /var/log/suricata /var/lib/suricata/pcap-in
chown -R suricata:suricata /var/log/suricata /var/lib/suricata

printf '\nSURICATA_VERSION='; suricata --build-info | sed -n '1,2p' | tr '\n' ' '; printf '\n'
printf 'HOME_NET=%s\n' "$IDS_HOME_NET"
printf 'ET_OPEN_RULES='; test -s /var/lib/suricata/rules/suricata.rules && wc -l </var/lib/suricata/rules/suricata.rules || echo 0
printf 'CONFIG_TEST=PASS\n'
printf 'SURICATA_SERVICE='; systemctl is-active suricata.service || true
IN_CONTAINER

log "Instalacja zakończona."
cat <<EOF

============================================================
DataSerwis IDS – kontener gotowy do dalszej konfiguracji
============================================================
CTID:       $CTID
Hostname:   $HOSTNAME
Adres:      $IP_CIDR
HOME_NET:   $HOME_NET

Wejście do kontenera:
  pct enter $CTID

Kontrola konfiguracji:
  suricata -T -c /etc/suricata/suricata.yaml

Reguły ET OPEN:
  /var/lib/suricata/rules/suricata.rules

Logi (po uruchomieniu analizy):
  /var/log/suricata/eve.json
  /var/log/suricata/fast.log

Aktualizacja reguł:
  systemctl status ds-ids-rules-update.timer
  systemctl start ds-ids-rules-update.service

WAŻNE:
- Suricata jest zainstalowana i skonfigurowana, ale jej usługa pozostaje zatrzymana.
- Nie skonfigurowano jeszcze interfejsu live-capture ani odbiornika TZSP.
- Nie dodano żadnych reguł firewall, NFQUEUE, DROP ani automatycznej blacklisty.
- Kontener jest nieuprzywilejowany; do pasywnego odbioru TZSP/PCAP nie powinien wymagać
  dostępu do surowego interfejsu hosta. Etap odbioru pakietów skonfigurujemy osobno.
============================================================
EOF
