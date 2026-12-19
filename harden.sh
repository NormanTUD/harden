#!/usr/bin/env bash
# Interaktives Lynis-Hardening für Debian/Ubuntu
# Nutzung: sudo bash lynis-fix.sh [--dry-run]

set -u
DRY=0
[[ "${1:-}" == "--dry-run" ]] && DRY=1

if [[ $EUID -ne 0 ]]; then echo "Bitte als root ausführen (sudo)."; exit 1; fi
if ! command -v apt-get >/dev/null; then echo "Nur für Debian/Ubuntu."; exit 1; fi

BK="/var/backups/lynis-fix-$(date +%Y%m%d-%H%M%S)"
LOG="/var/log/lynis-fix.log"
mkdir -p "$BK"
export DEBIAN_FRONTEND=noninteractive

G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; B=$'\e[34m'; N=$'\e[0m'
info()  { echo "${B}[INFO]${N} $*"; }
ok()    { echo "${G}[OK]${N}   $*"; }
warn()  { echo "${Y}[WARN]${N} $*"; }
bad()   { echo "${R}[FIX]${N}  $*"; }
head_() { echo; echo "${B}=== $* ===${N}"; }
log()   { echo "$(date '+%F %T') $*" >> "$LOG"; }

# ask "Frage" default(y|n)
ask() {
  local q="$1" d="${2:-n}" a p
  [[ $d == y ]] && p="[J/n]" || p="[j/N]"
  read -r -p "   -> $q $p " a
  a="${a:-$d}"
  [[ "$a" =~ ^([jJyY])$ ]]
}

# Befehle ausführen bzw. im Dry-Run nur anzeigen
run() {
  if (( DRY )); then echo "   (dry-run) $*"; return 0; fi
  log "RUN: $*"; "$@"
}

backup() {
  [[ -e "$1" ]] || return 0
  (( DRY )) && return 0
  mkdir -p "$BK$(dirname "$1")"; cp -a "$1" "$BK$1"
}

write_file() { # write_file pfad  (Inhalt via stdin)
  local f="$1"
  if (( DRY )); then echo "   (dry-run) schreibe $f:"; sed 's/^/      | /'; return 0; fi
  backup "$f"; cat > "$f"; log "WRITE: $f"
}

is_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"; }

APT_UPDATED=0
pkg_install() {
  local p
  for p in "$@"; do
    if is_installed "$p"; then ok "$p bereits installiert"; continue; fi
    if (( ! APT_UPDATED )) && (( ! DRY )); then apt-get update -qq; APT_UPDATED=1; fi
    run apt-get install -y --no-install-recommends "$p"
  done
}

# Paket-Punkt: pkg_item ID "Beschreibung" paket default [Warnhinweis]
pkg_item() {
  local id="$1" desc="$2" pkg="$3" def="${4:-y}" note="${5:-}"
  if is_installed "$pkg"; then ok "$id: $pkg bereits installiert"; return; fi
  bad "$id: $desc ($pkg fehlt)"
  [[ -n "$note" ]] && warn "$note"
  ask "$pkg installieren?" "$def" && pkg_install "$pkg"
}

set_kv() { # set_kv datei KEY WERT  (für login.defs-Stil "KEY WERT")
  local f="$1" k="$2" v="$3"
  if grep -Eq "^[[:space:]]*$k[[:space:]]" "$f"; then
    run sed -i -E "s|^[[:space:]]*$k[[:space:]].*|$k $v|" "$f"
  else
    if (( DRY )); then echo "   (dry-run) append '$k $v' an $f"; else echo "$k $v" >> "$f"; fi
  fi
}

blacklist_mod() { # blacklist_mod modul
  local m="$1" f="/etc/modprobe.d/99-hardening-$1.conf"
  [[ -f "$f" ]] && { ok "Modul $m bereits geblacklistet"; return; }
  printf 'blacklist %s\ninstall %s /bin/false\n' "$m" "$m" | write_file "$f"
}

mod_in_use() { lsmod | awk -v m="${1//-/_}" '$1==m {print $3}' | grep -qv '^0$'; }

