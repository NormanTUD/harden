#!/usr/bin/env bash
# ==============================================================================
#  harden.sh — übersichtliches, datengetriebenes Server-Hardening
#  Debian/Ubuntu • zustandsbasiert • gebündelte Paketinstallation • mit
#  Upsides/Downsides und Entscheidungshilfe für jeden Punkt.
#
#  Nutzung:
#    sudo bash harden.sh            # interaktiv (whiptail, falls vorhanden)
#    sudo bash harden.sh --dry-run  # Plan + Befehle zeigen, nichts ändern
#    sudo bash harden.sh --no-tui   # erzwungenes Textmenü
# ==============================================================================

set -u
shopt -s nullglob

DRY=0
USE_TUI=1
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    --no-tui)  USE_TUI=0 ;;
    -h|--help)
      sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unbekannte Option: $arg (erlaubt: --dry-run, --no-tui, --help)"
      exit 1
      ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "Bitte als root ausführen (sudo)."
  exit 1
fi
if ! command -v apt-get >/dev/null 2>&1; then
  echo "Dieses Skript ist nur für Debian/Ubuntu (apt) geeignet."
  exit 1
fi

BK="/var/backups/harden-$(date +%Y%m%d-%H%M%S)"
LOG="/var/log/harden.log"
SYSCTL_FILE="/etc/sysctl.d/99-zz-lynis-hardening.conf"
SSH_MAIN="/etc/ssh/sshd_config"
SSH_DROP="/etc/ssh/sshd_config.d/00-lynis-hardening.conf"
mkdir -p "$BK"
TMP_DIR="$(mktemp -d /tmp/harden.XXXXXX 2>/dev/null || echo "/tmp/harden-$$")"
mkdir -p "$TMP_DIR"
cleanup_tmp() { [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"; }
trap cleanup_tmp EXIT INT TERM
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
#  Farben & Ausgabe
# ------------------------------------------------------------------------------
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; B=$'\e[34m'
  C=$'\e[36m'; M=$'\e[35m'; D=$'\e[2m'; BOLD=$'\e[1m'; N=$'\e[0m'
else
  G=""; Y=""; R=""; B=""; C=""; M=""; D=""; BOLD=""; N=""
fi

repeat_str() {
  local ch="$1" count="$2" out="" i
  (( count < 0 )) && count=0
  for (( i = 0; i < count; i++ )); do out+="$ch"; done
  printf '%s' "$out"
}
hr()       { printf "${D}%s${N}\n" "$(repeat_str "─" "$TERM_COLS")"; }
head_()    { local pad=$(( TERM_COLS - ${#1} - 6 )); (( pad < 4 )) && pad=4; printf "\n${BOLD}${B}━━ %s %s${N}\n" "$*" "$(repeat_str "━" "$pad")"; }
grp_()     { local pad=$(( TERM_COLS - ${#1} - 13 )); (( pad < 4 )) && pad=4; printf "\n${BOLD}${M}╭─ GRUPPE: %s %s${N}\n" "$*" "$(repeat_str "─" "$pad")"; }
info()     { printf "  ${B}[INFO]${N} %s\n" "$*"; }
ok()       { printf "  ${G}[ OK ]${N} %s\n" "$*"; }
warn()     { printf "  ${Y}[WARN]${N} %s\n" "$*"; }
bad()      { printf "  ${R}[FIX ]${N} %s\n" "$*"; }
step()     { printf "  ${C}▸${N} %s\n" "$*"; }
upside()   { printf "     ${G}▲ Upside:${N}   %s\n" "$*"; }
downside() { printf "     ${Y}▼ Downside:${N} %s\n" "$*"; }
whenuse()  { printf "     ${C}✓ Nutzen:${N}    %s\n" "$*"; }
whennot()  { printf "     ${M}✗ Nicht:${N}    %s\n" "$*"; }
log()      { echo "$(date '+%F %T') $*" >> "$LOG"; }

wrap_field() {
  local label="$1" text="$2" color="$3" width=$(( TERM_COLS - 22 ))
  (( width < 36 )) && width=36
  local first=1 line
  while IFS= read -r line; do
    if (( first )); then
      printf "     ${color}%-9s${N} %s\n" "$label" "$line"
      first=0
    else
      printf "     %-9s %s\n" "" "$line"
    fi
  done < <(printf '%s\n' "$text" | fold -s -w "$width")
}

banner() {
  clear 2>/dev/null || true
  printf "${BOLD}${C}"
  hr
  printf "  HARDEN.SH  •  MODULAR  •  ZUSTANDSBASIERT  •  MIT ENTSCHEIDUNGSHILFE\n"
  hr
  printf "${N}"
  info "Backup:   ${BOLD}$BK${N}"
  info "Logfile:  ${BOLD}$LOG${N}"
  info "Terminal: ${BOLD}${TERM_COLS}x${TERM_LINES}${N}  |  UI: ${BOLD}$(( HAS_WHIPTAIL ? 1 : 0 ))${N} (1=whiptail, 0=Text)"
  (( DRY )) && warn "DRY-RUN aktiv: Es werden KEINE Dateien, Pakete oder Kernel-Parameter geändert."
  hr
}

# ------------------------------------------------------------------------------
#  Ausführungs-, Backup- und Schreibhelfer
# ------------------------------------------------------------------------------
run_cmd() {
  local cmd="$1"
  printf "     ${D}\$ %s${N}\n" "$cmd"
  log "CMD: $cmd"
  if (( DRY )); then return 0; fi
  bash -c "$cmd"
}

LAST_BACKUP=""
backup_file() {
  local f="$1" dest
  LAST_BACKUP=""
  [[ -e "$f" ]] || return 0
  (( DRY )) && return 0
  dest="$BK$f"
  if [[ ! -e "$dest" ]]; then
    mkdir -p "$BK$(dirname "$f")"
    cp -a "$f" "$dest"
    log "BACKUP: $f -> $dest"
  fi
  LAST_BACKUP="$dest"
}

write_block() {
  local f="$1" content="$2" mode="${3:-}"
  printf "     ${D}\$ cat > %s <<'EOF'${N}\n" "$f"
  local line
  while IFS= read -r line; do
    printf "       %s\n" "$line"
  done < <(printf '%s\n' "$content")
  printf "     ${D}EOF${N}\n"
  log "WRITE: $f"
  if (( DRY )); then return 0; fi
  backup_file "$f"
  mkdir -p "$(dirname "$f")"
  printf '%s\n' "$content" > "$f"
  [[ -n "$mode" ]] && chmod "$mode" "$f"
  return 0
}

apply_kv() {
  local f="$1" k="$2" v="$3"
  backup_file "$f"
  if [[ -f "$f" ]] && grep -Eq "^[[:space:]]*$k[[:space:]]" "$f"; then
    run_cmd "sed -i -E 's|^[[:space:]]*$k[[:space:]].*|$k $v|' $f"
  else
    run_cmd "printf '%s\\n' '$k $v' >> $f"
  fi
}

apply_assign() {
  local f="$1" k="$2" v="$3"
  backup_file "$f"
  if [[ -f "$f" ]] && grep -Eq "^[[:space:]]*$k[[:space:]]*=" "$f"; then
    run_cmd "sed -i -E 's|^[[:space:]]*$k[[:space:]]*=.*|$k = $v|' $f"
  else
    run_cmd "printf '%s\\n' '$k = $v' >> $f"
  fi
}

is_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

verify_item_pkgs() {
  local id="$1" p missing=0
  for p in ${M_PKGS[$id]}; do
    if is_installed "$p"; then
      ok "$p installiert"
    else
      bad "$p fehlt weiterhin"
      missing=1
    fi
  done
  return "$missing"
}

kv_has() {
  local f="$1" k="$2" v="$3"
  [[ -f "$f" ]] && awk -v k="$k" -v v="$v" '$1==k && $2==v {f=1} END{exit !f}' "$f"
}

conf_has_assign() {
  local f="$1" k="$2" v="$3"
  [[ -f "$f" ]] || return 1
  awk -v k="$k" -v v="$v" '
    /^[[:space:]]*#/ {next}
    {
      line=$0; sub(/#.*/,"",line)
      if (index(line,"=")>0) {
        split(line,a,"=")
        kk=a[1]; vv=a[2]
        gsub(/[[:space:]]/,"",kk); gsub(/[[:space:]]/,"",vv)
        if (tolower(kk)==tolower(k) && vv==v) found=1
      }
    }
    END { exit !found }' "$f"
}

# ------------------------------------------------------------------------------
#  Datenmodell: alle Prüfpunkte deklarativ an einer Stelle
# ------------------------------------------------------------------------------
declare -a ITEM_ORDER=()
declare -A M_GROUP M_TITLE M_LYNIS M_PKGS M_DEFAULT
declare -A M_UPSIDE M_DOWNSIDE M_WHEN M_WHENNOT M_CMD
declare -A STATE DETAIL PLAN_CMD

register_item() {
  local id="$1"
  ITEM_ORDER+=("$id")
  M_GROUP[$id]="$2"
  M_TITLE[$id]="$3"
  M_LYNIS[$id]="$4"
  M_PKGS[$id]="$5"
  M_DEFAULT[$id]="$6"
  M_UPSIDE[$id]="$7"
  M_DOWNSIDE[$id]="$8"
  M_WHEN[$id]="$9"
  M_WHENNOT[$id]="${10}"
  M_CMD[$id]="${11}"
}

init_items() {
  # ---------------------------- 1. SYSTEM & UPDATES ---------------------------
  register_item unattended_upgrades "1. SYSTEM & UPDATES" \
    "Automatische Sicherheitsupdates" "PKGS-7420, DEB-0811" \
    "unattended-upgrades" "ON" \
    "Sicherheitslücken in Paketen werden zeitnah automatisch geschlossen, ohne dass jedes Mal ein Admin eingreifen muss." \
    "Kein automatischer Reboot; Kernel-/Mikrocode-Fixes wirken teils erst nach Neustart. Updates können Dienste neu starten." \
    "Fast jeder langlebige Server mit stabiler Paketquelle." \
    "Streng getestete Produktionsumgebungen mit eigenem Staging-Prozess, Offline-Systeme oder sehr fragile Legacy-Software." \
    "apt-get install -y --no-install-recommends unattended-upgrades\ncat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'\nAPT::Periodic::Update-Package-Lists \"1\";\nAPT::Periodic::Unattended-Upgrade \"1\";\nEOF"

  register_item pkg_hygiene "1. SYSTEM & UPDATES" \
    "Hygiene-Pakete (gebündelt)" "DEB-0280, PKGS-7370, PKGS-7394, DEB-0811" \
    "libpam-tmpdir apt-listchanges debsums apt-show-versions" "OFF" \
    "Private TMP-Verzeichnisse pro Sitzung, Paket-Integritätsprüfung, Changelog-Ansicht und schnellere Versionsübersicht." \
    "apt-listchanges kann bei Upgrades interaktiv wirken; libpam-tmpdir greift erst in neuen Login-Sitzungen." \
    "Server mit interaktiver Administration und Wunsch nach besseren Diagnose- und Integritätsinfos." \
    "Vollautomatisierte CI-/Container-/Upgrade-Pipelines ohne TTY, in denen apt-listchanges hängen bleiben kann." \
    "apt-get install -y --no-install-recommends libpam-tmpdir apt-listchanges debsums apt-show-versions"

  register_item apt_listbugs "1. SYSTEM & UPDATES" \
    "apt-listbugs (Bug-Warnungen)" "DEB-0810" \
    "apt-listbugs" "OFF" \
    "Warnt vor bekannten RC-Bugs in Paketen, bevor ein Upgrade eingespielt wird." \
    "Kann bei nicht-interaktiven apt-Läufen durch Rückfragen blockieren oder Automatisierung stören." \
    "Manuell gepflegte Server mit geplanten Upgrades." \
    "Unattended-Upgrades/Automation oder Systeme mit eingeschränktem Netzwerkzugriff." \
    "apt-get install -y --no-install-recommends apt-listbugs"

  register_item vm_swappiness "1. SYSTEM & UPDATES" \
    "vm.swappiness (nur bei Wert 0 korrigieren)" "FILE-6394" \
    "" "ON" \
    "Bei vm.swappiness=0 verhindert der Wert 1, dass der Kernel bei Speicherdruck gar nicht auslagert und dadurch Prozesse per OOM tötet." \
    "Ein Wert >0 erlaubt früheres Auslagern von anonymem Speicher; bei langsamer Disk können Latenzspitzen entstehen." \
    "Server mit aktivem Swap, deren aktueller Wert 0 ist." \
    "Systeme ohne Swap oder Spezial-Workloads, die bewusst 0 gesetzt haben und ausreichend RAM besitzen." \
    "cat > /etc/sysctl.d/99-zz-swappiness.conf <<'EOF'\nvm.swappiness = 1\nEOF\nsysctl -p /etc/sysctl.d/99-zz-swappiness.conf"

  # ---------------------------- 2. KERNEL & HÄRTUNG ---------------------------
  register_item sysctl_kernel "2. KERNEL & HÄRTUNG" \
    "Kernel-Sysctl Basis (Speicher, eBPF, FS-Schutz)" "KRNL-6000, KERNEL-*" \
    "" "ON" \
    "Versteckt Kernel-Adressen, beschränkt dmesg, blockt Auto-Load von TTY-Line-Disciplines, härtet eBPF-JIT und schützt Symlinks, Hardlinks, FIFOs sowie regular Files in geteilten Verzeichnissen; ASLR bleibt aktiv." \
    "Kernel-Debugging/Tracing (perf, dmesg als Nicht-root, manche Diagnose-Tools) sieht weniger; eBPF erhält minimalen JIT-Overhead; unsaubere Skripte mit fremden FIFOs in /tmp können strenger scheitern." \
    "Nahezu alle Linux-Server." \
    "Kernel-Entwicklung/Debugging mit Bedarf an dmesg/perf oder sehr alte Kernel ohne diese Schlüssel (nicht vorhandene Schlüssel werden automatisch übersprungen)." \
    "siehe dynamische Befehlsliste nach dem Scan"

  register_item sysctl_network "2. KERNEL & HÄRTUNG" \
    "Kernel-Sysctl Netzwerk (Redirects, ICMP, SYN-Cookies)" "KRNL-6000" \
    "" "ON" \
    "Deaktiviert ICMP-Redirects und Source-Routing, ignoriert Broadcast-Pings und fehlerhafte ICMP-Antworten, aktiviert SYN-Cookies und RFC-1337-Schutz. ip_forward und rp_filter werden bewusst NICHT angefasst." \
    "Hosts, die als Router/Gateway auf ICMP-Redirects oder Source-Routing angewiesen sind, können sich anders verhalten; keine Änderung an asymmetrischem Routing." \
    "Normale Server, Web-/App-Hosts und VMs ohne Routing-Aufgabe." \
    "Router/Firewalls mit aktivem ip_forward und Spezialnetz, das auf ICMP-Redirects oder Source-Routing baut." \
    "siehe dynamische Befehlsliste nach dem Scan"

  register_item sysctl_martians "2. KERNEL & HÄRTUNG" \
    "Kernel-Sysctl: Martians loggen" "KRNL-6000" \
    "" "OFF" \
    "Loggt Pakete mit offensichtlich ungültigen/spoofed Quelladressen und hilft bei der Erkennung von Netzangriffen." \
    "Kann Logs bei fehlerhaft konfiguriertem Netz oder asymmetrischem Routing stark füllen." \
    "Server mit sauberem Netz und zentraler Log-Auswertung." \
    "Asymmetrisches Routing, Load-Balancer-Setups mit ungewöhnlichen Pfaden oder Systeme mit kleinem /var/log." \
    "siehe dynamische Befehlsliste nach dem Scan"

  register_item kmod_usb_storage "2. KERNEL & HÄRTUNG" \
    "USB-Massenspeicher-Module sperren" "USB-1000" \
    "" "OFF" \
    "Blockiert das automatische Laden von usb-storage/uas und reduziert die Angriffsfläche durch eingeschleuste USB-Datenträger." \
    "USB-Festplatten, USB-Sticks und USB-Backup-Medien funktionieren nicht mehr ohne manuelles Gegensteuern." \
    "Server, die nie USB-Datenträger benötigen." \
    "Workstations, Hypervisor mit USB-Passthrough, Server mit USB-Backup oder Systeme, die von USB booten." \
    "cat > /etc/modprobe.d/99-lynis-hardening-kmod_usb_storage.conf <<'EOF'\nblacklist usb-storage\ninstall usb-storage /bin/false\nblacklist uas\ninstall uas /bin/false\nEOF"

  register_item kmod_firewire "2. KERNEL & HÄRTUNG" \
    "FireWire-Module sperren" "USB-1000" \
    "" "OFF" \
    "Entfernt ungenutzte FireWire-Treiber aus der automatischen Ladung und verkleinert die Kernel-Angriffsfläche." \
    "FireWire-Geräte und FireWire-DMA funktionieren nicht mehr." \
    "Server ohne FireWire-Hardware." \
    "Systeme mit FireWire-Geräten, Audio-/Video-Workloads oder FireWire-Debugging." \
    "cat > /etc/modprobe.d/99-lynis-hardening-kmod_firewire.conf <<'EOF'\nblacklist firewire-ohci\ninstall firewire-ohci /bin/false\nblacklist firewire-sbp2\ninstall firewire-sbp2 /bin/false\nEOF"

  register_item kmod_rare_proto "2. KERNEL & HÄRTUNG" \
    "Seltene Netzwerkprotokoll-Module sperren (DCCP/SCTP/RDS/TIPC)" "NETW-3200" \
    "" "OFF" \
    "Blockiert selten benötigte Kernel-Protokolle und reduziert die Angriffsfläche durch ungenutzte Netzwerk-Stacks." \
    "Telekommunikations-/SIP-Anwendungen mit SCTP, RDS-Cluster oder TIPC-basierte Systeme funktionieren nicht mehr." \
    "Web-/App-/Datenbank-Server ohne Spezialprotokolle." \
    "Telecom-/SIP-Server (SCTP), Oracle/Cluster mit RDS oder TIPC-basierte verteilte Systeme." \
    "cat > /etc/modprobe.d/99-lynis-hardening-kmod_rare_proto.conf <<'EOF'\nblacklist dccp\ninstall dccp /bin/false\nblacklist sctp\ninstall sctp /bin/false\nblacklist rds\ninstall rds /bin/false\nblacklist tipc\ninstall tipc /bin/false\nEOF"

  register_item kmod_rare_fs "2. KERNEL & HÄRTUNG" \
    "Seltene Dateisystem-Module sperren" "FILE-*, KRNL-*" \
    "" "OFF" \
    "Blockiert alte/exotische Dateisystem-Treiber (cramfs, freevxfs, jffs2, hfs, hfsplus) gegen automatisches Laden." \
    "Das Mounten von HFS-/JFFS2-/cramfs-Abbildern oder entsprechenden Datenträgern schlägt fehl; SquashFS/UDF bleiben absichtlich erlaubt." \
    "Server, die nur ext4/xfs/btrfs nutzen." \
    "Systeme, die HFS-Datenträger, JFFS2-Images oder spezielle Embedded-Dateisysteme mounten müssen." \
    "cat > /etc/modprobe.d/99-lynis-hardening-kmod_rare_fs.conf <<'EOF'\nblacklist cramfs\ninstall cramfs /bin/false\nblacklist freevxfs\ninstall freevxfs /bin/false\nblacklist jffs2\ninstall jffs2 /bin/false\nblacklist hfs\ninstall hfs /bin/false\nblacklist hfsplus\ninstall hfsplus /bin/false\nEOF"

  register_item core_dumps "2. KERNEL & HÄRTUNG" \
    "Core-Dumps für Login-Sitzungen deaktivieren" "KRNL-*" \
    "" "ON" \
    "Verhindert, dass Absturz-Speicherabbilder (mit möglichen Passwörtern/Tokens) im Dateisystem landen." \
    "Crash-Dumps stehen für manuelle Fehlersuche interaktiver Programme nicht mehr zur Verfügung." \
    "Server, auf denen keine Crash-Analyse interaktiver Prozesse nötig ist." \
    "Entwicklungssysteme oder Server, auf denen reproduzierbare Crash-Dumps für Debugging gebraucht werden." \
    "cat > /etc/security/limits.d/99-hardening-core.conf <<'EOF'\n* soft core 0\n* hard core 0\nEOF"

  # ---------------------------- 3. ZUGRIFF & AUTH ----------------------------
  register_item ssh_baseline "3. ZUGRIFF & AUTH" \
    "SSH-Basis-Hardening (Logging, Timeouts, Auth-Limits)" "SSH-7408" \
    "" "ON" \
    "Bessere Login-Protokollierung, kürzere Grace-/Idle-Zeiten, weniger Auth-Versuche, keine leeren Passwörter/rhosts und TCPKeepAlive aus." \
    "Sehr langsame 2FA-/Netzwerk-Logins können in LoginGraceTime=60 laufen; Idle-Sessions trennen nach ca. 10 Minuten; Agent-Nutzer können bei MaxAuthTries=3 schneller anschlagen." \
    "Praktisch jeder SSH-Server." \
    "SSH-Sessions mit extrem langsamer Authentifizierung oder sehr vielen Agent-Keys ohne IdentitiesOnly; ggf. Werte anpassen." \
    "# /etc/ssh/sshd_config.d/00-lynis-hardening.conf:\nLogLevel VERBOSE\nMaxAuthTries 3\nLoginGraceTime 60\nClientAliveInterval 300\nClientAliveCountMax 2\nTCPKeepAlive no\nPermitEmptyPasswords no\nIgnoreRhosts yes\n# danach:\nsshd -t && systemctl reload ssh"

  register_item ssh_maxsessions "3. ZUGRIFF & AUTH" \
    "SSH MaxSessions begrenzen" "SSH-7408" \
    "" "OFF" \
    "Begrenzt gleichzeitige Multiplex-Sessions pro SSH-Verbindung und bremst Session-Vervielfachung aus." \
    "Ansible/ControlMaster/Tmux-Workflows mit vielen parallelen Sessions pro Verbindung können an das Limit stoßen." \
    "Server mit normaler interaktiver Nutzung und wenigen parallelen SSH-Sessions." \
    "Automatisierung mit SSH-Multiplexing oder Admins mit vielen gleichzeitigen Shells über eine Verbindung." \
    "# /etc/ssh/sshd_config.d/00-lynis-hardening.conf:\nMaxSessions 2\n# danach:\nsshd -t && systemctl reload ssh"

  register_item ssh_forwarding "3. ZUGRIFF & AUTH" \
    "SSH TCP-Forwarding deaktivieren" "SSH-7408" \
    "" "OFF" \
    "Verhindert, dass SSH-Verbindungen als Tunnel/Port-Forwarder (inkl. ProxyJump) missbraucht werden." \
    "SSH-Tunnel, Port-Forwards, VPN-over-SSH und ProxyJump funktionieren nicht mehr." \
    "Server, die ausschließlich als Login-/Deploy-Ziel dienen." \
    "Admins mit SSH-Tunneln, Jump-Hosts, Portweiterleitungen oder Datenbank-Zugriff über SSH-Forwarding." \
    "# /etc/ssh/sshd_config.d/00-lynis-hardening.conf:\nAllowTcpForwarding no\n# danach:\nsshd -t && systemctl reload ssh"

  register_item ssh_crypto "3. ZUGRIFF & AUTH" \
    "SSH moderne Krypto-Algorithmen" "SSH-7408" \
    "" "OFF" \
    "Entfernt schwache/veraltete Kex-, Cipher- und MAC-Verfahren und beschränkt SSH auf moderne Algorithmen." \
    "Sehr alte SSH-Clients oder Embedded-Geräte mit veraltetem OpenSSH können sich nicht mehr verbinden." \
    "Server mit aktuellen Clients (OpenSSH 7.4+ / moderne Distributionen)." \
    "Umgebungen mit alten Appliances, Legacy-Clients oder älteren OpenSSH-Versionen." \
    "# /etc/ssh/sshd_config.d/00-lynis-hardening.conf:\nKexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521,diffie-hellman-group-exchange-sha256,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512\nCiphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr\nMACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com,hmac-sha2-512,hmac-sha2-256\n# danach:\nsshd -t && systemctl reload ssh"

  register_item ssh_password_disable "3. ZUGRIFF & AUTH" \
    "SSH Passwort-Login deaktivieren" "SSH-7408" \
    "" "OFF" \
    "Eliminiert Passwort-Brute-Force über SSH; nur noch öffentlicher Schlüssel-Login möglich." \
    "Alle Nutzer ohne funktionierenden SSH-Key sowie Passwort-Fallback sind ausgesperrt. Vorher neuen Key-Login testen!" \
    "Wenn geprüfte SSH-Keys vorhanden sind und ein Konsolen-/Break-Glass-Zugang existiert." \
    "Wenn noch Passwort-Login genutzt wird, keine autorisierten Keys existieren oder kein Konsolenzugang verfügbar ist." \
    "# /etc/ssh/sshd_config.d/00-lynis-hardening.conf:\nPasswordAuthentication no\nKbdInteractiveAuthentication no  # bzw. ChallengeResponseAuthentication no\n# danach:\nsshd -t && systemctl reload ssh"

  register_item ssh_root_prohibit "3. ZUGRIFF & AUTH" \
    "SSH Root-Login nur mit Schlüssel" "SSH-7408" \
    "" "OFF" \
    "Erlaubt Root-Anmeldung nur noch per SSH-Key und blockiert Root-Passwort-Login über SSH." \
    "Ohne hinterlegten Root-Key ist direkter Root-Login über SSH nicht mehr möglich; Admin muss sich über regulären Nutzer + sudo anmelden." \
    "Server mit Root-SSH-Key oder sauberem sudo-Workflow." \
    "Systeme, bei denen Root ausschließlich per Passwort über SSH verwaltet wird oder kein Root-Key gepflegt ist." \
    "# /etc/ssh/sshd_config.d/00-lynis-hardening.conf:\nPermitRootLogin prohibit-password\n# danach:\nsshd -t && systemctl reload ssh"

  register_item ssh_banner "3. ZUGRIFF & AUTH" \
    "SSH-Login-Banner setzen" "BANN-7126, BANN-7136" \
    "" "OFF" \
    "Setzt einen rechtlichen Hinweis vor dem SSH-Login und erfüllt Compliance-/Audit-Anforderungen an Banner." \
    "Kein technischer Sicherheitsgewinn; Banner wird vor der Authentifizierung angezeigt und kann von Clients protokolliert werden." \
    "Externe oder regulierte Server mit Compliance-Vorgaben." \
    "Interne Systeme ohne Banner-Pflicht oder Umgebungen, die Banner-Ausgaben in Automatisierung störend finden." \
    "cat > /etc/issue.net <<'EOF'\nAuthorized use only. All activity may be logged and monitored.\nDisconnect now if you are not an authorized user.\nEOF\n# /etc/ssh/sshd_config.d/00-lynis-hardening.conf:\nBanner /etc/issue.net\n# danach:\nsshd -t && systemctl reload ssh"

  register_item auth_login_defs "3. ZUGRIFF & AUTH" \
    "Passwortrichtlinie in /etc/login.defs" "AUTH-9230, AUTH-9262" \
    "" "OFF" \
    "Setzt klare Ablauf-/Mindestfristen und höhere SHA-Crypt-Runden für künftig gesetzte Passwörter." \
    "Passwort-Ablauf kann Service-/Automatisierungs-Konten treffen; moderne NIST-Empfehlungen raten teilweise von erzwungener Rotation ab; wirkt nur bei neuen Passwörtern." \
    "Klassische Compliance-Umgebungen mit Passwort-Login und klarer Passwort-Policy." \
    "Key-only-SSH-Server, moderne NIST-Policy ohne Zwangsrotation, viele automatisierte Service-Accounts." \
    "# /etc/login.defs (aktive Zeilen werden ersetzt, fehlende ergänzt):\nPASS_MAX_DAYS 365\nPASS_MIN_DAYS 1\nPASS_WARN_AGE 7\nSHA_CRYPT_MIN_ROUNDS 65536\nSHA_CRYPT_MAX_ROUNDS 100000"

  register_item auth_pwquality "3. ZUGRIFF & AUTH" \
    "PAM-Passwortstärke (libpam-pwquality)" "AUTH-9262" \
    "libpam-pwquality" "OFF" \
    "Prüft neue Passwörter auf Mindeststärke und verhindert schwache/triviale Passwörter bei künftigen Änderungen." \
    "Bewusst einfache Test-/Übergangspasswörter werden abgewiesen; bestehende Passwörter bleiben unberührt." \
    "Systeme mit menschlichen Passwort-Logins." \
    "Reine Key-Authentifizierung, automatisierte Account-Provisionierung mit eigenen Regeln oder wenn keine Passwortänderungen gewünscht sind." \
    "apt-get install -y --no-install-recommends libpam-pwquality\n# /etc/security/pwquality.conf:\nminlen = 8\nDEBIAN_FRONTEND=noninteractive pam-auth-update --enable pwquality"

  register_item file_permissions "3. ZUGRIFF & AUTH" \
    "Rechte sensibler Systemdateien prüfen" "FILE-7524" \
    "" "ON" \
    "Stellt sicher, dass /etc/shadow, /etc/gshadow, deren Backups, /etc/sudoers und sudoers.d nicht für andere Nutzer lesbar/beschreibbar/ausführbar sind und root gehören." \
    "Nur Entfernen von Rechten für others; falls exotische Tools bewusst auf diese Dateien als Nicht-root zugreifen, würden sie scheitern (sehr selten)." \
    "Alle Server." \
    "Praktisch keine Ausnahme; betroffene Dateien müssen root gehören und dürfen nicht world-readable sein." \
    "chmod o-rwx /etc/shadow /etc/gshadow /etc/shadow- /etc/gshadow- /etc/sudoers /etc/sudoers.d/*\nchown root /etc/shadow /etc/gshadow /etc/shadow- /etc/gshadow- /etc/sudoers /etc/sudoers.d/*"

  register_item compiler_restrict "3. ZUGRIFF & AUTH" \
    "Compiler für andere Nutzer sperren" "HRDN-7222" \
    "" "OFF" \
    "Entfernt Lese-/Ausführrechte für others auf gcc/g++/cc/c++/as und erschwert das Nachkompilieren von Exploits." \
    "Normale Nutzer können ohne eigene Toolchain nicht mehr kompilieren; sudo/Root bzw. gezielte Gruppen bleiben möglich." \
    "Server, auf denen nur Dienste laufen und Nutzer nicht entwickeln/kompilieren." \
    "Entwicklungsserver, CI-Runner, Build-Hosts oder Systeme, auf denen Nutzer eigene Software bauen." \
    "chmod o-rx /usr/bin/gcc /usr/bin/g++ /usr/bin/cc /usr/bin/c++ /usr/bin/as  # jeweils aufgelöster realer Pfad"

  # ---------------------------- 4. NETZWERK & WEB ----------------------------
  register_item apache_evasive "4. NETZWERK & WEB" \
    "Apache mod_evasive (Rate-Limit)" "HTTP-6640" \
    "libapache2-mod-evasive" "OFF" \
    "Erkennt einfache Floods/Scanmuster und bremst wiederholte Zugriffe auf Apache aus." \
    "Hinter Proxies/NAT/CDN ohne korrekte Konfiguration können legitime Clients gesperrt werden; falsche Schwellen treffen Nutzer." \
    "Direkt erreichbarer Apache-Server mit klarer Client-IP." \
    "Reverse-Proxy/CDN-Setups (X-Forwarded-For beachten), hohe legitime Parallelzugriffe oder wenn WAF/Cloud-Schutz vorgelagert ist." \
    "a2enmod evasive\napache2ctl configtest && systemctl reload apache2"

  register_item apache_modsecurity "4. NETZWERK & WEB" \
    "Apache ModSecurity (DetectionOnly)" "HTTP-6643" \
    "libapache2-mod-security2" "OFF" \
    "Führt eine Web-Application-Firewall im Beobachtungsmodus ein und protokolliert verdächtige Requests ohne sofort zu blocken." \
    "Erhöht CPU-/Speicherlast und Logvolumen; DetectionOnly blockt noch nichts, bis Regeln/Modus später gezielt verschärft werden." \
    "Exponierte Apache-Webserver, die Angriffe zunächst sichtbar machen wollen." \
    "Sehr leistungsschwache Hosts, reine interne Testserver ohne Log-Auswertung oder Setups, die sofort blockieren statt beobachten wollen." \
    "cp -a /etc/modsecurity/modsecurity.conf-recommended /etc/modsecurity/modsecurity.conf\n# /etc/modsecurity/modsecurity.conf:\nSecRuleEngine DetectionOnly\na2enmod security2\napache2ctl configtest && systemctl reload apache2"

  register_item php_url_fopen "4. NETZWERK & WEB" \
    "PHP allow_url_fopen = Off" "PHP-2376" \
    "" "OFF" \
    "Verhindert, dass PHP beliebige Remote-URLs als Dateien öffnet; reduziert SSRF-/Remote-Include-Risiken." \
    "Manche Web-Updater, Plugins, Themes oder Anwendungen laden Dateien per URL und brechen." \
    "PHP-Anwendungen, die keine Remote-Includes/URL-Fetches über fopen benötigen (z. B. mit sauberem HTTP-Client)." \
    "WordPress-/Plugin-Auto-Updater oder Legacy-Anwendungen, die allow_url_fopen benötigen." \
    "cat > /etc/php/*/apache2/conf.d/99-hardening-urlfopen.ini <<'EOF'\nallow_url_fopen = Off\nEOF\ncat > /etc/php/*/fpm/conf.d/99-hardening-urlfopen.ini <<'EOF'\nallow_url_fopen = Off\nEOF"

  # ---------------------------- 5. LOGGING & AUDIT ----------------------------
  register_item acct "5. LOGGING & AUDIT" \
    "Process Accounting (acct)" "ACCT-9622" \
    "acct" "ON" \
    "Protokolliert ausgeführte Befehle und Ressourcenverbrauch pro Prozess; hilft bei Forensik und Incident-Analyse." \
    "Erzeugt laufend kleine Logdaten in /var/log/account; kann in sehr speicher-/I/O-knappen Umgebungen unerwünscht sein." \
    "Server mit Bedarf an Nachvollziehbarkeit von Befehlen." \
    "Datenschutzsensible Systeme mit klarer Vorgabe gegen Befehls-Logging oder extrem limitierte Embedded-Systeme." \
    "apt-get install -y --no-install-recommends acct\nsystemctl enable --now acct"

  register_item sysstat "5. LOGGING & AUDIT" \
    "sysstat (Performance-Historie)" "ACCT-9626" \
    "sysstat" "ON" \
    "Sammelt CPU-, Speicher-, I/O- und Netzwerk-Historie für Lastanalyse und Incident-Aufklärung." \
    "Schreibt regelmäßig Statistikdateien (geringe Plattenlast); ohne Retention-Aufräumen wächst /var/log/sysstat." \
    "Fast alle Server, insbesondere zur Performance- und Incident-Analyse." \
    "Systeme mit minimalem Schreibbudget (SD-Karte/embedded) oder ohne Diagnosebedarf." \
    "apt-get install -y --no-install-recommends sysstat\nsed -i -E 's|^[[:space:]]*#*[[:space:]]*ENABLED[[:space:]]*=.*|ENABLED=\"true\"|' /etc/default/sysstat\nsystemctl enable --now sysstat"

  register_item auditd "5. LOGGING & AUDIT" \
    "Linux Audit Daemon (auditd)" "ACCT-9628" \
    "auditd" "ON" \
    "Ermöglicht Kernel-Auditierung sicherheitsrelevanter Systemaufrufe und Dateizugriffe für Forensik/Compliance." \
    "Audit-Logs können stark wachsen und müssen rotiert/getunt werden; in Containern oder sehr alten/exotischen Kernen oft nicht sinnvoll nutzbar." \
    "Physische/VMs mit Compliance-, Forensik- oder Nachweispflichten." \
    "Minimal-Container, Systeme mit sehr kleinem Speicher/Logbudget oder ohne Regelnutzung." \
    "apt-get install -y --no-install-recommends auditd\nsystemctl enable --now auditd"

  register_item aide_install "5. LOGGING & AUDIT" \
    "AIDE installieren (Datei-Integrität)" "FINT-4350" \
    "aide" "ON" \
    "Stellt Werkzeuge bereit, um Dateiänderungen anhand einer signierten/gespeicherten Datenbank zu erkennen." \
    "Installation allein bringt noch keinen Schutz; die Initialdatenbank muss bewusst erstellt und regelmäßig geprüft werden." \
    "Server mit Integritäts-/Compliance-Anforderungen." \
    "Systeme, auf denen kein regelmäßiger AIDE-Lauf eingeplant wird (dann nur unnötiges Paket)." \
    "apt-get install -y --no-install-recommends aide"

  register_item aide_init "5. LOGGING & AUDIT" \
    "AIDE-Datenbank initialisieren" "FINT-4350" \
    "aide" "OFF" \
    "Erstellt die erste Referenzdatenbank für Datei-Integritätsprüfungen mit AIDE." \
    "Kann je nach Systemgröße mehrere Minuten CPU/I/O verbrauchen; muss nach großen Systemänderungen aktualisiert werden." \
    "Nach AIDE-Installation auf Servern mit Integritätsüberwachung." \
    "Sehr große Dateisysteme ohne Wartungsfenster, Low-Disk-Systeme oder wenn AIDE nicht regelmäßig genutzt wird." \
    "aide --init\nmv /var/lib/aide/aide.db.new /var/lib/aide/aide.db"

  register_item rkhunter "5. LOGGING & AUDIT" \
    "rkhunter (Rootkit-/Malware-Scanner)" "HRDN-7230" \
    "rkhunter" "ON" \
    "Bietet einen zusätzlichen Rootkit-/Malware-Check und ergänzt Datei-Integritätsprüfung." \
    "Kann bei Updates Fehlalarme melden und braucht gelegentliche Pflege (--propupd); Laufzeit/Netzwerkupdates können stören." \
    "Server mit zusätzlicher Malware-/Rootkit-Erkennung." \
    "Sehr ressourcenknappe Systeme oder Umgebungen, in denen Scanner nicht gewartet werden." \
    "apt-get install -y --no-install-recommends rkhunter"
}

# ------------------------------------------------------------------------------
#  Status-Helfer
# ------------------------------------------------------------------------------
set_pending() { STATE[$1]="pending"; DETAIL[$1]="$2"; }
set_done()    { STATE[$1]="done";    DETAIL[$1]="$2"; }
set_na()      { STATE[$1]="na";      DETAIL[$1]="$2"; }

# ------------------------------------------------------------------------------
#  Sysctl-Prüfung & Anwendung
# ------------------------------------------------------------------------------
SYSCTL_KERNEL=(
  "kernel.kptr_restrict=2"
  "kernel.dmesg_restrict=1"
  "dev.tty.ldisc_autoload=0"
  "net.core.bpf_jit_harden=2"
  "fs.protected_fifos=2"
  "fs.protected_regular=2"
  "fs.protected_symlinks=1"
  "fs.protected_hardlinks=1"
  "kernel.randomize_va_space=2"
  "fs.suid_dumpable=0"
)

SYSCTL_NETWORK=(
  "net.ipv4.conf.all.send_redirects=0"
  "net.ipv4.conf.default.send_redirects=0"
  "net.ipv4.conf.all.accept_redirects=0"
  "net.ipv4.conf.default.accept_redirects=0"
  "net.ipv4.conf.all.secure_redirects=0"
  "net.ipv4.conf.default.secure_redirects=0"
  "net.ipv4.conf.all.accept_source_route=0"
  "net.ipv4.conf.default.accept_source_route=0"
  "net.ipv6.conf.all.accept_redirects=0"
  "net.ipv6.conf.default.accept_redirects=0"
  "net.ipv6.conf.all.accept_source_route=0"
  "net.ipv6.conf.default.accept_source_route=0"
  "net.ipv4.icmp_echo_ignore_broadcasts=1"
  "net.ipv4.icmp_ignore_bogus_error_responses=1"
  "net.ipv4.tcp_syncookies=1"
  "net.ipv4.tcp_rfc1337=1"
)

SYSCTL_MARTIANS=(
  "net.ipv4.conf.all.log_martians=1"
  "net.ipv4.conf.default.log_martians=1"
)

sysctl_persisted() {
  local key="$1" val="$2" key_re
  key_re="${key//./\\.}"
  grep -REqs --include='*.conf' \
    "^[[:space:]]*${key_re}[[:space:]]*=[[:space:]]*${val}([[:space:]]|$)" \
    /etc/sysctl.conf /etc/sysctl.d 2>/dev/null
}

sysctl_check_group() {
  local id="$1"; shift
  local -a supported=() mismatches=() unpersisted=() pairs=("$@")
  local pair key val cur
  for pair in "${pairs[@]}"; do
    key="${pair%%=*}"; val="${pair#*=}"
    if ! cur="$(sysctl -n "$key" 2>/dev/null)"; then continue; fi
    supported+=("$pair")
    if [[ "$cur" != "$val" ]]; then
      mismatches+=("$key (ist=$cur soll=$val)")
    elif ! sysctl_persisted "$key" "$val"; then
      unpersisted+=("$key")
    fi
  done

  if (( ${#supported[@]} == 0 )); then
    set_na "$id" "Keiner der Schlüssel ist auf diesem Kernel vorhanden."
    return 0
  fi

  if (( ${#mismatches[@]} == 0 && ${#unpersisted[@]} == 0 )); then
    set_done "$id" "Alle ${#supported[@]} unterstützten Werte aktiv und persistent."
  else
    local detail=""
    (( ${#mismatches[@]} )) && detail+="Abweichend/fehlend: ${mismatches[*]}; "
    (( ${#unpersisted[@]} )) && detail+="Aktiv, aber nicht persistent: ${unpersisted[*]}"
    set_pending "$id" "${detail%; }"
  fi

  local cmd="# $SYSCTL_FILE:\n"
  if (( ${#supported[@]} )); then
    for pair in "${supported[@]}"; do
      cmd+="${pair%%=*} = ${pair#*=}\n"
    done
  fi
  cmd+="sysctl -p $SYSCTL_FILE"
  M_CMD[$id]="$cmd"
}

sysctl_apply_group() {
  local id="$1"; shift
  local -a supported=() existing=() out=()
  local pair key opening line
  for pair in "$@"; do
    if sysctl -n "${pair%%=*}" >/dev/null 2>&1; then
      supported+=("$pair")
    fi
  done
  if (( ${#supported[@]} == 0 )); then
    warn "Keine unterstützten Sysctl-Schlüssel vorhanden."
    return 0
  fi

  if [[ -f "$SYSCTL_FILE" ]]; then
    while IFS= read -r line; do existing+=("$line"); done < "$SYSCTL_FILE"
  fi

  local -a pending_pairs=("${supported[@]}")
  local i
  for line in "${existing[@]}"; do
    local replaced=0
    for i in "${!pending_pairs[@]}"; do
      pair="${pending_pairs[$i]}"
      [[ "$pair" == "__DONE__" ]] && continue
      key="${pair%%=*}"
      opening="${key//./\\.}"
      if [[ "$line" =~ ^[[:space:]]*${opening}[[:space:]]*= ]]; then
        out+=("$key = ${pair#*=}")
        pending_pairs[$i]="__DONE__"
        replaced=1
        break
      fi
    done
    (( replaced )) || out+=("$line")
  done
  for pair in "${pending_pairs[@]}"; do
    [[ "$pair" == "__DONE__" ]] && continue
    out+=("${pair%%=*} = ${pair#*=}")
  done

  local content
  if (( ${#out[@]} )); then
    content="$(printf '%s\n' "${out[@]}")"
  else
    content="# Managed by harden.sh"
  fi
  write_block "$SYSCTL_FILE" "$content" 644
  run_cmd "sysctl -p $SYSCTL_FILE"
}

# ------------------------------------------------------------------------------
#  Kernelmodul-Prüfung & Anwendung
# ------------------------------------------------------------------------------
mod_blacklisted() {
  local m="$1"
  grep -REqs "^[[:space:]]*blacklist[[:space:]]+$m([[:space:]]|$)" /etc/modprobe.d 2>/dev/null \
    && grep -REqs "^[[:space:]]*install[[:space:]]+$m[[:space:]]+/bin/false" /etc/modprobe.d 2>/dev/null
}

mod_loaded() {
  local m="$1"
  grep -qs "^$m " /proc/modules 2>/dev/null
}

kmod_check_group() {
  local id="$1"; shift
  local -a present=() missing_blacklist=() loaded=()
  local m
  if ! command -v modinfo >/dev/null 2>&1; then
    set_na "$id" "modinfo nicht verfügbar."
    return 0
  fi
  for m in "$@"; do
    modinfo "$m" >/dev/null 2>&1 || continue
    present+=("$m")
    mod_loaded "$m" && loaded+=("$m")
    mod_blacklisted "$m" || missing_blacklist+=("$m")
  done
  if (( ${#present[@]} == 0 )); then
    set_na "$id" "Keines der Module ist in diesem Kernel vorhanden."
    return 0
  fi
  if (( ${#loaded[@]} )); then
    set_na "$id" "Modul aktiv geladen: ${loaded[*]} — Blacklist wird nicht automatisch gesetzt."
    return 0
  fi
  if (( ${#missing_blacklist[@]} == 0 )); then
    set_done "$id" "Alle vorhandenen Module (${#present[@]}) sind geblacklistet."
    return 0
  fi
  set_pending "$id" "Noch nicht geblacklistet: ${missing_blacklist[*]}"
  local cmd="cat > /etc/modprobe.d/99-lynis-hardening-$id.conf <<'EOF'\n"
  for m in "${missing_blacklist[@]}"; do
    cmd+="blacklist $m\ninstall $m /bin/false\n"
  done
  cmd+="EOF"
  M_CMD[$id]="$cmd"
}

kmod_apply_group() {
  local id="$1"; shift
  local -a missing_blacklist=()
  local m
  for m in "$@"; do
    modinfo "$m" >/dev/null 2>&1 || continue
    mod_blacklisted "$m" || missing_blacklist+=("$m")
  done
  if (( ${#missing_blacklist[@]} == 0 )); then
    ok "Alle vorhandenen Module sind bereits geblacklistet."
    return 0
  fi
  local content=""
  for m in "${missing_blacklist[@]}"; do
    content+="blacklist $m"$'\n'"install $m /bin/false"$'\n'
  done
  content="${content%$'\n'}"
  write_block "/etc/modprobe.d/99-lynis-hardening-$id.conf" "$content" 644
  info "Hinweis: Bereits geladene Module werden erst nach Neustart/Neuladen entfernt; ggf. update-initramfs -u ausführen."
}

# ------------------------------------------------------------------------------
#  SSH-Prüfung & Anwendung
# ------------------------------------------------------------------------------
ssh_ready() {
  [[ -f "$SSH_MAIN" ]] && command -v sshd >/dev/null 2>&1 \
    && grep -Eqi '^[[:space:]]*include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSH_MAIN"
}

ssh_file_has() {
  local key="$1" val="$2"
  [[ -f "$SSH_DROP" ]] || return 1
  awk -v k="$key" -v v="$val" '
    /^[[:space:]]*#/ {next}
    tolower($1)==tolower(k) && $2==v {f=1}
    END { exit !f }' "$SSH_DROP"
}

ssh_check_group() {
  local id="$1"; shift
  if ! ssh_ready; then
    set_na "$id" "Kein sshd oder kein Include /etc/ssh/sshd_config.d/*.conf vorhanden."
    return 0
  fi
  local -a missing=() pairs=("$@")
  local pair key val
  for pair in "${pairs[@]}"; do
    key="${pair%% *}"; val="${pair#* }"
    ssh_file_has "$key" "$val" || missing+=("$key $val")
  done
  if (( ${#missing[@]} == 0 )); then
    set_done "$id" "Alle Direktiven in $SSH_DROP gesetzt."
  else
    set_pending "$id" "Fehlt/abweichend in $SSH_DROP: ${missing[*]}"
  fi
}

ssh_merge_content() {
  local content="${1:-}"; shift
  local pair key line out=""
  local -a lines=() pairs=("$@")
  if [[ -n "$content" ]]; then
    while IFS= read -r line; do lines+=("$line"); done <<< "$content"
  fi
  local i
  for line in "${lines[@]}"; do
    if [[ "$line" =~ ^[[:space:]]*# || -z "${line//[[:space:]]/}" ]]; then
      out+="$line"$'\n'
      continue
    fi
    local lk="${line#"${line%%[![:space:]]*}"}"
    lk="${lk%%[[:space:]]*}"
    local replaced=0
    for i in "${!pairs[@]}"; do
      pair="${pairs[$i]}"
      [[ "$pair" == "__DONE__" ]] && continue
      key="${pair%% *}"
      if [[ "${lk,,}" == "${key,,}" ]]; then
        out+="$key ${pair#* }"$'\n'
        pairs[$i]="__DONE__"
        replaced=1
        break
      fi
    done
    (( replaced )) || out+="$line"$'\n'
  done
  for pair in "${pairs[@]}"; do
    [[ "$pair" == "__DONE__" ]] && continue
    out+="$pair"$'\n'
  done
  out="${out%$'\n'}"
  printf '%s' "$out"
}

ssh_apply_directives() {
  local id="$1"; shift
  if ! ssh_ready; then
    warn "SSH-Konfiguration nicht bereit — übersprungen."
    return 0
  fi
  local current new_content backup
  current="$(cat "$SSH_DROP" 2>/dev/null || true)"
  new_content="$(ssh_merge_content "$current" "$@")"
  write_block "$SSH_DROP" "$new_content" 644
  if (( DRY )); then
    run_cmd "sshd -t && systemctl reload ssh"
    return 0
  fi

  backup="$LAST_BACKUP"
  printf "     ${D}\$ sshd -t${N}\n"
  log "CMD: sshd -t"
  if sshd -t 2>/tmp/sshd_err; then
    ok "sshd -t erfolgreich"
    if systemctl list-unit-files 2>/dev/null | grep -q '^ssh\.service'; then
      run_cmd "systemctl reload ssh"
    else
      run_cmd "systemctl reload sshd"
    fi
    warn "Vor dem Schließen dieser Session unbedingt einen NEUEN SSH-Login testen!"
  else
    bad "sshd -t fehlgeschlagen: $(cat /tmp/sshd_err 2>/dev/null) — Rollback"
    if [[ -n "$backup" && -f "$backup" ]]; then
      cp -a "$backup" "$SSH_DROP"
    else
      rm -f "$SSH_DROP"
    fi
    log "ROLLBACK: $SSH_DROP"
  fi
}

ssh_pw_extra_directive() {
  if sshd -T 2>/dev/null | grep -qi '^kbdinteractiveauthentication'; then
    printf 'KbdInteractiveAuthentication no'
  else
    printf 'ChallengeResponseAuthentication no'
  fi
}

has_ssh_keys() {
  local f
  for f in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    [[ -s "$f" ]] && return 0
  done
  return 1
}

# ------------------------------------------------------------------------------
#  Apache-/Systemd-/Container-Resthelfer
# ------------------------------------------------------------------------------
apache_ready() { is_installed apache2; }

apache_reload() {
  printf "     ${D}\$ apache2ctl configtest${N}\n"
  log "CMD: apache2ctl configtest"
  if (( DRY )); then
    run_cmd "systemctl reload apache2"
    return 0
  fi
  if apache2ctl configtest >/dev/null 2>&1; then
    run_cmd "systemctl reload apache2"
  else
    bad "apache2ctl configtest fehlgeschlagen — bitte Konfiguration prüfen."
  fi
}

is_container() {
  command -v systemd-detect-virt >/dev/null 2>&1 \
    && [[ "$(systemd-detect-virt --container 2>/dev/null)" != "none" ]]
}

unit_exists() {
  command -v systemctl >/dev/null 2>&1 \
    && systemctl list-unit-files --no-legend 2>/dev/null | grep -q "^$1"
}

# ------------------------------------------------------------------------------
#  CHECK-FUNKTIONEN
# ------------------------------------------------------------------------------
check_unattended_upgrades() {
  local f="/etc/apt/apt.conf.d/20auto-upgrades"
  if is_installed unattended-upgrades && [[ -f "$f" ]] \
     && grep -qs 'APT::Periodic::Update-Package-Lists "1"' "$f" \
     && grep -qs 'APT::Periodic::Unattended-Upgrade "1"' "$f"; then
    set_done unattended_upgrades "unattended-upgrades installiert und in 20auto-upgrades aktiv."
  else
    set_pending unattended_upgrades "Paket oder Konfiguration in $f fehlt/unvollständig."
  fi
}

check_pkg_hygiene() {
  local p miss=()
  for p in ${M_PKGS[pkg_hygiene]}; do
    is_installed "$p" || miss+=("$p")
  done
  if (( ${#miss[@]} == 0 )); then
    set_done pkg_hygiene "Alle Hygiene-Pakete sind installiert."
  else
    set_pending pkg_hygiene "Fehlende Pakete: ${miss[*]}"
  fi
}

check_apt_listbugs() {
  if is_installed apt-listbugs; then
    set_done apt_listbugs "apt-listbugs installiert."
  else
    set_pending apt_listbugs "apt-listbugs fehlt."
  fi
}

check_vm_swappiness() {
  local cur
  if ! cur="$(sysctl -n vm.swappiness 2>/dev/null)"; then
    set_na vm_swappiness "vm.swappiness auf diesem Kernel nicht verfügbar."
    return 0
  fi
  if [[ "$cur" == "0" ]]; then
    set_pending vm_swappiness "vm.swappiness=0 -> Zielwert 1 (persistent)."
  else
    set_done vm_swappiness "vm.swappiness=$cur (kein Handlungsbedarf)."
  fi
}

check_sysctl_kernel()   { sysctl_check_group sysctl_kernel "${SYSCTL_KERNEL[@]}"; }
check_sysctl_network()  { sysctl_check_group sysctl_network "${SYSCTL_NETWORK[@]}"; }
check_sysctl_martians() { sysctl_check_group sysctl_martians "${SYSCTL_MARTIANS[@]}"; }

check_kmod_usb_storage() { kmod_check_group kmod_usb_storage usb-storage uas; }
check_kmod_firewire()    { kmod_check_group kmod_firewire firewire-ohci firewire-sbp2; }
check_kmod_rare_proto()  { kmod_check_group kmod_rare_proto dccp sctp rds tipc; }
check_kmod_rare_fs()     { kmod_check_group kmod_rare_fs cramfs freevxfs jffs2 hfs hfsplus; }

check_core_dumps() {
  local f="/etc/security/limits.d/99-hardening-core.conf"
  if [[ -f "$f" ]] && grep -Eq '^[[:space:]]*\*[[:space:]]+hard[[:space:]]+core[[:space:]]+0' "$f" \
     && grep -Eq '^[[:space:]]*\*[[:space:]]+soft[[:space:]]+core[[:space:]]+0' "$f"; then
    set_done core_dumps "Core-Dumps für Login-Sitzungen sind deaktiviert."
  else
    set_pending core_dumps "Limits-Datei $f fehlt oder ist unvollständig."
  fi
}

check_compiler_restrict() {
  local c p perms other found=0
  local -a bad_paths=()
  local -A seen_paths=()
  for c in gcc g++ cc c++ as; do
    p="$(command -v "$c" 2>/dev/null)" || continue
    p="$(readlink -f "$p")"
    [[ -x "$p" ]] || continue
    [[ -v seen_paths[$p] ]] && continue
    seen_paths[$p]=1
    found=1
    perms="$(stat -c '%a' "$p" 2>/dev/null || echo 755)"
    other=$(( 10#${perms: -1} ))
    if (( other & 5 )); then
      bad_paths+=("$p")
    fi
  done
  if (( ! found )); then
    set_na compiler_restrict "Keine Compiler/Assembler gefunden."
  elif (( ${#bad_paths[@]} == 0 )); then
    set_done compiler_restrict "Compiler haben keine Rechte für others (r/x)."
  else
    set_pending compiler_restrict "Andere Nutzer dürfen lesen/ausführen: ${bad_paths[*]}"
    local cmd="" pth
    for pth in "${bad_paths[@]}"; do cmd+="chmod o-rx $pth\n"; done
    M_CMD[compiler_restrict]="${cmd%\\n}"
  fi
}

SSH_BASE_DIRECTIVES=(
  "LogLevel VERBOSE"
  "MaxAuthTries 3"
  "LoginGraceTime 60"
  "ClientAliveInterval 300"
  "ClientAliveCountMax 2"
  "TCPKeepAlive no"
  "PermitEmptyPasswords no"
  "IgnoreRhosts yes"
)
check_ssh_baseline()    { ssh_check_group ssh_baseline "${SSH_BASE_DIRECTIVES[@]}"; }
check_ssh_maxsessions() { ssh_check_group ssh_maxsessions "MaxSessions 2"; }
check_ssh_forwarding()  { ssh_check_group ssh_forwarding "AllowTcpForwarding no"; }

SSH_CRYPTO_DIRECTIVES=(
  "KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521,diffie-hellman-group-exchange-sha256,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512"
  "Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr"
  "MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com,hmac-sha2-512,hmac-sha2-256"
)
check_ssh_crypto() { ssh_check_group ssh_crypto "${SSH_CRYPTO_DIRECTIVES[@]}"; }

check_ssh_password_disable() {
  if ! ssh_ready; then
    set_na ssh_password_disable "Kein sshd oder kein Include /etc/ssh/sshd_config.d/*.conf vorhanden."
    return 0
  fi
  local eff_pw eff_kbd eff_t
  eff_t="$(sshd -T 2>/dev/null || true)"
  eff_pw="$(awk '$1=="passwordauthentication"{print $2; exit}' <<< "$eff_t")"
  eff_kbd="$(awk '$1=="kbdinteractiveauthentication" || $1=="challengeresponseauthentication"{print $2; exit}' <<< "$eff_t")"
  if [[ "$eff_pw" == "no" && "$eff_kbd" == "no" ]]; then
    set_done ssh_password_disable "Passwort-/Challenge-Response-Login ist effektiv deaktiviert."
    return 0
  fi
  if ! has_ssh_keys; then
    set_na ssh_password_disable "Keine nicht-leeren authorized_keys gefunden — Passwort-Login würde aussperren."
    return 0
  fi
  local -a missing=()
  local pair key val extra="PasswordAuthentication no"
  extra+=$'\n'"$(ssh_pw_extra_directive)"
  while IFS= read -r pair; do
    key="${pair%% *}"; val="${pair#* }"
    ssh_file_has "$key" "$val" || missing+=("$key $val")
  done <<< "$extra"
  if (( ${#missing[@]} == 0 )); then
    set_done ssh_password_disable "Passwort-Login ist per SSH-Konfiguration deaktiviert."
  else
    set_pending ssh_password_disable "Fehlt/abweichend: ${missing[*]} (SSH-Keys vorhanden)."
  fi
}

check_ssh_root_prohibit() {
  if ! ssh_ready; then
    set_na ssh_root_prohibit "Kein sshd oder kein Include /etc/ssh/sshd_config.d/*.conf vorhanden."
    return 0
  fi
  local eff
  eff="$(sshd -T 2>/dev/null | awk '$1=="permitrootlogin"{print $2; exit}' || true)"
  if [[ "$eff" == "no" || "$eff" == "prohibit-password" ]]; then
    set_done ssh_root_prohibit "Root-Login per SSH ist bereits auf '$eff' gesetzt."
    return 0
  fi
  if [[ ! -s /root/.ssh/authorized_keys ]]; then
    set_na ssh_root_prohibit "Kein Root-SSH-Key (/root/.ssh/authorized_keys) gefunden — Passwort-Root-Login würde entfallen."
    return 0
  fi
  set_pending ssh_root_prohibit "PermitRootLogin ist aktuell '$eff' — Ziel: prohibit-password."
}

check_ssh_banner() {
  if ! ssh_ready; then
    set_na ssh_banner "Kein sshd oder kein Include /etc/ssh/sshd_config.d/*.conf vorhanden."
    return 0
  fi
  if [[ -f /etc/issue.net ]] && grep -qs 'Authorized use only' /etc/issue.net \
     && ssh_file_has Banner /etc/issue.net; then
    set_done ssh_banner "Banner /etc/issue.net ist gesetzt."
  else
    set_pending ssh_banner "Banner-Datei oder SSH-Direktive fehlt."
  fi
}

check_auth_login_defs() {
  local LD="/etc/login.defs"
  local -a miss=()
  kv_has "$LD" PASS_MAX_DAYS 365 || miss+=("PASS_MAX_DAYS=365")
  kv_has "$LD" PASS_MIN_DAYS 1 || miss+=("PASS_MIN_DAYS=1")
  kv_has "$LD" PASS_WARN_AGE 7 || miss+=("PASS_WARN_AGE=7")
  kv_has "$LD" SHA_CRYPT_MIN_ROUNDS 65536 || miss+=("SHA_CRYPT_MIN_ROUNDS=65536")
  kv_has "$LD" SHA_CRYPT_MAX_ROUNDS 100000 || miss+=("SHA_CRYPT_MAX_ROUNDS=100000")
  if (( ${#miss[@]} == 0 )); then
    set_done auth_login_defs "Alle Zielwerte in /etc/login.defs aktiv."
  else
    set_pending auth_login_defs "Abweichend/fehlend: ${miss[*]}"
  fi
}

check_auth_pwquality() {
  local conf="/etc/security/pwquality.conf"
  if ! is_installed libpam-pwquality; then
    set_pending auth_pwquality "Paket libpam-pwquality fehlt."
  elif ! grep -Eqs '^[[:space:]]*[^#].*pam_pwquality\.so' /etc/pam.d/common-password; then
    set_pending auth_pwquality "Paket installiert, aber PAM-Profil pam_pwquality nicht aktiv."
  elif ! conf_has_assign "$conf" minlen 8; then
    set_pending auth_pwquality "minlen = 8 fehlt in $conf."
  else
    set_done auth_pwquality "libpam-pwquality aktiv und minlen=8 gesetzt."
  fi
}

check_file_permissions() {
  local f owner mode other
  local -a bad_files=() files=()
  for f in /etc/shadow /etc/gshadow /etc/shadow- /etc/gshadow- /etc/sudoers; do
    [[ -e "$f" ]] && files+=("$f")
  done
  for f in /etc/sudoers.d/*; do [[ -e "$f" ]] && files+=("$f"); done
  for f in "${files[@]}"; do
    owner="$(stat -c '%u' "$f" 2>/dev/null || echo 0)"
    mode="$(stat -c '%a' "$f" 2>/dev/null || echo 600)"
    other=$(( 10#${mode: -1} ))
    if [[ "$owner" != "0" ]] || (( other & 7 )); then
      bad_files+=("$f")
    fi
  done
  if (( ${#bad_files[@]} == 0 )); then
    set_done file_permissions "Sensible Dateien gehören root und haben keine Rechte für others."
  else
    set_pending file_permissions "Korrektur nötig: ${bad_files[*]}"
    local cmd="" fpath
    for fpath in "${bad_files[@]}"; do
      cmd+="chmod o-rwx $fpath\nchown root $fpath\n"
    done
    M_CMD[file_permissions]="${cmd%\\n}"
  fi
}

check_apache_evasive() {
  if ! apache_ready; then
    set_na apache_evasive "Apache2 ist nicht installiert."
    return 0
  fi
  if is_installed libapache2-mod-evasive && apache2ctl -M 2>/dev/null | grep -qi 'evasive'; then
    set_done apache_evasive "mod_evasive installiert und aktiv."
  else
    set_pending apache_evasive "mod_evasive-Paket oder Apache-Modul fehlt/ist nicht aktiv."
  fi
}

check_apache_modsecurity() {
  if ! apache_ready; then
    set_na apache_modsecurity "Apache2 ist nicht installiert."
    return 0
  fi
  if is_installed libapache2-mod-security2 && apache2ctl -M 2>/dev/null | grep -qi 'security2' \
     && [[ -f /etc/modsecurity/modsecurity.conf ]] \
     && grep -Eqs '^[[:space:]]*SecRuleEngine[[:space:]]+(DetectionOnly|On)' /etc/modsecurity/modsecurity.conf; then
    set_done apache_modsecurity "ModSecurity installiert, aktiv und mit DetectionOnly/On konfiguriert."
  else
    set_pending apache_modsecurity "ModSecurity-Paket, Apache-Modul oder Konfiguration fehlt/unvollständig."
  fi
}

check_php_url_fopen() {
  local -a dirs=(/etc/php/*/apache2/conf.d /etc/php/*/fpm/conf.d)
  if (( ${#dirs[@]} == 0 )); then
    set_na php_url_fopen "Keine PHP-Verzeichnisse (/etc/php/*/...) gefunden."
    return 0
  fi
  local d missing=()
  for d in "${dirs[@]}"; do
    if [[ ! -f "$d/99-hardening-urlfopen.ini" ]] \
       || ! grep -Eqs '^[[:space:]]*allow_url_fopen[[:space:]]*=[[:space:]]*Off' "$d/99-hardening-urlfopen.ini"; then
      missing+=("$d")
    fi
  done
  if (( ${#missing[@]} == 0 )); then
    set_done php_url_fopen "allow_url_fopen = Off ist in allen PHP-Verzeichnissen gesetzt."
  else
    set_pending php_url_fopen "Noch zu setzen in: ${missing[*]}"
    local cmd="" dir
    for dir in "${missing[@]}"; do
      cmd+="cat > $dir/99-hardening-urlfopen.ini <<'EOF'\nallow_url_fopen = Off\nEOF\n"
    done
    M_CMD[php_url_fopen]="${cmd%\\n}"
  fi
}

check_acct() {
  if ! is_installed acct; then
    set_pending acct "Paket acct fehlt."
  elif unit_exists 'acct\.service' && ! systemctl is-active --quiet acct; then
    set_pending acct "acct installiert, Dienst acct nicht aktiv."
  else
    set_done acct "acct installiert und aktiv."
  fi
}

check_sysstat() {
  if ! is_installed sysstat; then
    set_pending sysstat "Paket sysstat fehlt."
  elif ! grep -Eqs '^[[:space:]]*ENABLED[[:space:]]*=[[:space:]]*"?true"?' /etc/default/sysstat; then
    set_pending sysstat "sysstat installiert, aber in /etc/default/sysstat nicht aktiviert."
  elif unit_exists 'sysstat\.service' && ! systemctl is-active --quiet sysstat; then
    set_pending sysstat "sysstat aktiviert, Dienst läuft aber nicht."
  else
    set_done sysstat "sysstat installiert, aktiviert und aktiv."
  fi
}

check_auditd() {
  if is_container; then
    set_na auditd "Container erkannt — auditd ist hier meist nicht sinnvoll/nicht voll funktionsfähig."
    return 0
  fi
  if ! is_installed auditd; then
    set_pending auditd "Paket auditd fehlt."
  elif unit_exists 'auditd\.service' && ! systemctl is-active --quiet auditd; then
    set_pending auditd "auditd installiert, Dienst nicht aktiv."
  else
    set_done auditd "auditd installiert und aktiv."
  fi
}

check_aide_install() {
  if is_installed aide; then
    set_done aide_install "AIDE installiert."
  else
    set_pending aide_install "Paket aide fehlt."
  fi
}

check_aide_init() {
  if [[ -f /var/lib/aide/aide.db ]]; then
    set_done aide_init "AIDE-Datenbank /var/lib/aide/aide.db vorhanden."
  else
    set_pending aide_init "AIDE-Datenbank fehlt (Initialisierung kann dauern)."
  fi
}

check_rkhunter() {
  if is_installed rkhunter; then
    set_done rkhunter "rkhunter installiert."
  else
    set_pending rkhunter "Paket rkhunter fehlt."
  fi
}

# ------------------------------------------------------------------------------
#  APPLY-FUNKTIONEN
# ------------------------------------------------------------------------------
apply_unattended_upgrades() {
  verify_item_pkgs unattended_upgrades || true
  local content
  content='APT::Periodic::Update-Package-Lists "1";'$'\n''APT::Periodic::Unattended-Upgrade "1";'
  write_block /etc/apt/apt.conf.d/20auto-upgrades "$content" 644
  ok "Unattended-Upgrades konfiguriert (kein automatischer Reboot)."
}

apply_pkg_hygiene()   { verify_item_pkgs pkg_hygiene || true; }
apply_apt_listbugs()  { verify_item_pkgs apt_listbugs || true; }

apply_vm_swappiness() {
  write_block /etc/sysctl.d/99-zz-swappiness.conf "vm.swappiness = 1" 644
  run_cmd "sysctl -p /etc/sysctl.d/99-zz-swappiness.conf"
}

apply_sysctl_kernel()  { sysctl_apply_group sysctl_kernel "${SYSCTL_KERNEL[@]}"; }
apply_sysctl_network() { sysctl_apply_group sysctl_network "${SYSCTL_NETWORK[@]}"; }
apply_sysctl_martians(){ sysctl_apply_group sysctl_martians "${SYSCTL_MARTIANS[@]}"; }

apply_kmod_usb_storage() { kmod_apply_group kmod_usb_storage usb-storage uas; }
apply_kmod_firewire()    { kmod_apply_group kmod_firewire firewire-ohci firewire-sbp2; }
apply_kmod_rare_proto()  { kmod_apply_group kmod_rare_proto dccp sctp rds tipc; }
apply_kmod_rare_fs()     { kmod_apply_group kmod_rare_fs cramfs freevxfs jffs2 hfs hfsplus; }

apply_core_dumps() {
  local content=$'* soft core 0\n* hard core 0'
  write_block /etc/security/limits.d/99-hardening-core.conf "$content" 644
}

apply_compiler_restrict() {
  local c p
  local -A seen_paths=()
  for c in gcc g++ cc c++ as; do
    p="$(command -v "$c" 2>/dev/null)" || continue
    p="$(readlink -f "$p")"
    [[ -x "$p" ]] || continue
    [[ -v seen_paths[$p] ]] && continue
    seen_paths[$p]=1
    run_cmd "chmod o-rx $p"
  done
}

apply_ssh_baseline()    { ssh_apply_directives ssh_baseline "${SSH_BASE_DIRECTIVES[@]}"; }
apply_ssh_maxsessions() { ssh_apply_directives ssh_maxsessions "MaxSessions 2"; }
apply_ssh_forwarding()  { ssh_apply_directives ssh_forwarding "AllowTcpForwarding no"; }
apply_ssh_crypto()      { ssh_apply_directives ssh_crypto "${SSH_CRYPTO_DIRECTIVES[@]}"; }

apply_ssh_password_disable() {
  local extra
  extra="$(ssh_pw_extra_directive)"
  ssh_apply_directives ssh_password_disable "PasswordAuthentication no" "$extra"
}

apply_ssh_root_prohibit() {
  ssh_apply_directives ssh_root_prohibit "PermitRootLogin prohibit-password"
}

apply_ssh_banner() {
  local content=$'Authorized use only. All activity may be logged and monitored.\nDisconnect now if you are not an authorized user.'
  write_block /etc/issue.net "$content" 644
  ssh_apply_directives ssh_banner "Banner /etc/issue.net"
}

apply_auth_login_defs() {
  local LD="/etc/login.defs"
  apply_kv "$LD" PASS_MAX_DAYS 365
  apply_kv "$LD" PASS_MIN_DAYS 1
  apply_kv "$LD" PASS_WARN_AGE 7
  apply_kv "$LD" SHA_CRYPT_MIN_ROUNDS 65536
  apply_kv "$LD" SHA_CRYPT_MAX_ROUNDS 100000
  info "Wirkt nur auf künftig gesetzte Passwörter."
}

apply_auth_pwquality() {
  verify_item_pkgs auth_pwquality || true
  apply_assign /etc/security/pwquality.conf minlen 8
  if ! grep -Eqs '^[[:space:]]*[^#].*pam_pwquality\.so' /etc/pam.d/common-password; then
    local profile="pwquality" f
    for f in /usr/share/pam-configs/*; do
      [[ -f "$f" ]] || continue
      if grep -qs 'pam_pwquality' "$f"; then
        profile="$(basename "$f")"
        break
      fi
    done
    run_cmd "DEBIAN_FRONTEND=noninteractive pam-auth-update --enable $profile"
  else
    ok "pam_pwquality ist bereits in PAM aktiv."
  fi
}

apply_file_permissions() {
  local f owner mode other
  local -a files=()
  for f in /etc/shadow /etc/gshadow /etc/shadow- /etc/gshadow- /etc/sudoers; do
    [[ -e "$f" ]] && files+=("$f")
  done
  for f in /etc/sudoers.d/*; do [[ -e "$f" ]] && files+=("$f"); done
  for f in "${files[@]}"; do
    owner="$(stat -c '%u' "$f" 2>/dev/null || echo 0)"
    mode="$(stat -c '%a' "$f" 2>/dev/null || echo 600)"
    other=$(( 10#${mode: -1} ))
    if (( other & 7 )); then
      backup_file "$f"
      run_cmd "chmod o-rwx $f"
    fi
    if [[ "$owner" != "0" ]]; then
      backup_file "$f"
      run_cmd "chown root $f"
    fi
  done
}

apply_apache_evasive() {
  verify_item_pkgs apache_evasive || true
  run_cmd "a2enmod evasive"
  apache_reload
}

apply_apache_modsecurity() {
  verify_item_pkgs apache_modsecurity || true
  if [[ ! -f /etc/modsecurity/modsecurity.conf ]]; then
    if [[ -f /etc/modsecurity/modsecurity.conf-recommended ]]; then
      backup_file /etc/modsecurity/modsecurity.conf
      run_cmd "cp -a /etc/modsecurity/modsecurity.conf-recommended /etc/modsecurity/modsecurity.conf"
    else
      warn "modsecurity.conf-recommended nicht gefunden — Konfiguration bitte manuell prüfen."
    fi
  fi
  if [[ -f /etc/modsecurity/modsecurity.conf ]] \
     && ! grep -Eqs '^[[:space:]]*SecRuleEngine[[:space:]]+(DetectionOnly|On)' /etc/modsecurity/modsecurity.conf; then
    apply_kv /etc/modsecurity/modsecurity.conf SecRuleEngine DetectionOnly
  fi
  run_cmd "a2enmod security2"
  apache_reload
}

apply_php_url_fopen() {
  local -a dirs=(/etc/php/*/apache2/conf.d /etc/php/*/fpm/conf.d)
  local d
  for d in "${dirs[@]}"; do
    [[ -f "$d/99-hardening-urlfopen.ini" ]] && continue
    write_block "$d/99-hardening-urlfopen.ini" "allow_url_fopen = Off" 644
  done
}

apply_acct() {
  verify_item_pkgs acct || true
  if (( DRY )) || unit_exists 'acct\.service'; then
    run_cmd "systemctl enable --now acct"
  fi
}

apply_sysstat() {
  verify_item_pkgs sysstat || true
  if [[ -f /etc/default/sysstat ]]; then
    backup_file /etc/default/sysstat
    if grep -Eq '^[[:space:]]*#*[[:space:]]*ENABLED[[:space:]]*=' /etc/default/sysstat; then
      run_cmd "sed -i -E 's|^[[:space:]]*#*[[:space:]]*ENABLED[[:space:]]*=.*|ENABLED=\"true\"|' /etc/default/sysstat"
    else
      run_cmd "printf '%s\\n' 'ENABLED=\"true\"' >> /etc/default/sysstat"
    fi
  else
    write_block /etc/default/sysstat 'ENABLED="true"' 644
  fi
  if (( DRY )) || unit_exists 'sysstat\.service'; then
    run_cmd "systemctl enable --now sysstat"
  fi
}

apply_auditd() {
  verify_item_pkgs auditd || true
  if (( DRY )) || unit_exists 'auditd\.service'; then
    run_cmd "systemctl enable --now auditd"
  fi
}

apply_aide_install() { verify_item_pkgs aide_install || true; }

apply_aide_init() {
  verify_item_pkgs aide_init || true
  if run_cmd "aide --init"; then
    run_cmd "mv /var/lib/aide/aide.db.new /var/lib/aide/aide.db"
  else
    bad "aide --init fehlgeschlagen — Datenbank nicht verschoben."
  fi
}

apply_rkhunter() { verify_item_pkgs rkhunter || true; }

# ------------------------------------------------------------------------------
#  Scan, Status, Diagnose
# ------------------------------------------------------------------------------
scan_items() {
  local id fn
  for id in "${ITEM_ORDER[@]}"; do
    STATE[$id]="na"
    DETAIL[$id]=""
    fn="check_$id"
    if declare -F "$fn" >/dev/null; then
      "$fn"
    else
      set_na "$id" "Kein Check implementiert."
    fi
  done
}

wrap_sub() {
  local text="$1" color="${2:-$D}" width=$(( TERM_COLS - 8 ))
  (( width < 36 )) && width=36
  local line
  while IFS= read -r line; do
    printf "      ${color}%s${N}\n" "$line"
  done < <(printf '%s\n' "$text" | fold -s -w "$width")
}

print_status() {
  local id cur="" done_n=0 pending_n=0 na_n=0 icon color
  head_ "SYSTEMSTATUS — alle Prüfpunkte (erledigt / offen / nicht anwendbar)"
  for id in "${ITEM_ORDER[@]}"; do
    if [[ "${M_GROUP[$id]}" != "$cur" ]]; then
      grp_ "${M_GROUP[$id]}"
      cur="${M_GROUP[$id]}"
    fi
    case "${STATE[$id]}" in
      done)
        icon="✔"; color="$G"; done_n=$((done_n + 1))
        printf "  ${color}%-6s${N} %-24s %s\n" "[OK]" "$id" "${M_TITLE[$id]}"
        [[ -n "${DETAIL[$id]}" ]] && wrap_sub "${DETAIL[$id]}" "$D"
        ;;
      pending)
        icon="●"; color="$Y"; pending_n=$((pending_n + 1))
        printf "  ${color}%-6s${N} %-24s %s\n" "[TODO]" "$id" "${M_TITLE[$id]}"
        wrap_sub "${DETAIL[$id]}" "$Y"
        ;;
      *)
        icon="○"; color="$D"; na_n=$((na_n + 1))
        printf "  ${color}%-6s${N} %-24s %s\n" "[N/A]" "$id" "${M_TITLE[$id]}"
        wrap_sub "${DETAIL[$id]}" "$D"
        ;;
    esac
  done
  hr
  info "Erledigt: ${BOLD}$done_n${N}  |  Offen: ${BOLD}$pending_n${N}  |  Nicht anwendbar: ${BOLD}$na_n${N}  |  Gesamt: ${BOLD}${#ITEM_ORDER[@]}${N}"
}

show_diagnostics() {
  head_ "ANALYSE & HINWEISE (nur Information, keine Änderung)"
  if findmnt -n /home >/dev/null 2>&1 && [[ "$(findmnt -n -o TARGET --target /home 2>/dev/null)" == "/home" ]]; then
    ok "FILE-6310: /home ist eigener Mountpoint"
  else
    warn "FILE-6310: /home liegt auf dem Root-Dateisystem (nur manuell per Partitionierung änderbar)"
  fi
  if grep -qs '^password_pbkdf2' /etc/grub.d/* /boot/grub/grub.cfg 2>/dev/null; then
    ok "BOOT-5122: GRUB-Passwortschutz erkannt"
  else
    warn "BOOT-5122: Kein GRUB-Passwort erkannt (bewusst nicht automatisch: Aussperrrisiko bei VPS/Cloud)"
  fi
  info "BOOT-5180: systemd Default-Target: $(systemctl get-default 2>/dev/null || echo unbekannt)"
  info "NAME-4028: hostname -d='$(hostname -d 2>/dev/null || true)'  |  hostname -f='$(hostname -f 2>/dev/null || true)'"

  local found=0 c
  while IFS= read -r c; do
    openssl x509 -in "$c" -noout >/dev/null 2>&1 || continue
    found=1
    if openssl x509 -in "$c" -noout -checkend 2592000 >/dev/null 2>&1; then
      ok "CRYP-7902: $c (gültig bis: $(openssl x509 -in "$c" -noout -enddate | cut -d= -f2))"
    else
      bad "CRYP-7902: $c läuft in < 30 Tagen ab oder ist abgelaufen: $(openssl x509 -in "$c" -noout -enddate | cut -d= -f2)"
    fi
  done < <(find /etc/letsencrypt/live /etc/ssl/local /etc/pki /etc/apache2 /etc/nginx /etc/ssl/certs \
             -maxdepth 3 \( -name '*.pem' -o -name '*.crt' \) -type f 2>/dev/null \
             | grep -v -E 'fullchain|chain\.pem|privkey')
  (( found )) || info "CRYP-7902: Keine passenden lokalen Zertifikatdateien gefunden."

  if command -v iptables >/dev/null 2>&1; then
    info "FIRE-4513: iptables-Regeln mit 0 Paketen (erste 10):"
    iptables -L -n -v -x 2>/dev/null \
      | awk '$1 ~ /^[0-9]+$/ && $1==0 && $2==0 {print "        "$0}' | head -n 10
  else
    info "FIRE-4513: iptables nicht installiert (Firewall-Analyse übersprungen)."
  fi

  if [[ -r /etc/shadow ]]; then
    local u count=0
    info "AUTH-9282: Konten mit Passwort ohne Ablaufdatum (max. 10):"
    while IFS= read -r u; do
      if chage -l "$u" 2>/dev/null | grep -q 'Account expires.*never'; then
        printf "        - %s\n" "$u"
        count=$((count + 1))
        (( count >= 10 )) && break
      fi
    done < <(awk -F: '$2 ~ /^\$/ {print $1}' /etc/shadow)
    (( count )) || printf "        - keine\n"

    info "AUTH-9284: Speziell gesperrte Konten in /etc/shadow (max. 10):"
    count=0
    while IFS= read -r u; do
      printf "        - %s\n" "$u"
      count=$((count + 1))
      (( count >= 10 )) && break
    done < <(awk -F: '$2 ~ /^[!*]/ && $2 != "*" && $2 != "!*" && $2 != "!" {print $1}' /etc/shadow)
    (( count )) || printf "        - keine\n"
  fi

  if [[ -f /var/log/lynis.log ]]; then
    info "FILE-7524 / KRNL-6000: Hinweise aus /var/log/lynis.log:"
    grep -iE 'permission|sysctl' /var/log/lynis.log 2>/dev/null | tail -n 5 | sed 's/^/        /' || true
  else
    info "Kein /var/log/lynis.log gefunden (lynis audit system optional vorher ausführen)."
  fi
}

# ------------------------------------------------------------------------------
#  Auswahl (TUI oder Text — gleiche Semantik, nur eine Eingabe)
# ------------------------------------------------------------------------------
declare -a SELECTED_KEYS=()
declare -A PRESELECT=()

text_select() {
  local -a pending=("$@")
  local id i
  head_ "OFFENE PRÜFPUNKTE — Auswahl"
  for i in "${!pending[@]}"; do
    id="${pending[$i]}"
    printf "  ${BOLD}%2d)${N} %-22s %s\n" "$((i + 1))" "[$id]" "${M_TITLE[$id]}"
    printf "      ${D}Gruppe: %s  •  Lynis: %s  •  Standard: %s${N}\n" \
      "${M_GROUP[$id]}" "${M_LYNIS[$id]}" "${M_DEFAULT[$id]}"
    wrap_sub "${DETAIL[$id]}" "$Y"
  done
  printf "\n  ${D}Standardmäßig vorausgewählt sind die mit ON markierten Punkte.${N}\n"
  printf "  ${D}Upsides, Downsides, Nutzen/Nicht-Nutzen und exakte Befehle werden vor der Bestätigung angezeigt.${N}\n"

  local sel token j a b idp
  while true; do
    read -r -p "  Auswahl [a=alle, n=keine, z.B. 1,3,5-7; Enter=Standard]: " sel || exit 0
    SELECTED_KEYS=()
    if [[ -z "$sel" ]]; then
      for id in "${pending[@]}"; do
        [[ "${M_DEFAULT[$id]}" == "ON" ]] && SELECTED_KEYS+=("$id")
      done
      break
    fi
    if [[ "$sel" =~ ^[aA]$ ]]; then
      SELECTED_KEYS=("${pending[@]}")
      break
    fi
    if [[ "$sel" =~ ^[nN]$ ]]; then
      break
    fi

    local -a chosen=() tokens=()
    local valid=1
    sel="${sel//,/ }"
    for token in $sel; do tokens+=("$token"); done
    for token in "${tokens[@]}"; do
      if [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        a=$(( 10#${BASH_REMATCH[1]} ))
        b=$(( 10#${BASH_REMATCH[2]} ))
        if (( a < 1 || b > ${#pending[@]} || a > b )); then valid=0; break; fi
        for (( j = a; j <= b; j++ )); do
          chosen+=("${pending[$((j - 1))]}")
        done
      elif [[ "$token" =~ ^[0-9]+$ ]]; then
        a=$(( 10#$token ))
        if (( a < 1 || a > ${#pending[@]} )); then valid=0; break; fi
        chosen+=("${pending[$((a - 1))]}")
      else
        valid=0
        break
      fi
    done
    if (( ! valid )); then
      warn "Ungültige Auswahl. Bitte Nummern, Bereiche, a oder n eingeben."
      continue
    fi
    local -A seen=()
    for idp in "${chosen[@]}"; do
      [[ -v seen[$idp] ]] && continue
      seen[$idp]=1
      SELECTED_KEYS+=("$idp")
    done
    break
  done
}

select_modules() {
  local -a pending=()
  local id
  for id in "${ITEM_ORDER[@]}"; do
    [[ "${STATE[$id]}" == "pending" ]] && pending+=("$id")
  done
  SELECTED_KEYS=()
  (( ${#pending[@]} == 0 )) && return 0

  if (( HAS_WHIPTAIL )); then
    local -a wt_items=()
    local wt_h wt_w wt_list_h desc_w label num
    wt_h=$(( TERM_LINES - 4 )); (( wt_h < 15 )) && wt_h=15
    wt_w=$(( TERM_COLS - 4 )); (( wt_w < 84 )) && wt_w=84
    wt_list_h=$(( wt_h - 9 )); (( wt_list_h < 6 )) && wt_list_h=6
    desc_w=$(( wt_w - 18 )); (( desc_w < 46 )) && desc_w=46

    local st
    for id in "${pending[@]}"; do
      num="${M_GROUP[$id]%%.*}"
      label="[$num] ${M_TITLE[$id]} — ${DETAIL[$id]}"
      if (( ${#label} > desc_w )); then
        label="${label:0:$((desc_w - 1))}…"
      fi
      st="${M_DEFAULT[$id]}"
      if [[ -v PRESELECT[$id] ]]; then st="${PRESELECT[$id]}"; fi
      wt_items+=("$id" "$label" "$st")
    done

    local raw tok
    raw=$(tui_capture \
      --title "Hardening — Auswahl offener Punkte (${#pending[@]})" \
      --backtitle "harden.sh — noch NICHTS geändert" \
      --checklist "Bereits erledigte Punkte sind ausgeblendet. ON = 99-%-sicher vorausgewählt.\n[Leertaste] = Umschalten | [Pfeiltasten] = Navigieren | [Enter] = Plan anzeigen" \
      "$wt_h" "$wt_w" "$wt_list_h" \
      "${wt_items[@]}") || {
        warn "Auswahl abgebrochen — keine Änderungen vorgenommen."
        exit 0
      }
    for tok in $raw; do
      tok="${tok#\"}"
      tok="${tok%\"}"
      [[ -n "$tok" ]] && SELECTED_KEYS+=("$tok")
    done
  else
    text_select "${pending[@]}"
  fi
}

# ------------------------------------------------------------------------------
#  Review, Paket-Bündelung, Bestätigung
# ------------------------------------------------------------------------------
ask_yes() {
  local q="$1" d="${2:-y}" a p
  [[ "$d" == "y" ]] && p="[J/n]" || p="[j/N]"
  printf "  ${BOLD}?${N} %s %s " "$q" "$p"
  read -r a || return 1
  a="${a:-$d}"
  [[ "$a" =~ ^([jJyY])$ ]]
}

MISSING_PKGS=()
compute_missing_pkgs() {
  MISSING_PKGS=()
  local -A seen=()
  local id p
  for id in "${SELECTED_KEYS[@]}"; do
    for p in ${M_PKGS[$id]}; do
      is_installed "$p" && continue
      [[ -v seen[$p] ]] && continue
      seen[$p]=1
      MISSING_PKGS+=("$p")
    done
  done
}

review_selected() {
  local title="${1:-GEPLANTER DURCHLAUF — Entscheidungshilfe & exakte Befehle}"
  head_ "$title"
  info "Backup-Ziel: $BK  |  Log: $LOG  |  Dry-Run: $DRY  |  Ausgewählt: ${#SELECTED_KEYS[@]}"
  local id line sub cmd_w=$(( TERM_COLS - 12 ))
  (( cmd_w < 30 )) && cmd_w=30
  for id in "${SELECTED_KEYS[@]}"; do
    printf "\n  ${BOLD}${C}▸ [%s] %s${N}\n" "$id" "${M_TITLE[$id]}"
    printf "     ${D}Gruppe: %s  •  Lynis: %s  •  Pakete: %s${N}\n" \
      "${M_GROUP[$id]}" "${M_LYNIS[$id]}" "${M_PKGS[$id]:-keine}"
    wrap_field "Status:" "${DETAIL[$id]}" "$Y"
    wrap_field "Upside:" "${M_UPSIDE[$id]}" "$G"
    wrap_field "Downside:" "${M_DOWNSIDE[$id]}" "$Y"
    wrap_field "Nutzen:" "${M_WHEN[$id]}" "$C"
    wrap_field "Nicht:" "${M_WHENNOT[$id]}" "$M"
    printf "     ${B}⚙ Befehle / Konfiguration:${N}\n"
    while IFS= read -r line; do
      while IFS= read -r sub; do
        printf "        ${D}%s${N}\n" "$sub"
      done < <(printf '%s\n' "$line" | fold -s -w "$cmd_w")
    done < <(printf '%b\n' "${M_CMD[$id]}")
  done

  hr
  if (( ${#MISSING_PKGS[@]} > 0 )); then
    info "Pakete werden gebündelt in EINEM apt-Lauf installiert (${#MISSING_PKGS[@]} fehlend):"
    printf "     ${BOLD}%s${N}\n" "${MISSING_PKGS[*]}"
    printf "     ${D}\$ apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends %s${N}\n" "${MISSING_PKGS[*]}"
  else
    info "Keine Paketinstallation nötig (alle benötigten Pakete sind bereits vorhanden)."
  fi
}

install_missing_pkgs() {
  (( ${#MISSING_PKGS[@]} == 0 )) && return 0
  step "Aktualisiere Paketlisten (einmalig)..."
  if ! run_cmd "apt-get update -qq"; then
    bad "apt-get update fehlgeschlagen."
    return 1
  fi
  step "Installiere ${#MISSING_PKGS[@]} Pakete gebündelt in einem Lauf..."
  if ! run_cmd "DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ${MISSING_PKGS[*]}"; then
    bad "Paketinstallation fehlgeschlagen oder teilweise fehlgeschlagen."
    return 1
  fi
  return 0
}

apply_selected() {
  local id fn cur_grp=""
  for id in "${SELECTED_KEYS[@]}"; do
    if [[ "${M_GROUP[$id]}" != "$cur_grp" ]]; then
      grp_ "${M_GROUP[$id]}"
      cur_grp="${M_GROUP[$id]}"
    fi
    printf "\n  ${BOLD}${C}▸ [%s] %s${N}\n" "$id" "${M_TITLE[$id]}"
    fn="apply_$id"
    if declare -F "$fn" >/dev/null; then
      "$fn"
    else
      warn "Keine Apply-Funktion für $id vorhanden."
    fi
  done
}

# ------------------------------------------------------------------------------
#  TUI (whiptail) — scrollbare Status-, Detail- und Plan-Ansichten
# ------------------------------------------------------------------------------
tui_capture() { whiptail "$@" 3>&1 1>&2 2>&3; }

tui_textbox() {
  local title="$1" file="$2"
  local h=$(( TERM_LINES - 2 )) w=$(( TERM_COLS - 2 ))
  (( h < 20 )) && h=20
  (( w < 84 )) && w=84
  whiptail --title "$title" --backtitle "harden.sh" --scrolltext \
    --textbox "$file" "$h" "$w" || true
}

tui_msgbox() {
  local title="$1" text="$2"
  local h=$(( TERM_LINES - 8 )) w=$(( TERM_COLS - 8 ))
  (( h < 12 )) && h=12
  (( w < 70 )) && w=70
  whiptail --title "$title" --backtitle "harden.sh" --msgbox "$text" "$h" "$w" || true
}

tui_menu_main() {
  local h=$(( TERM_LINES - 10 )) w=$(( TERM_COLS - 6 ))
  (( h < 12 )) && h=12
  (( w < 72 )) && w=72
  tui_capture --title "Hardening — Hauptmenü" --backtitle "harden.sh — noch NICHTS geändert" \
    --menu "Was möchtest du tun?\n\nEs wird nichts ausgeführt, bevor du den kompletten Plan gesehen und bestätigt hast." \
    "$h" "$w" 3 \
    "select"  "Offene Punkte auswählen und Plan ansehen" \
    "details" "Details ALLER offenen Punkte (Upside/Downside/Befehle)" \
    "quit"    "Beenden ohne Änderung"
}

tui_confirm_plan() {
  local h=$(( TERM_LINES - 10 )) w=$(( TERM_COLS - 8 ))
  (( h < 14 )) && h=14
  (( w < 72 )) && w=72
  local msg
  msg="Plan jetzt ausführen?\n\n"
  msg+="Ausgewählte Punkte: ${#SELECTED_KEYS[@]}\n"
  msg+="Fehlende Pakete: ${#MISSING_PKGS[@]} (werden gebündelt in EINEM apt-Lauf installiert)\n"
  msg+="Backup-Ziel: $BK\n"
  msg+="Dry-Run: $DRY\n\n"
  msg+="Bis hierhin wurde NICHTS geändert.\nMit 'Zurück zur Auswahl' kannst du die Auswahl anpassen."
  whiptail --title "Bestätigung — Plan ausführen?" --backtitle "harden.sh — noch NICHTS geändert" \
    --defaultno --yes-button "Ausführen" --no-button "Zurück zur Auswahl" \
    --yesno "$msg" "$h" "$w" 3>&1 1>&2 2>&3
}

sync_preselect() {
  local -a pending=()
  local id
  for id in "${ITEM_ORDER[@]}"; do
    [[ "${STATE[$id]}" == "pending" ]] && pending+=("$id")
  done
  PRESELECT=()
  for id in "${pending[@]}"; do PRESELECT[$id]="OFF"; done
  for id in "${SELECTED_KEYS[@]}"; do PRESELECT[$id]="ON"; done
}

render_status_plain() {
  local file="$1" width="$2"
  (
    G=""; Y=""; R=""; B=""; C=""; M=""; D=""; BOLD=""; N=""
    TERM_COLS="$width"
    print_status
    show_diagnostics
    printf "\nHinweis: Mit Pfeiltasten / Bild↑ / Bild↓ scrollen, mit Enter/OK schließen.\n"
    printf "Es wurde noch NICHTS geändert.\n"
  ) > "$file"
}

render_plain_review() {
  local file="$1" width="$2" title="$3"
  shift 3
  (
    G=""; Y=""; R=""; B=""; C=""; M=""; D=""; BOLD=""; N=""
    TERM_COLS="$width"
    SELECTED_KEYS=("$@")
    compute_missing_pkgs
    review_selected "$title"
    printf "\nHinweis: Mit Pfeiltasten / Bild↑ / Bild↓ scrollen, mit Enter/OK schließen.\n"
    printf "Bis zur Bestätigung wird NICHTS verändert.\n"
  ) > "$file"
}

render_done_plain() {
  local file="$1" width="$2"
  local id has_ssh=0
  for id in "${SELECTED_KEYS[@]}"; do
    [[ "$id" == ssh_* ]] && has_ssh=1
  done
  (
    printf "FERTIG — Ausführung abgeschlossen\n"
    printf "============================================================\n\n"
    printf "Backup-Verzeichnis: %s\n" "$BK"
    printf "Logdatei:           %s\n" "$LOG"
    printf "Dry-Run:            %s\n\n" "$DRY"
    if (( DRY )); then
      printf "DRY-RUN aktiv: Es wurden KEINE Systemänderungen vorgenommen.\n\n"
    else
      printf "Die folgenden Punkte wurden verarbeitet:\n\n"
    fi
    for id in "${SELECTED_KEYS[@]}"; do
      printf "  [OK] %-24s %s\n" "$id" "${M_TITLE[$id]}"
    done
    if (( ${#MISSING_PKGS[@]} > 0 )); then
      printf "\nPakete (gebündelt): %s\n" "${MISSING_PKGS[*]}"
    fi
    if (( has_ssh )); then
      printf "\nWICHTIG: SSH-Konfiguration wurde geändert.\n"
      printf "Vor dem Schließen der aktuellen Session einen NEUEN SSH-Login testen!\n"
    fi
    printf "\nNächster Schritt: 'lynis audit system' erneut ausführen und Ergebnisse vergleichen.\n"
  ) > "$file"
}

main_text() {
  local pending_n="$1" id
  print_status
  show_diagnostics
  if (( pending_n == 0 )); then
    hr
    ok "Alle Prüfpunkte sind bereits erledigt oder nicht anwendbar."
    exit 0
  fi

  select_modules
  if (( ${#SELECTED_KEYS[@]} == 0 )); then
    warn "Keine Punkte ausgewählt — es wurde nichts geändert."
    exit 0
  fi

  compute_missing_pkgs
  review_selected
  hr
  info "Ausgewählt: ${#SELECTED_KEYS[@]} Punkt(e): ${SELECTED_KEYS[*]}"
  if ! ask_yes "Plan ausführen (Pakete gebündelt, danach ausgewählte Punkte)?" y; then
    warn "Abgebrochen — keine Änderungen vorgenommen."
    exit 0
  fi

  install_missing_pkgs || true
  apply_selected

  head_ "Fertig"
  ok "Backups: $BK"
  ok "Log:     $LOG"
  info "Nächster Schritt: 'lynis audit system' erneut ausführen und Ergebnisse vergleichen."
  (( DRY )) && warn "DRY-RUN beendet — es wurden keine Systemänderungen vorgenommen."
}

main_tui() {
  local width=$(( TERM_COLS - 4 ))
  (( width < 76 )) && width=76
  local pending_n=0 id
  local -a pending=()
  for id in "${ITEM_ORDER[@]}"; do
    if [[ "${STATE[$id]}" == "pending" ]]; then
      pending+=("$id")
      pending_n=$((pending_n + 1))
    fi
  done

  render_status_plain "$TMP_DIR/status.txt" "$width"
  tui_textbox "Systemstatus & Analyse (${#ITEM_ORDER[@]} Punkte)" "$TMP_DIR/status.txt"

  if (( pending_n == 0 )); then
    tui_msgbox "Alles erledigt" "Alle Prüfpunkte sind bereits erledigt oder nicht anwendbar.\nEs wurde nichts geändert."
    exit 0
  fi

  local action
  while true; do
    action="$(tui_menu_main)" || { warn "Beendet — keine Änderungen vorgenommen."; exit 0; }
    case "$action" in
      select) break ;;
      details)
        render_plain_review "$TMP_DIR/details.txt" "$width" "DETAILS ALLER OFFENEN PUNKTE" "${pending[@]}"
        tui_textbox "Details aller offenen Punkte — Entscheidungshilfe" "$TMP_DIR/details.txt"
        ;;
      quit)
        warn "Beendet — keine Änderungen vorgenommen."
        exit 0
        ;;
    esac
  done

  while true; do
    select_modules
    if (( ${#SELECTED_KEYS[@]} == 0 )); then
      tui_msgbox "Keine Auswahl" "Es wurden keine Punkte ausgewählt.\nBitte erneut auswählen oder mit Abbrechen beenden.\nEs wurde nichts geändert."
      continue
    fi
    sync_preselect
    compute_missing_pkgs
    render_plain_review "$TMP_DIR/plan.txt" "$width" "GEPLANTER DURCHLAUF — Entscheidungshilfe & exakte Befehle" "${SELECTED_KEYS[@]}"
    tui_textbox "Geplant (noch NICHTS geändert) — Plan & exakte Befehle" "$TMP_DIR/plan.txt"
    if tui_confirm_plan; then
      break
    fi
  done

  install_missing_pkgs || true
  apply_selected

  render_done_plain "$TMP_DIR/done.txt" "$width"
  tui_textbox "Fertig — Zusammenfassung" "$TMP_DIR/done.txt"
  ok "Backups: $BK"
  ok "Log:     $LOG"
  (( DRY )) && warn "DRY-RUN beendet — es wurden keine Systemänderungen vorgenommen."
}

# ------------------------------------------------------------------------------
#  Hauptablauf
# ------------------------------------------------------------------------------
main() {
  init_items
  banner
  step "Prüfe Systemzustand für alle ${#ITEM_ORDER[@]} Punkte..."
  scan_items

  local pending_n=0 id
  for id in "${ITEM_ORDER[@]}"; do
    [[ "${STATE[$id]}" == "pending" ]] && pending_n=$((pending_n + 1))
  done

  if (( HAS_WHIPTAIL )); then
    main_tui
  else
    main_text "$pending_n"
  fi
}

main

