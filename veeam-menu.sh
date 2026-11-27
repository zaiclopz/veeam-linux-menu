#!/usr/bin/env bash
# veeam-menu.sh - instalare Veeam Agent for Linux (Free) + backup complet cu meniu
# Testat pentru Ubuntu/Debian. Ruleaza ca root:  bash veeam-menu.sh
# Nu contine parole: parolele (SMB/FTP) se cer la rulare si nu se salveaza.

CONF=/etc/veeam-menu.conf
VEEAM_REPO_DEB_URL="https://repository.veeam.com/backup/linux/agent/dpkg/debian/public/pool/veeam/v/veeam-release-deb/veeam-release-deb_1.0.9_amd64.deb"
VEEAM_KEYS_URL="https://repository.veeam.com/keys"
TMP_LV_NAME=veeam_tmp
TMP_LV_MNT=/mnt/veeam_tmp
NET_MNT=/mnt/veeam_net
FS_TYPES="ext2 ext3 ext4 xfs btrfs vfat"

# ---------- config ----------
NAME="$(hostname -s)"
DEST_TYPE=""      # local | lvm | smb | nfs
DEST_PATH=""      # director unde scrie Veeam
TMP_VG=""         # VG pentru LV temporar
NET_SRC=""        # //srv/share  sau  srv:/export
NET_USER=""; NET_DOMAIN=""
FTP_HOST=""; FTP_PORT="21"; FTP_USER=""; FTP_DIR="/"
COMPRESSION=3     # 0 none,1 rle,2 lz4,3 zstd3,4 zstd9

[ -f "$CONF" ] && . "$CONF"

save_conf() {
  cat > "$CONF" <<EOF
NAME="$NAME"
DEST_TYPE="$DEST_TYPE"
DEST_PATH="$DEST_PATH"
TMP_VG="$TMP_VG"
NET_SRC="$NET_SRC"
NET_USER="$NET_USER"
NET_DOMAIN="$NET_DOMAIN"
FTP_HOST="$FTP_HOST"
FTP_PORT="$FTP_PORT"
FTP_USER="$FTP_USER"
FTP_DIR="$FTP_DIR"
COMPRESSION="$COMPRESSION"
EOF
  chmod 600 "$CONF"
}

# ---------- helpers ----------
c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_cyn=$'\e[36m'; c_off=$'\e[0m'
info() { echo "${c_cyn}>> $*${c_off}"; }
ok()   { echo "${c_grn}OK: $*${c_off}"; }
warn() { echo "${c_yel}ATENTIE: $*${c_off}"; }
err()  { echo "${c_red}EROARE: $*${c_off}"; }
pause(){ echo; read -rp "Enter pentru a continua..." _; }
ask()  { local p="$1" d="$2" v; read -rp "$p [${d}]: " v; echo "${v:-$d}"; }
yesno(){ local v; read -rp "$1 (d/n) [n]: " v; [[ "$v" =~ ^[dDyY] ]]; }
have_veeam(){ command -v veeamconfig >/dev/null 2>&1; }
repo_name(){ echo "repo-$NAME"; }

need_root() { [ "$(id -u)" -eq 0 ] || { err "Ruleaza ca root (sudo bash $0)"; exit 1; }; }

ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]; }

