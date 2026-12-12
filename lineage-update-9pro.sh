#!/bin/bash
# =============================================================================
#  lineage-update-9pro.sh
#  Aggiornamento LineageOS (+ MindTheGapps) per OnePlus 9 Pro  — codename lemonadep
#
#  Cosa fa:
#    1. controlla gli strumenti sul Mac (adb, curl, jq, shasum)
#    2. legge dal telefono: codename, versione LineageOS, Android, patch, GApps, batteria
#    3. cerca l'ultima build ufficiale sull'API di LineageOS
#    4. capisce se è un aggiornamento minore o un salto di versione major
#    5. se serve, cerca le MindTheGapps per la versione di Android giusta
#    6. scarica (con ripresa) e verifica SHA-256 di tutto
#    7. sideload ROM -> (riavvio recovery) -> sideload GApps -> riavvio
#    8. verifica a sistema avviato che la versione installata sia quella attesa
#
#  Uso:
#    ./lineage-update-9pro.sh              aggiornamento guidato
#    ./lineage-update-9pro.sh --dry-run    controlli + download + verifica, NON flasha
#
#  Opzioni:
#    --dry-run        non flasha nulla, si ferma dopo download e verifica
#    --yes            non chiede conferme sul Mac (le azioni sul telefono restano)
#    --force          procede anche se la build è uguale/già installata o batteria bassa
#    --gapps          flasha le GApps anche in un aggiornamento minore
#    --no-gapps       non flasha le GApps (sconsigliato in un salto major se le hai)
#    --workdir DIR    cartella download (default: ~/Downloads/lineage-lemonadep)
#    -h, --help       questo aiuto
#
#  Compatibile con il bash 3.2 di macOS.
# =============================================================================

set -uo pipefail

# ----------------------------------------------------------------- config ----
DEVICE="lemonadep"
DEVICE_NAME="OnePlus 9 Pro"
LINEAGE_API="https://download.lineageos.org/api/v2/devices/${DEVICE}/builds"
LINEAGE_MIRROR="https://mirrorbits.lineageos.org"
GAPPS_ARCH="arm64"
MIN_BATTERY=50
SIDELOAD_TIMEOUT=600     # secondi di attesa per la modalità sideload
BOOT_TIMEOUT=1200        # secondi di attesa per il primo avvio dopo l'aggiornamento

WORKDIR="$HOME/Downloads/lineage-${DEVICE}"
DRY_RUN=0; ASSUME_YES=0; FORCE=0; FORCE_GAPPS=0; NO_GAPPS=0
LOGFILE="/dev/null"

# ----------------------------------------------------------------- output ----
if [ -t 1 ]; then
  C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[36m'; C_W=$'\033[1m'; C_0=$'\033[0m'
else
  C_R=""; C_G=""; C_Y=""; C_B=""; C_W=""; C_0=""
fi

_log()  { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*" >> "$LOGFILE"; }
info()  { printf '%s[i]%s %s\n'  "$C_B" "$C_0" "$*"; _log "INFO  $*"; }
ok()    { printf '%s[✓]%s %s\n'  "$C_G" "$C_0" "$*"; _log "OK    $*"; }
warn()  { printf '%s[!]%s %s\n'  "$C_Y" "$C_0" "$*"; _log "WARN  $*"; }
err()   { printf '%s[✗]%s %s\n'  "$C_R" "$C_0" "$*" >&2; _log "ERROR $*"; }
step()  { printf '\n%s==> %s%s\n' "$C_W" "$*" "$C_0"; _log "STEP  $*"; }
phone() { printf '\n%s📱 SUL TELEFONO:%s %s\n' "$C_Y$C_W" "$C_0" "$*"; _log "PHONE $*"; }
die()   { err "$*"; [ "$LOGFILE" != "/dev/null" ] && err "Log completo: $LOGFILE"; exit 1; }

confirm() {
  [ "$ASSUME_YES" -eq 1 ] && return 0
  local a; read -r -p "$1 [s/N] " a
  case "$a" in s|S|si|Si|SI|y|Y|yes) return 0 ;; *) return 1 ;; esac
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

usage() { sed -n '2,31p' "$0" | sed 's/^#  \{0,1\}//'; exit 0; }

# ---------------------------------------------------------------- argomenti --
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)  DRY_RUN=1 ;;
    --yes)      ASSUME_YES=1 ;;
    --force)    FORCE=1 ;;
    --gapps)    FORCE_GAPPS=1 ;;
    --no-gapps) NO_GAPPS=1 ;;
    --workdir)  shift; [ $# -gt 0 ] || die "--workdir richiede una cartella"; WORKDIR="$1" ;;
    -h|--help)  usage ;;
    *) die "Opzione sconosciuta: $1 (usa --help)" ;;
  esac
  shift
