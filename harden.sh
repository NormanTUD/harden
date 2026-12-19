#!/usr/bin/env bash
# ==============================================================================
#  Interaktives & Modulares Lynis-Hardening für Debian/Ubuntu
#  Nutzung:
#    sudo bash lynis-fix.sh            # Interaktiv (mit whiptail, falls vorhanden)
#    sudo bash lynis-fix.sh --dry-run  # Simuliert alle gewählten Module ohne Änderung
#    sudo bash lynis-fix.sh --no-tui   # Erzwingt reine Text-Abfragen (ohne whiptail)
# ==============================================================================

set -u
shopt -s nullglob

# ------------------------------------------------------------------------------
#  Konfiguration & CLI-Flags
# ------------------------------------------------------------------------------
DRY=0
USE_TUI=1
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    --no-tui)  USE_TUI=0 ;;
    -h|--help)
      sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unbekannte Option: $arg (nutze --dry-run, --no-tui oder --help)"
      exit 1
      ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "Bitte als root ausführen (sudo)."
  exit 1
fi
if ! command -v apt-get >/dev/null 2>&1; then
  echo "Dieses Skript ist nur für Debian/Ubuntu gedacht."
  exit 1
fi

BK="/var/backups/lynis-fix-$(date +%Y%m%d-%H%M%S)"
LOG="/var/log/lynis-fix.log"
mkdir -p "$BK"
export DEBIAN_FRONTEND=noninteractive

# Prüfen, ob whiptail nutzbar ist
HAS_WHIPTAIL=0
if (( USE_TUI )) && command -v whiptail >/dev/null 2>&1 && [[ -t 0 && -t 1 ]]; then
  HAS_WHIPTAIL=1
fi

# ------------------------------------------------------------------------------
#  Farben & Output-Helfer
# ------------------------------------------------------------------------------
G=$'\e[32m'   # Grün
Y=$'\e[33m'   # Gelb
R=$'\e[31m'   # Rot
B=$'\e[34m'   # Blau
C=$'\e[36m'   # Cyan
D=$'\e[2m'    # Dim
BOLD=$'\e[1m' # Fett
N=$'\e[0m'    # Reset

hr()    { printf "${D}%s${N}\n" "────────────────────────────────────────────────────────────────────"; }
info()  { printf "  ${B}[INFO]${N} %s\n" "$*"; }
ok()    { printf "  ${G}[ OK ]${N} %s\n" "$*"; }
warn()  { printf "  ${Y}[WARN]${N} %s\n" "$*"; }
bad()   { printf "  ${R}[FIX ]${N} %s\n" "$*"; }
step()  { printf "  ${C}▸${N} %s\n" "$*"; }
head_() { printf "\n${BOLD}${B}═══ %s ═══${N}\n" "$*"; }
log()   { echo "$(date '+%F %T') $*" >> "$LOG"; }

banner() {
  clear 2>/dev/null || true
  printf "${BOLD}${C}"
  cat <<'EOF'
  ╔══════════════════════════════════════════════════════════════════╗
  ║                LYNIS-HARDENING  •  DEBIAN / UBUNTU               ║
  ║            Modular  •  Backup-fähig  •  Dry-Run-bereit           ║
  ╚══════════════════════════════════════════════════════════════════╝
EOF
  printf "${N}"
  info "Backup-Pfad: ${BOLD}$BK${N}"
  info "Log-Datei:   ${BOLD}$LOG${N}"
  (( DRY )) && warn "DRY-RUN aktiv – es werden KEINE Änderungen am System vorgenommen."
  (( HAS_WHIPTAIL )) && ok "UI-Modus: whiptail (TUI)" || info "UI-Modus: Terminal-Text"
  hr
}

# ------------------------------------------------------------------------------
#  Kern-Helferfunktionen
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

