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

TERM_COLS="$(tput cols 2>/dev/null || echo 120)"
TERM_LINES="$(tput lines 2>/dev/null || echo 36)"
(( TERM_COLS < 80 )) && TERM_COLS=80
(( TERM_LINES < 24 )) && TERM_LINES=24

HAS_WHIPTAIL=0
if (( USE_TUI )) && command -v whiptail >/dev/null 2>&1 && [[ -t 0 && -t 1 ]]; then
  HAS_WHIPTAIL=1
fi

# ------------------------------------------------------------------------------
#  Farben & UTF-8-sichere Ausgabe-Helfer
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

repeat_str() {
  local ch="$1" count="$2" out="" i
  (( count < 0 )) && count=0
  for (( i = 0; i < count; i++ )); do
    out+="$ch"
  done
  printf '%s' "$out"
}

hr()      { printf "${D}%s${N}\n" "$(repeat_str "─" "$TERM_COLS")"; }
info()    { printf "  ${B}[INFO]${N} %s\n" "$*"; }
ok()      { printf "  ${G}[ OK ]${N} %s\n" "$*"; }
warn()    { printf "  ${Y}[WARN]${N} %s\n" "$*"; }
bad()     { printf "  ${R}[FIX ]${N} %s\n" "$*"; }
step()    { printf "  ${C}▸${N} %s\n" "$*"; }
upside()  { printf "     ${G}▲ Upside:${N}   %s\n" "$*"; }
downside(){ printf "     ${Y}▼ Downside:${N} %s\n" "$*"; }