done
[ "$FORCE_GAPPS" -eq 1 ] && [ "$NO_GAPPS" -eq 1 ] && die "--gapps e --no-gapps insieme non hanno senso"

mkdir -p "$WORKDIR" || die "Impossibile creare $WORKDIR"
LOGFILE="$WORKDIR/update-$(date '+%Y%m%d-%H%M%S').log"
: > "$LOGFILE" || die "Impossibile scrivere il log in $WORKDIR"

trap 'echo; warn "Interrotto dall utente."; warn "Se era in corso un sideload: NON scollegare il telefono, guarda lo schermo e riparti dalla recovery."; exit 130' INT

# ============================================================ 1. strumenti ===
check_deps() {
  step "Controllo strumenti sul Mac"
  local missing=0 t
  for t in adb curl jq shasum awk df; do
    if command -v "$t" >/dev/null 2>&1; then
      ok "$t: $(command -v "$t")"
    else
      err "$t non trovato"; missing=1
      case "$t" in
        adb) err "  -> installa i Platform-Tools in ~/tools/platform-tools e aggiungili al PATH" ;;
        jq)  err "  -> macOS 15+ lo include (/usr/bin/jq). Altrimenti scarica 'jq-macos-arm64' da"
             err "     github.com/jqlang/jq/releases, rinominalo 'jq' in ~/tools, chmod +x e"
             err "     xattr -d com.apple.quarantine ~/tools/jq" ;;
      esac
    fi
  done
  [ "$missing" -eq 0 ] || die "Strumenti mancanti"
  adb start-server >/dev/null 2>&1 || die "adb non riesce ad avviare il server"
}

# ============================================================ stato adb ======
adb_state() {
  local out
  out=$(adb -d get-state 2>&1 | tr -d '\r')
  case "$out" in
    *unauthorized*)                          echo unauthorized ;;
    *"more than one"*)                       echo multiple ;;
    *"no devices"*|*"not found"*|*offline*)  echo none ;;
    device|recovery|sideload|bootloader|rescue) echo "$out" ;;
    *)                                       echo unknown ;;
  esac
}

# wait_for_state <stato> <timeout_s> [secondi dopo cui mostrare l'aiuto] [testo aiuto]
wait_for_state() {
  local target="$1" timeout="$2" hint_after="${3:-0}" hint="${4:-}"
  local start now elapsed st hinted=0 last=""
  start=$(date +%s)
  while :; do
    st=$(adb_state)
    [ "$st" = "$target" ] && { printf '\r%60s\r' ''; return 0; }
    now=$(date +%s); elapsed=$((now - start))
    if [ "$st" != "$last" ]; then _log "stato adb: $st"; last="$st"; fi
    if [ "$st" = "multiple" ]; then printf '\n'; die "Più di un dispositivo USB collegato: lasciane solo uno"; fi
    if [ "$st" = "unauthorized" ] && [ "$target" = "device" ] && [ "$hinted" -eq 0 ]; then
      printf '\n'; phone "accetta la richiesta 'Consentire debug USB?' (spunta 'Consenti sempre')"; hinted=1
    fi
    if [ "$hint_after" -gt 0 ] && [ "$elapsed" -ge "$hint_after" ] && [ "$hinted" -eq 0 ] && [ -n "$hint" ]; then
      printf '\n'; phone "$hint"; hinted=1
    fi
    if [ "$elapsed" -ge "$timeout" ]; then printf '\n'; return 1; fi
    printf '\r   in attesa di "%s"... %ds (stato attuale: %s)   ' "$target" "$elapsed" "$st"
    sleep 2
  done
}