write_file() { # write_file <pfad>  (Inhalt via stdin)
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
    ok "$id: $pkg bereits installiert"
    return 0
  fi
  bad "$id: $desc ($pkg fehlt)"
  [[ -n "$note" ]] && warn "$note"
  ask "$pkg installieren?" "$def" && pkg_install "$pkg"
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
    ok "Modul $m bereits geblacklistet"
    return 0
  fi
  printf 'blacklist %s\ninstall %s /bin/false\n' "$m" "$m" | write_file "$f"
}

mod_in_use() {
  lsmod | awk -v m="${1//-/_}" '$1==m {print $3}' | grep -qv '^0$'
}

# ------------------------------------------------------------------------------
#  MODUL 1: Basis-Pakete (DEB-0280, DEB-0811, PKGS-7370, PKGS-7394, DEB-0810)
# ------------------------------------------------------------------------------
mod_packages() {
  head_ "Pakete: Basis (DEB-0280, DEB-0811, PKGS-7370, PKGS-7394, DEB-0810)"
  pkg_item DEB-0280  "PAM-Tmpdir (privates \$TMP je Nutzer)"       libpam-tmpdir     y
  pkg_item DEB-0811  "apt-listchanges (zeigt wichtige Änderungen)" apt-listchanges   y
  pkg_item PKGS-7370 "debsums (Paket-Integritätsprüfung)"          debsums           y
  pkg_item PKGS-7394 "apt-show-versions (Patch-Management)"        apt-show-versions y
  pkg_item DEB-0810  "apt-listbugs (kritische Bugs vor Install)"   apt-listbugs      n \
    "Kann apt in Automatisierung/Skripten blockieren, weil es Rückfragen stellt."
}

# ------------------------------------------------------------------------------
#  MODUL 2: Automatische Sicherheitsupdates (PKGS-7420)
# ------------------------------------------------------------------------------
mod_unattended() {
  head_ "Automatische Updates (PKGS-7420)"
  if is_installed unattended-upgrades && grep -qs 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades; then
    ok "unattended-upgrades ist bereits aktiv"
  else
    bad "Keine automatischen Sicherheitsupdates konfiguriert"
    info "Nur Sicherheitsupdates (Standard-Origins), kein automatischer Reboot."
    if ask "unattended-upgrades installieren und aktivieren?" y; then
      pkg_install unattended-upgrades
      printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' \
        | write_file /etc/apt/apt.conf.d/20auto-upgrades
    fi
  fi
}

# ------------------------------------------------------------------------------
#  MODUL 3: Die 5 risikoärmsten High-Impact Kernel-Sysctl-Werte (KRNL-6000)
# ------------------------------------------------------------------------------
mod_sysctl_top5() {
  head_ "Kernel-Hardening: Top 5 risikoarme High-Impact sysctl-Werte"
  info "Diese 5 Werte bieten viel Sicherheitsgewinn bei sehr geringem Risiko im Alltag."
  local sysctl_file="/etc/sysctl.d/99-lynis-kernel-hardening.conf"
  local -a lines=()

  # Format: "key|expected|beschreibung"
  local -a items=(
    "kernel.kptr_restrict|2|Versteckt Kernel-Speicheradressen (auch vor root). Erschwert Exploits, die Adress-Layouts auslesen."
    "dev.tty.ldisc_autoload|0|Verhindert automatisches Nachladen von TTY-Line-Discipline-Modulen durch unprivilegierte Prozesse."
    "net.core.bpf_jit_harden|2|Härtet den eBPF-JIT-Compiler (z. B. Constant Blinding) gegen Kernel-Exploits bei minimalem Overhead."
    "fs.protected_fifos|2|Schützt Named Pipes (FIFOs) in geteilten Verzeichnissen (z. B. /tmp) vor Spoofing & Race-Conditions."
    "net.ipv4.conf.all.send_redirects|0|Verbietet dem Host, ICMP-Redirect-Pakete zu senden (sinnvoll für Nicht-Router)."
  )

  local entry key exp desc cur
  for entry in "${items[@]}"; do
    IFS='|' read -r key exp desc <<< "$entry"
    cur="$(sysctl -n "$key" 2>/dev/null || echo "N/A")"
    if [[ "$cur" == "$exp" ]]; then
      ok "$key = $cur (bereits optimal)"
    elif [[ "$cur" == "N/A" ]]; then
      warn "$key nicht vorhanden auf diesem Kernel (übersprungen)"
    else
      bad "$key = $cur  (empfohlen: $exp)"
      info "$desc"
      if ask "$key = $exp setzen (persistent)?" y; then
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
    ok "Sysctl-Werte in $sysctl_file gespeichert & angewendet"
  else
    info "Keine Änderungen an den Top-5-sysctl-Werten nötig."
  fi
}

