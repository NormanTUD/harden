#!/usr/bin/env bash
# ==============================================================================
#  Interaktives, gruppiertes & zustandsbasiertes Lynis-Hardening (Debian/Ubuntu)
#  Nutzung:
#    sudo bash lynis-fix.sh            # Interaktiv (whiptail nutzt vollen Platz)
#    sudo bash lynis-fix.sh --dry-run  # Simuliert ausgewählte Module ohne Änderung
#    sudo bash lynis-fix.sh --no-tui   # Erzwingt Text-Menü statt whiptail
# ==============================================================================

set -u
shopt -s nullglob

# ------------------------------------------------------------------------------
#  CLI-Argumente & System-Checks
# ------------------------------------------------------------------------------
DRY=0
USE_TUI=1
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    --no-tui)  USE_TUI=0 ;;
    -h|--help)
      sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unbekannte Option: $arg (--dry-run, --no-tui, --help)"
      exit 1
      ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "Bitte als root ausführen (sudo)."
  exit 1
fi
if ! command -v apt-get >/dev/null 2>&1; then
  echo "Dieses Skript ist nur für Debian/Ubuntu geeignet."
  exit 1
fi

BK="/var/backups/lynis-fix-$(date +%Y%m%d-%H%M%S)"
LOG="/var/log/lynis-fix.log"
mkdir -p "$BK"
export DEBIAN_FRONTEND=noninteractive

# Terminalgröße ermitteln und vollen Platz nutzen
TERM_COLS="$(tput cols 2>/dev/null || echo 120)"
TERM_LINES="$(tput lines 2>/dev/null || echo 36)"
(( TERM_COLS < 80 )) && TERM_COLS=80
(( TERM_LINES < 24 )) && TERM_LINES=24

HAS_WHIPTAIL=0
if (( USE_TUI )) && command -v whiptail >/dev/null 2>&1 && [[ -t 0 && -t 1 ]]; then
  HAS_WHIPTAIL=1
fi

# ------------------------------------------------------------------------------
#  Farben & Ausgabe-Helfer
# ------------------------------------------------------------------------------
G=$'\e[32m'
Y=$'\e[33m'
R=$'\e[31m'
B=$'\e[34m'
C=$'\e[36m'
M=$'\e[35m'
D=$'\e[2m'
BOLD=$'\e[1m'
N=$'\e[0m'

line_repeat() {
  local ch="$1" n="$2"
  printf "%${n}s" "" | tr ' ' "$ch"
}

hr()    { printf "${D}%s${N}\n" "$(line_repeat "─" "$TERM_COLS")"; }
info()  { printf "  ${B}[INFO]${N} %s\n" "$*"; }
ok()    { printf "  ${G}[ OK ]${N} %s\n" "$*"; }
warn()  { printf "  ${Y}[WARN]${N} %s\n" "$*"; }
bad()   { printf "  ${R}[FIX ]${N} %s\n" "$*"; }
step()  { printf "  ${C}▸${N} %s\n" "$*"; }
head_() {
  printf "\n${BOLD}${B}═══ %s %s${N}\n" "$*" "$(line_repeat "═" $(( TERM_COLS - ${#1} - 6 > 4 ? TERM_COLS - ${#1} - 6 : 4 )))"
}
grp_()  {
  printf "\n${BOLD}${M}┌── GRUPPE: %s %s${N}\n" "$*" "$(line_repeat "─" $(( TERM_COLS - ${#1} - 13 > 4 ? TERM_COLS - ${#1} - 13 : 4 )))"
}
log()   { echo "$(date '+%F %T') $*" >> "$LOG"; }

banner() {
  clear 2>/dev/null || true
  printf "${BOLD}${C}"
  hr
  printf "  LYNIS-HARDENING (MODULAR & ZUSTANDSBASIERT)  •  DEBIAN / UBUNTU\n"
  hr
  printf "${N}"
  info "Backup:   ${BOLD}$BK${N}"
  info "Logfile:  ${BOLD}$LOG${N}"
  info "Terminal: ${BOLD}${TERM_COLS}x${TERM_LINES}${N}  |  UI: ${BOLD}$(( HAS_WHIPTAIL ? 1 : 0 ))${N} (1=whiptail, 0=Text)"
  (( DRY )) && warn "DRY-RUN aktiv: Es werden KEINE Dateien, Pakete oder Kernel-Parameter geändert."
  hr
}

# ------------------------------------------------------------------------------
#  Basis-Helferfunktionen
# ------------------------------------------------------------------------------
ask() {
  local q="$1" d="${2:-n}" a p
  [[ "$d" == "y" ]] && p="[J/n]" || p="[j/N]"
  read -r -p "     -> $q $p " a
  a="${a:-$d}"
  [[ "$a" =~ ^([jJyY])$ ]]
}

run() {
  if (( DRY )); then
    printf "     ${D}(dry-run)${N} %s\n" "$*"
    return 0
  fi
  log "RUN: $*"
  "$@"
}

backup() {
  [[ -e "$1" ]] || return 0
  (( DRY )) && return 0
  mkdir -p "$BK$(dirname "$1")"
  cp -a "$1" "$BK$1"
}

write_file() { # write_file <pfad> (Inhalt via stdin)
  local f="$1"
  if (( DRY )); then
    printf "     ${D}(dry-run) schreibe %s:${N}\n" "$f"
    sed 's/^/        | /'
    return 0
  fi
  backup "$f"
  cat > "$f"
  log "WRITE: $f"
}

is_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

APT_UPDATED=0
pkg_install() {
  local p
  for p in "$@"; do
    if is_installed "$p"; then
      ok "$p bereits installiert"
      continue
    fi
    if (( ! APT_UPDATED )) && (( ! DRY )); then
      step "Aktualisiere Paketlisten (apt-get update)..."
      apt-get update -qq
      APT_UPDATED=1
    fi
    run apt-get install -y --no-install-recommends "$p"
  done
}