getprop() { adb -d shell getprop "$1" 2>/dev/null | tr -d '\r'; }

# ============================================================ 2. telefono ====
check_device() {
  step "Controllo telefono"
  local st; st=$(adb_state)
  case "$st" in
    device) ;;
    none)         die "Nessun telefono collegato via USB (o Debug USB disattivato)" ;;
    multiple)     die "Più di un dispositivo collegato: lasciane solo uno" ;;
    unauthorized) warn "Telefono non autorizzato"
                  wait_for_state device 90 || die "Autorizzazione non concessa" ;;
    recovery|sideload)
      die "Il telefono è in recovery: avvialo nel sistema (Reboot system now) e rilancia lo script" ;;
    *) die "Stato del telefono non gestito: $st" ;;
  esac

  CODENAME=$(getprop ro.lineage.device); [ -n "$CODENAME" ] || CODENAME=$(getprop ro.product.device)
  CUR_VERSION=$(getprop ro.lineage.version)          # es. 24.0-20261123-NIGHTLY-lemonadep
  CUR_RELTYPE=$(getprop ro.lineage.releasetype)      # NIGHTLY / UNOFFICIAL ...
  CUR_ANDROID=$(getprop ro.build.version.release)
  CUR_PATCH=$(getprop ro.build.version.security_patch)
  BATTERY=$(adb -d shell dumpsys battery 2>/dev/null | tr -d '\r' | awk '/level:/{print $2; exit}')

  if adb -d shell pm list packages com.google.android.gms 2>/dev/null | tr -d '\r' | grep -qx 'package:com.google.android.gms'; then
    HAS_GAPPS=1
  else
    HAS_GAPPS=0
  fi

  info "Codename:          ${CODENAME:-?}"
  info "LineageOS:         ${CUR_VERSION:-?} (${CUR_RELTYPE:-?})"
  info "Android:           ${CUR_ANDROID:-?}   patch: ${CUR_PATCH:-?}"
  info "GApps installate:  $([ "$HAS_GAPPS" -eq 1 ] && echo sì || echo no)"
  info "Batteria:          ${BATTERY:-?}%"

  [ "$CODENAME" = "$DEVICE" ] || die "Questo script è solo per $DEVICE_NAME ($DEVICE), trovato: '${CODENAME:-vuoto}'"
  [ -n "$CUR_VERSION" ] || die "Non risulta una ROM LineageOS (ro.lineage.version vuoto)"
  if [ "$(lower "$CUR_RELTYPE")" != "nightly" ]; then
    die "Build '$CUR_RELTYPE' non ufficiale: il percorso di upgrade vale solo per build ufficiali. Segui la guida di installazione del wiki."
  fi

  CUR_MAJOR="${CUR_VERSION%%.*}"
  CUR_DATE=$(printf '%s' "$CUR_VERSION" | cut -d- -f2)
  case "$CUR_DATE" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;; *) die "Non riesco a leggere la data della build da '$CUR_VERSION'" ;; esac
  ok "Telefono riconosciuto: $DEVICE_NAME, LineageOS $CUR_MAJOR del $CUR_DATE"
}

android_for_lineage() {
  case "$1" in 21) echo 14 ;; 22) echo 15 ;; 23) echo 16 ;; 24) echo 17 ;; 25) echo 18 ;; *) echo "" ;; esac
}