###############################################################################
head_ "Pakete: Basis (DEB-0280, DEB-0811, PKGS-7370, PKGS-7394)"
pkg_item DEB-0280 "PAM-Tmpdir (privates \$TMP je Nutzer)" libpam-tmpdir y
pkg_item DEB-0811 "apt-listchanges (zeigt wichtige Änderungen)" apt-listchanges y
pkg_item PKGS-7370 "debsums (Paket-Integritätsprüfung)" debsums y
pkg_item PKGS-7394 "apt-show-versions (Patch-Management)" apt-show-versions y
pkg_item DEB-0810 "apt-listbugs (kritische Bugs vor Installation)" apt-listbugs n \
  "Kann apt in Automatisierung/Skripten blockieren, weil es Rückfragen stellt."

###############################################################################
head_ "Automatische Updates (PKGS-7420)"
if is_installed unattended-upgrades && grep -qs 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades; then
  ok "unattended-upgrades aktiv"
else
  bad "Keine automatischen Updates konfiguriert"
  info "Es werden nur Sicherheitsupdates (Standard-Origins), kein automatischer Reboot, aktiviert."
  if ask "unattended-upgrades installieren und aktivieren?" y; then
    pkg_install unattended-upgrades
    printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' \
      | write_file /etc/apt/apt.conf.d/20auto-upgrades
  fi
fi