# Volumele sistemului care trebuie salvate: "device|fstype|mountpoint" (fara loop/tmpfs/snap)
system_volumes() {
  findmnt -rn -o SOURCE,FSTYPE,TARGET | while read -r src fs tgt; do
    src="${src%%[*}"                       # btrfs: /dev/sda2[/@] -> /dev/sda2
    [[ "$src" == /dev/* ]] || continue
    [[ "$src" == /dev/loop* ]] && continue
    [[ " $FS_TYPES " == *" $fs "* ]] || continue
    case "$tgt" in "$TMP_LV_MNT"*|"$NET_MNT"*|/snap/*) continue;; esac
    echo "$src|$fs|$tgt"
  done | sort -u -t'|' -k1,1
}

# Converteste un device in numele acceptat de Veeam (LV -> /dev/vg/lv)
veeam_dev() {
  local d="$1" vg lv
  read -r vg lv < <(lvs --noheadings -o vg_name,lv_name "$d" 2>/dev/null)
  if [ -n "$lv" ]; then echo "/dev/$vg/$lv"; else readlink -f "$d"; fi
}

used_gb() {  # spatiu ocupat total pe volumele sistemului, in GB
  system_volumes | while IFS='|' read -r s f t; do df -BG --output=used "$t" | tail -1; done |
    tr -dc '0-9\n' | awk '{s+=$1} END{print s+0}'
}

# ---------- 1. instalare ----------
install_veeam() {
  local ID ID_LIKE PRETTY_NAME   # nu sursam tot os-release (ar suprascrie NAME)
  eval "$(grep -E '^(ID|ID_LIKE|PRETTY_NAME)=' /etc/os-release)"
  if [[ "$ID" != "ubuntu" && "$ID" != "debian" && "$ID_LIKE" != *debian* ]]; then
    err "Scriptul suporta doar Ubuntu/Debian (detectat: $PRETTY_NAME)"; return
  fi
  local kv; kv="$(uname -r | cut -d- -f1)"
  info "Sistem: $PRETTY_NAME, kernel $(uname -r)"
  if command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    warn "Secure Boot e ACTIV: modulul de snapshot va cere inrolare MOK (parola la instalare + confirmare la reboot)."
  fi
  if have_veeam; then ok "Veeam e deja instalat: $(veeamconfig --version 2>/dev/null | head -1)"; yesno "Reinstalez/actualizez?" || { accept_eula; return; }; fi

  local snap=veeamsnap
  ver_ge "$kv" "5.10" && snap=blksnap
  info "Modul snapshot ales pentru kernel $kv: $snap"

  export DEBIAN_FRONTEND=noninteractive
  command -v wget >/dev/null || apt-get install -y wget
  local deb=/tmp/veeam-release.deb
  wget -qO "$deb" "$VEEAM_REPO_DEB_URL" || { err "Nu pot descarca $VEEAM_REPO_DEB_URL"; return; }
  dpkg -i "$deb" || { err "Repo Veeam nu s-a adaugat"; return; }
  # pachetul release are cheia veche (expirata); repo-ul e semnat acum cu cheile din /keys
  wget -qO /etc/apt/trusted.gpg.d/veeam.gpg "$VEEAM_KEYS_URL/veeam.gpg" || warn "Nu pot descarca veeam.gpg"
  wget -qO /etc/apt/trusted.gpg.d/veeam-deb.gpg "$VEEAM_KEYS_URL/DEB-9BB5AC67.gpg" || warn "Nu pot descarca DEB-9BB5AC67.gpg"
  apt-get update || { err "apt update a esuat"; return; }
  apt-get install -y ca-certificates dkms "linux-headers-$(uname -r)" || warn "headere kernel lipsa? (modulul poate esua la compilare)"
  if ! apt-get install -y "$snap" veeam; then
    err "Instalarea $snap + veeam a esuat (de obicei lipsesc headerele kernelului sau Secure Boot blocheaza modulul)."
    err "Backup-ul complet (volume-level) are nevoie de modulul de snapshot. Rezolva eroarea de mai sus si reincearca."
    return
  fi
  have_veeam && ok "Instalat: $(veeamconfig --version 2>/dev/null | head -1)"
  accept_eula
}

accept_eula() {
  info "Accept licenta Veeam (EULA)..."
  veeamconfig agreement acceptEula
  veeamconfig agreement acceptThirdPartyLicenses
  veeamconfig agreement show | sed 's/^/   /'
}

# ---------- 2. nume ----------
set_name() {
  NAME="$(ask "Nume backup (job + folder pe FTP)" "$NAME")"
  NAME="${NAME// /-}"
  save_conf; ok "Nume: $NAME"
}

# ---------- 3. destinatie ----------
set_dest() {
  echo
  echo "Unde scrie Veeam backup-ul?"
  echo "  1) Folder pe alt disc/partitie (USB, disc 2 etc.)"
  echo "  2) Volum LVM temporar nou (din spatiul liber al unui VG; se sterge la Curatenie)"
  echo "  3) Share SMB/CIFS (Windows/NAS)"
  echo "  4) Share NFS"
  echo "  0) Inapoi"
  local c; read -rp "Alege: " c
  case "$c" in
    1) dest_local ;;
    2) dest_lvm ;;
    3) dest_net smb ;;
    4) dest_net nfs ;;
  esac
}

# verifica sa nu scriem pe un volum vital al sistemului (/, /boot, /var ...)
# (orice alt disc e acceptat si e exclus automat din backup)
dest_is_system() {
  local src m; src="$(findmnt -n -o SOURCE -T "$1" | sed 's/\[.*//')"
  for m in / /boot /boot/efi /usr /var /home /opt /srv /root; do
    [ "$(findmnt -n -o SOURCE "$m" 2>/dev/null | sed 's/\[.*//')" = "$src" ] && return 0
  done
  return 1
}

dest_local() {
  echo; info "Discuri si partitii:"; lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINT | grep -v loop
  local p; p="$(ask "Cale folder destinatie" "${DEST_PATH:-/media/backup}")"
  mkdir -p "$p" || { err "Nu pot crea $p"; return; }
  if dest_is_system "$p"; then
    err "$p este pe un volum care face parte din backup. Alege alt disc sau optiunea LVM temporar."; return
  fi
  df -h "$p"
  DEST_TYPE=local; DEST_PATH="$p"; save_conf; ok "Destinatie: $p"
}

dest_lvm() {
  command -v vgs >/dev/null || { err "LVM nu e instalat pe acest sistem."; return; }
  echo; info "Volume groups (spatiu liber):"
  vgs --noheadings --units g -o vg_name,vg_size,vg_free | sed 's/^/   /'
  local best; best="$(vgs --noheadings --units g --nosuffix -o vg_name,vg_free | sort -k2 -nr | awk 'NR==1{print $1}')"
  [ -z "$best" ] && { err "Nu exista niciun VG."; return; }
  local vg; vg="$(ask "VG" "${TMP_VG:-$best}")"
  local free; free="$(vgs --noheadings --units g --nosuffix -o vg_free "$vg" 2>/dev/null | tr -d ' ' | cut -d. -f1)"
  [ -z "$free" ] && { err "VG $vg nu exista"; return; }
  local used; used="$(used_gb)"
  local sugg=$(( used + 10 ))
  info "Date ocupate pe sistem: ~${used}G, liber in $vg: ${free}G"
  local size; size="$(ask "Marime LV temporar in GB" "$sugg")"
  (( size >= free )) && { err "Nu e destul spatiu liber in $vg"; return; }

  if lvs "$vg/$TMP_LV_NAME" >/dev/null 2>&1; then
    warn "$vg/$TMP_LV_NAME exista deja, il refolosesc."
  else
    lvcreate -y -L "${size}G" -n "$TMP_LV_NAME" "$vg" || { err "lvcreate a esuat"; return; }
    mkfs.ext4 -q -L veeam_tmp "/dev/$vg/$TMP_LV_NAME" || { err "mkfs a esuat"; return; }
  fi
  mkdir -p "$TMP_LV_MNT"
  mountpoint -q "$TMP_LV_MNT" || mount "/dev/$vg/$TMP_LV_NAME" "$TMP_LV_MNT" || { err "mount a esuat"; return; }
  TMP_VG="$vg"; DEST_TYPE=lvm; DEST_PATH="$TMP_LV_MNT"; save_conf
  df -h "$TMP_LV_MNT"; ok "Destinatie: LV temporar $vg/$TMP_LV_NAME montat in $TMP_LV_MNT"
}

dest_net() {
  local t="$1"
  if [ "$t" = smb ]; then
    command -v mount.cifs >/dev/null || apt-get install -y cifs-utils
    NET_SRC="$(ask "Share SMB (//server/share)" "${NET_SRC:-//192.168.0.10/backup}")"
    NET_USER="$(ask "User SMB" "$NET_USER")"
    NET_DOMAIN="$(ask "Domeniu (gol daca nu e)" "$NET_DOMAIN")"
  else
    command -v mount.nfs >/dev/null || apt-get install -y nfs-common
    NET_SRC="$(ask "Export NFS (server:/cale)" "${NET_SRC:-192.168.0.10:/backup}")"
  fi
  DEST_TYPE="$t"; DEST_PATH="$NET_MNT"; save_conf
  net_mount && ok "Destinatie: $t $NET_SRC (montat in $NET_MNT)"
}

net_mount() {
  [[ "$DEST_TYPE" == smb || "$DEST_TYPE" == nfs ]] || return 0
  mountpoint -q "$NET_MNT" && return 0
  mkdir -p "$NET_MNT"
  if [ "$DEST_TYPE" = smb ]; then
    local pw cred; read -rsp "Parola SMB pentru $NET_USER: " pw; echo
    cred="$(mktemp)"; chmod 600 "$cred"
    printf 'username=%s\npassword=%s\n' "$NET_USER" "$pw" > "$cred"
    [ -n "$NET_DOMAIN" ] && echo "domain=$NET_DOMAIN" >> "$cred"
    mount -t cifs "$NET_SRC" "$NET_MNT" -o "credentials=$cred,vers=3.0"; local r=$?
    rm -f "$cred"; unset pw
    [ $r -eq 0 ] || { err "Mount SMB esuat"; return 1; }
  else
    mount -t nfs "$NET_SRC" "$NET_MNT" || { err "Mount NFS esuat"; return 1; }
  fi
}

ensure_dest_mounted() {
  case "$DEST_TYPE" in
    lvm) mountpoint -q "$TMP_LV_MNT" || mount "/dev/$TMP_VG/$TMP_LV_NAME" "$TMP_LV_MNT" ;;
    smb|nfs) net_mount ;;
    local) [ -d "$DEST_PATH" ] ;;
    *) err "Seteaza intai destinatia (optiunea 3)"; return 1 ;;
  esac
}