pkg_item() {
  local id="$1" desc="$2" pkg="$3" def="${4:-y}" note="${5:-}"
  if is_installed "$pkg"; then
    return 0
  fi
  bad "$id: $desc — Paket '$pkg' fehlt"
  [[ -n "$note" ]] && warn "$note"
  ask "$pkg jetzt installieren?" "$def" && pkg_install "$pkg"
}

set_kv() { # set_kv <datei> <KEY> <WERT>
  local f="$1" k="$2" v="$3"
  if grep -Eq "^[[:space:]]*$k[[:space:]]" "$f"; then
    run sed -i -E "s|^[[:space:]]*$k[[:space:]].*|$k $v|" "$f"
  else
    if (( DRY )); then
      printf "     ${D}(dry-run) append '%s %s' an %s${N}\n" "$k" "$v" "$f"
    else
      echo "$k $v" >> "$f"
      log "APPEND: $k $v -> $f"
    fi
  fi
}

blacklist_mod() {
  local m="$1" f="/etc/modprobe.d/99-hardening-$1.conf"
  if [[ -f "$f" ]]; then
    ok "Modul $m bereits in $f geblacklistet"
    return 0
  fi
  printf 'blacklist %s\ninstall %s /bin/false\n' "$m" "$m" | write_file "$f"
}

mod_in_use() {
  lsmod | awk -v m="${1//-/_}" '$1==m {print $3}' | grep -qv '^0$'
}

# ------------------------------------------------------------------------------
#  Zustands-Checks (0 = offen / relevant, 1 = bereits erledigt / nicht zutreffend)
# ------------------------------------------------------------------------------
# Top-5 risikoarme High-Impact sysctl-Werte:
# Format: "key|expected|beschreibung"
SYSCTL_TOP5=(
  "kernel.kptr_restrict|2|Versteckt Kernel-Speicheradressen (auch vor root). Erschwert Exploits, die Speicherlayouts (KASLR/Adressen) auslesen."
  "dev.tty.ldisc_autoload|0|Verhindert automatisches Nachladen von TTY-Line-Discipline-Modulen durch unprivilegierte Prozesse."
  "net.core.bpf_jit_harden|2|Härtet den eBPF-JIT-Compiler (z. B. durch Constant Blinding) gegen Kernel-Exploits bei minimalem Performance-Einfluss."
  "fs.protected_fifos|2|Schützt Named Pipes (FIFOs) in geteilten Verzeichnissen (z. B. /tmp) vor Spoofing und Race-Conditions."
  "net.ipv4.conf.all.send_redirects|0|Verbietet dem Host das Senden von ICMP-Redirect-Paketen (auf Nicht-Routern unproblematisch und verhindert falsche Routenhinweise)."
)

check_pending_packages() {
  local p
  for p in libpam-tmpdir apt-listchanges debsums apt-show-versions apt-listbugs; do
    is_installed "$p" || return 0
  done
  return 1
}

check_pending_unattended() {
  if is_installed unattended-upgrades && grep -qs 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades; then
    return 1
  fi
  return 0
}

check_pending_sysctl_top5() {
  local entry key exp desc cur
  for entry in "${SYSCTL_TOP5[@]}"; do
    IFS='|' read -r key exp desc <<< "$entry"
    cur="$(sysctl -n "$key" 2>/dev/null || echo "N/A")"
    if [[ "$cur" != "N/A" && "$cur" != "$exp" ]]; then
      return 0
    fi
  done
  return 1
}

check_pending_boot_services() {
  # Immer als Analyse/Check verfügbar, falls GRUB-Passwort fehlt oder laufende Services analysiert werden sollen
  return 0
}

check_pending_auth() {
  local LD="/etc/login.defs"
  local max_d min_d
  max_d="$(grep -E '^PASS_MAX_DAYS' "$LD" 2>/dev/null | awk '{print $2}')"
  min_d="$(grep -E '^PASS_MIN_DAYS' "$LD" 2>/dev/null | awk '{print $2}')"
  [[ "$max_d" != "365" || "$min_d" != "1" ]] && return 0
  if ! is_installed libpam-passwdqc && ! is_installed libpam-pwquality; then
    return 0
  fi
  return 1
}

check_pending_fs_swap() {
  local sw
  sw="$(sysctl -n vm.swappiness 2>/dev/null || echo "")"
  [[ "$sw" == "0" ]] && return 0
  if ! findmnt -n /home >/dev/null 2>&1 || [[ "$(findmnt -n -o TARGET --target /home)" != "/home" ]]; then
    return 0
  fi
  return 1
}

check_pending_kernel_modules() {
  local m
  for m in usb-storage firewire-ohci firewire-sbp2 dccp sctp rds tipc; do
    if modinfo "$m" >/dev/null 2>&1 && [[ ! -f "/etc/modprobe.d/99-hardening-$m.conf" ]]; then
      return 0
    fi
  done
  return 1
}

check_pending_dns_fw() {
  [[ -z "$(hostname -d 2>/dev/null)" ]] && return 0
  command -v iptables >/dev/null 2>&1 && return 0
  return 1
}

check_pending_apache() {
  is_installed apache2 || return 1
  if ! is_installed libapache2-mod-evasive || ! is_installed libapache2-mod-security2; then
    return 0
  fi
  if [[ ! -f /etc/modsecurity/modsecurity.conf && -f /etc/modsecurity/modsecurity.conf-recommended ]]; then
    return 0
  fi
  return 1
}

check_pending_ssh() {
  local SSHD_MAIN="/etc/ssh/sshd_config"
  local DROP="/etc/ssh/sshd_config.d/00-lynis-hardening.conf"
  [[ -f "$SSHD_MAIN" ]] && command -v sshd >/dev/null 2>&1 || return 1
  grep -Eq '^\s*Include\s+/etc/ssh/sshd_config.d/\*\.conf' "$SSHD_MAIN" || return 1
  [[ -f "$DROP" ]] && return 1
  return 0
}