head_() {
  local pad=$(( TERM_COLS - ${#1} - 6 ))
  (( pad < 4 )) && pad=4
  printf "\n${BOLD}${B}━━ %s %s${N}\n" "$*" "$(repeat_str "━" "$pad")"
}

grp_() {
  local pad=$(( TERM_COLS - ${#1} - 13 ))
  (( pad < 4 )) && pad=4
  printf "\n${BOLD}${M}╭─ GRUPPE: %s %s${N}\n" "$*" "$(repeat_str "─" "$pad")"
}

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

banner() {
  clear 2>/dev/null || true
  printf "${BOLD}${C}"
  hr
  printf "  LYNIS-HARDENING  •  MODULAR, ZUSTANDSBASIERT & INTERAKTIV  •  DEBIAN/UBUNTU\n"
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

write_file() {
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
  local id="$1" desc="$2" pkg="$3" def="${4:-n}" note="${5:-}"
  if is_installed "$pkg"; then
    return 0
  fi
  bad "$id: $desc — Paket '$pkg' fehlt"
  [[ -n "$note" ]] && warn "$note"
  ask "$pkg jetzt installieren?" "$def" && pkg_install "$pkg"
}

set_kv() {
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
#  Top-5 risikoarme High-Impact sysctl-Werte mit Upsides & Downsides
#  Format: "key|expected|kurzinfo|upside|downside"
# ------------------------------------------------------------------------------
SYSCTL_TOP5=(
  "kernel.kptr_restrict|2|Versteckt Kernel-Adressen (auch vor root)|Erschwert Exploits, die Kernel-Speicherlayouts auslesen, deutlich.|Kernel-Profiling/Tracing-Tools (z. B. perf/SystemTap/manche Debug-Skripte) zeigen statt Adressen ggf. nur Nullen oder eingeschränkte Infos."
  "dev.tty.ldisc_autoload|0|Blockt Auto-Load von TTY-Line-Disciplines|Verhindert das automatische Nachladen potenziell anfälliger TTY-Module durch unprivilegierte Prozesse.|Exotische serielle/TTY-Treiber oder spezielle Line-Disciplines werden nicht automatisch nachgeladen (lässt sich bei Bedarf gezielt laden)."
  "net.core.bpf_jit_harden|2|Härtet den eBPF-JIT-Compiler (Constant Blinding)|Schützt den eBPF-JIT vor bestimmten Exploit-Techniken bei in der Regel minimalem Overhead.|Minimaler CPU-/JIT-Overhead bei eBPF-Programmen; extrem seltene oder ältere eBPF-Workloads könnten strengere JIT-Prüfungen spüren."
  "fs.protected_fifos|2|Schützt FIFOs in geteilten Ordnern (/tmp)|Verhindert Spoofing und Race-Conditions bei Named Pipes in gemeinsam genutzten Verzeichnissen (z. B. /tmp).|Alte oder unsauber gebaute Skripte, die bewusst über fremde oder nicht-eigene FIFOs in /tmp kommunizieren wollen, schlagen fehl."
  "net.ipv4.conf.all.send_redirects|0|Deaktiviert das Senden von ICMP-Redirects|Verhindert unerwünschte Routing-Hinweise im Netzwerk und reduziert unnötige ICMP-Ausgaben.|Falls das System doch als Router/Gateway für andere Hosts fungiert, erhalten Clients keine ICMP-Redirects mehr von diesem Host."
)

# ------------------------------------------------------------------------------
#  Zustands-Checks (0 = offen, 1 = bereits erledigt)
# ------------------------------------------------------------------------------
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
  local entry key exp short_d up down cur
  for entry in "${SYSCTL_TOP5[@]}"; do
    IFS='|' read -r key exp short_d up down <<< "$entry"
    cur="$(sysctl -n "$key" 2>/dev/null || echo "N/A")"
    if [[ "$cur" != "N/A" && "$cur" != "$exp" ]]; then
      return 0
    fi
  done
  return 1
}

check_pending_boot_services() {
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
  [[ -r /etc/shadow ]] && return 0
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
  local c p perms
  for c in gcc g++ cc c++ as; do
    p="$(command -v "$c" 2>/dev/null)" || continue
    p="$(readlink -f "$p")"
    if [[ -x "$p" && -O "$p" ]]; then
      perms="$(stat -c '%a' "$p" 2>/dev/null || echo "0755")"
      if (( (10#${perms: -1} & 5) != 0 )); then
        return 0
      fi
    fi
  done
  return 1
}

# ------------------------------------------------------------------------------
#  MODUL-FUNKTIONEN
# ------------------------------------------------------------------------------
mod_packages() {
  head_ "Basis-Pakete (DEB-0280, DEB-0811, PKGS-7370, PKGS-7394, DEB-0810)"
  pkg_item DEB-0280  "PAM-Tmpdir (privates \$TMP/\$TMPDIR pro Nutzer)" libpam-tmpdir     n
  pkg_item DEB-0811  "apt-listchanges (NEWS/Changelogs vor Upgrade)" apt-listchanges   n
  pkg_item PKGS-7370 "debsums (Paket-Integritätsprüfung)"          debsums           n
  pkg_item PKGS-7394 "apt-show-versions (Paketstände)"            apt-show-versions n
  pkg_item DEB-0810  "apt-listbugs (Bug-Warnungen vor Install)"    apt-listbugs      n \
    "Kann nicht-interaktive Automatisierung/Skripte durch Rückfragen blockieren."
}

mod_unattended() {
  head_ "Automatische Sicherheitsupdates (PKGS-7420)"
  if is_installed unattended-upgrades && grep -qs 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades; then
    ok "unattended-upgrades ist bereits aktiv"
  else
    bad "Automatische Sicherheitsupdates noch nicht vollständig aktiv"
    upside "Sicherheitslücken werden zeitnah automatisch geschlossen (nur Standard-Sicherheitsquellen)."
    downside "Kein automatischer Reboot; bei Kernel-/Lib-Updates greifen manche Fixes erst nach Neustart oder Service-Restart."
    if ask "unattended-upgrades installieren und aktivieren?" y; then
      pkg_install unattended-upgrades
      printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' \
        | write_file /etc/apt/apt.conf.d/20auto-upgrades
    fi
  fi
}

mod_sysctl_top5() {
  head_ "Kernel-Sysctl: Einzelauswahl in der TUI + Upsides/Downsides in der Shell"
  local sysctl_file="/etc/sysctl.d/99-lynis-kernel-hardening.conf"
  local -a pending_entries=()
  local -a wt_items=()
  local -a chosen_keys=()
  local entry key exp short_d up down cur label

  for entry in "${SYSCTL_TOP5[@]}"; do
    IFS='|' read -r key exp short_d up down <<< "$entry"
    cur="$(sysctl -n "$key" 2>/dev/null || echo "N/A")"
    if [[ "$cur" == "N/A" ]]; then
      info "$key auf diesem Kernel nicht vorhanden (übersprungen)"
    elif [[ "$cur" == "$exp" ]]; then
      ok "$key = $cur (bereits auf Zielwert $exp)"
    else
      pending_entries+=("$entry|$cur")
    fi
  done

  if (( ${#pending_entries[@]} == 0 )); then
    ok "Alle 5 Kernel-Sysctl-Werte sind bereits auf ihren Zielwerten."
    return 0
  fi

  if (( HAS_WHIPTAIL )); then
    local wt_h wt_w wt_list_h desc_w
    wt_h=$(( TERM_LINES - 4 ))
    wt_w=$(( TERM_COLS - 4 ))
    (( wt_h < 15 )) && wt_h=15
    (( wt_w < 84 )) && wt_w=84
    wt_list_h=$(( wt_h - 9 ))
    (( wt_list_h < 5 )) && wt_list_h=5
    desc_w=$(( wt_w - 36 ))
    (( desc_w < 44 )) && desc_w=44

    for entry in "${pending_entries[@]}"; do
      IFS='|' read -r key exp short_d up down cur <<< "$entry"
      label="[ist=$cur -> soll=$exp] $short_d"
      if (( ${#label} > desc_w )); then
        label="${label:0:$((desc_w - 1))}…"
      fi
      wt_items+=("$key" "$label" "ON")
    done

    local raw
    raw=$(whiptail \
      --title "Kernel-Sysctl einzeln wählen" \
      --checklist "Wähle die Kernel-Parameter aus, die du gleich in der Shell mit Upsides & Downsides bestätigen willst:\n[Leertaste] = Umschalten  |  [Pfeiltasten] = Navigieren  |  [Enter] = Weiter zur Shell-Prüfung" \
      "$wt_h" "$wt_w" "$wt_list_h" \
      "${wt_items[@]}" \
      3>&1 1>&2 2>&3) || {
        warn "Kernel-Sysctl-Auswahl abgebrochen — keine Sysctl-Werte geändert."
        return 0
      }

    local tok
    for tok in $raw; do
      tok="${tok#\"}"
      tok="${tok%\"}"
      [[ -n "$tok" ]] && chosen_keys+=("$tok")
    done
  else
    for entry in "${pending_entries[@]}"; do
      IFS='|' read -r key exp short_d up down cur <<< "$entry"
      chosen_keys+=("$key")
    done
  fi

  if (( ${#chosen_keys[@]} == 0 )); then
    info "Keine Kernel-Sysctl-Werte in der TUI ausgewählt."
    return 0
  fi

  local -a lines=()
  local sel_k
  for sel_k in "${chosen_keys[@]}"; do
    for entry in "${pending_entries[@]}"; do
      IFS='|' read -r key exp short_d up down cur <<< "$entry"
      if [[ "$key" == "$sel_k" ]]; then
        printf "\n"
        bad "$key  (aktuell: ${BOLD}$cur${N}  ->  Ziel: ${BOLD}$exp${N})  •  $short_d"
        upside "$up"
        downside "$down"
        if ask "$key = $exp setzen?" y; then
          lines+=("$key = $exp")
        else
          info "$key übersprungen."
        fi
        break
      fi
    done
  done

  if (( ${#lines[@]} > 0 )); then
    {
      echo "# Generiert von lynis-fix.sh am $(date '+%F %T')"
      echo "# Bestätigte Kernel-Sysctl-Werte"
      printf '%s\n' "${lines[@]}"
    } | write_file "$sysctl_file"

    local line
    for line in "${lines[@]}"; do
      key="$(awk '{print $1}' <<< "$line")"
      exp="$(awk '{print $3}' <<< "$line")"
      run sysctl -w "${key}=${exp}"
    done
    ok "Bestätigte Sysctl-Werte in $sysctl_file gespeichert und angewendet"
  else
    info "Keine Sysctl-Werte übernommen."
  fi
}

mod_boot_services() {
  head_ "Bootloader & Systemd-Service-Analyse (BOOT-5122, BOOT-5180, BOOT-5264)"
  if grep -qs '^password_pbkdf2' /etc/grub.d/* /boot/grub/grub.cfg 2>/dev/null; then
    ok "BOOT-5122: GRUB-Passwortschutz erkannt"
  else
    warn "BOOT-5122: Kein GRUB-Passwort. Bewusst keine Automatik (Aussperr-Risiko bei Cloud/VPS)."
  fi
  info "BOOT-5180: Default-Target: $(systemctl get-default 2>/dev/null || echo 'unbekannt')"
  info "BOOT-5264: Top-10 laufende Services nach Exposure-Score (nur Analyse):"
  systemctl list-units --type=service --state=running --no-legend 2>/dev/null \
    | awk '{print $1}' \
    | while read -r s; do
        printf '        %-6s  %s\n' \
          "$(systemd-analyze security "$s" --no-pager 2>/dev/null | tail -1 | grep -oE '[0-9]+\.[0-9]+' | head -1)" \
          "$s"
      done | sort -rn | head -10
}

mod_auth() {
  head_ "Auth & Konten — Feingranulare Auswahl (AUTH-9230, 9262, 9282, 9284, 9286)"
  local LD="/etc/login.defs"
  local max_d min_d enc_m rounds_min
  max_d="$(grep -E '^PASS_MAX_DAYS' "$LD" 2>/dev/null | awk '{print $2}')"
  min_d="$(grep -E '^PASS_MIN_DAYS' "$LD" 2>/dev/null | awk '{print $2}')"
  enc_m="$(grep -E '^ENCRYPT_METHOD' "$LD" 2>/dev/null | awk '{print $2}')"
  rounds_min="$(grep -E '^SHA_CRYPT_MIN_ROUNDS' "$LD" 2>/dev/null | awk '{print $2}')"

  info "Aktuell (/etc/login.defs): MAX=${max_d:-n/a}, MIN=${min_d:-n/a}, METHOD=${enc_m:-n/a}, ROUNDS_MIN=${rounds_min:-n/a}"

  if (( HAS_WHIPTAIL )); then
    local wt_h wt_w
    wt_h=$(( TERM_LINES - 6 ))
    wt_w=$(( TERM_COLS - 6 ))
    (( wt_h < 14 )) && wt_h=14
    (( wt_w < 78 )) && wt_w=78

    local s_login="OFF" s_pwq="OFF" s_exp="OFF" s_lock="OFF"
    [[ "$max_d" != "365" || "$min_d" != "1" ]] && s_login="ON"
    if ! is_installed libpam-passwdqc && ! is_installed libpam-pwquality; then
      s_pwq="ON"
    fi

    local raw
    raw=$(whiptail \
      --title "AUTH-Details genau wählen" \
      --checklist "Wähle gezielt aus, welche AUTH-Schritte ausgeführt werden sollen:\n[Leertaste] = Umschalten  |  [Enter] = Bestätigen" \
      "$wt_h" "$wt_w" 6 \
      "login_defs"  "login.defs: PASS_MAX_DAYS=365, PASS_MIN_DAYS=1, SHA_ROUNDS (nur neue Passwörter)" "$s_login" \
      "pwquality"   "PAM: libpam-pwquality installieren (prüft neue Passwörter auf Stärke)"          "$s_pwq" \
      "audit_exp"   "Analyse: Konten ohne Ablaufdatum (chage -l / /etc/shadow) anzeigen"            "$s_exp" \
      "audit_lock"  "Analyse: Speziell gesperrte Konten in /etc/shadow anzeigen"                   "$s_lock" \
      3>&1 1>&2 2>&3) || {
        warn "AUTH-Auswahl abgebrochen."
        return 0
      }

    local -a auth_sel=() tok
    for tok in $raw; do
      tok="${tok#\"}"
      tok="${tok%\"}"
      [[ -n "$tok" ]] && auth_sel+=("$tok")
    done

    local item
    for item in "${auth_sel[@]}"; do
      case "$item" in
        login_defs)
          upside "Stärkere Hash-Runden und klare Ablauf-/Mindestfristen für neu gesetzte Passwörter."
          downside "Kann bei automatisierten Provisioning-Skripten oder Service-Accounts auffallen, wenn Passwörter regelmäßig rotiert werden müssen."
          if ask "In $LD PASS_MAX_DAYS=365, PASS_MIN_DAYS=1, SHA_CRYPT_MIN/MAX_ROUNDS=65536/100000 setzen?" n; then
            backup "$LD"
            set_kv "$LD" PASS_MAX_DAYS 365
            set_kv "$LD" PASS_MIN_DAYS 1
            set_kv "$LD" SHA_CRYPT_MIN_ROUNDS 65536
            set_kv "$LD" SHA_CRYPT_MAX_ROUNDS 100000
          fi
          ;;
        pwquality)
          if is_installed libpam-passwdqc || is_installed libpam-pwquality; then
            ok "PAM-Passwortstärke-Modul ist bereits installiert"
          else
            upside "Verhindert schwache Passwörter bei künftigen Passwortänderungen."
            downside "Skripte oder Admins, die bewusst einfache Test-/Übergangspasswörter setzen wollen, werden abgewiesen."
            ask "libpam-pwquality installieren?" n && pkg_install libpam-pwquality
          fi
          ;;
        audit_exp)
          info "AUTH-9282: Konten mit Passwort ohne Ablaufdatum:"
          awk -F: '$2 ~ /^\$/ {print $1}' /etc/shadow | while read -r u; do
            chage -l "$u" 2>/dev/null | grep -q 'Account expires.*never' && printf "        - %s\n" "$u"
          done
          ;;
        audit_lock)
          info "AUTH-9284: Speziell gesperrte Konten in /etc/shadow:"
          awk -F: '$2 ~ /^[!*]/ && $2 != "*" && $2 != "!*" && $2 != "!" {print "        - "$1}' /etc/shadow
          ;;
      esac
    done
  else
    if ask "1) /etc/login.defs (PASS_MAX_DAYS=365, PASS_MIN_DAYS=1, SHA_ROUNDS) anpassen?" n; then
      backup "$LD"
      set_kv "$LD" PASS_MAX_DAYS 365
      set_kv "$LD" PASS_MIN_DAYS 1
      set_kv "$LD" SHA_CRYPT_MIN_ROUNDS 65536
      set_kv "$LD" SHA_CRYPT_MAX_ROUNDS 100000
    fi
    if ask "2) libpam-pwquality installieren?" n; then
      pkg_install libpam-pwquality
    fi
    if ask "3) Konten ohne Ablaufdatum (AUTH-9282) auflisten?" n; then
      awk -F: '$2 ~ /^\$/ {print $1}' /etc/shadow | while read -r u; do
        chage -l "$u" 2>/dev/null | grep -q 'Account expires.*never' && printf "        - %s\n" "$u"
      done
    fi
    if ask "4) Speziell gesperrte Konten (AUTH-9284) auflisten?" n; then
      awk -F: '$2 ~ /^[!*]/ && $2 != "*" && $2 != "!*" && $2 != "!" {print "        - "$1}' /etc/shadow
    fi
  fi
}

mod_fs_swap() {
  head_ "Dateisystem-Layout & Swappiness (FILE-6310, FILE-6394)"
  if findmnt -n /home >/dev/null 2>&1 && [[ "$(findmnt -n -o TARGET --target /home)" == "/home" ]]; then
    ok "FILE-6310: /home ist eigener Mountpoint"
  else
    warn "FILE-6310: /home liegt auf dem Root-FS (nur manuell durch Partitionierung änderbar)."
  fi

  local sw
  sw="$(sysctl -n vm.swappiness 2>/dev/null || echo "N/A")"
  if [[ "$sw" == "0" ]]; then
    bad "FILE-6394: vm.swappiness=0"
    upside "Verhindert extreme Auslagerungsverweigerung, die bei Speicherengpässen zu plötzlichen OOM-Kills führen kann."
    downside "Der Kernel kann bei Speicherdruck früher anonymen Speicher auslagern, was einzelne Latenzspitzen verursachen kann."
    if ask "vm.swappiness=1 persistent in /etc/sysctl.d/99-swappiness.conf setzen?" n; then
      echo "vm.swappiness = 1" | write_file /etc/sysctl.d/99-swappiness.conf
      run sysctl -w vm.swappiness=1
    fi
  else
    ok "FILE-6394: vm.swappiness=$sw"
  fi
}

mod_kernel_modules() {
  head_ "Kernel-Module sperren (USB-1000, STRG-1846, NETW-3200)"
  local m
  for m in usb-storage firewire-ohci firewire-sbp2 dccp sctp rds tipc; do
    modinfo "$m" >/dev/null 2>&1 || continue
    [[ -f "/etc/modprobe.d/99-hardening-$m.conf" ]] && { ok "$m bereits gesperrt"; continue; }
    if mod_in_use "$m" || ss -a 2>/dev/null | grep -qi "$m"; then
      warn "$m ist aktiv in Benutzung — übersprungen."
      continue
    fi
    upside "Reduziert die Angriffsfläche durch ungenutzte Treiber/Protokolle im Kernel."
    downside "Falls später doch ein entsprechendes Gerät oder Protokoll genutzt wird, schlägt das automatische Laden fehl."
    ask "Modul '$m' in /etc/modprobe.d sperren?" n && blacklist_mod "$m"
  done
}

mod_dns_fw() {
  head_ "DNS-Domain & Firewall-Analyse (NAME-4028, FIRE-4513)"
  info "hostname -d = '$(hostname -d 2>/dev/null || true)'  |  hostname -f = '$(hostname -f 2>/dev/null || true)'"
  if command -v iptables >/dev/null 2>&1; then
    info "iptables-Regeln mit 0 Paketen (erste 25):"
    iptables -L -n -v -x 2>/dev/null | awk '$1==0 && $2==0 && $1 ~ /^[0-9]+$/ {print "        "$0}' | head -25
  fi
}

mod_apache() {
  head_ "Apache Webserver-Hardening (HTTP-6640, HTTP-6643)"
  if ! is_installed apache2; then
    info "Apache2 nicht installiert."
    return 0
  fi
  pkg_item HTTP-6640 "mod_evasive" libapache2-mod-evasive n \
    "Kann hinter Proxies/NAT/CDN legitime Clients sperren."
  pkg_item HTTP-6643 "ModSecurity (DetectionOnly)" libapache2-mod-security2 n
  (( DRY )) || { apache2ctl configtest 2>&1 | tail -n 3 | sed 's/^/        /'; }
}

mod_ssh() {
  head_ "SSH-Daemon Hardening (SSH-7408)"
  local SSHD_MAIN="/etc/ssh/sshd_config"
  local DROP="/etc/ssh/sshd_config.d/00-lynis-hardening.conf"
  if [[ ! -f "$SSHD_MAIN" ]] || ! command -v sshd >/dev/null 2>&1; then
    info "Kein sshd installiert."
    return 0
  fi
  if ! grep -Eq '^\s*Include\s+/etc/ssh/sshd_config.d/\*\.conf' "$SSHD_MAIN"; then
    warn "Kein 'Include /etc/ssh/sshd_config.d/*.conf' in $SSHD_MAIN gefunden."
    return 0
  fi

  local -a OPTS=()
  upside "Bessere Login-Protokollierung (VERBOSE), weniger Brute-Force-Versuche (MaxAuthTries 3) und sauberere Idle-Erkennung."
  downside "Wer viele SSH-Keys im Agent hat, kann ohne 'IdentitiesOnly yes' schneller an MaxAuthTries stoßen."
  if ask "99-%-sichere SSH-Basis setzen: LogLevel VERBOSE, MaxAuthTries 3, ClientAliveCountMax 2, TCPKeepAlive no?" y; then
    OPTS+=("LogLevel VERBOSE" "MaxAuthTries 3" "ClientAliveCountMax 2" "TCPKeepAlive no")
  fi
  ask "MaxSessions 2 setzen (kann Multiplexing/Ansible stören)?" n && OPTS+=("MaxSessions 2")
  ask "AllowTcpForwarding no setzen (bricht SSH-Tunnel/Port-Forwards/ProxyJump)?" n && OPTS+=("AllowTcpForwarding no")

  if (( ${#OPTS[@]} > 0 )); then
    printf '%s\n' "${OPTS[@]}" | write_file "$DROP"
    if (( ! DRY )); then
      if sshd -t 2>/tmp/sshd_err; then
        ok "sshd -t erfolgreich"
        if ask "SSH-Dienst jetzt neu laden?" y; then
          systemctl reload ssh 2>/dev/null || systemctl reload sshd
          warn "Vor dem Schließen dieser Session unbedingt einen neuen SSH-Login testen!"
        fi
      else
        bad "sshd -t fehlgeschlagen — Rollback: $(cat /tmp/sshd_err)"
        rm -f "$DROP"
      fi
    fi
  fi
}

mod_php() {
  head_ "PHP-Hardening (PHP-2376)"
  local -a PHPDIRS=(/etc/php/*/apache2/conf.d /etc/php/*/fpm/conf.d)
  (( ${#PHPDIRS[@]} > 0 )) || { info "Keine Web-PHP-Konfiguration gefunden."; return 0; }
  warn "allow_url_fopen = Off kann Web-Updater/Plugins stören."
  if ask "allow_url_fopen = Off für Web/FPM setzen?" n; then
    local d
    for d in "${PHPDIRS[@]}"; do
      [[ -f "$d/99-hardening-urlfopen.ini" ]] && continue
      echo "allow_url_fopen = Off" | write_file "$d/99-hardening-urlfopen.ini"
    done
  fi
}

mod_logging_banner_acct() {
  head_ "Logging & Accounting (LOGG-2154, ACCT-*)"
  info "LOGG-2154: Remote-Logging bei Bedarf in /etc/rsyslog.d/ konfigurieren."
  pkg_item ACCT-9622 "Process Accounting (acct)" acct y
  if is_installed sysstat; then
    if grep -q '^ENABLED="true"' /etc/default/sysstat 2>/dev/null; then
      ok "ACCT-9626: sysstat bereits aktiv"
    elif ask "ACCT-9626: sysstat aktivieren?" y; then
      backup /etc/default/sysstat
      run sed -i 's/^ENABLED=.*/ENABLED="true"/' /etc/default/sysstat
      run systemctl enable --now sysstat
    fi
  elif ask "ACCT-9626: sysstat installieren und aktivieren?" y; then
    pkg_install sysstat
    (( DRY )) || { sed -i 's/^ENABLED=.*/ENABLED="true"/' /etc/default/sysstat; systemctl enable --now sysstat; }
  fi
  pkg_item ACCT-9628 "Linux Audit Daemon (auditd)" auditd y
}

mod_certs() {
  head_ "Lokale Zertifikate prüfen (CRYP-7902)"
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
  head_ "Integrität & Malware-Scanner (FINT-4350, HRDN-7230)"
  pkg_item FINT-4350 "AIDE (File Integrity)" aide y "Initialisierung ('aideinit') erfolgt separat."
  if is_installed rkhunter || is_installed chkrootkit; then
    ok "HRDN-7230: Malware-/Rootkit-Scanner vorhanden"
  else
    ask "HRDN-7230: rkhunter installieren?" y && pkg_install rkhunter
  fi
}

mod_manual_hints() {
  head_ "Manuelle Lynis-Auswertung (FILE-7524, KRNL-6000)"
  info "FILE-7524:  grep -i 'permission' /var/log/lynis.log"
  info "KRNL-6000:  grep -i 'sysctl' /var/log/lynis.log | grep -i 'different'"
  if [[ -f /var/log/lynis.log ]]; then
    grep -i 'sysctl' /var/log/lynis.log 2>/dev/null | grep -iE 'different|found' | tail -n 10 | sed 's/^/        /'
  fi
}

mod_compiler() {
  head_ "Compiler-Zugriff einschränken (HRDN-7222)"
  warn "Entfernt Rechte für 'others' auf Compiler/Assembler — kann Nutzer-Builds blockieren."
  if ask "Compiler-Rechte für 'others' (chmod o-rx) einschränken?" n; then
    local c p
    for c in gcc g++ cc c++ as; do
      p="$(command -v "$c" 2>/dev/null)" || continue
      p="$(readlink -f "$p")"
      step "chmod o-rx $p"
      run chmod o-rx "$p"
    done
  fi
}

# ------------------------------------------------------------------------------
#  Gruppierte Modul-Registry
#  Format: "KEY|GRUPPE|TITEL|BESCHREIBUNG|DEFAULT_IF_PENDING(ON/OFF)|CHECK_FN|RUN_FN"
# ------------------------------------------------------------------------------
MODULES=(
  "unattended|1. SYSTEM & UPDATES|Automatische Sicherheitsupdates (PKGS-7420)|Nur Sicherheitsupdates ohne automatischen Reboot|ON|check_pending_unattended|mod_unattended"
  "packages|1. SYSTEM & UPDATES|Optionale Basis-Pakete (DEB/PKGS)|libpam-tmpdir, apt-listchanges, debsums, apt-show-versions, apt-listbugs|OFF|check_pending_packages|mod_packages"
  "fsswap|1. SYSTEM & UPDATES|Dateisystem & Swappiness (FILE-6310/6394)|Prüft /home-Mount und vm.swappiness|OFF|check_pending_fs_swap|mod_fs_swap"

  "sysctl5|2. KERNEL & HÄRTUNG|Kernel-Sysctl (TUI-Wahl + Shell Upside/Downside)|Wählt Werte in TUI vor und zeigt in der Shell Upsides & Downsides vor Bestätigung|ON|check_pending_sysctl_top5|mod_sysctl_top5"
  "kmods|2. KERNEL & HÄRTUNG|Kernel-Module sperren|Blacklisten von Storage-, FireWire- oder Netzwerkprotokoll-Modulen|OFF|check_pending_kernel_modules|mod_kernel_modules"
  "boot|2. KERNEL & HÄRTUNG|Bootloader & Systemd-Analyse (BOOT-*)|GRUB-Status und Systemd-Security-Scores (nur Analyse)|OFF|check_pending_boot_services|mod_boot_services"

  "ssh|3. ZUGRIFF & AUTH|SSH-Basis-Hardening (SSH-7408)|LogLevel VERBOSE, MaxAuthTries 3, ClientAliveCountMax 2, TCPKeepAlive no mit sshd -t|ON|check_pending_ssh|mod_ssh"
  "auth|3. ZUGRIFF & AUTH|Auth & Konten fein wählen (AUTH-*)|Einzelauswahl für login.defs, pwquality und Konto-Analyse|OFF|check_pending_auth|mod_auth"
  "compiler|3. ZUGRIFF & AUTH|Compiler für 'others' sperren (HRDN-7222)|chmod o-rx auf gcc/g++/cc/c++/as|OFF|check_pending_compiler|mod_compiler"

  "dnsfw|4. NETZWERK & WEB|DNS- & Firewall-Analyse (NAME/FIRE)|Domain/FQDN und iptables-Regeln mit 0 Treffern|OFF|check_pending_dns_fw|mod_dns_fw"
  "apache|4. NETZWERK & WEB|Apache-Hardening (HTTP-6640/6643)|mod_evasive und ModSecurity|OFF|check_pending_apache|mod_apache"
  "php|4. NETZWERK & WEB|PHP allow_url_fopen=Off (PHP-2376)|Setzt allow_url_fopen=Off für Apache/FPM|OFF|check_pending_php|mod_php"

  "acct|5. LOGGING & AUDIT|Accounting & Audit (ACCT-*)|acct, sysstat und auditd|ON|check_pending_logging_banner_acct|mod_logging_banner_acct"
  "certs|5. LOGGING & AUDIT|Lokale Zertifikate prüfen (CRYP-7902)|Prüft lokale Zertifikate auf Ablauf innerhalb von 30 Tagen|ON|check_pending_certs|mod_certs"
  "malware|5. LOGGING & AUDIT|Integrität & Malware-Scanner (FINT/HRDN)|AIDE und rkhunter/chkrootkit|ON|check_pending_integrity_malware|mod_integrity_malware"
  "hints|5. LOGGING & AUDIT|Manuelle Lynis-Log-Hinweise (FILE/KRNL)|Zeigt Suchbefehle und Auszüge aus /var/log/lynis.log|ON|check_pending_manual_hints|mod_manual_hints"
)

AVAILABLE_MODULES=()
collect_open_modules() {
  AVAILABLE_MODULES=()
  local entry key grp title desc def_pend chk_fn run_fn
  for entry in "${MODULES[@]}"; do
    IFS='|' read -r key grp title desc def_pend chk_fn run_fn <<< "$entry"
    if "$chk_fn"; then
      AVAILABLE_MODULES+=("$key|$grp|$title|$desc|$def_pend|$chk_fn|$run_fn")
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
    wt_h=$(( TERM_LINES - 4 ))
    wt_w=$(( TERM_COLS - 4 ))
    (( wt_h < 14 )) && wt_h=14
    (( wt_w < 78 )) && wt_w=78
    wt_list_h=$(( wt_h - 8 ))
    (( wt_list_h < 6 )) && wt_list_h=6
    desc_w=$(( wt_w - 28 ))
    (( desc_w < 40 )) && desc_w=40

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
      --checklist "Bereits erledigte Punkte sind ausgeblendet. Nur 99-%-server-sichere Punkte sind voraktiviert.\n[Leertaste] = Umschalten  |  [Pfeiltasten] = Navigieren  |  [Enter] = Starten" \
      "$wt_h" "$wt_w" "$wt_list_h" \
      "${wt_items[@]}" \
      3>&1 1>&2 2>&3) || {
        warn "Auswahl abgebrochen. Keine Änderungen vorgenommen."
        exit 0
      }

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

main() {
  banner
  step "Prüfe aktuellen Systemzustand und blende bereits erledigte Punkte aus..."
  collect_open_modules

  local total_mods="${#MODULES[@]}"
  local open_mods="${#AVAILABLE_MODULES[@]}"
  ok "Offene Module erkannt: ${BOLD}${open_mods}${N} von ${BOLD}${total_mods}${N} (${BOLD}$(( total_mods - open_mods ))${N} bereits erledigt/ausgeblendet)"

  if (( open_mods == 0 )); then
    hr
    ok "Alle geprüften Punkte sind bereits erfüllt."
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
  ok "Backups: $BK"
  ok "Log:     $LOG"
  info "Nächster Schritt: 'lynis audit system' erneut ausführen und Ergebnisse vergleichen."
  (( DRY )) && warn "DRY-RUN beendet — es wurden keine Systemänderungen vorgenommen."
}

main