# ---------- 4. FTP ----------
set_ftp() {
  FTP_HOST="$(ask "Server FTP (fara ftp://)" "$FTP_HOST")"
  FTP_PORT="$(ask "Port" "$FTP_PORT")"
  FTP_USER="$(ask "User" "$FTP_USER")"
  FTP_DIR="$(ask "Folder pe FTP (backup-ul merge in <folder>/$NAME/)" "$FTP_DIR")"
  FTP_DIR="/${FTP_DIR#/}"
  save_conf
  ftp_netrc || return
  info "Test conexiune FTP..."
  if curl -sS --netrc-file "$NETRC" --list-only "ftp://$FTP_HOST:$FTP_PORT${FTP_DIR%/}/" >/dev/null; then
    ok "FTP functioneaza"
  else
    err "Nu ma pot conecta la FTP (verifica user/parola/port)"; rm -f "$NETRC"; unset NETRC
  fi
}

ftp_netrc() {  # parola doar in memorie / fisier temporar 600, nu in config
  [ -n "$NETRC" ] && [ -f "$NETRC" ] && return 0
  [ -z "$FTP_HOST" ] && { err "Seteaza FTP intai (optiunea 4)"; return 1; }
  local pw; read -rsp "Parola FTP pentru $FTP_USER@$FTP_HOST: " pw; echo
  NETRC="$(mktemp)"; chmod 600 "$NETRC"
  printf 'machine %s login %s password %s\n' "$FTP_HOST" "$FTP_USER" "$pw" > "$NETRC"
  unset pw
}

# ---------- 5. backup ----------
run_backup() {
  have_veeam || { err "Veeam nu e instalat (optiunea 1)"; return; }
  ensure_dest_mounted || { err "Destinatia nu e disponibila"; return; }
  if [ "$DEST_TYPE" = local ] && dest_is_system "$DEST_PATH"; then err "Destinatia e pe un volum de sistem"; return; fi

  local repo; repo="$(repo_name)"
  local dsrc; dsrc="$(findmnt -n -o SOURCE -T "$DEST_PATH" | sed 's/\[.*//')"

  # SMB/NFS: imaginea intregului calculator (--backupallsystem)
  # local/LVM: lista de volume, fara volumul pe care se scrie backup-ul
  local scope=() objs="" s f t
  if [[ "$DEST_TYPE" == smb || "$DEST_TYPE" == nfs ]]; then
    objs="TOT CALCULATORUL (--backupallsystem)"; scope=(--backupallsystem)
  else
    while IFS='|' read -r s f t; do
      [ "$s" = "$dsrc" ] && continue
      objs+="${objs:+,}$(veeam_dev "$s")"
    done < <(system_volumes)
    [ -z "$objs" ] && { err "Nu am gasit volume de salvat"; return; }
    scope=(--objects "$objs")
  fi

  echo
  info "Rezumat backup"
  echo "   Nume job     : $NAME"
  echo "   Destinatie   : $DEST_TYPE -> $DEST_PATH ($(df -h --output=avail "$DEST_PATH" | tail -1 | tr -d ' ') liber)"
  echo "   Volume       : $objs"
  echo "   Date ocupate : ~$(used_gb)G (compresie zstd => backup mai mic)"
  yesno "Pornesc backup-ul?" || return

  accept_eula
  # job-ul se recreeaza (setari proaspete); repository-ul se refoloseste daca are aceeasi cale
  veeamconfig job list 2>/dev/null | grep -qw -- "$NAME" && veeamconfig job delete --name "$NAME"
  if veeamconfig repository list 2>/dev/null | grep -w -- "$repo" | grep -qF -- "$DEST_PATH"; then
    info "Refolosesc repository-ul $repo ($DEST_PATH)"
  else
    veeamconfig repository list 2>/dev/null | grep -qw -- "$repo" && \
      { veeamconfig repository delete --name "$repo" || warn "Nu pot sterge vechiul repository $repo"; }
    veeamconfig repository create --name "$repo" --location "$DEST_PATH" || { err "Nu pot crea repository"; return; }
  fi
  veeamconfig job create volumelevel --name "$NAME" --reponame "$repo" "${scope[@]}" \
      --compressionlevel "$COMPRESSION" --maxpoints 2 || { err "Nu pot crea job-ul (daca cere EULA: ruleaza o data 'veeam' si accepta licenta)"; return; }

  local out sid
  out="$(veeamconfig job start --name "$NAME" 2>&1)"; echo "$out"
  sid="$(echo "$out" | grep -o '{[0-9a-fA-F-]*}' | head -1)"
  [ -z "$sid" ] && { err "Job-ul nu a pornit"; return; }

  info "Backup in curs (Ctrl+C opreste doar afisarea, nu backup-ul)..."
  local st unk=0
  while :; do
    st="$(veeamconfig session list 2>/dev/null | grep -F "$sid" | grep -oE 'Running|Starting|Pending|Stopping|Success|Warning|Failed|Stopped' | head -1)"
    printf '\r   %s  stare: %-12s scris: %s   ' "$(date +%T)" "${st:-?}" "$(du -sh "$DEST_PATH" 2>/dev/null | cut -f1)"
    if [ -z "$st" ]; then
      unk=$(( ${unk:-0} + 1 ))
      (( unk > 15 )) && { echo; warn "Nu pot citi starea sesiunii; verifica cu optiunea 7."; return; }
    fi
    case "$st" in Running|Starting|Pending|Stopping|"") sleep 20 ;; *) break ;; esac
  done; echo
  case "$st" in
    Success) ok "Backup reusit." ;;
    Warning) warn "Backup terminat cu avertismente. Vezi log (optiunea 7)." ;;
    *) err "Backup esuat ($st). Vezi log (optiunea 7)."; return ;;
  esac
  last_backup_dir >/dev/null && { info "Fisiere:"; ls -lh "$(last_backup_dir)"; }
  [ -n "$FTP_HOST" ] && yesno "Urc acum backup-ul pe FTP?" && upload_ftp
}

