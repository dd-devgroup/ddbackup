#!/usr/bin/env bash
# ddbackup — бэкап конфигов сервера в Telegram (шифрование, прокси, ротация)
#
# Запуск одной командой (ставит себя в /usr/local/bin/ddbackup и открывает меню):
#   bash <(curl -Ls https://raw.githubusercontent.com/fxfuren/ddbackup/main/ddbackup.sh)
# Потом просто: ddbackup
# Команды: setup | run [--no-send] | test | status | edit | timer install|remove|status | decrypt <файл> [ключ] [выход] | update | uninstall
set -Eeuo pipefail

ETC=${DDB_ETC:-/etc/ddbackup}
STATE_DIR=${DDB_STATE:-/var/lib/ddbackup}
LOG=${DDB_LOG:-/var/log/ddbackup.log}
CONF=$ETC/ddbackup.conf
PATHS_FILE=$ETC/paths.list
EXCL_FILE=$ETC/exclude.list
STATE=$STATE_DIR/sent.tsv      # epoch \t chat_id \t id1,id2 \t имя
LAST_OK=$STATE_DIR/last_ok
LOCK=${DDB_LOCK:-/run/ddbackup.lock}
SELF=/usr/local/bin/ddbackup
SCRIPT_URL=${DDB_URL:-https://raw.githubusercontent.com/dd-devgroup/ddbackup/refs/heads/main/ddbackup.sh}

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG" >&2; }
die() { log "ERROR: $*"; exit 1; }
need_root() { [[ $EUID -eq 0 ]] || die "запускай от root"; }

load_conf() {
  [[ -f $CONF ]] || die "нет $CONF, сначала: ddbackup setup"
  # shellcheck disable=SC1090
  source "$CONF"
  : "${BOT_TOKEN:?BOT_TOKEN не задан}" "${CHAT_ID:?CHAT_ID не задан}"
  : "${HOST_LABEL:=$(hostname)}" "${PROXY_MODE:=none}" "${PROXY_URL:=}" "${BACKUP_TIME:=04:00}"
  : "${RETENTION_DAYS:=7}" "${CHUNK_MB:=45}" "${KEY_FILE:=$ETC/key}" "${THREAD_ID:=}"
  mkdir -p "$STATE_DIR"
}

ask() { # ask VAR "вопрос" "по умолчанию"
  local __v=$1 __p=$2 __d=${3-} __a=
  read -r -p "$__p${__d:+ [$__d]}: " __a || true
  printf -v "$__v" '%s' "${__a:-$__d}"
}

# ---------- Telegram ----------
ACTIVE_PROXY=""
tg() { # tg метод [аргументы curl]; токен не светится в ps
  local m=$1; shift
  local px=()
  [[ -n $ACTIVE_PROXY ]] && px=(--proxy "$ACTIVE_PROXY")
  curl -sS -m "${CURL_TIMEOUT:-600}" "${px[@]}" \
    -K <(printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$BOT_TOKEN" "$m") "$@"
}

choose_proxy() {
  ACTIVE_PROXY=""
  case $PROXY_MODE in
    none) ;;
    proxy) ACTIVE_PROXY=$PROXY_URL ;;
    auto)
      if ! CURL_TIMEOUT=10 tg getMe >/dev/null 2>&1; then
        ACTIVE_PROXY=$PROXY_URL
        log "Telegram напрямую недоступен, иду через прокси $PROXY_URL"
      fi ;;
    *) die "неизвестный PROXY_MODE=$PROXY_MODE" ;;
  esac
  if [[ $PROXY_MODE != none && -z $ACTIVE_PROXY && $PROXY_MODE == proxy ]]; then die "PROXY_URL пуст"; fi
}

send_doc() { # send_doc файл подпись -> печатает message_id
  local f=$1 cap=$2 out
  local extra=()
  [[ -n $THREAD_ID ]] && extra+=(-F "message_thread_id=$THREAD_ID")
  out=$(tg sendDocument -F "chat_id=$CHAT_ID" "${extra[@]}" -F "caption=$cap" -F "document=@$f") || return 1
  grep -q '"ok":true' <<<"$out" || { log "Telegram ответил: $out"; return 1; }
  grep -o '"message_id":[0-9]*' <<<"$out" | head -1 | cut -d: -f2
}