# ============================================================ 3. build =======
fetch_latest_build() {
  step "Cerco l'ultima build ufficiale per $DEVICE"
  local json latest file
  json=$(curl -fsSL --retry 3 --retry-delay 3 "$LINEAGE_API") \
    || die "Impossibile contattare l'API LineageOS ($LINEAGE_API)"
  printf '%s' "$json" | jq -e 'type=="array" and length>0' >/dev/null 2>&1 \
    || die "Risposta dell'API inattesa o nessuna build per $DEVICE (il dispositivo è ancora supportato?)"

  latest=$(printf '%s' "$json" | jq -c 'sort_by(.datetime) | last')
  NEW_VERSION=$(printf '%s' "$latest" | jq -r '.version')                 # es. 24.0
  NEW_DATE=$(printf '%s' "$latest" | jq -r '.date' | tr -d '-')           # es. 20261123
  NEW_PATCH=$(printf '%s' "$latest" | jq -r '.os_patch_level // "?"')
  NEW_MAJOR="${NEW_VERSION%%.*}"

  file=$(printf '%s' "$latest" | jq -c '[.files[] | select(.filename | test("^lineage-.*-signed\\.zip$"))][0] // empty')
  [ -n "$file" ] || die "Nella build più recente non trovo lo zip lineage-*-signed.zip"
  ROM_NAME=$(printf '%s' "$file" | jq -r '.filename')
  ROM_SHA=$(lower "$(printf '%s' "$file" | jq -r '.sha256 // empty')")
  ROM_SIZE=$(printf '%s' "$file" | jq -r '.size // 0')
  ROM_URL=$(printf '%s' "$file" | jq -r --arg m "$LINEAGE_MIRROR" '.url // ($m + .filepath)')

  case "$ROM_NAME" in *"-${DEVICE}-"*) ;; *) die "Lo zip '$ROM_NAME' non è per $DEVICE" ;; esac
  [ ${#ROM_SHA} -eq 64 ] || die "L'API non fornisce uno SHA-256 valido per $ROM_NAME"

  info "Ultima build: LineageOS $NEW_VERSION del $NEW_DATE (patch $NEW_PATCH)"
  info "File:         $ROM_NAME ($((ROM_SIZE / 1048576)) MB)"
}

decide_update() {
  step "Confronto con quanto installato"
  if [ "$NEW_MAJOR" -lt "$CUR_MAJOR" ]; then
    die "La build disponibile ($NEW_VERSION) è più vecchia della tua major ($CUR_MAJOR): il downgrade non si fa con questo script"
  fi
  if [ "$NEW_MAJOR" -eq "$CUR_MAJOR" ] && [ "$NEW_DATE" -le "$CUR_DATE" ]; then
    if [ "$FORCE" -eq 1 ]; then
      warn "Sei già all'ultima build ($CUR_DATE), procedo perché hai usato --force"
    else
      ok "Sei già aggiornato (installata $CUR_DATE, ultima $NEW_DATE). Niente da fare."
      exit 0
    fi
  fi

  if [ "$NEW_MAJOR" -gt "$CUR_MAJOR" ]; then UPGRADE_TYPE="major"; else UPGRADE_TYPE="minor"; fi
  NEW_ANDROID=$(android_for_lineage "$NEW_MAJOR")
  info "Tipo aggiornamento: $UPGRADE_TYPE ($CUR_MAJOR -> $NEW_MAJOR)"

  NEED_GAPPS=0
  if [ "$NO_GAPPS" -eq 1 ]; then
    if [ "$HAS_GAPPS" -eq 1 ] && [ "$UPGRADE_TYPE" = "major" ]; then
      warn "Salto major SENZA aggiornare le GApps: le app Google probabilmente smetteranno di funzionare"
      confirm "Confermi di voler procedere senza GApps?" || die "Annullato"
    fi
  elif [ "$HAS_GAPPS" -eq 0 ]; then
    if [ "$FORCE_GAPPS" -eq 1 ]; then
      warn "Le GApps non sono installate: aggiungerle ora richiede un FACTORY RESET."
      warn "Lo script non lo fa per te. Procedo senza GApps."
    else
      info "GApps non installate: non verranno flashate"
    fi
  elif [ "$UPGRADE_TYPE" = "major" ] || [ "$FORCE_GAPPS" -eq 1 ]; then
    NEED_GAPPS=1
  else
    info "Aggiornamento minore: le GApps attuali vengono preservate (addon.d), non serve riflasharle"
  fi

  if [ "$NEED_GAPPS" -eq 1 ] && [ -z "$NEW_ANDROID" ]; then
    die "Non so a quale versione di Android corrisponda LineageOS $NEW_MAJOR: aggiorna la funzione android_for_lineage"
  fi
}

# ============================================================ 4. GApps =======
fetch_gapps() {
  local repo="MindTheGapps/${NEW_ANDROID}.0.0-${GAPPS_ARCH}" json rel asset sumurl
  step "Cerco MindTheGapps per Android $NEW_ANDROID ($GAPPS_ARCH)"
  json=$(curl -fsSL --retry 3 --retry-delay 3 -H "Accept: application/vnd.github+json" \
         "https://api.github.com/repos/${repo}/releases?per_page=15") \
    || die "Impossibile contattare GitHub per $repo (repo inesistente o limite API raggiunto)"

  rel=$(printf '%s' "$json" | jq -c '[.[] | select(.draft == false)] | sort_by(.published_at) | last // empty')
  [ -n "$rel" ] || die "Nessuna release trovata in $repo"
  asset=$(printf '%s' "$rel" | jq -c '[.assets[] | select(.name | test("^MindTheGapps-.*\\.zip$"))][0] // empty')
  [ -n "$asset" ] || die "Nella release più recente di $repo non c'è lo zip"

  GAPPS_NAME=$(printf '%s' "$asset" | jq -r '.name')
  GAPPS_URL=$(printf '%s' "$asset" | jq -r '.browser_download_url')
  GAPPS_SIZE=$(printf '%s' "$asset" | jq -r '.size // 0')
  GAPPS_SHA=$(lower "$(printf '%s' "$asset" | jq -r '.digest // empty' | sed 's/^sha256://')")

  if [ ${#GAPPS_SHA} -ne 64 ]; then
    sumurl=$(printf '%s' "$rel" | jq -r --arg n "${GAPPS_NAME}.sha256sum" '.assets[] | select(.name == $n) | .browser_download_url' | head -n1)
    [ -n "$sumurl" ] && GAPPS_SHA=$(lower "$(curl -fsSL --retry 3 "$sumurl" | awk '{print $1; exit}')")
  fi
  [ ${#GAPPS_SHA} -eq 64 ] || die "Non trovo uno SHA-256 per $GAPPS_NAME: non lo flasho senza verifica"

  case "$GAPPS_NAME" in *"-${NEW_ANDROID}.0.0-${GAPPS_ARCH}-"*) ;; *) die "Lo zip GApps '$GAPPS_NAME' non corrisponde ad Android $NEW_ANDROID $GAPPS_ARCH" ;; esac
  info "GApps: $GAPPS_NAME ($((GAPPS_SIZE / 1048576)) MB)"
}

# ============================================================ 5. download ====
check_space() {
  local need_b=$(( (ROM_SIZE + ${GAPPS_SIZE:-0}) * 11 / 10 )) free_kb
  free_kb=$(df -k "$WORKDIR" | awk 'NR==2{print $4}')
  [ $((free_kb * 1024)) -ge "$need_b" ] || die "Spazio insufficiente in $WORKDIR: servono ~$((need_b / 1048576)) MB"
}

sha_of() { lower "$(shasum -a 256 "$1" | awk '{print $1}')"; }

# download_verify <url> <nome> <sha256>  -> scarica in WORKDIR e verifica
download_verify() {
  local url="$1" name="$2" sha="$3" dest="$WORKDIR/$2" part="$WORKDIR/$2.part" actual
  if [ -f "$dest" ]; then
    info "$name già presente, verifico SHA-256..."
    if [ "$(sha_of "$dest")" = "$sha" ]; then ok "$name: già scaricato e integro"; return 0; fi
    warn "$name presente ma corrotto: lo riscarico"; rm -f "$dest"
  fi
  info "Scarico $name"
  _log "URL: $url"
  if ! curl -fL --retry 3 --retry-delay 5 -C - --progress-bar -o "$part" "$url"; then
    warn "Download interrotto, riprovo da zero"
    rm -f "$part"
    curl -fL --retry 3 --retry-delay 5 --progress-bar -o "$part" "$url" || die "Download di $name fallito"
  fi
  info "Verifico SHA-256 di $name..."
  actual=$(sha_of "$part")
  if [ "$actual" != "$sha" ]; then
    rm -f "$part"
    die "SHA-256 NON corrisponde per $name (atteso $sha, ottenuto $actual). File eliminato."
  fi
  mv "$part" "$dest"
  ok "$name scaricato e verificato"
}

# ============================================================ 6. sideload ====
# sideload_file <percorso> <etichetta>  -> ritorna 0 se installato
sideload_file() {
  local file="$1" label="$2" tmp rc
  tmp=$(mktemp -t lineage-sideload)
  info "Invio $label al telefono (la percentuale qui sotto è quella del trasferimento)"
  adb -d sideload "$file" 2>&1 | tee "$tmp"
  rc=${PIPESTATUS[0]}
  tr '\r' '\n' < "$tmp" >> "$LOGFILE"
  echo

  if [ "$rc" -eq 0 ] || grep -q 'Total xfer' "$tmp"; then
    rm -f "$tmp"; ok "$label: trasferimento completato"; return 0
  fi
  if grep -q 'failed to read command: Success' "$tmp"; then
    rm -f "$tmp"
    warn "$label: adb ha dato 'failed to read command: Success' (spesso al 47%). Di solito l'installazione è riuscita."
    phone "controlla che la recovery dica 'Install completed with status 0' (o che sia tornata al menu senza errori)"
    confirm "Il telefono conferma l'installazione riuscita?" && return 0
    return 1
  fi
  if grep -qiE 'unauthorized|no devices|not found' "$tmp"; then
    rm -f "$tmp"; err "$label: il telefono non era in modalità sideload"; return 1
  fi
  if grep -qi 'signature' "$tmp"; then
    rm -f "$tmp"; err "$label: verifica della firma fallita"; return 1
  fi
  rm -f "$tmp"; err "$label: sideload fallito (codice $rc), vedi il log"; return 1
}

enter_sideload_from_menu() {
  wait_for_state sideload "$SIDELOAD_TIMEOUT" 1 "$1" \
    || die "Il telefono non è entrato in modalità sideload entro $((SIDELOAD_TIMEOUT / 60)) minuti"
  ok "Telefono in modalità sideload"
}

flash() {
  step "Pronto per l'installazione"
  info "ROM:   $ROM_NAME"
  [ "$NEED_GAPPS" -eq 1 ] && info "GApps: $GAPPS_NAME"
  if [ -n "${BATTERY:-}" ] && [ "$BATTERY" -lt "$MIN_BATTERY" ]; then
    if [ "$FORCE" -eq 1 ]; then warn "Batteria al ${BATTERY}%, procedo per --force"
    else die "Batteria al ${BATTERY}%: caricala almeno al ${MIN_BATTERY}% (o usa --force)"; fi
  fi
  warn "Prima di continuare: hai un BACKUP recente (foto, chat, codici 2FA)?"
  warn "Il cavo USB è affidabile e non va staccato fino alla fine."
  [ "$UPGRADE_TYPE" = "major" ] && warn "Salto major: controlla sul wiki LineageOS di lemonadep se serve un firmware OxygenOS specifico."
  confirm "Procedo con l'installazione?" || die "Annullato dall'utente"

  # tiene sveglio il Mac finché lo script è in esecuzione
  caffeinate -dims -w $$ >/dev/null 2>&1 &

  step "Riavvio in modalità sideload"
  adb -d reboot sideload >/dev/null 2>&1 || warn "Il comando di riavvio ha restituito un errore, controllo comunque lo stato"
  info "Su alcune recovery lo schermo resta nero in sideload: è un bug noto, aspetta."
  wait_for_state sideload "$SIDELOAD_TIMEOUT" 120 \
    "se il telefono è nel menu della recovery scegli 'Apply update' -> 'Apply from ADB'" \
    || die "Il telefono non è entrato in modalità sideload. Avvialo in recovery e scegli Apply update -> Apply from ADB, poi rilancia."
  ok "Telefono in modalità sideload"

  step "Installazione ROM"
  info "Lo step 2/2 sul telefono può durare 10-20 minuti: è normale."
  sideload_file "$WORKDIR/$ROM_NAME" "ROM" || die "Installazione della ROM non riuscita. NON riavviare nel sistema: rientra in sideload e rilancia, o reinstalla la build precedente."

  if [ "$NEED_GAPPS" -eq 1 ]; then
    step "Installazione GApps"
    phone "se chiede di riavviare in recovery per installare add-on rispondi YES; altrimenti Advanced -> Reboot to recovery.
         Poi, a recovery riavviata: Apply update -> Apply from ADB.
         NON scegliere 'Reboot system now' adesso."
    enter_sideload_from_menu "Apply update -> Apply from ADB (dopo il riavvio della recovery)"
    phone "quando compare l'avviso 'Signature verification failed' scegli YES / Continue: per le GApps è normale"
    sideload_file "$WORKDIR/$GAPPS_NAME" "GApps" \
      || die "Installazione GApps non riuscita. NON avviare il sistema: rientra in Apply from ADB e rilancia 'adb -d sideload $WORKDIR/$GAPPS_NAME'"
  else
    phone "se la recovery chiede di installare add-on rispondi NO"
  fi

  step "Riavvio nel sistema"
  phone "torna al menu principale della recovery e scegli 'Reboot system now'"
  info "Il primo avvio dopo l'aggiornamento può richiedere diversi minuti."
  wait_for_state device "$BOOT_TIMEOUT" \
    || die "Il telefono non è tornato raggiungibile da adb entro $((BOOT_TIMEOUT / 60)) min. Se è avviato, controlla Debug USB e rilancia con --dry-run per la verifica."
  local i=0
  while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 120 ]; do
    printf '\r   attendo il completamento del boot... %ds ' $((i * 5)); sleep 5; i=$((i + 1))
  done
  printf '\n'
}

# ============================================================ 7. verifica ====
verify() {
  step "Verifica finale"
  local v a p good=1
  v=$(getprop ro.lineage.version); a=$(getprop ro.build.version.release); p=$(getprop ro.build.version.security_patch)
  info "LineageOS: $v   Android: $a   patch: $p"
  case "$v" in
    "${NEW_VERSION}-${NEW_DATE}-"*) ok "Versione installata corretta" ;;
    *) err "Versione attesa ${NEW_VERSION}-${NEW_DATE}, trovata '$v'"; good=0 ;;
  esac
  if [ "$NEED_GAPPS" -eq 1 ] || [ "$HAS_GAPPS" -eq 1 ]; then
    if adb -d shell pm list packages com.google.android.gms 2>/dev/null | tr -d '\r' | grep -qx 'package:com.google.android.gms'; then
      ok "Google Play Services presenti"
    else
      err "Google Play Services NON trovati"; good=0
    fi
  fi
  if [ "$good" -eq 1 ]; then
    ok "Aggiornamento completato. Apri il Play Store e le app importanti (banca, 2FA) per un controllo."
  else
    die "Verifica non superata"
  fi
  info "Log: $LOGFILE"
}

# ================================================================== main =====
printf '%sAggiornamento LineageOS — %s (%s)%s\n' "$C_W" "$DEVICE_NAME" "$DEVICE" "$C_0"
[ "$DRY_RUN" -eq 1 ] && warn "Modalità --dry-run: nessuna modifica al telefono"
info "Cartella di lavoro: $WORKDIR"

check_deps
check_device
fetch_latest_build
decide_update
GAPPS_SIZE=0
[ "$NEED_GAPPS" -eq 1 ] && fetch_gapps

step "Download e verifica"
check_space
download_verify "$ROM_URL" "$ROM_NAME" "$ROM_SHA"
[ "$NEED_GAPPS" -eq 1 ] && download_verify "$GAPPS_URL" "$GAPPS_NAME" "$GAPPS_SHA"

if [ "$DRY_RUN" -eq 1 ]; then
  step "Dry run completato"
  ok "Tutto pronto: rilancia senza --dry-run per installare."
  info "Log: $LOGFILE"
  exit 0
fi

flash
verify
