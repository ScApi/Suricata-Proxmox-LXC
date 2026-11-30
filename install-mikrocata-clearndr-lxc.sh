#!/usr/bin/env bash
# Mikrocata + Clear NDR Proxmox LXC installer
# Creates a NEW Debian 13 LXC on the Proxmox host, then installs Clear NDR,
# TZSP receiver/replay, and Mikrocata from the pinned KILLPC beta revision.
# It does NOT modify MikroTik configuration and does NOT enable IP blocking.

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_VERSION="0.1.0"
MIKROCATA_REPO="https://github.com/KILLPC/mikrocata2selks"
MIKROCATA_BETA_COMMIT="c4b14ccb7d91c9122cf0ee22b0bbe970081b381e"
TZSP_REPO="https://github.com/thefloweringash/tzsp2pcap.git"
TCPREPLAY_VERSION="4.6.2"
DEFAULT_HOSTNAME="clearndr-mikrocata"
DEFAULT_BRIDGE="vmbr0"
DEFAULT_IP="192.168.88.252/24"
DEFAULT_GW="192.168.88.1"
DEFAULT_CORES="4"
DEFAULT_RAM="12288"
DEFAULT_SWAP="2048"
DEFAULT_DISK="128"
DEFAULT_NDR_PATH="/opt/clearndr"

log()  { printf '\033[1;32m[+ ]\033[0m %s\n' "$*"; }
info() { printf '\033[1;34m[i ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[! ]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[ERR]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<USAGE
Mikrocata + Clear NDR LXC installer v${SCRIPT_VERSION}

Uruchom jako root NA HOŚCIE PROXMOX VE:
  bash install-mikrocata-clearndr-lxc.sh

Skrypt:
  - tworzy NOWY, nieuprzywilejowany kontener Debian 13;
  - konfiguruje nesting/keyctl i memlock dla Docker/OpenSearch;
  - instaluje Docker, Clear NDR, tzsp2pcap, tcpreplay i Mikrocata (KILLPC beta);
  - uruchamia odbiornik TZSP na UDP/37008 i przekazuje pakiety na tzsp0;
  - pozostawia usługę automatycznego blokowania Mikrocata WYŁĄCZONĄ.

Skrypt NIE:
  - nie modyfikuje istniejących LXC/VM;
  - nie zmienia konfiguracji MikroTika ani Proxmox Firewall;
  - nie dodaje reguł DROP/RAW ani list blokowania;
  - nie instaluje opcjonalnych komponentów ICAP/SSLproxy/DNSproxy z gałęzi beta.
USAGE
}