# ------------------------------------------------------------------------------
#  MODUL 4: Bootloader & Systemd-Analyse (BOOT-5122, BOOT-5180, BOOT-5264)
# ------------------------------------------------------------------------------
mod_boot_services() {
  head_ "Bootloader & Services (BOOT-5122, BOOT-5180, BOOT-5264)"
  if grep -qs '^password_pbkdf2' /etc/grub.d/* /boot/grub/grub.cfg 2>/dev/null; then
    ok "BOOT-5122: GRUB-Passwort scheint gesetzt"
  else
    warn "BOOT-5122: Kein GRUB-Passwort. Wird bewusst NICHT automatisch gesetzt (Aussperr-Risiko bei VPS/Cloud)."
    info "Manuell: grub-mkpasswd-pbkdf2 -> /etc/grub.d/40_custom -> update-grub."
  fi
  info "BOOT-5180: Standard-Target: $(systemctl get-default 2>/dev/null)"
  info "BOOT-5264: Die 10 am schlechtesten bewerteten laufenden Services (nur Analyse):"
  systemctl list-units --type=service --state=running --no-legend 2>/dev/null \
    | awk '{print $1}' \
    | while read -r s; do
        printf '%s\t%s\n' \
          "$(systemd-analyze security "$s" --no-pager 2>/dev/null | tail -1 | grep -oE '[0-9]+\.[0-9]+' | head -1)" \
          "$s"
      done | sort -rn | head -10 | sed 's/^/        /'
  info "Details: systemd-analyze security <service>"
}

# ------------------------------------------------------------------------------
#  MODUL 5: Passwort-Richtlinien & Accounts (AUTH-9230, 9262, 9282, 9284, 9286)
# ------------------------------------------------------------------------------
mod_auth() {
  head_ "Passwort-Richtlinien & Stärke (AUTH-9230, AUTH-9286, AUTH-9262)"
  local LD="/etc/login.defs"
  info "Aktuell: MAX=$(grep -E '^PASS_MAX_DAYS' "$LD" | awk '{print $2}') MIN=$(grep -E '^PASS_MIN_DAYS' "$LD" | awk '{print $2}') ENCRYPT_METHOD=$(grep -E '^ENCRYPT_METHOD' "$LD" | awk '{print $2}') SHA_ROUNDS_MIN=$(grep -E '^SHA_CRYPT_MIN_ROUNDS' "$LD" | awk '{print $2}')"
  info "Betrifft nur NEUE Accounts bzw. neue Passwörter."
  if ask "PASS_MAX_DAYS=365, PASS_MIN_DAYS=1, SHA_CRYPT_MIN/MAX_ROUNDS=65536/100000 setzen?" y; then
    backup "$LD"
    set_kv "$LD" PASS_MAX_DAYS 365
    set_kv "$LD" PASS_MIN_DAYS 1
    set_kv "$LD" SHA_CRYPT_MIN_ROUNDS 65536
    set_kv "$LD" SHA_CRYPT_MAX_ROUNDS 100000
  fi

  if is_installed libpam-passwdqc || is_installed libpam-pwquality; then
    ok "AUTH-9262: PAM-Passwortstärke-Modul vorhanden"
  else
    bad "AUTH-9262: Kein PAM-Modul für Passwortstärke"
    warn "Neue Passwörter werden danach auf Stärke geprüft. Bestehende Logins bleiben unberührt."
    ask "libpam-pwquality installieren?" y && pkg_install libpam-pwquality
  fi

  head_ "Accounts analysieren (AUTH-9282, AUTH-9284)"
  info "Accounts mit Passwort OHNE Ablaufdatum (nur Analyse):"
  awk -F: '$2 ~ /^\$/ {print $1}' /etc/shadow | while read -r u; do
    chage -l "$u" 2>/dev/null | grep -q 'Account expires.*never' && echo "        $u"
  done
  info "Gesperrte Accounts (Kandidaten zum Prüfen, nur Analyse):"
  awk -F: '$2 ~ /^[!*]/ && $2 != "*" && $2 != "!*" && $2 != "!" {print "        "$1}' /etc/shadow
}

# ------------------------------------------------------------------------------
#  MODUL 6: Dateisystem & Swappiness (FILE-6310, FILE-6394)
# ------------------------------------------------------------------------------
mod_fs_swap() {
  head_ "Dateisystem & Swappiness (FILE-6310, FILE-6394)"
  if findmnt -n /home >/dev/null 2>&1 && [[ "$(findmnt -n -o TARGET --target /home)" == "/home" ]]; then
    ok "FILE-6310: /home ist eigene Partition"
  else
    warn "FILE-6310: /home liegt auf dem Root-FS. Nur manuell lösbar (Partitionierung)."
  fi

  local sw
  sw="$(sysctl -n vm.swappiness 2>/dev/null || echo "N/A")"
  if [[ "$sw" == "0" ]]; then
    bad "FILE-6394: vm.swappiness=0 (OOM-Killer-Risiko)"
    if ask "vm.swappiness=1 setzen (persistent)?" y; then
      echo "vm.swappiness = 1" | write_file /etc/sysctl.d/99-swappiness.conf
      run sysctl -w vm.swappiness=1
    fi
  else
    ok "vm.swappiness=$sw"
  fi
}

# ------------------------------------------------------------------------------
#  MODUL 7: Ungenutzte Kernel-Module sperren (USB-1000, STRG-1846, NETW-3200)
# ------------------------------------------------------------------------------
mod_kernel_modules() {
  head_ "Kernel-Module (USB-1000, STRG-1846, NETW-3200)"
  local m
  for m in usb-storage; do
    modinfo "$m" >/dev/null 2>&1 || { info "$m nicht vorhanden"; continue; }
    mod_in_use "$m" && warn "USB-1000: $m wird GERADE genutzt!" || info "USB-1000: $m aktuell ungenutzt"
    warn "Danach funktionieren USB-Sticks/-Platten nicht mehr (Tastatur/Maus bleiben ok)."
    ask "usb-storage sperren?" n && blacklist_mod "$m"
  done
  for m in firewire-ohci firewire-sbp2; do
    modinfo "$m" >/dev/null 2>&1 || continue
    mod_in_use "$m" && warn "STRG-1846: $m in Benutzung!"
    ask "$m sperren (STRG-1846, sicher falls kein FireWire)?" y && blacklist_mod "$m"
  done
  for m in dccp sctp rds tipc; do
    modinfo "$m" >/dev/null 2>&1 || { info "NETW-3200: $m nicht vorhanden"; continue; }
    if mod_in_use "$m" || ss -a 2>/dev/null | grep -qi "$m"; then
      warn "NETW-3200: $m ist AKTIV in Benutzung, wird übersprungen."
      continue
    fi
    ask "Protokoll $m sperren (aktuell ungenutzt)?" y && blacklist_mod "$m"
  done
}

# ------------------------------------------------------------------------------
#  MODUL 8: DNS & Firewall-Analyse (NAME-4028, FIRE-4513)
# ------------------------------------------------------------------------------
mod_dns_fw() {
  head_ "DNS & Firewall (NAME-4028, FIRE-4513)"
  info "NAME-4028: hostname -d = '$(hostname -d 2>/dev/null)'; hostname -f = '$(hostname -f 2>/dev/null)'"
  [[ -z "$(hostname -d 2>/dev/null)" ]] && warn "Kein DNS-Domainname. Ggf. FQDN in /etc/hosts und /etc/hostname prüfen."
  if command -v iptables >/dev/null 2>&1; then
    info "FIRE-4513: iptables-Regeln mit 0 Paketen (evtl. ungenutzt, nur Analyse):"
    iptables -L -n -v -x 2>/dev/null | awk '$1==0 && $2==0 && $1 ~ /^[0-9]+$/ {print "        "$0}' | head -20
  else
    info "iptables nicht installiert"
  fi
}

# ------------------------------------------------------------------------------
#  MODUL 9: Apache-Hardening (HTTP-6640, HTTP-6643)
# ------------------------------------------------------------------------------
mod_apache() {
  head_ "Apache (HTTP-6640, HTTP-6643)"
  if ! is_installed apache2; then
    info "Apache nicht installiert, übersprungen"
    return 0
  fi
  pkg_item HTTP-6640 "mod_evasive (DoS/Brute-Force-Schutz)" libapache2-mod-evasive n \
    "Kann bei vielen legitimen Anfragen (z. B. hinter Proxy/CDN) Clients blocken."
  pkg_item HTTP-6643 "ModSecurity (WAF)" libapache2-mod-security2 y \
    "Startet im Modus DetectionOnly (nur loggen, nicht blocken). Das ist sicher."
  if is_installed libapache2-mod-security2 && [[ ! -f /etc/modsecurity/modsecurity.conf ]] && \
     [[ -f /etc/modsecurity/modsecurity.conf-recommended ]]; then
    ask "modsecurity.conf aus Vorlage erstellen (DetectionOnly)?" y && \
      run cp /etc/modsecurity/modsecurity.conf-recommended /etc/modsecurity/modsecurity.conf
  fi
  (( DRY )) || { apache2ctl configtest 2>&1 | tail -1; }
  info "Danach: systemctl reload apache2 (erst nach OK vom configtest)."
}

# ------------------------------------------------------------------------------
#  MODUL 10: SSH-Hardening (SSH-7408)
# ------------------------------------------------------------------------------
mod_ssh() {
  head_ "SSH-Hardening (SSH-7408)"
  local SSHD_MAIN="/etc/ssh/sshd_config"
  local DROP="/etc/ssh/sshd_config.d/00-lynis-hardening.conf"
  if [[ ! -f "$SSHD_MAIN" ]] || ! command -v sshd >/dev/null 2>&1; then
    info "Kein sshd installiert, übersprungen"
    return 0
  fi
  if ! grep -Eq '^\s*Include\s+/etc/ssh/sshd_config.d/\*\.conf' "$SSHD_MAIN"; then
    warn "Keine Include-Zeile für sshd_config.d vorhanden, übersprungen (kein sicherer Drop-in möglich)."
    return 0
  fi

  eff() { sshd -T 2>/dev/null | grep -i "^$1 " | awk '{print $2}'; }
  info "Aktuell: logLevel=$(eff loglevel) maxauthtries=$(eff maxauthtries) clientalivecountmax=$(eff clientalivecountmax) tcpkeepalive=$(eff tcpkeepalive) maxsessions=$(eff maxsessions) allowtcpforwarding=$(eff allowtcpforwarding) port=$(eff port)"

  local -a OPTS=()
  if ask "Sichere Gruppe: LogLevel VERBOSE, MaxAuthTries 3, ClientAliveCountMax 2, TCPKeepAlive no?" y; then
    OPTS+=("LogLevel VERBOSE" "MaxAuthTries 3" "ClientAliveCountMax 2" "TCPKeepAlive no")
    warn "MaxAuthTries 3: Bei vielen Keys im ssh-agent ggf. 'IdentitiesOnly yes' beim Client nutzen."
  fi
  ask "MaxSessions 2 (kann Multiplexing/Ansible stören)?" n && OPTS+=("MaxSessions 2")
  ask "AllowTcpForwarding no (bricht SSH-Tunnel/Port-Forwards/ProxyJump)?" n && OPTS+=("AllowTcpForwarding no")
  info "Port-Änderung wird bewusst nicht automatisiert (Firewall/Aussperr-Risiko)."

  if (( ${#OPTS[@]} > 0 )); then
    printf '%s\n' "${OPTS[@]}" | write_file "$DROP"
    if (( ! DRY )); then
      if sshd -t 2>/tmp/sshd_err; then
        ok "sshd -t erfolgreich"
        if ask "SSH jetzt neu laden (bestehende Sitzungen bleiben bestehen)?" y; then
          systemctl reload ssh 2>/dev/null || systemctl reload sshd
          warn "WICHTIG: Teste einen NEUEN SSH-Login, bevor du diese Sitzung schließt!"
        fi
      else
        bad "sshd -t fehlgeschlagen, Rollback: $(cat /tmp/sshd_err)"
        rm -f "$DROP"
      fi
    fi
  fi
}

# ------------------------------------------------------------------------------
#  MODUL 11: PHP (PHP-2376)
# ------------------------------------------------------------------------------
mod_php() {
  head_ "PHP (PHP-2376)"
  local -a PHPDIRS=(/etc/php/*/apache2/conf.d /etc/php/*/fpm/conf.d)
  if (( ${#PHPDIRS[@]} == 0 )); then
    info "Keine Web-PHP-Konfiguration gefunden, übersprungen"
    return 0
  fi
  warn "allow_url_fopen=Off kann Apps brechen (Updater, Composer-Web, manche CMS-Plugins). CLI bleibt unberührt."
  if ask "allow_url_fopen=Off für apache2/fpm setzen?" n; then
    local d
    for d in "${PHPDIRS[@]}"; do
      echo "allow_url_fopen = Off" | write_file "$d/99-hardening-urlfopen.ini"
    done
    info "Danach PHP-FPM bzw. Apache neu laden."
  fi
}

# ------------------------------------------------------------------------------
#  MODUL 12: Logging, Banner & Accounting (LOGG-2154, BANN-*, ACCT-*)
# ------------------------------------------------------------------------------
mod_logging_banner_acct() {
  head_ "Logging, Banner & Accounting (LOGG-2154, BANN-*, ACCT-*)"
  warn "LOGG-2154: Remote-Logging braucht deinen Ziel-Host. Beispiel: '*.* @@loghost:514' in /etc/rsyslog.d/."
  local BANNER=$'*** Zugriff nur für autorisierte Benutzer. ***\nAlle Aktivitäten können protokolliert werden. Unbefugter Zugriff ist untersagt\nund kann rechtlich verfolgt werden.\nAuthorized use only. Activity may be monitored and reported.\n'
  local f
  for f in /etc/issue /etc/issue.net; do
    if grep -qiE 'unbefugt|unauthori|authorized' "$f" 2>/dev/null; then
      ok "Banner in $f vorhanden"
    else
      bad "Kein Banner in $f"
      if ask "Banner zu $f hinzufügen?" y; then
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

  pkg_item ACCT-9622 "Process Accounting" acct y
  if is_installed sysstat; then
    if grep -q '^ENABLED="true"' /etc/default/sysstat 2>/dev/null; then
      ok "sysstat aktiv"
    else
      bad "ACCT-9626: sysstat installiert, aber nicht aktiviert"
      if ask "sysstat aktivieren?" y; then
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
  pkg_item ACCT-9628 "auditd" auditd y "auditd schreibt Logs. Bei kleinen Platten /var/log/audit beobachten."
}

# ------------------------------------------------------------------------------
#  MODUL 13: Lokale Zertifikate prüfen (CRYP-7902)
# ------------------------------------------------------------------------------
mod_certs() {
  head_ "Zertifikate prüfen (CRYP-7902)"
  info "Prüfe lokale Zertifikate auf Ablauf innerhalb von 30 Tagen (nur Analyse):"
  local FOUND=0 c
  while IFS= read -r c; do
    openssl x509 -in "$c" -noout >/dev/null 2>&1 || continue
    FOUND=1
    if openssl x509 -in "$c" -noout -checkend 2592000 >/dev/null 2>&1; then
      ok "$c (läuft ab: $(openssl x509 -in "$c" -noout -enddate | cut -d= -f2))"
    else
      bad "$c LÄUFT BALD AB oder ist abgelaufen: $(openssl x509 -in "$c" -noout -enddate | cut -d= -f2)"
    fi
  done < <(find /etc/letsencrypt/live /etc/ssl/local /etc/pki /etc/apache2 /etc/nginx /etc/ssl/certs -maxdepth 3 \( -name '*.pem' -o -name '*.crt' \) -type f 2>/dev/null | grep -v -E 'fullchain|chain\.pem|privkey')
  (( FOUND )) || info "Keine lokalen Zertifikate gefunden"
}

# ------------------------------------------------------------------------------
#  MODUL 14: Integrität & Malware (FINT-4350, HRDN-7230)
# ------------------------------------------------------------------------------
mod_integrity_malware() {
  head_ "Integrität & Malware (FINT-4350, HRDN-7230)"
  pkg_item FINT-4350 "AIDE (File-Integrity)" aide y \
    "Nur Installation. Datenbank-Initialisierung (aideinit) dauert lange, später manuell starten."
  if is_installed rkhunter || is_installed chkrootkit; then
    ok "HRDN-7230: Malware-Scanner vorhanden"
  else
    bad "HRDN-7230: Kein Malware-Scanner"
    ask "rkhunter installieren?" y && pkg_install rkhunter
  fi
}

# ------------------------------------------------------------------------------
#  MODUL 15: Dateirechte & Sysctl-Hinweise (FILE-7524, KRNL-6000)
# ------------------------------------------------------------------------------
mod_manual_hints() {
  head_ "Dateirechte & Sysctl-Analyse (FILE-7524, KRNL-6000)"
  info "FILE-7524: grep -i 'permission' /var/log/lynis.log"
  info "KRNL-6000: grep -i 'sysctl' /var/log/lynis.log | grep -i 'different'"
  info "Weitere Abweichungen bitte manuell anhand des Lynis-Logs prüfen."
}

# ------------------------------------------------------------------------------
#  MODUL 16: Compiler einschränken (HRDN-7222)
# ------------------------------------------------------------------------------
mod_compiler() {
  head_ "Compiler (HRDN-7222)"
  warn "Beschränkt gcc/g++/cc/c++/as auf root. Bricht Builds für normale Nutzer (pip/npm nativ, etc.)."
  if ask "Compiler-Rechte für 'others' entfernen?" n; then
    local c p
    for c in gcc g++ cc c++ as; do
      p="$(command -v "$c" 2>/dev/null)" || continue
      p="$(readlink -f "$p")"
      step "chmod o-rx $p"
      run chmod o-rx "$p"
    done
    info "Rückgängig: chmod o+rx <pfad>"
  fi
}

# ------------------------------------------------------------------------------
#  Modul-Registry & Menü (whiptail + Text-Fallback)
# ------------------------------------------------------------------------------
# Format: "KEY|TITEL|STANDARD(ON/OFF)|FUNKTION"
MODULES=(
  "packages|Basis-Pakete (libpam-tmpdir, debsums, ...)|ON|mod_packages"
  "unattended|Automatische Sicherheitsupdates|ON|mod_unattended"
  "sysctl5|Kernel-Hardening: Top 5 risikoarme Sysctl-Werte|ON|mod_sysctl_top5"
  "boot|Bootloader-Check & Systemd-Service-Analyse|ON|mod_boot_services"
  "auth|Passwort-Richtlinien, Stärke & Account-Analyse|ON|mod_auth"
  "fsswap|Dateisystem-Check & Swappiness|ON|mod_fs_swap"
  "kmods|Ungenutzte Kernel-Module sperren (USB/FireWire/Net)|OFF|mod_kernel_modules"
  "dnsfw|DNS- & Firewall-Analyse (iptables 0-Hit)|ON|mod_dns_fw"
  "apache|Apache-Hardening (mod_evasive / ModSecurity)|OFF|mod_apache"
  "ssh|SSH-Hardening (Drop-in mit sshd -t Test)|ON|mod_ssh"
  "php|PHP allow_url_fopen=Off (nur Web)|OFF|mod_php"
  "acct|Logging, Banner, acct, sysstat & auditd|ON|mod_logging_banner_acct"
  "certs|Lokale Zertifikate auf Ablauf prüfen|ON|mod_certs"
  "malware|Integrität & Malware (AIDE / rkhunter)|ON|mod_integrity_malware"
  "hints|Dateirechte & Sysctl-Analyse-Hinweise|ON|mod_manual_hints"
  "compiler|Compiler für 'others' sperren (gcc/g++)|OFF|mod_compiler"
)

select_modules() {
  local -a chosen=()
  if (( HAS_WHIPTAIL )); then
    local -a wt_items=()
    local entry key title def fn
    for entry in "${MODULES[@]}"; do
      IFS='|' read -r key title def fn <<< "$entry"
      wt_items+=("$key" "$title" "$def")
    done

    local raw
    raw=$(whiptail --title "Lynis-Hardening Modulauswahl" \
      --checklist "Wähle die gewünschten Module mit [Leertaste] aus.\nNavigieren mit [Pfeiltasten], bestätigen mit [Enter]." \
      22 78 13 \
      "${wt_items[@]}" \
      3>&1 1>&2 2>&3) || {
        warn "Auswahl abgebrochen. Keine Änderungen vorgenommen."
        exit 0
      }

    # Anführungszeichen entfernen
    eval "chosen=($raw)"
  else
    head_ "Modulauswahl (Text-Modus)"
    local entry key title def fn d
    for entry in "${MODULES[@]}"; do
      IFS='|' read -r key title def fn <<< "$entry"
      [[ "$def" == "ON" ]] && d="y" || d="n"
      if ask "[$key] $title" "$d"; then
        chosen+=("$key")
      fi
    done
  fi

  SELECTED_KEYS=("${chosen[@]}")
}

# ------------------------------------------------------------------------------
#  Hauptablauf
# ------------------------------------------------------------------------------
main() {
  banner
  declare -a SELECTED_KEYS=()
  select_modules

  if (( ${#SELECTED_KEYS[@]} == 0 )); then
    warn "Keine Module ausgewählt. Beendet."
    exit 0
  fi

  banner
  info "Ausgewählte Module (${#SELECTED_KEYS[@]}): ${BOLD}${SELECTED_KEYS[*]}${N}"
  hr

  local sel entry key title def fn
  for sel in "${SELECTED_KEYS[@]}"; do
    for entry in "${MODULES[@]}"; do
      IFS='|' read -r key title def fn <<< "$entry"
      if [[ "$key" == "$sel" ]]; then
        "$fn"
        break
      fi
    done
  done

  head_ "Fertig"
  ok "Backups: $BK"
  ok "Log:     $LOG"
  info "Empfohlen: 'lynis audit system' erneut ausführen und Ergebnis vergleichen."
  (( DRY )) && warn "Das war ein DRY-RUN – es wurde nichts am System verändert."
}

main
