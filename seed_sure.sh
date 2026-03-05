#!/usr/bin/env bash
set -euo pipefail

# electrum_seedlab.sh
# Uso:
#   sudo ./electrum_seedlab.sh /ruta/a/electrum  # o simplemente "electrum" si está en PATH
#
# Objetivo: lanzar Electrum en un entorno sin red y sin escrituras persistentes (HOME en tmpfs).
# Limitaciones: no puede garantizar ausencia de spyware en el sistema host.

ELECTRUM_BIN="${1:-electrum}"

STATE_DIR="/var/lib/electrum_seedlab"
IPT_BACKUP="$STATE_DIR/iptables.v4"
IP6T_BACKUP="$STATE_DIR/iptables.v6"
IFACE_UP_LIST="$STATE_DIR/ifaces_were_up.txt"
SWAP_WAS_ON="$STATE_DIR/swap_was_on.txt"

TMP_MNT="/mnt/electrum-seedlab-tmpfs"
TMP_SIZE="1024m"   # ajusta si quieres (Electrum no necesita mucho)

need_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "ERROR: Ejecuta como root (sudo)."
    exit 1
  fi
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { echo "ERROR: falta '$1'"; exit 1; }
}

ensure_state() {
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
}

save_firewall() {
  iptables-save > "$IPT_BACKUP" 2>/dev/null || true
  ip6tables-save > "$IP6T_BACKUP" 2>/dev/null || true
  chmod 600 "$IPT_BACKUP" "$IP6T_BACKUP" 2>/dev/null || true
}

lockdown_firewall() {
  # IPv4
  iptables -F || true
  iptables -X || true
  iptables -P INPUT DROP || true
  iptables -P OUTPUT DROP || true
  iptables -P FORWARD DROP || true
  iptables -A INPUT  -i lo -j ACCEPT || true
  iptables -A OUTPUT -o lo -j ACCEPT || true
  iptables -A INPUT  -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT || true
  iptables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT || true

  # IPv6
  ip6tables -F || true
  ip6tables -X || true
  ip6tables -P INPUT DROP || true
  ip6tables -P OUTPUT DROP || true
  ip6tables -P FORWARD DROP || true
  ip6tables -A INPUT  -i lo -j ACCEPT || true
  ip6tables -A OUTPUT -o lo -j ACCEPT || true
  ip6tables -A INPUT  -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT || true
  ip6tables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT || true
}

restore_firewall() {
  if [[ -f "$IPT_BACKUP" ]]; then
    iptables-restore < "$IPT_BACKUP" 2>/dev/null || true
  else
    iptables -F || true
    iptables -X || true
    iptables -P INPUT ACCEPT || true
    iptables -P OUTPUT ACCEPT || true
    iptables -P FORWARD ACCEPT || true
  fi

  if [[ -f "$IP6T_BACKUP" ]]; then
    ip6tables-restore < "$IP6T_BACKUP" 2>/dev/null || true
  else
    ip6tables -F || true
    ip6tables -X || true
    ip6tables -P INPUT ACCEPT || true
    ip6tables -P OUTPUT ACCEPT || true
    ip6tables -P FORWARD ACCEPT || true
  fi
}

stop_network_services() {
  # Silencioso si no existen
  systemctl stop NetworkManager 2>/dev/null || true
  systemctl stop systemd-networkd 2>/dev/null || true
  systemctl stop wpa_supplicant 2>/dev/null || true
  systemctl stop avahi-daemon 2>/dev/null || true
  systemctl stop bluetooth 2>/dev/null || true
}

start_network_services() {
  # No intento adivinar tu stack; sólo levanto los típicos si estaban instalados.
  systemctl start systemd-networkd 2>/dev/null || true
  systemctl start NetworkManager 2>/dev/null || true
  systemctl start wpa_supplicant 2>/dev/null || true
  systemctl start avahi-daemon 2>/dev/null || true
  systemctl start bluetooth 2>/dev/null || true
}

down_ifaces() {
  : > "$IFACE_UP_LIST"
  mapfile -t ifaces < <(ip -o link show | awk -F': ' '{print $2}' | grep -v '^lo$' || true)

  for i in "${ifaces[@]}"; do
    if ip link show "$i" | grep -q "state UP"; then
      echo "$i" >> "$IFACE_UP_LIST"
      ip link set "$i" down 2>/dev/null || true
    fi
  done
  chmod 600 "$IFACE_UP_LIST" 2>/dev/null || true
}

up_ifaces() {
  [[ -f "$IFACE_UP_LIST" ]] || return 0
  while IFS= read -r i; do
    [[ -n "$i" ]] || continue
    ip link set "$i" up 2>/dev/null || true
  done < "$IFACE_UP_LIST"
}