###############################################################################
head_ "Bootloader & Services (BOOT-5122, BOOT-5180, BOOT-5264)"
if grep -qs '^password_pbkdf2' /etc/grub.d/* /boot/grub/grub.cfg 2>/dev/null; then
  ok "BOOT-5122: GRUB-Passwort scheint gesetzt"
else
  warn "BOOT-5122: Kein GRUB-Passwort. Wird bewusst NICHT automatisch gesetzt (Aussperr-Risiko, besonders bei Cloud/VPS ohne physischen Zugriff)."
  info "Manuell: grub-mkpasswd-pbkdf2 und Eintrag in /etc/grub.d/40_custom, danach update-grub."
fi
info "BOOT-5180: Standard-Target: $(systemctl get-default 2>/dev/null)"
info "BOOT-5264: Die 10 am schlechtesten bewerteten Services (nur Analyse):"
systemctl list-units --type=service --state=running --no-legend 2>/dev/null | awk '{print $1}' | while read -r s; do
  printf '%s\t%s\n' "$(systemd-analyze security "$s" --no-pager 2>/dev/null | tail -1 | grep -oE '[0-9]+\.[0-9]+' | head -1)" "$s"
done | sort -rn | head -10 | sed 's/^/      /'
info "Details: systemd-analyze security <service>. Hardening je Service per Drop-in manuell, da anwendungsspezifisch."

###############################################################################
head_ "Passwort-Richtlinien (AUTH-9230, AUTH-9286)"
LD=/etc/login.defs
info "Aktuell: MAX=$(grep -E '^PASS_MAX_DAYS' $LD | awk '{print $2}') MIN=$(grep -E '^PASS_MIN_DAYS' $LD | awk '{print $2}') ENCRYPT_METHOD=$(grep -E '^ENCRYPT_METHOD' $LD | awk '{print $2}') SHA_ROUNDS_MIN=$(grep -E '^SHA_CRYPT_MIN_ROUNDS' $LD | awk '{print $2}')"
info "Betrifft nur NEUE Accounts bzw. neue Passwörter. Bestehende Accounts bleiben unberührt."
if ask "PASS_MAX_DAYS=365, PASS_MIN_DAYS=1, SHA_CRYPT_MIN/MAX_ROUNDS=65536/100000 setzen?" y; then
  backup $LD
  set_kv $LD PASS_MAX_DAYS 365
  set_kv $LD PASS_MIN_DAYS 1
  set_kv $LD SHA_CRYPT_MIN_ROUNDS 65536
  set_kv $LD SHA_CRYPT_MAX_ROUNDS 100000
fi

head_ "Passwortstärke (AUTH-9262)"
if is_installed libpam-passwdqc || is_installed libpam-pwquality; then
  ok "PAM-Passwortstärke-Modul vorhanden"
else
  bad "Kein PAM-Modul für Passwortstärke"
  warn "Neue Passwörter werden danach auf Stärke geprüft. Bestehende Logins bleiben unberührt."
  ask "libpam-pwquality installieren?" y && pkg_install libpam-pwquality
fi

head_ "Accounts analysieren (AUTH-9282, AUTH-9284)"
info "Accounts mit Passwort OHNE Ablaufdatum (nur Analyse):"
awk -F: '$2 ~ /^\$/ {print $1}' /etc/shadow | while read -r u; do
  chage -l "$u" 2>/dev/null | grep -q 'Account expires.*never' && echo "      $u"
done
info "Gesperrte Accounts (Kandidaten zum Entfernen, nur Analyse):"
awk -F: '$2 ~ /^[!*]/ && $2 != "*" && $2 != "!*" && $2 != "!" {print "      "$1}' /etc/shadow
info "Hinweis: Systemkonten mit '*' oder '!' sind normal. Nichts wird automatisch gelöscht oder gesetzt (Ablaufdaten könnten Accounts sperren)."

###############################################################################
head_ "Dateisystem & Kernel (FILE-6310, FILE-6394)"
if findmnt -n /home >/dev/null 2>&1 && [[ "$(findmnt -n -o TARGET --target /home)" == "/home" ]]; then
  ok "FILE-6310: /home ist eigene Partition"
else
  warn "FILE-6310: /home liegt auf dem Root-FS. Nur manuell lösbar (Partitionierung), keine Automatik."
fi

sw=$(sysctl -n vm.swappiness 2>/dev/null)
if [[ "$sw" == "0" ]]; then
  bad "FILE-6394: vm.swappiness=0 (OOM-Killer-Risiko)"
  if ask "vm.swappiness=1 setzen (persistent)?" y; then
    echo "vm.swappiness = 1" | write_file /etc/sysctl.d/99-swappiness.conf
    run sysctl -w vm.swappiness=1
  fi
else
  ok "vm.swappiness=$sw"
fi

###############################################################################
head_ "Kernel-Module (USB-1000, STRG-1846, NETW-3200)"
for m in usb-storage; do
  if ! modinfo "$m" >/dev/null 2>&1; then info "$m nicht vorhanden"; continue; fi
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
    warn "NETW-3200: $m ist AKTIV in Benutzung, wird übersprungen."; continue
  fi
  ask "Protokoll $m sperren (aktuell ungenutzt)?" y && blacklist_mod "$m"
done

###############################################################################
head_ "DNS & Firewall (NAME-4028, FIRE-4513)"
info "NAME-4028: hostname -d = '$(hostname -d 2>/dev/null)'; hostname -f = '$(hostname -f 2>/dev/null)'"
[[ -z "$(hostname -d 2>/dev/null)" ]] && warn "Kein DNS-Domainname. Ggf. FQDN in /etc/hosts und /etc/hostname prüfen (manuell)."
if command -v iptables >/dev/null; then
  info "FIRE-4513: iptables-Regeln mit 0 Paketen (evtl. ungenutzt, nur Analyse):"
  iptables -L -n -v -x 2>/dev/null | awk '$1==0 && $2==0 && $1 ~ /^[0-9]+$/ {print "      "$0}' | head -20
else
  info "iptables nicht installiert"
fi

###############################################################################
head_ "Apache (HTTP-6640, HTTP-6643)"
if is_installed apache2; then
  pkg_item HTTP-6640 "mod_evasive (DoS/Brute-Force-Schutz)" libapache2-mod-evasive n \
    "Kann bei vielen legitimen Anfragen (z. B. hinter Proxy/CDN) Clients blocken."
  pkg_item HTTP-6643 "ModSecurity (WAF)" libapache2-mod-security2 y \
    "Das Paket startet im Modus DetectionOnly (nur loggen, nicht blocken). Das ist sicher."
  if is_installed libapache2-mod-security2 && [[ ! -f /etc/modsecurity/modsecurity.conf ]] && \
     [[ -f /etc/modsecurity/modsecurity.conf-recommended ]]; then
    ask "modsecurity.conf aus Vorlage erstellen (DetectionOnly)?" y && \
      run cp /etc/modsecurity/modsecurity.conf-recommended /etc/modsecurity/modsecurity.conf
  fi
  (( DRY )) || { apache2ctl configtest 2>&1 | tail -1; }
  info "Danach: systemctl reload apache2 (erst nach OK vom configtest)."
else
  info "Apache nicht installiert, übersprungen"
fi

###############################################################################
head_ "SSH-Hardening (SSH-7408)"
SSHD_MAIN=/etc/ssh/sshd_config
DROP=/etc/ssh/sshd_config.d/00-lynis-hardening.conf
if [[ ! -f $SSHD_MAIN ]] || ! command -v sshd >/dev/null; then
  info "Kein sshd installiert, übersprungen"
elif ! grep -Eq '^\s*Include\s+/etc/ssh/sshd_config.d/\*\.conf' $SSHD_MAIN; then
  warn "Keine Include-Zeile für sshd_config.d vorhanden, übersprungen (kein sicherer Drop-in möglich)."
else
  eff() { sshd -T 2>/dev/null | grep -i "^$1 " | awk '{print $2}'; }
  info "Aktuell: logLevel=$(eff loglevel) maxauthtries=$(eff maxauthtries) clientalivecountmax=$(eff clientalivecountmax) tcpkeepalive=$(eff tcpkeepalive) maxsessions=$(eff maxsessions) allowtcpforwarding=$(eff allowtcpforwarding) port=$(eff port)"
  OPTS=()
  if ask "Sichere Gruppe: LogLevel VERBOSE, MaxAuthTries 3, ClientAliveCountMax 2, TCPKeepAlive no?" y; then
    OPTS+=("LogLevel VERBOSE" "MaxAuthTries 3" "ClientAliveCountMax 2" "TCPKeepAlive no")
    warn "MaxAuthTries 3: Bei vielen Keys im ssh-agent ggf. 'IdentitiesOnly yes' beim Client nutzen."
  fi
  ask "MaxSessions 2 (kann Multiplexing/Ansible stören)?" n && OPTS+=("MaxSessions 2")
  ask "AllowTcpForwarding no (bricht SSH-Tunnel/Port-Forwards/ProxyJump)?" n && OPTS+=("AllowTcpForwarding no")
  info "Port-Änderung wird bewusst nicht automatisiert (Firewall/Aussperr-Risiko)."
  if (( ${#OPTS[@]} )); then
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
fi

###############################################################################
head_ "PHP (PHP-2376)"
shopt -s nullglob
PHPDIRS=(/etc/php/*/apache2/conf.d /etc/php/*/fpm/conf.d)
if (( ${#PHPDIRS[@]} == 0 )); then
  info "Keine Web-PHP-Konfiguration gefunden, übersprungen"
else
  warn "allow_url_fopen=Off kann Apps brechen (Updater, Composer-Web, manche CMS-Plugins). CLI bleibt unberührt."
  if ask "allow_url_fopen=Off für apache2/fpm setzen?" n; then
    for d in "${PHPDIRS[@]}"; do
      echo "allow_url_fopen = Off" | write_file "$d/99-hardening-urlfopen.ini"
    done
    info "Danach PHP-FPM bzw. Apache neu laden."
  fi
fi
shopt -u nullglob

###############################################################################
head_ "Logging, Banner, Accounting (LOGG-2154, BANN-*, ACCT-*)"
warn "LOGG-2154: Remote-Logging braucht deinen Ziel-Host, daher keine Automatik. Beispiel: '*.* @@loghost:514' in /etc/rsyslog.d/."
BANNER=$'*** Zugriff nur für autorisierte Benutzer. ***\nAlle Aktivitäten können protokolliert werden. Unbefugter Zugriff ist untersagt\nund kann rechtlich verfolgt werden.\nAuthorized use only. Activity may be monitored and reported.\n'
for f in /etc/issue /etc/issue.net; do
  if grep -qiE 'unbefugt|unauthori|authorized' "$f" 2>/dev/null; then ok "Banner in $f vorhanden"
  else
    bad "Kein Banner in $f"
    if ask "Banner zu $f hinzufügen?" y; then
      if (( DRY )); then echo "   (dry-run) Banner an $f anhängen"; else backup "$f"; printf '\n%s' "$BANNER" >> "$f"; fi
    fi
  fi
done

pkg_item ACCT-9622 "Process Accounting" acct y
if is_installed sysstat; then
  grep -q '^ENABLED="true"' /etc/default/sysstat 2>/dev/null && ok "sysstat aktiv" || {
    bad "ACCT-9626: sysstat installiert, aber nicht aktiviert"
    if ask "sysstat aktivieren?" y; then
      backup /etc/default/sysstat
      run sed -i 's/^ENABLED=.*/ENABLED="true"/' /etc/default/sysstat
      run systemctl enable --now sysstat
    fi; }