# ---------- архив ----------
sysdump() {
  local d=$1; mkdir -p "$d/files"
  crontab -l >"$d/crontab-root.txt" 2>/dev/null || true
  ufw status verbose >"$d/ufw-status.txt" 2>&1 || true
  docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' >"$d/docker-ps.txt" 2>&1 || true
  sysctl -a 2>/dev/null | grep -E 'tcp_congestion_control|default_qdisc|ip_forward' >"$d/sysctl-key.txt" || true
  local f
  for f in /etc/ufw/user.rules /etc/ufw/user6.rules /etc/sysctl.conf /etc/sysctl.d /etc/crontab /etc/cron.d \
           /etc/ssh/sshd_config /etc/ssh/sshd_config.d \
           "$PATHS_FILE" "$EXCL_FILE" /etc/systemd/system/ddbackup.service /etc/systemd/system/ddbackup.timer; do
    [[ -e $f ]] && cp -a --parents "$f" "$d/files/" 2>/dev/null || true
  done
}

build_archive() { # результат: переменная ARCH (зашифрованный файл)
  local ts incl=() excl=() p rc=0
  ts=$(date +%Y%m%d-%H%M%S)
  WORK=$(mktemp -d /var/tmp/ddbackup.XXXXXX)
  mkdir -p "$WORK/stage/_system"
  sysdump "$WORK/stage/_system"

  [[ -f $PATHS_FILE ]] || die "нет $PATHS_FILE"
  while IFS= read -r p; do
    [[ -z $p || $p == \#* ]] && continue
    if [[ -e $p ]]; then incl+=("${p#/}"); else log "WARN: путь $p не существует, пропускаю"; fi
  done <"$PATHS_FILE"
  [[ ${#incl[@]} -gt 0 ]] || die "нечего бэкапить"
  if [[ -f $EXCL_FILE ]]; then
    while IFS= read -r p; do
      [[ -z $p || $p == \#* ]] && continue
      excl+=(--exclude="${p#/}")
    done <"$EXCL_FILE"
  fi

  local plain="$WORK/${HOST_LABEL}-${ts}.tar.gz"
  tar -czf "$plain" --warning=no-file-changed -C / "${excl[@]}" "${incl[@]}" -C "$WORK/stage" _system || rc=$?
  [[ $rc -le 1 ]] || die "tar завершился с кодом $rc"

  [[ -s $KEY_FILE ]] || die "нет ключа шифрования $KEY_FILE (ddbackup setup). Без шифрования не отправляю: в архиве .env, ключи и токены"
  ARCH="$plain.enc"
  openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass "file:$KEY_FILE" -in "$plain" -out "$ARCH"
  rm -f "$plain"
}

# ---------- ротация ----------
prune() {
  [[ -f $STATE ]] || return 0
  local now cutoff hard keep=() line ts chat ids name id ok
  now=$(date +%s); cutoff=$((now - RETENTION_DAYS * 86400)); hard=$((now - (RETENTION_DAYS + 3) * 86400))
  while IFS=$'\t' read -r ts chat ids name; do
    [[ -z $ts ]] && continue
    if (( ts >= cutoff )); then keep+=("$ts"$'\t'"$chat"$'\t'"$ids"$'\t'"$name"); continue; fi
    ok=1
    for id in ${ids//,/ }; do
      if ! tg deleteMessage -d "chat_id=$chat" -d "message_id=$id" 2>/dev/null | grep -q '"ok":true'; then ok=0; fi
    done
    if (( ok )); then
      log "удалён старый бэкап: $name"
    elif (( ts >= hard )); then
      keep+=("$ts"$'\t'"$chat"$'\t'"$ids"$'\t'"$name")
      log "WARN: не смог удалить $name, повторю в следующий раз"
    else
      log "WARN: $name не удаляется (скорее всего старше 48ч), убираю из учёта, удали вручную"
    fi
  done <"$STATE"
  if [[ ${#keep[@]} -gt 0 ]]; then printf '%s\n' "${keep[@]}" >"$STATE.tmp"; else : >"$STATE.tmp"; fi
  mv "$STATE.tmp" "$STATE"
}

# ---------- команды ----------
cmd_run() {
  local nosend=0; [[ ${1-} == --no-send ]] && nosend=1
  load_conf
  exec 9>"$LOCK"; flock -n 9 || die "уже выполняется другой запуск"
  trap 'rm -rf "${WORK:-}"' EXIT
  build_archive
  local size sum name; size=$(stat -c %s "$ARCH"); sum=$(sha256sum "$ARCH" | cut -c1-16); name=$(basename "$ARCH")
  log "архив: $name, $((size / 1024)) КБ, sha256=$sum…"

  if (( nosend )); then
    mkdir -p "$STATE_DIR/out"; mv "$ARCH" "$STATE_DIR/out/"; log "--no-send: лежит в $STATE_DIR/out/$name"; return 0
  fi

  choose_proxy
  local files=("$ARCH") limit=$((CHUNK_MB * 1024 * 1024))
  if (( size > limit )); then
    split -b "${CHUNK_MB}M" -d -a 3 "$ARCH" "$ARCH.part"
    mapfile -t files < <(ls "$ARCH".part*)
    log "больше ${CHUNK_MB} МБ, режу на ${#files[@]} частей"
  fi

  local ids=() f id i n=${#files[@]} try cap
  for i in "${!files[@]}"; do
    f=${files[$i]}; cap="$HOST_LABEL $(date '+%F %H:%M') | $(basename "$f") | $((i + 1))/$n | sha256(всего)=$sum"
    id=""
    for try in 1 2 3; do
      id=$(send_doc "$f" "$cap") && break || { log "отправка не удалась (попытка $try/3)"; id=""; sleep $((try * 10)); }
    done
    [[ -n $id ]] || die "не удалось отправить $(basename "$f")"
    ids+=("$id")
  done
  printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$CHAT_ID" "$(IFS=,; echo "${ids[*]}")" "$name" >>"$STATE"
  date +%s >"$LAST_OK"
  log "отправлено: $name (${n} шт.)"
  prune   # только после успешной отправки нового
}

cmd_test() {
  load_conf; choose_proxy
  local extra=(); [[ -n $THREAD_ID ]] && extra+=(-d "message_thread_id=$THREAD_ID")
  tg sendMessage -d "chat_id=$CHAT_ID" "${extra[@]}" --data-urlencode "text=ddbackup test: $HOST_LABEL, $(date '+%F %T')" | grep -q '"ok":true' \
    && log "тест ок (прокси: ${ACTIVE_PROXY:-нет})" || die "Telegram не принял сообщение, проверь токен/chat_id/прокси"
}

cmd_status() {
  load_conf
  echo "сервер:      $HOST_LABEL"
  echo "время:       $BACKUP_TIME (время сервера), хранить $RETENTION_DAYS дн."
  echo "прокси:      $PROXY_MODE ${PROXY_URL:+($PROXY_URL)}"
  echo "ключ:        $KEY_FILE $([[ -s $KEY_FILE ]] && echo ok || echo ОТСУТСТВУЕТ)"
  if [[ -f $LAST_OK ]]; then echo "последний ок: $(date -d @"$(cat "$LAST_OK")" '+%F %T')"; else echo "последний ок: ещё не было"; fi
  echo "в учёте:     $( [[ -f $STATE ]] && wc -l <"$STATE" || echo 0 ) бэкапов"
  systemctl list-timers ddbackup.timer --no-pager 2>/dev/null | head -3 || true
  echo "--- пути:"; grep -vE '^\s*(#|$)' "$PATHS_FILE" || true
}

cmd_edit() { need_root; "${EDITOR:-nano}" "$PATHS_FILE"; "${EDITOR:-nano}" "$EXCL_FILE"; }

cmd_timer() {
  need_root; load_conf
  case ${1-} in
    install)
      cat >/etc/systemd/system/ddbackup.service <<EOF
[Unit]
Description=ddbackup: бэкап конфигов в Telegram
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SELF run
Nice=10
IOSchedulingClass=idle
EOF
      cat >/etc/systemd/system/ddbackup.timer <<EOF
[Unit]
Description=ddbackup daily

[Timer]
OnCalendar=*-*-* ${BACKUP_TIME}:00
Persistent=true
RandomizedDelaySec=60

[Install]
WantedBy=timers.target
EOF
      systemctl daemon-reload; systemctl enable --now ddbackup.timer
      systemctl list-timers ddbackup.timer --no-pager | head -3 ;;
    remove) systemctl disable --now ddbackup.timer; rm -f /etc/systemd/system/ddbackup.{service,timer}; systemctl daemon-reload ;;
    status|"") systemctl status ddbackup.timer --no-pager || true; journalctl -u ddbackup.service -n 15 --no-pager || true ;;
    *) die "timer install|remove|status" ;;
  esac
}

cmd_decrypt() { # работает без конфига, годится для чистого сервера
  local in=${1-} key=${2:-$ETC/key} out=${3-}
  [[ -f $in ]] || die "использование: ddbackup decrypt файл.enc [ключ] [выход.tar.gz]  (части .partNNN сначала склей: cat x.enc.part* > x.enc)"
  out=${out:-${in%.enc}}
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass "file:$key" -in "$in" -out "$out"
  echo "готово: $out  (распаковка: tar -xzf $out -C /)"
}

cmd_setup() {
  need_root; mkdir -p "$ETC" "$STATE_DIR"; chmod 700 "$ETC"
  # shellcheck disable=SC1090
  [[ -f $CONF ]] && source "$CONF" || true
  local pm pdef=2
  ask BOT_TOKEN "Токен бота-хранилища" "${BOT_TOKEN:-}"
  ask CHAT_ID "chat_id чата/канала" "${CHAT_ID:-}"
  ask THREAD_ID "ID топика (пусто, если не нужен)" "${THREAD_ID:-}"
  ask HOST_LABEL "Метка сервера в названии файла" "${HOST_LABEL:-$(hostname)}"
  echo "Прокси к Telegram: 1) не использовать  2) авто (напрямую, при неудаче через прокси)  3) всегда через прокси"
  case ${PROXY_MODE:-auto} in none) pdef=1;; proxy) pdef=3;; esac
  ask pm "Выбор" "$pdef"
  case $pm in 1) PROXY_MODE=none;; 3) PROXY_MODE=proxy;; *) PROXY_MODE=auto;; esac
  if [[ $PROXY_MODE != none ]]; then ask PROXY_URL "URL прокси (socks5h://host:port или http://host:port)" "${PROXY_URL:-socks5h://127.0.0.1:1080}"; else PROXY_URL=${PROXY_URL:-}; fi
  ask BACKUP_TIME "Время бэкапа HH:MM (по времени сервера)" "${BACKUP_TIME:-04:00}"
  ask RETENTION_DAYS "Хранить дней" "${RETENTION_DAYS:-7}"
  ask CHUNK_MB "Размер части, МБ (лимит Bot API 50)" "${CHUNK_MB:-45}"
  KEY_FILE=${KEY_FILE:-$ETC/key}
  if [[ ! -s $KEY_FILE ]]; then
    umask 077; openssl rand -base64 33 >"$KEY_FILE"
    echo; echo "=== КЛЮЧ ШИФРОВАНИЯ (сохрани В ДРУГОМ МЕСТЕ: менеджер паролей, не на этот сервер и не в этот чат) ==="
    cat "$KEY_FILE"; echo "=== Без него бэкапы нельзя расшифровать, а при потере сервера файл $KEY_FILE пропадёт вместе с ним ==="; echo
  fi
  [[ -f $PATHS_FILE ]] || cat >"$PATHS_FILE" <<'EOF'
# что бэкапим, по одному пути в строке
/opt/nginx
/opt/remnanode
/opt/ddvpn-telegram-bot
/opt/rw-pair
/var/www
EOF
  [[ -f $EXCL_FILE ]] || cat >"$EXCL_FILE" <<'EOF'
# исключения (шаблоны tar)
/opt/ddvpn-telegram-bot/.logs
/opt/ddvpn-telegram-bot/backups
*.log
node_modules
.git
EOF
  local v
  { echo "# ddbackup, $(date -Is)"
    for v in BOT_TOKEN CHAT_ID THREAD_ID HOST_LABEL PROXY_MODE PROXY_URL BACKUP_TIME RETENTION_DAYS CHUNK_MB KEY_FILE; do
      printf '%s=%q\n' "$v" "${!v:-}"
    done; } >"$CONF"
  chmod 600 "$CONF" "$KEY_FILE"
  log "конфиг записан в $CONF; пути: $PATHS_FILE, исключения: $EXCL_FILE"
  ask v "Отправить тестовое сообщение сейчас? (y/n)" y
  [[ $v == y ]] && cmd_test
  ask v "Включить ежедневный таймер? (y/n)" y
  [[ $v == y ]] && cmd_timer install
  echo "Дальше: ddbackup run   (первый ручной запуск), ddbackup status"
}

bootstrap() { # при запуске через bash <(curl ...) ставит себя в систему и перезапускается оттуда
  [[ $0 == "$SELF" || -n ${DDB_NO_BOOTSTRAP:-} ]] && return 0
  need_root
  local t
  for t in curl openssl tar flock; do
    command -v "$t" >/dev/null || { apt-get update -qq && apt-get install -y -qq curl openssl tar util-linux; break; }
  done
  if curl -fsSL "$SCRIPT_URL" -o "$SELF.new" 2>/dev/null && bash -n "$SELF.new"; then :
  elif [[ -f $0 ]]; then cp "$0" "$SELF.new"; log "WARN: не скачался $SCRIPT_URL, ставлю из локального файла"
  else die "не удалось скачать $SCRIPT_URL"; fi
  install -m755 "$SELF.new" "$SELF"; rm -f "$SELF.new"
  log "установлен $SELF"
  exec "$SELF" "$@"
}

cmd_update() {
  need_root
  curl -fsSL "$SCRIPT_URL" -o "$SELF.new" || die "не скачался $SCRIPT_URL"
  bash -n "$SELF.new" || die "скачанный файл повреждён, обновление отменено"
  install -m755 "$SELF.new" "$SELF"; rm -f "$SELF.new"; log "обновлено"
}

cmd_uninstall() {
  need_root
  systemctl disable --now ddbackup.timer 2>/dev/null || true
  rm -f /etc/systemd/system/ddbackup.{service,timer} "$SELF"; systemctl daemon-reload 2>/dev/null || true
  echo "Удалены команда и таймер. Остались $ETC (конфиг и ключ) и $STATE_DIR: убери вручную, если не нужны."
}

cmd_menu() {
  need_root
  [[ -f $CONF ]] || { cmd_setup; return; }
  local c
  while true; do
    cat <<'EOF'

=== ddbackup ===
 1) Сделать бэкап сейчас
 2) Статус
 3) Настройки (токен, прокси, время, срок хранения)
 4) Пути и исключения
 5) Тест Telegram
 6) Включить/обновить ежедневный таймер
 7) Расшифровать файл
 8) Обновить скрипт
 9) Удалить скрипт и таймер
 0) Выход
EOF
    read -r -p "> " c || return 0
    case $c in
      1) (cmd_run) || true ;;
      2) (cmd_status) || true ;;
      3) (cmd_setup) || true ;;
      4) cmd_edit ;;
      5) (cmd_test) || true ;;
      6) (cmd_timer install) || true ;;
      7) read -r -p "файл .enc: " f; read -r -p "ключ [$ETC/key]: " k; (cmd_decrypt "$f" "${k:-$ETC/key}") || true ;;
      8) (cmd_update) || true ;;
      9) cmd_uninstall; return 0 ;;
      0|q) return 0 ;;
    esac
  done
}

bootstrap "$@"

case ${1-} in
  "") cmd_menu ;;
  setup) cmd_setup ;;
  run) shift; need_root; cmd_run "$@" ;;
  test) cmd_test ;;
  status) cmd_status ;;
  edit) cmd_edit ;;
  timer) shift; cmd_timer "$@" ;;
  decrypt) shift; cmd_decrypt "$@" ;;
  update) cmd_update ;;
  uninstall) cmd_uninstall ;;
  *) sed -n '2,8p' "$0"; exit 1 ;;
esac