last_backup_dir() {
  local f; f="$(find "$DEST_PATH" -type f -name '*.vbm' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 | cut -d' ' -f2-)"
  [ -z "$f" ] && return 1
  dirname "$f"
}

# ---------- 6. upload ----------
upload_ftp() {
  ensure_dest_mounted || return
  local d; d="$(last_backup_dir)" || { err "Nu gasesc niciun backup in $DEST_PATH"; return; }
  ftp_netrc || return
  local url="ftp://$FTP_HOST:$FTP_PORT${FTP_DIR%/}/$NAME/"
  info "Urc $d -> $url"
  local f fail=0
  for f in "$d"/*; do
    [ -f "$f" ] || continue
    echo "   $(basename "$f") ($(du -h "$f" | cut -f1))"
    local resume=()   # reluare doar pentru fisierele mari de date; .vbm se rescrie complet
    [[ "$f" == *.vbk || "$f" == *.vib ]] && resume=(-C -)
    curl --netrc-file "$NETRC" --ftp-create-dirs --retry 5 --retry-delay 10 "${resume[@]}" \
         -T "$f" "$url" --progress-bar || { err "Upload esuat: $f"; fail=1; }
  done
  [ $fail -eq 0 ] || { warn "Reia optiunea 6: upload-ul continua de unde a ramas."; return; }

  info "Verific marimile pe FTP..."
  local name lsz rsz bad=0
  for f in "$d"/*; do
    [ -f "$f" ] || continue
    name="$(basename "$f")"; lsz="$(stat -c %s "$f")"
    rsz="$(curl -sI --netrc-file "$NETRC" "$url$(printf %s "$name" | sed 's/ /%20/g')" | awk 'tolower($1)=="content-length:"{print $2}' | tr -d '\r')"
    if [ "$lsz" = "$rsz" ]; then ok "$name ($lsz bytes)"; else err "$name local=$lsz ftp=${rsz:-?}"; bad=1; fi
  done
  [ $bad -eq 0 ] && ok "Backup-ul e complet pe FTP in ${FTP_DIR%/}/$NAME/"
}

# ---------- 7. status ----------
show_status() {
  have_veeam || { err "Veeam nu e instalat"; return; }
  info "Job-uri:"; veeamconfig job list
  info "Ultimele sesiuni:"; veeamconfig session list | tail -6
  local sid; sid="$(veeamconfig session list 2>/dev/null | grep -o '{[0-9a-fA-F-]*}' | tail -1)"
  if [ -n "$sid" ] && yesno "Afisez log-ul ultimei sesiuni?"; then
    veeamconfig session log --id "$sid" | tail -40
  fi
  [ -n "$DEST_PATH" ] && mountpoint -q "$DEST_PATH" 2>/dev/null && { info "Destinatie:"; df -h "$DEST_PATH"; }
}

# ---------- 8. curatenie ----------
cleanup() {
  warn "Sterge job-ul '$NAME', repository-ul din Veeam si demonteaza destinatia."
  [ "$DEST_TYPE" = lvm ] && warn "STERGE si LV-ul temporar $TMP_VG/$TMP_LV_NAME cu tot backup-ul local de pe el!"
  yesno "Continui?" || return
  have_veeam && { veeamconfig job delete --name "$NAME"; veeamconfig repository delete --name "$(repo_name)"; }
  case "$DEST_TYPE" in
    lvm)
      umount "$TMP_LV_MNT" 2>/dev/null
      lvremove -y "$TMP_VG/$TMP_LV_NAME" && ok "LV temporar sters" ;;
    smb|nfs) umount "$NET_MNT" 2>/dev/null && ok "Share demontat" ;;
  esac
  [ -n "$NETRC" ] && rm -f "$NETRC"
  DEST_TYPE=""; DEST_PATH=""; save_conf
  ok "Curatenie facuta. (Veeam ramane instalat: apt remove veeam $(dpkg -l | awk '/^ii +(veeamsnap|blksnap) /{print $2}') pentru dezinstalare)"
}

# ---------- meniu ----------
header() {
  clear
  local v="NU"; have_veeam && v="$(veeamconfig --version 2>/dev/null | head -1)"
  echo "================ Veeam Backup - $(hostname) ================"
  echo " Veeam      : $v"
  echo " Nume       : $NAME"
  echo " Destinatie : ${DEST_TYPE:-nesetata} ${DEST_PATH}"
  echo " FTP        : ${FTP_HOST:+$FTP_USER@$FTP_HOST:$FTP_PORT${FTP_DIR%/}/$NAME/}${FTP_HOST:-nesetat}"
  echo " Volume     : $(system_volumes | cut -d'|' -f3 | paste -sd' ')"
  echo "============================================================="
  echo " 1) Instaleaza / verifica Veeam"
  echo " 2) Seteaza numele backup-ului"
  echo " 3) Seteaza destinatia (folder / LVM temporar / SMB / NFS)"
  echo " 4) Seteaza FTP (optional, upload dupa backup)"
  echo " 5) PORNESTE BACKUP COMPLET"
  echo " 6) Urca ultimul backup pe FTP"
  echo " 7) Status / sesiuni / log"
  echo " 8) Curatenie (job, repo, demontare, sterge LV temporar)"
  echo " 0) Iesire"
}

need_root
trap '[ -n "$NETRC" ] && rm -f "$NETRC"' EXIT
while :; do
  header
  read -rp "Alege: " opt
  case "$opt" in
    1) install_veeam; pause ;;
    2) set_name ;;
    3) set_dest; pause ;;
    4) set_ftp; pause ;;
    5) run_backup; pause ;;
    6) upload_ftp; pause ;;
    7) show_status; pause ;;
    8) cleanup; pause ;;
    0) exit 0 ;;
  esac
done