else
  bad "ACCT-9626: sysstat fehlt"
  if ask "sysstat installieren und aktivieren?" y; then
    pkg_install sysstat
    (( DRY )) || { sed -i 's/^ENABLED=.*/ENABLED="true"/' /etc/default/sysstat; systemctl enable --now sysstat; }
  fi
fi
pkg_item ACCT-9628 "auditd" auditd y "auditd schreibt Logs. Bei kleinen Platten /var/log/audit beobachten."

###############################################################################
head_ "Zertifikate (CRYP-7902)"
info "Prüfe lokale Zertifikate auf Ablauf innerhalb von 30 Tagen (nur Analyse):"
FOUND=0
while IFS= read -r c; do
  openssl x509 -in "$c" -noout >/dev/null 2>&1 || continue
  FOUND=1
  if openssl x509 -in "$c" -noout -checkend 2592000 >/dev/null 2>&1; then
    ok "$c (läuft ab: $(openssl x509 -in "$c" -noout -enddate | cut -d= -f2))"
  else
    bad "$c LÄUFT BALD AB oder ist abgelaufen: $(openssl x509 -in "$c" -noout -enddate | cut -d= -f2)"
  fi
done < <(find /etc/letsencrypt/live /etc/ssl/local /etc/pki /etc/apache2 /etc/nginx /etc/ssl/certs -maxdepth 3 \( -name '*.pem' -o -name '*.crt' \) \( -type f \) 2>/dev/null | grep -v -E 'fullchain|chain\.pem|privkey')
(( FOUND )) || info "Keine lokalen Zertifikate gefunden"