swap_off_temporarily() {
  if swapon --show | grep -q '.'; then
    echo "1" > "$SWAP_WAS_ON"
    swapoff -a || true
  else
    echo "0" > "$SWAP_WAS_ON"
  fi
}

swap_restore() {
  if [[ -f "$SWAP_WAS_ON" ]] && [[ "$(cat "$SWAP_WAS_ON")" == "1" ]]; then
    swapon -a || true
  fi
}

mount_tmpfs() {
  mkdir -p "$TMP_MNT"
  mountpoint -q "$TMP_MNT" || mount -t tmpfs -o "size=$TMP_SIZE,nosuid,nodev,noexec" tmpfs "$TMP_MNT"
  mkdir -p "$TMP_MNT/home" "$TMP_MNT/xdg" "$TMP_MNT/electrum"
  chmod 700 "$TMP_MNT/home"
}

umount_tmpfs() {
  if mountpoint -q "$TMP_MNT"; then
    umount "$TMP_MNT" || true
  fi
}

basic_suspicious_check() {
  echo "==> Chequeo rápido de procesos con red (orientativo, no infalible):"
  if command -v ss >/dev/null 2>&1; then
    ss -tupn 2>/dev/null | sed -n '1,25p' || true
  elif command -v netstat >/dev/null 2>&1; then
    netstat -tupn 2>/dev/null | sed -n '1,25p' || true
  else
    echo "   (no tengo ss/netstat)"
  fi
}

run_electrum_in_ram() {
  # Ejecuta Electrum con HOME y XDG en tmpfs para minimizar escrituras persistentes.
  local RAM_HOME="$TMP_MNT/home"
  local RAM_XDG="$TMP_MNT/xdg"
  local RAM_ELECTRUM="$TMP_MNT/electrum"

  # Algunas versiones soportan --dir para el directorio de configuración.
  # También exporto ELECTRUMDIR por si tu build lo respeta.
  echo "==> Lanzando Electrum en entorno RAM (sin red)."
  echo "    - HOME=$RAM_HOME"
  echo "    - XDG_*=$RAM_XDG"
  echo "    - Electrum dir=$RAM_ELECTRUM"

  # Limpia historial de bash en esta ejecución (por si copias/pegas algo)
  unset HISTFILE || true
  export HISTFILE=/dev/null

  export HOME="$RAM_HOME"
  export XDG_CONFIG_HOME="$RAM_XDG/config"
  export XDG_DATA_HOME="$RAM_XDG/data"
  export XDG_CACHE_HOME="$RAM_XDG/cache"
  export ELECTRUMDIR="$RAM_ELECTRUM"
  umask 077

  mkdir -p "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_CACHE_HOME" "$RAM_ELECTRUM"

  # Si tu electrum está en PATH o pasaste ruta, esto lo ejecuta.
  # Nota: NO uses opciones como "create seed vía CLI"; mejor GUI para no volcar seed al terminal.
  if "$ELECTRUM_BIN" --help 2>/dev/null | grep -q -- '--dir'; then
    "$ELECTRUM_BIN" --dir "$RAM_ELECTRUM"
  else
    "$ELECTRUM_BIN"
  fi
}

cleanup() {
  set +e
  echo "==> Saliendo: restaurando estado..."
  umount_tmpfs
  restore_firewall
  up_ifaces
  start_network_services
  swap_restore
  echo "==> Listo."
}

main() {
  need_root
  require_cmd ip
  require_cmd iptables
  require_cmd ip6tables
  require_cmd mount
  require_cmd umount

  ensure_state
  trap cleanup EXIT INT TERM

  # Comprueba que el bin existe o está en PATH
  if ! command -v "$ELECTRUM_BIN" >/dev/null 2>&1 && [[ ! -x "$ELECTRUM_BIN" ]]; then
    echo "ERROR: No encuentro Electrum: '$ELECTRUM_BIN'"
    echo "Ejemplo: sudo ./electrum_seedlab.sh electrum"
    exit 1
  fi

  echo "==> Preparando entorno sin red..."
  save_firewall
  swap_off_temporarily
  stop_network_services
  down_ifaces
  lockdown_firewall
  basic_suspicious_check

  echo "==> Montando tmpfs (RAM) para evitar escrituras en disco..."
  mount_tmpfs

  echo
  echo "=============================================="
  echo "INSTRUCCIONES IMPORTANTES (no te las saltes)"
  echo "1) Genera la seed y APÚNTALA EN PAPEL (no fotos, no clipboard si puedes evitarlo)."
  echo "2) NO la pegues en terminal, chats, notas, etc."
  echo "3) Cierra Electrum cuando termines."
  echo "   Al cerrar, el entorno RAM se destruye al desmontarse."
  echo "=============================================="
  echo

  run_electrum_in_ram
}

main "$@"