[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { usage; exit 0; }

[[ ${EUID} -eq 0 ]] || die "Uruchom skrypt jako root na hoście Proxmox VE."
command -v pct >/dev/null 2>&1 || die "Nie znaleziono pct. Skrypt musi działać na hoście Proxmox VE."
command -v pveam >/dev/null 2>&1 || die "Nie znaleziono pveam."
command -v pvesm >/dev/null 2>&1 || die "Nie znaleziono pvesm."
command -v pvesh >/dev/null 2>&1 || die "Nie znaleziono pvesh."
command -v python3 >/dev/null 2>&1 || die "Brakuje python3 na hoście Proxmox."
pveversion >/dev/null 2>&1 || die "Nie udało się potwierdzić wersji Proxmox VE."

ARCH="$(dpkg --print-architecture)"
[[ "$ARCH" == "amd64" ]] || die "Clear NDR stamusctl w tym instalatorze obsługuje amd64; wykryto: ${ARCH}."

printf '\nMikrocata + Clear NDR – Proxmox LXC installer v%s\n' "$SCRIPT_VERSION"
printf '%s\n' '=================================================='
warn "Skrypt tworzy NOWY kontener. Nie uruchamiaj go wewnątrz istniejącego CT."
warn "Zalecany jest snapshot/backup hosta i wybranie wolnego adresu IP."
warn "Clear NDR wymaga zasobów; domyślnie przydzielane jest 12 GB RAM i 4 vCPU."
warn "Mikrocata zostanie zainstalowana, ale automatyczne blokowanie pozostanie zablokowane do ręcznego odblokowania."
printf '\n'

mapfile -t TEMPLATE_STORAGES < <(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}')
mapfile -t ROOTFS_STORAGES < <(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}')
((${#TEMPLATE_STORAGES[@]} > 0)) || die "Brak aktywnego storage z obsługą vztmpl."
((${#ROOTFS_STORAGES[@]} > 0)) || die "Brak aktywnego storage z obsługą rootdir."

choose_storage() {
  local label="$1" preferred="$2" candidate answer default="$2" found=0
  shift 2
  local -a choices=("$@")
  for candidate in "${choices[@]}"; do [[ "$candidate" == "$default" ]] && found=1; done
  (( found == 1 )) || default="${choices[0]}"
  printf '\n%s\n' "$label" >&2
  printf 'Dostępne: %s\n' "${choices[*]}" >&2
  read -r -p "Storage [${default}]: " answer
  answer="${answer:-$default}"
  for candidate in "${choices[@]}"; do
    if [[ "$candidate" == "$answer" ]]; then SELECTED_STORAGE="$answer"; return 0; fi
  done
  die "Storage '${answer}' nie jest dostępny dla: ${label}"
}

choose_storage "Storage na szablon LXC (vztmpl)" "local" "${TEMPLATE_STORAGES[@]}"
TEMPLATE_STORAGE="$SELECTED_STORAGE"
choose_storage "Storage na dysk LXC (rootdir)" "local-lvm" "${ROOTFS_STORAGES[@]}"
ROOTFS_STORAGE="$SELECTED_STORAGE"

AVAILABLE_TEMPLATES="$(pveam available --section system 2>/dev/null || true)"
TEMPLATE="$(printf '%s\n' "$AVAILABLE_TEMPLATES" | awk -v a="$ARCH" '$2 ~ /^debian-13-standard_/ && $2 ~ ("_" a "\\.tar\\.zst$") {print $2}' | sort -V | tail -n1)"
[[ -n "$TEMPLATE" ]] || die "Nie znaleziono szablonu Debian 13 dla ${ARCH}. Odśwież listę: pveam update && pveam available --section system"

NEXT_ID="$(pvesh get /cluster/nextid 2>/dev/null | tr -dc '0-9')"
[[ "$NEXT_ID" =~ ^[0-9]+$ ]] || NEXT_ID="252"
read -r -p "ID nowego kontenera [${NEXT_ID}]: " CTID
CTID="${CTID:-$NEXT_ID}"
[[ "$CTID" =~ ^[0-9]{3,9}$ ]] || die "Nieprawidłowy CTID: ${CTID}"
pct config "$CTID" >/dev/null 2>&1 && die "CTID ${CTID} jest już zajęty. Niczego nie zmieniono."

read -r -p "Hostname [${DEFAULT_HOSTNAME}]: " HOSTNAME
HOSTNAME="${HOSTNAME:-$DEFAULT_HOSTNAME}"
[[ "$HOSTNAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]{0,62}$ ]] || die "Nieprawidłowy hostname."

read -r -p "Bridge Proxmox [${DEFAULT_BRIDGE}]: " BRIDGE
BRIDGE="${BRIDGE:-$DEFAULT_BRIDGE}"
ip link show "$BRIDGE" >/dev/null 2>&1 || die "Bridge ${BRIDGE} nie istnieje."

read -r -p "Adres IPv4/CIDR lub 'dhcp' [${DEFAULT_IP}]: " IP_CIDR
IP_CIDR="${IP_CIDR:-$DEFAULT_IP}"
if [[ "$IP_CIDR" == "dhcp" ]]; then
  NET0="name=eth0,bridge=${BRIDGE},ip=dhcp,firewall=1"
  CT_IP="DHCP"
else
  read -r -p "Brama IPv4 [${DEFAULT_GW}]: " GATEWAY
  GATEWAY="${GATEWAY:-$DEFAULT_GW}"
  python3 - "$IP_CIDR" "$GATEWAY" <<'PY'
import ipaddress, sys
try:
    iface = ipaddress.ip_interface(sys.argv[1])
    gateway = ipaddress.ip_address(sys.argv[2])
    if iface.version != 4 or gateway.version != 4:
        raise ValueError("wymagany IPv4")
    if gateway not in iface.network:
        raise ValueError("brama nie należy do podanej podsieci")
except Exception as exc:
    print(f"Nieprawidłowa konfiguracja IP: {exc}", file=sys.stderr)
    sys.exit(1)
PY
  CT_IP="${IP_CIDR%/*}"
  NET0="name=eth0,bridge=${BRIDGE},ip=${IP_CIDR},gw=${GATEWAY},firewall=1"
  if ping -c 1 -W 1 "$CT_IP" >/dev/null 2>&1; then
    warn "Adres ${CT_IP} odpowiada na ping."
    read -r -p "Kontynuować mimo możliwego konfliktu IP? [y/N]: " CONFIRM_IP
    [[ "$CONFIRM_IP" =~ ^[YyTt]$ ]] || die "Przerwano z powodu potencjalnego konfliktu IP."
  fi
fi

read -r -p "Liczba vCPU [${DEFAULT_CORES}]: " CORES; CORES="${CORES:-$DEFAULT_CORES}"
read -r -p "RAM w MB [${DEFAULT_RAM}]: " RAM; RAM="${RAM:-$DEFAULT_RAM}"
read -r -p "Swap w MB [${DEFAULT_SWAP}]: " SWAP; SWAP="${SWAP:-$DEFAULT_SWAP}"
read -r -p "Rootfs w GB [${DEFAULT_DISK}]: " DISK; DISK="${DISK:-$DEFAULT_DISK}"
for pair in "vCPU:${CORES}" "RAM:${RAM}" "Swap:${SWAP}" "Dysk:${DISK}"; do
  value="${pair#*:}"
  [[ "$value" =~ ^[0-9]+$ ]] && (( value > 0 )) || die "Nieprawidłowa wartość ${pair/:*/}: ${value}"
done
(( CORES >= 4 && CORES <= 32 )) || die "Clear NDR wymaga co najmniej 4 vCPU; maksymalnie 32."
(( RAM >= 10240 && RAM <= 131072 )) || die "Clear NDR wymaga co najmniej 10240 MB RAM; maksymalnie 131072 MB."
(( DISK >= 40 && DISK <= 4096 )) || die "Dysk rootfs powinien mieć 40–4096 GB. 200 GB+ jest zalecane dla większej retencji."

read -r -p "Katalog Clear NDR w kontenerze [${DEFAULT_NDR_PATH}]: " NDR_PATH
NDR_PATH="${NDR_PATH:-$DEFAULT_NDR_PATH}"
[[ "$NDR_PATH" =~ ^/[a-zA-Z0-9/_.-]+$ && "$NDR_PATH" != "/" ]] || die "Nieprawidłowa ścieżka Clear NDR."

read -r -s -p "Hasło root kontenera (min. 12 znaków): " ROOT_PASS
printf '\n'
((${#ROOT_PASS} >= 12)) || die "Hasło musi mieć co najmniej 12 znaków."

cat <<SUMMARY

Podsumowanie:
  CTID:             ${CTID}
  Hostname:         ${HOSTNAME}
  Debian template:  ${TEMPLATE}
  Template storage: ${TEMPLATE_STORAGE}
  Rootfs storage:   ${ROOTFS_STORAGE}
  Bridge:           ${BRIDGE}
  IP:               ${IP_CIDR}
  vCPU / RAM:       ${CORES} / ${RAM} MB
  Swap / dysk:      ${SWAP} MB / ${DISK} GB
  Clear NDR path:   ${NDR_PATH}
  Mikrocata beta:   ${MIKROCATA_BETA_COMMIT}

Mikrocata będzie zainstalowana, ale usługa blokowania nie będzie aktywna.
Nie zostaną wykonane żadne polecenia na MikroTiku.
SUMMARY
read -r -p "Utworzyć nowy CT i zainstalować komponenty? [y/N]: " CONFIRM
[[ "$CONFIRM" =~ ^[YyTt]$ ]] || die "Anulowano przez użytkownika."

if ! pveam list "$TEMPLATE_STORAGE" 2>/dev/null | grep -Fq "$TEMPLATE"; then
  log "Pobieranie szablonu ${TEMPLATE}..."
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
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
  --features nesting=1,keyctl=1
  --onboot 1
  --password "$ROOT_PASS"
  --description "Clear NDR + Mikrocata (KILLPC beta ${MIKROCATA_BETA_COMMIT:0:12}); blocking disabled by default"
)

log "Tworzenie nowego, nieuprzywilejowanego LXC ${CTID}..."
pct create "${CREATE_ARGS[@]}"
ROOT_PASS=""

# Docker/OpenSearch inside unprivileged LXC requires nesting, keyctl and a sufficient memlock limit.
PVE_CT_CONFIG="/etc/pve/lxc/${CTID}.conf"
[[ -f "$PVE_CT_CONFIG" ]] || die "Nie znaleziono konfiguracji ${PVE_CT_CONFIG} po utworzeniu kontenera."
if ! grep -q '^lxc.prlimit.memlock:' "$PVE_CT_CONFIG"; then
  printf '\nlxc.prlimit.memlock: unlimited\n' >> "$PVE_CT_CONFIG"
fi

log "Uruchamianie kontenera..."
pct start "$CTID"
for _ in $(seq 1 60); do
  if pct exec "$CTID" -- test -d /var/lib/dpkg >/dev/null 2>&1; then break; fi
  sleep 2
done
pct exec "$CTID" -- test -d /var/lib/dpkg || die "Kontener nie uruchomił się poprawnie. Sprawdź: pct status ${CTID}"

log "Instalowanie Docker, Clear NDR, TZSP i Mikrocata wewnątrz CT..."
pct exec "$CTID" -- env MIKROCATA_BETA_COMMIT="$MIKROCATA_BETA_COMMIT" NDR_PATH="$NDR_PATH" bash -s <<'IN_CONTAINER'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates curl wget unzip git gnupg lsb-release \
  build-essential make gcc pkg-config libpcap-dev \
  tcpdump iproute2 iputils-ping procps htop \
  python3 python3-pyinotify python3-ujson python3-librouteros python3-requests \
  jq logrotate

# Set local time zone for Mikrocata comments and logs.
ln -snf /usr/share/zoneinfo/Europe/Warsaw /etc/localtime
printf 'Europe/Warsaw\n' >/etc/timezone

# Install Docker Engine and Compose plugin using Docker's official convenience installer.
curl -fsSL https://get.docker.com -o /root/get-docker.sh
sh /root/get-docker.sh
systemctl enable --now docker

docker info >/dev/null

docker_dir=/etc/docker
mkdir -p "$docker_dir"
if [[ ! -e "$docker_dir/daemon.json" ]]; then
  cat >"$docker_dir/daemon.json" <<'DOCKERJSON'
{
  "log-driver": "local",
  "log-opts": {
    "max-size": "20m",
    "max-file": "5"
  }
}
DOCKERJSON
  systemctl restart docker
fi

# Build tzsp2pcap from the upstream source (default UDP listen port is 37008).
install -d /usr/local/src
git clone --depth 1 https://github.com/thefloweringash/tzsp2pcap.git /usr/local/src/tzsp2pcap
make -C /usr/local/src/tzsp2pcap
make -C /usr/local/src/tzsp2pcap install

# Build tcpreplay-edit, as used by the KILLPC beta TZSP replay service.
cd /usr/local/src
wget -q "https://github.com/appneta/tcpreplay/releases/download/v4.6.2/tcpreplay-4.6.2.tar.gz" -O tcpreplay.tar.gz
tar -xzf tcpreplay.tar.gz
cd /usr/local/src/tcpreplay-4.6.2
./configure --prefix=/usr/local
make -j"$(nproc)"
make install
command -v tcpreplay-edit >/dev/null

# Create a persistent dummy interface without restarting systemd-networkd (which owns eth0 in LXC).
cat >/usr/local/sbin/mikrocata-tzsp-ifup <<'IFUP'
#!/usr/bin/env bash
set -Eeuo pipefail
if ! ip link show tzsp0 >/dev/null 2>&1; then
  ip link add tzsp0 type dummy
fi
ip link set dev tzsp0 mtu 9000
ip address replace 192.168.254.10/24 dev tzsp0
ip link set dev tzsp0 up
IFUP
chmod 0755 /usr/local/sbin/mikrocata-tzsp-ifup

cat >/etc/systemd/system/mikrocata-tzsp-ifup.service <<'UNIT'
[Unit]
Description=Create Mikrocata TZSP dummy interface
After=network-pre.target
Before=TZSPreplay37008@tzsp0.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/mikrocata-tzsp-ifup
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT

cat >/etc/systemd/system/TZSPreplay37008@.service <<'UNIT'
[Unit]
Description=TZSP receive and replay on %I
Wants=network-online.target
After=network-online.target mikrocata-tzsp-ifup.service
Requires=mikrocata-tzsp-ifup.service

[Service]
Type=simple
ExecStartPre=/usr/sbin/ip link set dev %I mtu 9000
ExecStart=/bin/bash -o pipefail -c '/usr/local/bin/tzsp2pcap -f -p 37008 | /usr/local/bin/tcpreplay-edit --topspeed -i %I -'
Restart=always
RestartSec=3
ProtectSystem=full
ProtectHome=true
NoNewPrivileges=false

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now mikrocata-tzsp-ifup.service
systemctl enable --now TZSPreplay37008@tzsp0.service

# Fetch a fixed beta snapshot, not a moving branch head.
cd /opt
wget -q "https://github.com/KILLPC/mikrocata2selks/archive/${MIKROCATA_BETA_COMMIT}.tar.gz" -O mikrocata-beta.tar.gz
mkdir -p /opt/mikrocata2selks
tar -xzf mikrocata-beta.tar.gz --strip-components=1 -C /opt/mikrocata2selks

# Prepare Mikrocata's EVE path. It reads Clear NDR's persistent Suricata log directory.
python3 - "$NDR_PATH" <<'PY'
from pathlib import Path
import re, sys
src = Path('/opt/mikrocata2selks/mikrocata.py')
text = src.read_text(encoding='utf-8')
path = sys.argv[1].rstrip('/') + '/config/containers-data/suricata/logs/'
pattern = re.compile(r'(?m)^NDR_SURICATA_LOG_PATH\s*=.*$')
text2, count = pattern.subn(f'NDR_SURICATA_LOG_PATH="{path}"', text, count=1)
if count != 1:
    raise SystemExit(f'Nie udało się jednoznacznie ustawić NDR_SURICATA_LOG_PATH (dopasowania: {count})')
src.write_text(text2, encoding='utf-8')
PY

install -m 0700 /opt/mikrocata2selks/mikrocata.py /usr/local/bin/mikrocataTZSP0.py
install -d -m 0750 /var/lib/mikrocata /etc/mikrocata
install -m 0600 /dev/null /var/lib/mikrocata/savelists-tzsp0.json
install -m 0600 /dev/null /var/lib/mikrocata/uptime-tzsp0.bookmark
install -m 0600 /dev/null /var/lib/mikrocata/ignore-tzsp0.conf

# ConditionPathExists is an additional safety interlock: the service cannot run until explicitly armed.
cat >/etc/systemd/system/mikrocataTZSP0.service <<'UNIT'
[Unit]
Description=Mikrocata – Suricata EVE to MikroTik address-list integration
After=network-online.target docker.service TZSPreplay37008@tzsp0.service
Wants=network-online.target
Requires=TZSPreplay37008@tzsp0.service
ConditionPathExists=/etc/mikrocata/ENABLE-BLOCKING

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/mikrocataTZSP0.py
Restart=always
RestartSec=3
Environment=PYTHONUNBUFFERED=1
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=false
ReadWritePaths=/var/lib/mikrocata

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl disable --now mikrocataTZSP0.service >/dev/null 2>&1 || true

# Install Clear NDR using the same stamusctl flow as the KILLPC beta installer.
NDR_PATH="${NDR_PATH:-/opt/clearndr}"
mkdir -p "$NDR_PATH"
curl -fsSL https://dl.clearndr.io/stamusctl-linux-amd64 -o /usr/local/bin/stamusctl
chmod 0755 /usr/local/bin/stamusctl
cd "$NDR_PATH"
if [[ ! -f .stamusctl.yaml && ! -f config.yaml && ! -d config ]]; then
  stamusctl compose init suricata.interfaces=tzsp0
else
  echo "Clear NDR configuration already exists under $NDR_PATH; refusing to reinitialize it." >&2
  exit 1
fi
stamusctl config set suricata.interfaces=tzsp0
stamusctl compose up -d

# Make sure Mikrocata will watch the expected EVE log directory.
EVE_DIR="$NDR_PATH/config/containers-data/suricata/logs"
install -d -m 0755 "$EVE_DIR"

cat >/root/MIKROCATA-FIRST-START.txt <<EOF2
Mikrocata + Clear NDR – first start checklist
=============================================

Clear NDR panel:
  https://<IP-TEGO-LXC>/
  Domyślne dane logowania Clear NDR są opisane w dokumentacji instalacji.
  Zmień hasło po pierwszym logowaniu.

Sprawdzenie usług:
  systemctl status docker
  systemctl status mikrocata-tzsp-ifup.service
  systemctl status TZSPreplay37008@tzsp0.service
  docker ps
  ls -lh "$EVE_DIR/eve.json"

Odbiór TZSP:
  tcpdump -ni eth0 udp port 37008
  tcpdump -ni tzsp0

Mikrocata:
  Plik konfiguracji (ustaw USERNAME, PASSWORD i ROUTER_IP):
    /usr/local/bin/mikrocataTZSP0.py
  EVE path:
    $EVE_DIR/eve.json

UWAGA: Blokowanie jest WYŁĄCZONE. Nie uruchamiaj usługi, dopóki:
  1. Nie skonfigurujesz prawidłowych danych API MikroTika w mikrocataTZSP0.py.
  2. Nie sprawdzisz whitelisty, TIMEOUT i listy SEVERITY.
  3. Nie utworzysz świadomie blokady startowej:
       touch /etc/mikrocata/ENABLE-BLOCKING
  4. Nie włączysz usługi:
       systemctl enable --now mikrocataTZSP0.service

Bez touch ENABLE-BLOCKING systemd odmówi uruchomienia usługi.

To narzędzie nie konfiguruje MikroTika ani nie tworzy reguł DROP/RAW.
W tym LXC Mikrocata używa RouterOS API (librouteros), domyślnie port 8728;
przy TLS ustaw USE_SSL=True i port API-SSL według konfiguracji routera.
EOF2

printf 'SURICATA_EVE_DIRECTORY=%s\n' "$EVE_DIR"
printf 'MIKROCATA_BETA_COMMIT=%s\n' "$MIKROCATA_BETA_COMMIT"
printf 'DOCKER='; docker --version
printf 'STAMUSCTL='; /usr/local/bin/stamusctl version 2>/dev/null || true
printf 'TZSP2PCAP='; command -v tzsp2pcap
printf 'TCPREPLAY_EDIT='; command -v tcpreplay-edit
printf 'MIKROCATA_SERVICE='; systemctl is-enabled mikrocataTZSP0.service 2>/dev/null || true
IN_CONTAINER

if [[ "$IP_CIDR" == "dhcp" ]]; then
  CT_IP="$(pct exec "$CTID" -- bash -lc "ip -4 -o addr show dev eth0 | awk 'NR==1 {sub(/\\/.*$/, \"\", \\$4); print \\$4}'" 2>/dev/null | tr -d '\r' || true)"
  CT_IP="${CT_IP:-adres-DHCP}"
fi

log "Instalacja zakończona. Kontener ${CTID} został utworzony."
cat <<SUMMARY

============================================================
Clear NDR + Mikrocata – LXC gotowy do testów
============================================================
CTID:       ${CTID}
Hostname:   ${HOSTNAME}
Adres:      ${IP_CIDR}
RAM:        ${RAM} MB
CPU:        ${CORES}
Dysk:       ${DISK} GB
Clear NDR:  ${NDR_PATH}

Panel:
  https://${CT_IP}/

Wejście do kontenera:
  pct enter ${CTID}

Lista kontrolna:
  cat /root/MIKROCATA-FIRST-START.txt

WAŻNE:
- TZSP receiver nasłuchuje na UDP/37008.
- Suricata w Clear NDR ma być podłączona do tzsp0.
- Mikrocata jest zainstalowana, ale blokowanie pozostaje WYŁĄCZONE.
- Nie wykonano żadnych zmian na MikroTiku.
- Przed skierowaniem TZSP na nowy adres sprawdź dostępność i politykę firewall Proxmox.
- Dla produkcyjnej retencji zalecany jest szybki dysk SSD i większy rootfs (200 GB+).
============================================================
SUMMARY