check_pending_php() {
  local -a PHPDIRS=(/etc/php/*/apache2/conf.d /etc/php/*/fpm/conf.d)
  (( ${#PHPDIRS[@]} > 0 )) || return 1
  local d
  for d in "${PHPDIRS[@]}"; do
    [[ -f "$d/99-hardening-urlfopen.ini" ]] || return 0
  done
  return 1
}

check_pending_logging_banner_acct() {
  local f
  for f in /etc/issue /etc/issue.net; do
    grep -qiE 'unbefugt|unauthori|authorized' "$f" 2>/dev/null || return 0
  done
  is_installed acct || return 0
  is_installed auditd || return 0
  if ! is_installed sysstat || ! grep -q '^ENABLED="true"' /etc/default/sysstat 2>/dev/null; then
    return 0
  fi
  return 1
}

check_pending_certs() {
  local c
  while IFS= read -r c; do
    openssl x509 -in "$c" -noout >/dev/null 2>&1 || continue
    if ! openssl x509 -in "$c" -noout -checkend 2592000 >/dev/null 2>&1; then
      return 0
    fi
  done < <(find /etc/letsencrypt/live /etc/ssl/local /etc/pki /etc/apache2 /etc/nginx /etc/ssl/certs -maxdepth 3 \( -name '*.pem' -o -name '*.crt' \) -type f 2>/dev/null | grep -v -E 'fullchain|chain\.pem|privkey')
  return 1
}

check_pending_integrity_malware() {
  is_installed aide || return 0
  if ! is_installed rkhunter && ! is_installed chkrootkit; then
    return 0
  fi
  return 1
}

check_pending_manual_hints() {
  [[ -f /var/log/lynis.log ]] && return 0
  return 1
}

check_pending_compiler() {
  local c p
  for c in gcc g++ cc c++ as; do
    p="$(command -v "$c" 2>/dev/null)" || continue
    p="$(readlink -f "$p")"
    if [[ -x "$p" && -O "$p" ]]; then
      # Prüfen ob 'others' noch Lese-/Ausführrechte hat
      local perms
      perms="$(stat -c '%a' "$p" 2>/dev/null || echo "0755")"
      if (( (10#${perms: -1} & 5) != 0 )); then
        return 0
      fi
    fi
  done
  return 1
}

# ------------------------------------------------------------------------------
#  MODUL-FUNKTIONEN (mit allen Details & Erklärungen)
# ------------------------------------------------------------------------------
mod_packages() {
  head_ "Basis-Pakete (DEB-0280, DEB-0811, PKGS-7370, PKGS-7394, DEB-0810)"
  info "Prüft und installiert nützliche Debian/Ubuntu-Sicherheits- und Audit-Werkzeuge."
  pkg_item DEB-0280  "PAM-Tmpdir: eigenes \$TMP/\$TMPDIR pro Nutzer gegen /tmp-Races" libpam-tmpdir     y
  pkg_item DEB-0811  "apt-listchanges: zeigt NEWS/Changelogs vor Paket-Upgrades"      apt-listchanges   y
  pkg_item PKGS-7370 "debsums: prüft installierte Dateien gegen MD5-Prüfsummen"      debsums           y
  pkg_item PKGS-7394 "apt-show-versions: zeigt Paketversionen & Release-Stände"      apt-show-versions y
  pkg_item DEB-0810  "apt-listbugs: warnt vor kritischen Bugs vor Installation"       apt-listbugs      n \
    "Kann nicht-interaktive Automatisierung/Skripte durch Rückfragen blockieren."
}

mod_unattended() {
  head_ "Automatische Sicherheitsupdates (PKGS-7420)"
  info "Aktiviert unattended-upgrades für automatische Sicherheitsupdates ohne automatischen Reboot."
  if is_installed unattended-upgrades && grep -qs 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades; then
    ok "unattended-upgrades ist bereits aktiv"
  else
    bad "Automatische Sicherheitsupdates sind noch nicht vollständig aktiviert"
    if ask "unattended-upgrades installieren und 20auto-upgrades setzen?" y; then
      pkg_install unattended-upgrades
      printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' \
        | write_file /etc/apt/apt.conf.d/20auto-upgrades
    fi
  fi
}

mod_sysctl_top5() {
  head_ "Top 5 risikoarme High-Impact Kernel-Sysctl-Werte (KRNL-6000)"
  info "Setzt nur noch abweichende Werte aus den 5 empfohlenen Härtungs-Parametern."
  local sysctl_file="/etc/sysctl.d/99-lynis-kernel-hardening.conf"
  local -a lines=()
  local entry key exp desc cur

  for entry in "${SYSCTL_TOP5[@]}"; do
    IFS='|' read -r key exp desc <<< "$entry"
    cur="$(sysctl -n "$key" 2>/dev/null || echo "N/A")"
    if [[ "$cur" == "N/A" ]]; then
      info "$key ist auf diesem Kernel nicht vorhanden (übersprungen)"
    elif [[ "$cur" == "$exp" ]]; then
      ok "$key = $cur (bereits auf Zielwert $exp)"
    else
      bad "$key ist aktuell '$cur' (Zielwert: '$exp')"
      info "Wirkung: $desc"
      if ask "$key = $exp setzen?" y; then
        lines+=("$key = $exp")
      fi
    fi
  done

  if (( ${#lines[@]} > 0 )); then
    {
      echo "# Generiert von lynis-fix.sh am $(date '+%F %T')"
      echo "# Top 5 risikoarme High-Impact Kernel-Hardening-Werte"
      printf '%s\n' "${lines[@]}"
    } | write_file "$sysctl_file"

    for entry in "${lines[@]}"; do
      key="$(awk '{print $1}' <<< "$entry")"
      exp="$(awk '{print $3}' <<< "$entry")"
      run sysctl -w "${key}=${exp}"
    done
    ok "Gespeichert in $sysctl_file und zur Laufzeit angewendet"
  fi
}

mod_boot_services() {
  head_ "Bootloader & Systemd-Service-Analyse (BOOT-5122, BOOT-5180, BOOT-5264)"
  if grep -qs '^password_pbkdf2' /etc/grub.d/* /boot/grub/grub.cfg 2>/dev/null; then
    ok "BOOT-5122: GRUB-Passwortschutz erkannt"
  else
    warn "BOOT-5122: Kein GRUB-Passwort gesetzt. Wird absichtlich nicht automatisch gesetzt (Aussperr-Risiko bei Cloud/VPS)."
    info "Anleitung: 'grub-mkpasswd-pbkdf2' ausführen, in /etc/grub.d/40_custom eintragen und 'update-grub' starten."
  fi
  info "BOOT-5180: Aktives Default-Target: $(systemctl get-default 2>/dev/null || echo 'unbekannt')"
  info "BOOT-5264: Top-10 laufende Services mit höchstem Exposure-Score (höher = mehr Angriffsfläche):"
  systemctl list-units --type=service --state=running --no-legend 2>/dev/null \
    | awk '{print $1}' \
    | while read -r s; do
        printf '        %-6s  %s\n' \
          "$(systemd-analyze security "$s" --no-pager 2>/dev/null | tail -1 | grep -oE '[0-9]+\.[0-9]+' | head -1)" \
          "$s"
      done | sort -rn | head -10
}

mod_auth() {
  head_ "Passwort-Richtlinien, Stärke & Accounts (AUTH-9230, 9262, 9282, 9284, 9286)"
  local LD="/etc/login.defs"
  local max_d min_d enc_m rounds_min
  max_d="$(grep -E '^PASS_MAX_DAYS' "$LD" 2>/dev/null | awk '{print $2}')"
  min_d="$(grep -E '^PASS_MIN_DAYS' "$LD" 2>/dev/null | awk '{print $2}')"
  enc_m="$(grep -E '^ENCRYPT_METHOD' "$LD" 2>/dev/null | awk '{print $2}')"
  rounds_min="$(grep -E '^SHA_CRYPT_MIN_ROUNDS' "$LD" 2>/dev/null | awk '{print $2}')"

  info "Aktuelle /etc/login.defs Werte: PASS_MAX_DAYS=${max_d:-n/a}, PASS_MIN_DAYS=${min_d:-n/a}, ENCRYPT_METHOD=${enc_m:-n/a}, SHA_CRYPT_MIN_ROUNDS=${rounds_min:-n/a}"
  if [[ "$max_d" != "365" || "$min_d" != "1" ]]; then
    bad "AUTH-9230/9286: Passwort-Alter/Rounds weichen ab (gilt nur für neue/geänderte Passwörter)"
    if ask "PASS_MAX_DAYS=365, PASS_MIN_DAYS=1, SHA_CRYPT_MIN/MAX_ROUNDS=65536/100000 setzen?" y; then
      backup "$LD"
      set_kv "$LD" PASS_MAX_DAYS 365
      set_kv "$LD" PASS_MIN_DAYS 1
      set_kv "$LD" SHA_CRYPT_MIN_ROUNDS 65536
      set_kv "$LD" SHA_CRYPT_MAX_ROUNDS 100000
    fi
  else
    ok "PASS_MAX_DAYS=365 und PASS_MIN_DAYS=1 sind bereits gesetzt"
  fi

  if is_installed libpam-passwdqc || is_installed libpam-pwquality; then
    ok "AUTH-9262: PAM-Passwortstärke-Modul vorhanden"
  else
    bad "AUTH-9262: Kein PAM-Passwortstärke-Modul installiert"
    warn "Prüft künftige Passwortänderungen auf Komplexität/Länge."
    ask "libpam-pwquality installieren?" y && pkg_install libpam-pwquality
  fi

  info "AUTH-9282 (Analyse): Menschliche/Gehashte Accounts mit 'Account expires: never':"
  awk -F: '$2 ~ /^\$/ {print $1}' /etc/shadow | while read -r u; do
    chage -l "$u" 2>/dev/null | grep -q 'Account expires.*never' && printf "        - %s\n" "$u"
  done
  info "AUTH-9284 (Analyse): Speziell gesperrte Accounts in /etc/shadow:"
  awk -F: '$2 ~ /^[!*]/ && $2 != "*" && $2 != "!*" && $2 != "!" {print "        - "$1}' /etc/shadow
}

mod_fs_swap() {
  head_ "Dateisystem-Layout & Swappiness (FILE-6310, FILE-6394)"
  if findmnt -n /home >/dev/null 2>&1 && [[ "$(findmnt -n -o TARGET --target /home)" == "/home" ]]; then
    ok "FILE-6310: /home hat einen eigenen Mountpoint"
  else
    warn "FILE-6310: /home liegt auf dem Root-Dateisystem (nur manuell durch Partitionierung/Mount änderbar)."
  fi

  local sw
  sw="$(sysctl -n vm.swappiness 2>/dev/null || echo "N/A")"
  if [[ "$sw" == "0" ]]; then
    bad "FILE-6394: vm.swappiness=0 erhöht das Risiko für abrupte OOM-Kills"
    if ask "vm.swappiness=1 persistent in /etc/sysctl.d/99-swappiness.conf setzen?" y; then
      echo "vm.swappiness = 1" | write_file /etc/sysctl.d/99-swappiness.conf
      run sysctl -w vm.swappiness=1
    fi
  else
    ok "FILE-6394: vm.swappiness=$sw"
  fi
}

mod_kernel_modules() {
  head_ "Kernel-Module sperren (USB-1000, STRG-1846, NETW-3200)"
  info "Blacklisted ungenutzte Storage-, FireWire- oder Netzwerkprotokoll-Module über /etc/modprobe.d/."
  local m
  for m in usb-storage; do
    modinfo "$m" >/dev/null 2>&1 || continue
    [[ -f "/etc/modprobe.d/99-hardening-$m.conf" ]] && { ok "$m bereits gesperrt"; continue; }
    mod_in_use "$m" && warn "USB-1000: $m ist AKTIV in Benutzung!" || info "USB-1000: $m aktuell nicht in Benutzung"
    warn "Sperrt USB-Massenspeicher (Sticks/externe Festplatten); Tastatur und Maus funktionieren weiter."
    ask "Modul '$m' sperren?" n && blacklist_mod "$m"
  done

  for m in firewire-ohci firewire-sbp2; do
    modinfo "$m" >/dev/null 2>&1 || continue
    [[ -f "/etc/modprobe.d/99-hardening-$m.conf" ]] && { ok "$m bereits gesperrt"; continue; }
    mod_in_use "$m" && warn "STRG-1846: $m ist AKTIV in Benutzung!"
    ask "FireWire-Modul '$m' sperren?" y && blacklist_mod "$m"
  done

  for m in dccp sctp rds tipc; do
    modinfo "$m" >/dev/null 2>&1 || continue
    [[ -f "/etc/modprobe.d/99-hardening-$m.conf" ]] && { ok "$m bereits gesperrt"; continue; }
    if mod_in_use "$m" || ss -a 2>/dev/null | grep -qi "$m"; then
      warn "NETW-3200: Protokoll '$m' wird aktuell genutzt — wird übersprungen."
      continue
    fi
    ask "Netzwerkprotokoll-Modul '$m' sperren?" y && blacklist_mod "$m"
  done
}

mod_dns_fw() {
  head_ "DNS-Domain & Firewall-Analyse (NAME-4028, FIRE-4513)"
  local dom fqdn
  dom="$(hostname -d 2>/dev/null || true)"
  fqdn="$(hostname -f 2>/dev/null || true)"
  info "hostname -d = '${dom:-<leer>}'  |  hostname -f = '${fqdn:-<leer>}'"
  [[ -z "$dom" ]] && warn "NAME-4028: Keine DNS-Domain gesetzt (/etc/hosts und /etc/hostname bei Bedarf prüfen)."
  if command -v iptables >/dev/null 2>&1; then
    info "FIRE-4513: iptables-Regeln mit 0 Paketen/Bytes (erste 25 Zeilen zur Prüfung):"
    iptables -L -n -v -x 2>/dev/null | awk '$1==0 && $2==0 && $1 ~ /^[0-9]+$/ {print "        "$0}' | head -25
  fi
}

mod_apache() {
  head_ "Apache Webserver-Hardening (HTTP-6640, HTTP-6643)"
  if ! is_installed apache2; then
    info "Apache2 ist nicht installiert."
    return 0
  fi
  pkg_item HTTP-6640 "mod_evasive (Rate-Limiting / DoS-Abwehr)" libapache2-mod-evasive n \
    "Kann hinter Reverse-Proxies, NAT oder CDNs legitime Clients sperren, wenn viele Requests von einer IP kommen."
  pkg_item HTTP-6643 "ModSecurity WAF (startet im DetectionOnly-Modus)" libapache2-mod-security2 y \
    "Loggt zunächst nur im DetectionOnly-Modus, ohne Traffic hart zu blocken."

  if is_installed libapache2-mod-security2 && [[ ! -f /etc/modsecurity/modsecurity.conf ]] && \
     [[ -f /etc/modsecurity/modsecurity.conf-recommended ]]; then
    ask "modsecurity.conf aus modsecurity.conf-recommended anlegen?" y && \
      run cp /etc/modsecurity/modsecurity.conf-recommended /etc/modsecurity/modsecurity.conf
  fi
  (( DRY )) || { apache2ctl configtest 2>&1 | tail -n 3 | sed 's/^/        /'; }
}

mod_ssh() {
  head_ "SSH-Daemon Hardening (SSH-7408)"
  local SSHD_MAIN="/etc/ssh/sshd_config"
  local DROP="/etc/ssh/sshd_config.d/00-lynis-hardening.conf"
  if [[ ! -f "$SSHD_MAIN" ]] || ! command -v sshd >/dev/null 2>&1; then
    info "Kein OpenSSH-Server gefunden."
    return 0
  fi
  if ! grep -Eq '^\s*Include\s+/etc/ssh/sshd_config.d/\*\.conf' "$SSHD_MAIN"; then
    warn "Keine 'Include /etc/ssh/sshd_config.d/*.conf'-Direktive in $SSHD_MAIN gefunden."
    return 0
  fi

  eff() { sshd -T 2>/dev/null | grep -i "^$1 " | awk '{print $2}'; }
  info "Effektive Werte: LogLevel=$(eff loglevel), MaxAuthTries=$(eff maxauthtries), ClientAliveCountMax=$(eff clientalivecountmax), TCPKeepAlive=$(eff tcpkeepalive), MaxSessions=$(eff maxsessions), AllowTcpForwarding=$(eff allowtcpforwarding), Port=$(eff port)"

  local -a OPTS=()
  if ask "Basis-Gruppe setzen: LogLevel VERBOSE, MaxAuthTries 3, ClientAliveCountMax 2, TCPKeepAlive no?" y; then
    OPTS+=("LogLevel VERBOSE" "MaxAuthTries 3" "ClientAliveCountMax 2" "TCPKeepAlive no")
    warn "Bei vielen SSH-Keys im Agent ggf. clientseitig 'IdentitiesOnly yes' nutzen."
  fi
  ask "MaxSessions 2 setzen (kann SSH-Multiplexing oder parallele Sessions stören)?" n && OPTS+=("MaxSessions 2")
  ask "AllowTcpForwarding no setzen (deaktiviert SSH-Port-Forwards / ProxyJump)?" n && OPTS+=("AllowTcpForwarding no")

  if (( ${#OPTS[@]} > 0 )); then
    printf '%s\n' "${OPTS[@]}" | write_file "$DROP"
    if (( ! DRY )); then
      if sshd -t 2>/tmp/sshd_err; then
        ok "Konfigurationstest 'sshd -t' erfolgreich"
        if ask "SSH-Dienst jetzt neu laden (bestehende Sitzungen bleiben aktiv)?" y; then
          systemctl reload ssh 2>/dev/null || systemctl reload sshd
          warn "Bitte vor dem Schließen der aktuellen Session einen neuen Login testen!"
        fi
      else
        bad "sshd -t fehlgeschlagen — Rollback von $DROP: $(cat /tmp/sshd_err)"
        rm -f "$DROP"
      fi
    fi
  fi
}

mod_php() {
  head_ "PHP-Hardening (PHP-2376)"
  local -a PHPDIRS=(/etc/php/*/apache2/conf.d /etc/php/*/fpm/conf.d)
  if (( ${#PHPDIRS[@]} == 0 )); then
    info "Keine Apache/FPM-PHP-Konfigurationsverzeichnisse gefunden."
    return 0
  fi
  warn "'allow_url_fopen = Off' kann Web-Updater, Remote-Feeds oder bestimmte Plugins/Apps beeinträchtigen."
  if ask "allow_url_fopen = Off in 99-hardening-urlfopen.ini für Web/FPM setzen?" n; then
    local d
    for d in "${PHPDIRS[@]}"; do
      [[ -f "$d/99-hardening-urlfopen.ini" ]] && { ok "Bereits vorhanden in $d"; continue; }
      echo "allow_url_fopen = Off" | write_file "$d/99-hardening-urlfopen.ini"
    done
    info "Danach ggf. PHP-FPM bzw. Apache neu laden."
  fi
}

mod_logging_banner_acct() {
  head_ "Logging, Login-Banner & Accounting (LOGG-2154, BANN-*, ACCT-*)"
  info "LOGG-2154: Für zentrales Remote-Logging Zielserver in /etc/rsyslog.d/ eintragen (z. B. '*.* @@loghost:514')."
  local BANNER=$'*** Zugriff nur für autorisierte Benutzer. ***\nAlle Aktivitäten können protokolliert werden. Unbefugter Zugriff ist untersagt\nund kann rechtlich verfolgt werden.\nAuthorized use only. Activity may be monitored and reported.\n'
  local f
  for f in /etc/issue /etc/issue.net; do
    if grep -qiE 'unbefugt|unauthori|authorized' "$f" 2>/dev/null; then
      ok "Banner in $f bereits vorhanden"
    else
      bad "Kein Banner in $f gefunden"
      if ask "Warnbanner an $f anhängen?" y; then
        if (( DRY )); then
          printf "     ${D}(dry-run) Banner an %s anhängen${N}\n" "$f"
        else
          backup "$f"
          printf '\n%s' "$BANNER" >> "$f"
          log "APPEND BANNER: $f"
        fi
      fi
    fi
  done

  pkg_item ACCT-9622 "Process Accounting (acct)" acct y
  if is_installed sysstat; then
    if grep -q '^ENABLED="true"' /etc/default/sysstat 2>/dev/null; then
      ok "ACCT-9626: sysstat ist bereits aktiviert"
    else
      bad "ACCT-9626: sysstat installiert, aber in /etc/default/sysstat deaktiviert"
      if ask "sysstat aktivieren und starten?" y; then
        backup /etc/default/sysstat
        run sed -i 's/^ENABLED=.*/ENABLED="true"/' /etc/default/sysstat
        run systemctl enable --now sysstat
      fi
    fi
  else
    bad "ACCT-9626: sysstat fehlt"
    if ask "sysstat installieren und aktivieren?" y; then
      pkg_install sysstat
      (( DRY )) || {
        sed -i 's/^ENABLED=.*/ENABLED="true"/' /etc/default/sysstat
        systemctl enable --now sysstat
      }
    fi
  fi
  pkg_item ACCT-9628 "Linux Audit Daemon (auditd)" auditd y \
    "Schreibt Audit-Logs nach /var/log/audit — Speicherplatz im Blick behalten."
}

mod_certs() {
  head_ "Lokale Zertifikate prüfen (CRYP-7902)"
  info "Prüft Zertifikate auf Ablauf innerhalb der nächsten 30 Tage (2.592.000 Sekunden):"
  local FOUND=0 c
  while IFS= read -r c; do
    openssl x509 -in "$c" -noout >/dev/null 2>&1 || continue
    FOUND=1
    if openssl x509 -in "$c" -noout -checkend 2592000 >/dev/null 2>&1; then
      ok "$c (gültig bis: $(openssl x509 -in "$c" -noout -enddate | cut -d= -f2))"
    else
      bad "$c ABLAUF BALD / ABGELAUFEN: $(openssl x509 -in "$c" -noout -enddate | cut -d= -f2)"
    fi
  done < <(find /etc/letsencrypt/live /etc/ssl/local /etc/pki /etc/apache2 /etc/nginx /etc/ssl/certs -maxdepth 3 \( -name '*.pem' -o -name '*.crt' \) -type f 2>/dev/null | grep -v -E 'fullchain|chain\.pem|privkey')
  (( FOUND )) || info "Keine passenden lokalen Zertifikatdateien gefunden."
}

mod_integrity_malware() {
  head_ "Datei-Integrität & Malware-Scanner (FINT-4350, HRDN-7230)"
  pkg_item FINT-4350 "AIDE (File Integrity Checker)" aide y \
    "Installiert AIDE; Initialisierung der Baseline ('aideinit') erfolgt separat."
  if is_installed rkhunter || is_installed chkrootkit; then
    ok "HRDN-7230: Malware-/Rootkit-Scanner vorhanden"
  else
    bad "HRDN-7230: Kein Malware-/Rootkit-Scanner installiert"
    ask "rkhunter installieren?" y && pkg_install rkhunter
  fi
}

mod_manual_hints() {
  head_ "Manuelle Lynis-Auswertung (FILE-7524, KRNL-6000)"
  info "FILE-7524 (Dateirechte):  grep -i 'permission' /var/log/lynis.log"
  info "KRNL-6000 (Sysctl-Abweichungen): grep -i 'sysctl' /var/log/lynis.log | grep -i 'different'"
  if [[ -f /var/log/lynis.log ]]; then
    info "Letzte abweichende Sysctl-Einträge aus /var/log/lynis.log:"
    grep -i 'sysctl' /var/log/lynis.log 2>/dev/null | grep -iE 'different|found' | tail -n 10 | sed 's/^/        /'
  fi
}

mod_compiler() {
  head_ "Compiler-Zugriff einschränken (HRDN-7222)"
  warn "Entfernt Lese-/Ausführrechte für 'others' auf Compiler/Assembler. Kann Builds unprivilegierter Nutzer blockieren."
  if ask "Compiler-Rechte für 'others' (chmod o-rx) einschränken?" n; then
    local c p
    for c in gcc g++ cc c++ as; do
      p="$(command -v "$c" 2>/dev/null)" || continue
      p="$(readlink -f "$p")"
      step "chmod o-rx $p"
      run chmod o-rx "$p"
    done
    info "Rückgängig machbar mit: chmod o+rx <pfad>"
  fi
}

# ------------------------------------------------------------------------------
#  Gruppierte Modul-Registry
#  Format: "KEY|GRUPPE|TITEL_KURZ|BESCHREIBUNG_LANG|DEFAULT_IF_PENDING(ON/OFF)|CHECK_FN|RUN_FN"
# ------------------------------------------------------------------------------
MODULES=(
  "packages|1. SYSTEM & PAKETE|Basis-Pakete (DEB/PKGS)|libpam-tmpdir, apt-listchanges, debsums, apt-show-versions, apt-listbugs|ON|check_pending_packages|mod_packages"
  "unattended|1. SYSTEM & PAKETE|Automatische Sicherheitsupdates (PKGS-7420)|unattended-upgrades für automatische Sicherheitsupdates ohne Reboot|ON|check_pending_unattended|mod_unattended"
  "fsswap|1. SYSTEM & PAKETE|Dateisystem & Swappiness (FILE-6310/6394)|Prüft /home-Mount und behebt vm.swappiness=0 (OOM-Risiko)|ON|check_pending_fs_swap|mod_fs_swap"

  "sysctl5|2. KERNEL & MODUL-HÄRTUNG|Top 5 Low-Risk High-Impact Sysctl (KRNL-6000)|kptr_restrict=2, ldisc_autoload=0, bpf_jit_harden=2, protected_fifos=2, send_redirects=0|ON|check_pending_sysctl_top5|mod_sysctl_top5"
  "kmods|2. KERNEL & MODUL-HÄRTUNG|Ungenutzte Kernel-Module sperren|Blacklisten von usb-storage, FireWire oder ungenutzten Netzwerkprotokollen|OFF|check_pending_kernel_modules|mod_kernel_modules"
  "boot|2. KERNEL & MODUL-HÄRTUNG|Bootloader & Systemd-Analyse (BOOT-*)|Prüft GRUB-Passwort-Status, Default-Target und Systemd-Security-Scores|ON|check_pending_boot_services|mod_boot_services"

  "auth|3. AUTH & ZUGRIFF|Passwort-Richtlinien, PAM & Accounts (AUTH-*)|PASS_MAX_DAYS/MIN_DAYS/ROUNDS, libpam-pwquality sowie Konto-Analyse|ON|check_pending_auth|mod_auth"
  "ssh|3. AUTH & ZUGRIFF|SSH-Hardening mit sshd -t Test (SSH-7408)|Drop-in unter /etc/ssh/sshd_config.d/00-lynis-hardening.conf mit Syntax-Check|ON|check_pending_ssh|mod_ssh"
  "compiler|3. AUTH & ZUGRIFF|Compiler für 'others' sperren (HRDN-7222)|Beschränkt gcc/g++/cc/c++/as per chmod o-rx auf root|OFF|check_pending_compiler|mod_compiler"

  "dnsfw|4. NETZWERK, WEB & DIENSTE|DNS-Domain & Firewall-Analyse (NAME/FIRE)|Prüft Domain/FQDN und listet iptables-Regeln mit 0 Treffern|ON|check_pending_dns_fw|mod_dns_fw"
  "apache|4. NETZWERK, WEB & DIENSTE|Apache-Hardening (HTTP-6640/6643)|mod_evasive und ModSecurity (DetectionOnly) + configtest|OFF|check_pending_apache|mod_apache"
  "php|4. NETZWERK, WEB & DIENSTE|PHP allow_url_fopen=Off (PHP-2376)|Setzt allow_url_fopen=Off in Apache/FPM conf.d (nur bei installiertem PHP)|OFF|check_pending_php|mod_php"

  "acct|5. LOGGING, AUDIT & KONTROLLE|Banner, acct, sysstat & auditd (BANN/ACCT)|Login-Banner (/etc/issue*), Process Accounting, sysstat und auditd|ON|check_pending_logging_banner_acct|mod_logging_banner_acct"
  "certs|5. LOGGING, AUDIT & KONTROLLE|Lokale Zertifikate prüfen (CRYP-7902)|Prüft lokale Zertifikate auf Ablauf innerhalb von 30 Tagen|ON|check_pending_certs|mod_certs"
  "malware|5. LOGGING, AUDIT & KONTROLLE|Integrität & Malware-Scanner (FINT/HRDN)|AIDE und rkhunter/chkrootkit prüfen bzw. installieren|ON|check_pending_integrity_malware|mod_integrity_malware"
  "hints|5. LOGGING, AUDIT & KONTROLLE|Manuelle Lynis-Log-Hinweise (FILE/KRNL)|Zeigt gezielte Suchbefehle und Auszüge aus /var/log/lynis.log|ON|check_pending_manual_hints|mod_manual_hints"
)

# Ermittelt nur offene Module und berechnet deren Default-Status
AVAILABLE_MODULES=()
collect_open_modules() {
  AVAILABLE_MODULES=()
  local entry key grp title desc def_pend chk_fn run_fn eff_state
  for entry in "${MODULES[@]}"; do
    IFS='|' read -r key grp title desc def_pend chk_fn run_fn <<< "$entry"
    if "$chk_fn"; then
      eff_state="$def_pend"
      AVAILABLE_MODULES+=("$key|$grp|$title|$desc|$eff_state|$chk_fn|$run_fn")
    fi
  done
}

select_modules() {
  local -a chosen=()
  if (( ${#AVAILABLE_MODULES[@]} == 0 )); then
    SELECTED_KEYS=()
    return 0
  fi

  if (( HAS_WHIPTAIL )); then
    local -a wt_items=()
    local wt_h wt_w wt_list_h desc_w
    wt_h=$(( TERM_LINES - 5 ))
    wt_w=$(( TERM_COLS - 4 ))
    (( wt_h < 14 )) && wt_h=14
    (( wt_w < 76 )) && wt_w=76
    wt_list_h=$(( wt_h - 9 ))
    (( wt_list_h < 5 )) && wt_list_h=5
    desc_w=$(( wt_w - 34 ))
    (( desc_w < 36 )) && desc_w=36

    local entry key grp title desc eff_state chk_fn run_fn label_full
    for entry in "${AVAILABLE_MODULES[@]}"; do
      IFS='|' read -r key grp title desc eff_state chk_fn run_fn <<< "$entry"
      label_full="[$grp] $title — $desc"
      if (( ${#label_full} > desc_w )); then
        label_full="${label_full:0:$((desc_w - 1))}…"
      fi
      wt_items+=("$key" "$label_full" "$eff_state")
    done

    local raw
    raw=$(whiptail \
      --title "Lynis-Hardening — Nur offene Punkte (${#AVAILABLE_MODULES[@]} verfügbar)" \
      --checklist "Bereits erledigte Punkte sind ausgeblendet. Nur unkritische offene Punkte sind voraktiviert.\n[Leertaste] = Umschalten  |  [Pfeiltasten] = Navigieren  |  [Enter] = Starten" \
      "$wt_h" "$wt_w" "$wt_list_h" \
      "${wt_items[@]}" \
      3>&1 1>&2 2>&3) || {
        warn "Auswahl abgebrochen. Keine Änderungen vorgenommen."
        exit 0
      }

    # Sicheres Parsen der von whiptail zurückgegebenen "key1" "key2" Strings ohne eval
    local token
    for token in $raw; do
      token="${token#\"}"
      token="${token%\"}"
      [[ -n "$token" ]] && chosen+=("$token")
    done
  else
    local cur_grp="" d
    local entry key grp title desc eff_state chk_fn run_fn
    for entry in "${AVAILABLE_MODULES[@]}"; do
      IFS='|' read -r key grp title desc eff_state chk_fn run_fn <<< "$entry"
      if [[ "$grp" != "$cur_grp" ]]; then
        grp_ "$grp"
        cur_grp="$grp"
      fi
      printf "  ${BOLD}%-12s${N} %s\n" "[$key]" "$title"
      printf "               ${D}%s${N}\n" "$desc"
      [[ "$eff_state" == "ON" ]] && d="y" || d="n"
      if ask "Modul '$key' ausführen?" "$d"; then
        chosen+=("$key")
      fi
    done
  fi

  SELECTED_KEYS=("${chosen[@]}")
}

# ------------------------------------------------------------------------------
#  Hauptprogramm
# ------------------------------------------------------------------------------
main() {
  banner
  step "Prüfe aktuellen Systemzustand und blende bereits erledigte Punkte aus..."
  collect_open_modules

  local total_mods="${#MODULES[@]}"
  local open_mods="${#AVAILABLE_MODULES[@]}"
  ok "Offene Module erkannt: ${BOLD}${open_mods}${N} von ${BOLD}${total_mods}${N} (${BOLD}$(( total_mods - open_mods ))${N} bereits erledigt/ausgeblendet)"

  if (( open_mods == 0 )); then
    hr
    ok "Alle geprüften Härtungspunkte sind bereits erfüllt. Nichts zu tun!"
    exit 0
  fi

  declare -a SELECTED_KEYS=()
  select_modules

  if (( ${#SELECTED_KEYS[@]} == 0 )); then
    warn "Keine Module ausgewählt. Es wurde nichts geändert."
    exit 0
  fi

  banner
  info "Ausgewählte Module (${#SELECTED_KEYS[@]}): ${BOLD}${SELECTED_KEYS[*]}${N}"
  hr

  local sel entry key grp title desc eff_state chk_fn run_fn cur_grp=""
  for sel in "${SELECTED_KEYS[@]}"; do
    for entry in "${AVAILABLE_MODULES[@]}"; do
      IFS='|' read -r key grp title desc eff_state chk_fn run_fn <<< "$entry"
      if [[ "$key" == "$sel" ]]; then
        if [[ "$grp" != "$cur_grp" ]]; then
          grp_ "$grp"
          cur_grp="$grp"
        fi
        "$run_fn"
        break
      fi
    done
  done

  head_ "Fertig"
  ok "Backups gespeichert unter: $BK"
  ok "Protokoll geschrieben nach: $LOG"
  info "Nächster Schritt: 'lynis audit system' erneut ausführen und Ergebnisse vergleichen."
  (( DRY )) && warn "DRY-RUN beendet — es wurden keine Systemänderungen vorgenommen."
}

main