###############################################################################
head_ "Integrität & Malware (FINT-4350, HRDN-7230)"
pkg_item FINT-4350 "AIDE (File-Integrity)" aide y "Nur Installation. Datenbank-Initialisierung (aideinit) dauert lange, später manuell starten."
if is_installed rkhunter || is_installed chkrootkit; then ok "HRDN-7230: Malware-Scanner vorhanden"
else
  bad "HRDN-7230: Kein Malware-Scanner"
  ask "rkhunter installieren?" y && pkg_install rkhunter
fi

###############################################################################
head_ "Dateirechte & Sysctl (FILE-7524, KRNL-6000)"
info "FILE-7524: Lynis-Details: grep -i 'permission' /var/log/lynis.log. Keine Automatik (Anwendungen könnten brechen)."
info "KRNL-6000: Abweichende sysctl-Werte: grep -i 'sysctl' /var/log/lynis.log | grep -i 'different'."
info "Diese zwei Punkte bitte manuell mit dem Lynis-Log durchgehen."

head_ "Compiler (HRDN-7222)"
warn "Beschränkt gcc/g++/cc/make/as auf root. Bricht Builds für normale Nutzer (pip/npm mit nativen Modulen, DKMS-Nutzer-Builds)."
if ask "Compiler-Rechte für 'others' entfernen?" n; then
  for c in gcc g++ cc c++ as; do
    p=$(command -v "$c" 2>/dev/null) || continue
    p=$(readlink -f "$p"); info "chmod o-rx $p"; run chmod o-rx "$p"
  done
  info "Rückgängig: chmod o+rx <pfad>"
fi

###############################################################################
head_ "Fertig"
ok "Backups: $BK | Log: $LOG"
info "Empfohlen: lynis audit system erneut ausführen und Ergebnis vergleichen."
(( DRY )) && info "Das war ein Dry-Run, es wurde nichts verändert."
