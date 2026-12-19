#!/usr/bin/env bash
# ddbackup | Linux, Bash 4.4+, GNU tar/coreutils, openssl, curl, jq, flock
set -Eeuo pipefail
umask 077
unset TAR_OPTIONS
ETC=${DDB_ETC:-/etc/ddbackup}
DATA=${DDB_STATE:-/var/lib/ddbackup}
LOG=${DDB_LOG:-/var/log/ddbackup.log}
LOCK=${DDB_LOCK:-/run/ddbackup.lock}
CONF=$ETC/ddbackup.conf
PATHS=$ETC/paths.list
EXCL=$ETC/exclude.list
STATE=$DATA/sent.tsv
SELF=/usr/local/bin/ddbackup
URL=${DDB_URL:-https://raw.githubusercontent.com/dd-devgroup/ddbackup/main/ddbackup.sh}
UNIT=/etc/systemd/system/ddbackup
WORK= TMP= CYAN= GREEN= RED= RESET=
if [[ -t 1 && ${TERM:-dumb} != dumb && ! -v NO_COLOR ]]; then
  CYAN=$'\e[1;36m'; GREEN=$'\e[1;32m'; RED=$'\e[1;31m'; RESET=$'\e[0m'
fi
cleanup() {
  if [[ -n $TMP ]]; then rm -f -- "$TMP"; fi
  if [[ -n $WORK ]]; then rm -rf -- "$WORK"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
title() { printf '\n%s  DDBACKUP  /  %s%s\n\n' "$CYAN" "$1" "$RESET"; }
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG" >&2; }
die() { printf '%sОшибка: %s%s\n' "$RED" "$*" "$RESET" >&2; exit 1; }
root() { (( EUID == 0 )) || die 'Запустите через sudo'; }
lock() { exec 9>"$LOCK"; flock -n 9 || die 'Другая операция ещё выполняется'; }
require() {
  local x
  for x; do command -v "$x" >/dev/null || die "Нет $x. Debian/Ubuntu: apt install curl jq openssl tar gzip util-linux coreutils"; done
}
ask() {
  local val hint=${3:-} opts=()
  if [[ ${4:-} == secret ]]; then
    opts=(-s); if [[ -n $hint ]]; then hint='Enter: оставить'; fi
  fi
  printf '%s%s: ' "$2" "${hint:+ [$hint]}" >&2
  IFS= read -r "${opts[@]}" val || exit 1
  if ((${#opts[@]})); then printf '\n' >&2; fi
  printf -v "$1" '%s' "${val:-${3:-}}"
}
yesno() { local a; ask a "$1 (y/n)" n; [[ ${a,,} =~ ^(y|yes)$ ]]; }

fields=(BOT_TOKEN CHAT_ID THREAD_ID HOST_LABEL PROXY_MODE PROXY_URL BACKUP_TIME RETENTION_DAYS CHUNK_MB KEY_FILE TARGET REMOTES)
TARGET=telegram REMOTES=
BOT_TOKEN= CHAT_ID= THREAD_ID= HOST_LABEL=$(hostname) PROXY_MODE=none PROXY_URL=
BACKUP_TIME=04:00 RETENTION_DAYS=7 CHUNK_MB=45 KEY_FILE=$ETC/key
read_config() {
  local line k v
  [[ -f $CONF ]] || die 'Сначала выполните ddbackup setup'
  # Старый printf %q: снимаем обратные слеши, не выполняя shell-код.
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -z $line || $line == '#'* ]] && continue
    k=${line%%=*}; v=${line#*=}
    [[ $k =~ ^[A-Z_]+$ && " ${fields[*]} " == *" $k "* && $line == *=* ]] || die 'Некорректная строка конфигурации'
    [[ $v != "''" ]] || v=
    [[ $v != \$\'* ]] || die "Недопустимые управляющие символы: $k"
    printf -v "$k" '%s' "${v//\\/}"
  done < "$CONF"
}
validate_tg() {
  [[ $BOT_TOKEN =~ ^[0-9]+:[a-zA-Z0-9_-]+$ ]] || die 'Неверный формат токена'
  [[ $CHAT_ID =~ ^(-?[1-9][0-9]*|@[A-Za-z0-9_]+)$ ]] || die 'Неверный chat_id'
  [[ -z $THREAD_ID || $THREAD_ID =~ ^[1-9][0-9]*$ ]] || die 'Неверный ID топика'
}
validate() {
  case $TARGET in
    telegram) validate_tg ;;
    local) : ;;
    s3) [[ $REMOTES =~ ^[a-zA-Z0-9_-]+:[a-zA-Z0-9._/-]+(,[a-zA-Z0-9_-]+:[a-zA-Z0-9._/-]+){0,4}$ && $REMOTES != *..* && $REMOTES != *:/* ]] || die 'Укажите 1..5 адресов remote:bucket/path через запятую' ;;
    *) die 'Неизвестное назначение' ;;
  esac
  [[ $HOST_LABEL =~ ^[[:alnum:]_][[:alnum:]_.-]{0,79}$ ]] || die 'Метка: буквы, цифры, точка, дефис, подчёркивание'
  [[ $BACKUP_TIME =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die 'Ожидается время 00:00..23:59'
  [[ $CHUNK_MB =~ ^([1-9]|[1-3][0-9]|4[0-7])$ ]] || die 'Размер части: 1..47 МиБ'
  [[ $RETENTION_DAYS =~ ^[1-9][0-9]{0,3}$ ]] || die 'Срок: 1..9999 дней'
  [[ $KEY_FILE == /* && $KEY_FILE != *\\* ]] || die 'Нужен абсолютный путь к ключу'
  [[ $PROXY_MODE =~ ^(none|auto|proxy)$ ]] || die 'Неверный режим прокси'
  if [[ $PROXY_MODE != none ]]; then
    [[ $PROXY_URL =~ ^(https?|socks5h?)://[^[:space:][:cntrl:]]+$ && $PROXY_URL != *\"* && $PROXY_URL != *\\* ]] || die 'Проверьте URL прокси'
  fi
}
load() { read_config; validate; }
pick() {
  local heading=$1 shortcuts=$2 index=$3 note=$4 key seq i prefix
  shift 4
  local options=("$@")
  while :; do
    if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then printf '\033[H\033[2J'; fi
    title "$heading"
    printf '  %s\n\n' "$note"
    for i in "${!options[@]}"; do
      prefix='  '
      if (( i == index )); then prefix="${GREEN}▸ ${GREEN:+$'\e[1;97;42m'}"; fi
      printf '  %s %s. %s %s\n' "$prefix" "${shortcuts:i:1}" "${options[i]}" "$RESET"
    done
    printf '\n  ↑ ↓  Выбор    Enter  Принять    0  Назад\n'
    if [[ -t 0 ]]; then IFS= read -rsn1 key || exit 1; else IFS= read -r key || exit 1; fi
    if [[ $key == $'\e' ]]; then
      IFS= read -rsn2 -t 0.2 seq || continue
      case $seq in '[A'|OA) key=k ;; '[B'|OB) key=j ;; *) continue ;; esac
    fi
    case $key in
      k) index=$(( (index+$#-1)%$# )) ;;
      j) index=$(( (index+1)%$# )) ;;
      q|0) choice=0; return ;;
      '') choice=${shortcuts:index:1}; return ;;
      ?) if [[ ${shortcuts:0:$#} == *"$key"* ]]; then choice=$key; return; fi ;;
    esac
  done
}
choose_value() {
  local field=$1 heading=$2 example=$3 note=$4 n=-1 i value choice pattern
  shift 4
  local values=("$@")
  case $field in
    BACKUP_TIME) pattern='^([01][0-9]|2[0-3]):[0-5][0-9]$' ;;
    RETENTION_DAYS) pattern='^[1-9][0-9]{0,3}$' ;;
    CHUNK_MB) pattern='^([1-9]|[1-3][0-9]|4[0-7])$' ;;
  esac
  for i in "${!values[@]}"; do
    if [[ ${values[i]} == "${!field}" ]]; then n=$i; fi
  done
  if (( n < 0 )); then n=${#values[@]}; values+=("${!field}"); fi
  while :; do
    pick "$heading" 123456789 "$n" "$note" "${values[@]}" "Своё значение (например, $example)"
    if [[ $choice == 0 ]]; then return; fi
    if (( choice > ${#values[@]} )); then
      ask value "Введите значение, например $example (Enter: назад)"
      [[ -n $value ]] || continue
    else value=${values[choice-1]}; fi
    if [[ $value =~ $pattern ]]; then
      printf -v "$field" '%s' "$value"; return
    fi
    ask value "Неверное значение. Пример: $example. Enter для повторного выбора"
  done
}
choose_time() {
  choose_value BACKUP_TIME 'Время бэкапа' 03:30 "Время сервера: $(date '+%H:%M %Z'). Сейчас выбрано: $BACKUP_TIME" 00:00 02:00 04:00 06:00 12:00 18:00 23:00
}
destination() {
  local choice
  pick 'Куда сохранять' 123 0 "Сейчас: $TARGET" 'Локально' 'Telegram' 'S3 через rclone'
  case $choice in
    0) return 1 ;;
    1) TARGET=local ;;
    2) TARGET=telegram
       ask BOT_TOKEN 'Токен от BotFather' "$BOT_TOKEN" secret
       ask CHAT_ID 'Чат, например -1001234567890' "$CHAT_ID" ;;
    3) TARGET=s3
       echo 'Настройте S3 через sudo rclone config. До 5 адресов через запятую.'
       ask REMOTES 'remote:bucket/ddbackup' "$REMOTES" ;;
  esac
}
setup() {
  local choice original= old_time=$BACKUP_TIME selected=0 mode pm pause notice='Изменения применятся только после сохранения.'
  require openssl
  if [[ -f $CONF ]]; then
    original=$(sha256sum "$CONF"); read_config; old_time=$BACKUP_TIME
  else
    TARGET=local
  fi
  if [[ -z $original || ${1:-} == target ]]; then destination || return 0; selected=9; fi
  while :; do
    case $PROXY_MODE in none) mode='напрямую'; pm=0 ;; auto) mode='автоматически'; pm=1 ;; *) mode='всегда'; pm=2 ;; esac
    pick 'Настройки' 123456789s "$selected" "$notice" \
      "Время бэкапа     $BACKUP_TIME" "Чат              ${CHAT_ID:-не задан}" \
      "Топик            ${THREAD_ID:-без топика}" "Метка сервера    $HOST_LABEL" \
      "Прокси           $mode" "Удаление в Telegram через $RETENTION_DAYS дн." \
      "Размер части     $CHUNK_MB МиБ" 'Токен бота       скрыт' "Назначение       $TARGET $REMOTES" 'Сохранить и выйти'
    case $choice in
      0) echo 'Изменения не сохранены.'; return ;;
      s) if (validate); then break; fi; ask pause 'Enter для исправления'; continue ;;
    esac
    selected=$((choice-1))
    case $choice in
      1) choose_time ;;
      2) ask CHAT_ID 'Чат, например -1001234567890 или @my_channel' "$CHAT_ID" ;;
      3) ask THREAD_ID 'ID топика, например 42 (минус: отключить)' "$THREAD_ID"
         if [[ $THREAD_ID == - ]]; then THREAD_ID=; fi ;;
      4) ask HOST_LABEL 'Метка, например de-01' "$HOST_LABEL" ;;
      5) edit_proxy "$pm" ;;
      6) choose_value RETENTION_DAYS 'Срок хранения, дней' 10 'После 48 ч бот не удалит сообщения. Используйте автоудаление чата.' 1 3 7 14 30 ;;
      7) choose_value CHUNK_MB 'Размер части, МиБ' 32 'От 1 до 47 МиБ' 10 20 30 40 45 47 ;;
      8) ask BOT_TOKEN 'Токен от BotFather (скрыт)' "$BOT_TOKEN" secret ;;
      9) destination || continue ;;
    esac
  done
  validate
  lock
  local current=
  if [[ -f $CONF ]]; then current=$(sha256sum "$CONF"); fi
  [[ $current == "$original" ]] || die 'Настройки изменились в другом сеансе. Откройте их заново.'
  mkdir -p "$ETC" "$DATA"; chmod 700 "$ETC" "$DATA"
  if [[ ! -s $KEY_FILE ]]; then
    [[ ! -e $KEY_FILE && ! -L $KEY_FILE ]] || die 'Пустой или повреждённый ключ, восстановите его вручную'
    if [[ -f $CONF ]]; then yesno 'Старый ключ отсутствует! Создать новый только для будущих копий?' || exit 1; fi
    (set -C; openssl rand -base64 33 > "$KEY_FILE")
  fi
  chmod 600 "$KEY_FILE"
  [[ -f $PATHS ]] || printf '%s\n' '# Абсолютные пути, по одному в строке' '# /var/www' > "$PATHS"
  [[ -f $EXCL ]] || printf '%s\n' '# Шаблоны GNU tar' '*.log' node_modules .git > "$EXCL"
  TMP=$(mktemp "$CONF.XXXXXX")
  local k
  for k in "${fields[@]}"; do printf '%s=%q\n' "$k" "${!k}"; done > "$TMP"
  mv -fT "$TMP" "$CONF"; TMP=
  printf 'Настройки записаны. Храните отдельную защищённую копию ключа %s вне сервера!\n' "$KEY_FILE"
  printf 'Укажите пути через ddbackup edit: %s\n' "$PATHS"
  if [[ -z $original ]]; then
    if yesno 'Включить ежедневный бэкап?'; then timer install; fi
  elif [[ $old_time != "$BACKUP_TIME" ]]; then
    if systemctl is-enabled --quiet ddbackup.timer 2>/dev/null; then timer install
    else echo 'Таймер не включён. Для применения: ddbackup timer install'; fi
  fi
}

proxy=
tg() {
  local method=$1; shift
  {
    printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$BOT_TOKEN" "$method"
    printf 'proxy = "%s"\n' "$proxy"
  } | curl -q -s --connect-timeout 10 --max-time "${TIMEOUT:-600}" --noproxy '' -K - "$@"
}
edit_proxy() {
  local choice address= candidate= mode proxy= reply rc pause
  if [[ -n $PROXY_URL ]]; then
    address=${PROXY_URL#*://}; address=${address##*@}
    address="${PROXY_URL%%:*}://${address%%[/?#]*}"
  fi
  pick 'Прокси' 123 "$1" "Адрес: ${address:-не задан}" 'Напрямую' 'Автоматически при сбое' 'Всегда через прокси'
  case $choice in 0) return ;; 1) PROXY_MODE=none; return ;; 2) mode=auto ;; 3) mode=proxy ;; esac
  printf 'Ввод виден, включая пароль. Пример: socks5h://127.0.0.1:1080\n'
  if [[ -n $address ]]; then printf 'Enter: проверить %s\n' "$address"; fi
  ask candidate 'URL прокси (0: назад)'
  [[ $candidate != 0 ]] || return 0
  proxy=${candidate:-$PROXY_URL}
  if ! (PROXY_MODE=$mode; PROXY_URL=$proxy; validate); then
    ask pause 'Настройки не изменены. Enter для возврата'; return
  fi
  require curl jq
  printf 'Проверяю Telegram только через прокси (до 12 с)...\n'
  if reply=$(TIMEOUT=12 tg getMe); then
    if jq -e '.ok == true and .result.is_bot == true' <<< "$reply" >/dev/null 2>&1; then
      printf '%sПрокси работает. Telegram подтвердил токен бота.%s\n' "$GREEN" "$RESET"
      PROXY_MODE=$mode; PROXY_URL=$proxy
      ask pause 'Enter для возврата, затем s для сохранения'; return
    elif jq -e '.error_code == 401 or .error_code == 404' <<< "$reply" >/dev/null 2>&1; then
      echo 'Telegram доступен через прокси, но отклонил токен бота.'
    else echo 'Telegram не подтвердил запрос. Проверьте токен и доступ к API.'; fi
  else
    rc=$?
    case $rc in
      5|6) echo 'Не удалось определить IP по имени хоста.' ;;
      7) echo 'Нет соединения с прокси. Проверьте адрес и порт.' ;;
      28) echo 'Время ожидания истекло.' ;;
      35|60) echo 'Ошибка TLS. Проверьте сертификаты и время сервера.' ;;
      56|97) echo 'Прокси не установил туннель. Проверьте протокол, логин и пароль.' ;;
      *) printf 'Ошибка подключения: curl %s.\n' "$rc" ;;
    esac
  fi
  if yesno 'Применить адрес несмотря на ошибку?'; then PROXY_MODE=$mode; PROXY_URL=$proxy; fi
}
connect() {
  require curl jq
  proxy=
  case $PROXY_MODE in
    proxy) proxy=$PROXY_URL ;;
    auto) if ! TIMEOUT=12 tg getMe | jq -e '.ok == true' >/dev/null; then proxy=$PROXY_URL; log 'Включён резервный прокси'; fi ;;
  esac
  target=(--form-string "chat_id=$CHAT_ID")
  if [[ -n $THREAD_ID ]]; then target+=(--form-string "message_thread_id=$THREAD_ID"); fi
}
send_request() {
  local method=$1 route=напрямую rc code detail
  shift
  [[ -z $proxy ]] || route='через прокси'
  retryable=1
  if reply=$(tg "$method" "${target[@]}" "$@"); then
    if id=$(jq -er 'select(.ok == true) | .result.message_id | numbers' <<< "$reply" 2>/dev/null) && [[ $id =~ ^[1-9][0-9]*$ ]]; then return 0; fi
    code=$(jq -er '.error_code | numbers' <<< "$reply" 2>/dev/null) || code=
    detail=$(jq -er '.description | strings | gsub("[[:cntrl:]]"; " ") | .[:240]' <<< "$reply" 2>/dev/null) || detail=
    detail=${detail//"$BOT_TOKEN"/[скрыто]}
    if [[ -n $PROXY_URL ]]; then detail=${detail//"$PROXY_URL"/[скрыто]}; fi
    if [[ $code =~ ^4[0-9]{2}$ && $code != 429 && $code != 408 ]]; then retryable=0; fi
    log "$method ($route): Telegram ${code:-?}: ${detail:-нет подтверждения отправки, проверьте чат}"
  else
    rc=$?; reply=
    case $rc in
      5|6) detail='ошибка DNS' ;;
      7) detail='нет соединения, проверьте адрес и порт' ;;
      26) detail='не удалось прочитать файл'; retryable=0 ;;
      28) detail='истекло время ожидания' ;;
      35|60) detail='ошибка TLS или сертификата' ;;
      52|55|56) detail='соединение прервано при передаче' ;;
      97) detail='ошибка SOCKS, проверьте доступ прокси к Telegram' ;;
      *) detail='запрос не завершён' ;;
    esac
    log "$method ($route): curl $rc: $detail"
  fi
  return 1
}
tg_card() {
  printf '<b>ddbackup</b>  #%s\n──────────────\n<b>%s</b>\n' "$1" "$2"
  printf '• <b>Сервер:</b> <code>%s</code>\n• <b>Дата:</b> %s\n' "$HOST_LABEL" "$(date '+%d.%m.%Y %H:%M %Z')"
}
test_message() {
  local reply id retryable
  connect
  send_request sendMessage --form-string parse_mode=HTML --form-string "text=$(tg_card backup_test 'Проверка отправки в Telegram')" || die 'Нет подтверждения тестового сообщения'
  if [[ -n $proxy ]]; then log 'Тестовое сообщение доставлено через прокси'; else log 'Тестовое сообщение доставлено напрямую'; fi
}
prune() {
  local now ts chat ids name id pending reply parts
  now=$(date +%s); TMP=$(mktemp "$STATE.XXXXXX")
  while IFS=$'\t' read -r ts chat ids name; do
    [[ $ts =~ ^[1-9][0-9]{0,11}$ && $ids =~ ^[0-9]+(,[0-9]+)*$ ]] || die 'Повреждён sent.tsv'
    pending=$ids
    if (( now-ts >= RETENTION_DAYS*86400 )); then
      if (( now-ts >= 172800 )); then
        printf '%s\t%s\t%s\t%s\n' "$ts" "$chat" "$ids" "$name" >> "$DATA/manual.tsv"
        log "Старше 48 ч: проверьте удаление вручную: $name"
        continue
      fi
      pending=; IFS=, read -ra parts <<< "$ids"
      for id in "${parts[@]}"; do
        if reply=$(tg deleteMessage --data-urlencode "chat_id=$chat" -d "message_id=$id") && jq -e '.ok == true or .description == "Bad Request: message to delete not found"' <<< "$reply" >/dev/null; then continue; fi
        pending+=${pending:+,}$id
      done
      if [[ -n $pending ]]; then log "Не все части удалены: $name"; fi
    fi
    if [[ -n $pending ]]; then printf '%s\t%s\t%s\t%s\n' "$ts" "$chat" "$pending" "$name" >> "$TMP"; fi
  done < "$STATE"
  mv -fT "$TMP" "$STATE"; TMP=
}
snapshot() {
  local d=$WORK/_system f
  mkdir -p "$d/files"
  crontab -l > "$d/crontab-root.txt" 2>/dev/null || :
  ufw status verbose > "$d/ufw-status.txt" 2>/dev/null || :
  docker ps -a --format '{{.Names}} {{.Image}} {{.Status}}' > "$d/docker-ps.txt" 2>/dev/null || :
  sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv4.ip_forward > "$d/sysctl-key.txt" 2>/dev/null || :
  for f in /etc/ufw/user{,6}.rules /etc/sysctl.{conf,d} /etc/crontab /etc/cron.d /etc/ssh/sshd_config{,.d} "$PATHS" "$EXCL" "$UNIT".{service,timer}; do
    if [[ -e $f ]]; then cp -a --parents "$f" "$d/files/"; fi
  done
}
cipher=(-aes-256-cbc -pbkdf2 -iter 200000)
run() {
  [[ $# == 0 || ( $# == 1 && $1 == --no-send ) ]] || die 'run [--no-send]'
  lock; load; require openssl tar gzip sha256sum
  [[ -f $KEY_FILE && -s $KEY_FILE ]] || die 'Ключ отсутствует'
  [[ -f $PATHS && -f $EXCL ]] || die 'Нет списка путей или исключений'
  mkdir -p "$DATA"; chmod 700 "$DATA"
  WORK=$(mktemp -d /var/tmp/ddbackup.XXXXXXXX)
  local p name arch size sum f i id try reply retryable delay ids= incl=() excl=() files=()
  while IFS= read -r p || [[ -n $p ]]; do
    p=${p%$'\r'}; [[ -z $p || $p == '#'* ]] && continue
    [[ $p == /* && $p != / && $p == "$(realpath -ms -- "$p")" ]] || die "Нужен нормализованный абсолютный путь без завершающего /: $p"
    if [[ -e $p ]]; then incl+=("--add-file=${p#/}"); else log "Пропущен отсутствующий путь: $p"; fi
  done < "$PATHS"
  ((${#incl[@]})) || die 'Нет доступных путей. Измените paths.list через ddbackup edit'
  while IFS= read -r p || [[ -n $p ]]; do
    p=${p%$'\r'}; [[ -z $p || $p == '#'* ]] && continue
    excl+=(--exclude="${p#/}")
  done < "$EXCL"
  for p in "$WORK" "$DATA" "$KEY_FILE" "$CONF" "$LOG"; do excl+=(--exclude="${p#/}"); done
  log "[1/3] Системный снимок и ${#incl[@]} путей"
  snapshot
  name="$HOST_LABEL-$(date +%Y%m%d-%H%M%S)-${WORK##*.}.tar.gz.enc"; arch=$WORK/$name
  log '[2/3] Сжатие и шифрование'
  tar -czf - "${excl[@]}" -C / "${incl[@]}" -C "$WORK" _system | openssl enc "${cipher[@]}" -salt -pass "file:$KEY_FILE" -out "$arch"
  size=$(stat -c %s "$arch"); sum=$(sha256sum "$arch"); sum=${sum%% *}
  log "$name | $size байт | SHA256 $sum"
  if [[ ${1:-} == --no-send || $TARGET == local ]]; then
    mkdir -p "$DATA/out"; mv "$arch" "$DATA/out/"; log "[3/3] Локально: $DATA/out/$name"
    date +%s > "$DATA/last_ok"; return
  elif [[ $TARGET == s3 ]]; then
    local remote failed=0 destinations=()
    IFS=, read -ra destinations <<< "$REMOTES"
    for remote in "${destinations[@]}"; do
      if rclone copyto --immutable "$arch" "$remote/$name"; then log "[3/3] S3: $remote/$name"
      else failed=1; log "Ошибка S3: $remote"; fi
    done
    if ((failed)); then
      mkdir -p "$DATA/out"; mv "$arch" "$DATA/out/"
      die "Не все копии доставлены. Архив сохранён: $DATA/out/$name"
    fi
    date +%s > "$DATA/last_ok"; return
  fi
  connect; files=("$arch")
  if (( size > CHUNK_MB*1048576 )); then
    split -b "${CHUNK_MB}M" -d -a 4 "$arch" "$arch.part"
    files=("$arch".part*)
  fi
  local card caption
  card=$(tg_card backup_success 'Резервная копия создана')
  card+=$(printf '\n• <b>Размер архива:</b> %s\n• <b>Шифрование:</b> AES-256-CBC' "$(numfmt --to=iec-i --suffix=B "$size" || printf '%s байт' "$size")")
  for i in "${!files[@]}"; do
    f=${files[i]}; log "[3/3] Telegram | часть $((i+1))/${#files[@]}"
    caption=$card
    if (( ${#files[@]} > 1 )); then caption+=$'\n'"• <b>Часть:</b> $((i+1)) из ${#files[@]}"; fi
    caption+=$'\n\n<b>SHA-256 всего архива</b>\n'"<code>$sum</code>"
    for try in 1 2 3; do
      if send_request sendDocument --form-string parse_mode=HTML --form-string "caption=$caption" -F "document=@$f"; then break; fi
      if (( !retryable || try == 3 )); then
        if [[ -n $ids ]]; then
          printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$CHAT_ID" "$ids" "$name" >> "$DATA/manual.tsv"
          log "Ранее отправленные части записаны в $DATA/manual.tsv"
        fi
        die "Нет подтверждения отправки части $((i+1))/${#files[@]}. Проверьте чат перед повтором."
      fi
      delay=$(jq -r '.parameters.retry_after // empty' <<< "$reply" 2>/dev/null) || delay=
      [[ $delay =~ ^[1-9][0-9]{0,3}$ ]] || delay=$((try*5))
      log "Повтор через $delay с"; sleep "$delay"
    done
    ids+=${ids:+,}$id
  done
  printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$CHAT_ID" "$ids" "$name" >> "$STATE"
  date +%s > "$DATA/last_ok"; log 'Все части доставлены'; prune
}
decrypt() {
  local src=${1:-} key=${2:-$ETC/key} out=${3:-} base parts=()
  [[ -f $src && -s $key ]] || die 'decrypt файл.enc[.part0000] [ключ] [выход.tar.gz]'
  base=$src; parts=("$src")
  if [[ $src =~ ^(.+\.enc)\.part[0-9]+$ ]]; then base=${BASH_REMATCH[1]}; parts=("$base".part[0-9]*); fi
  [[ $base == *.enc ]] || die 'Нужен файл .enc или его часть'
  out=${out:-${base%.enc}}
  [[ ! -e $out && ! -L $out ]] || die "Файл уже существует: $out"
  TMP=$(mktemp -- "$out.XXXXXX")
  cat -- "${parts[@]}" | openssl enc -d "${cipher[@]}" -pass "file:$key" -out "$TMP"
  gzip -t -- "$TMP"; tar -tzf "$TMP" >/dev/null
  ln -T -- "$TMP" "$out"
  printf 'Архив проверен: %s. Распакуйте сначала в отдельный пустой каталог.\n' "$out"
}
timer() {
  require systemctl
  case ${1:-status} in
    install)
      load; [[ -x $SELF ]] || die 'Сначала выполните install'
      [[ $ETC == /etc/ddbackup && $DATA == /var/lib/ddbackup ]] || die 'Таймер требует стандартных каталогов'
      printf '%s\n' '[Unit]' 'Description=ddbackup' 'After=network-online.target docker.service' 'Wants=network-online.target' '' '[Service]' 'Type=oneshot' "ExecStart=$SELF run" 'Nice=10' 'IOSchedulingClass=idle' > "$UNIT.service"
      printf '%s\n' '[Unit]' 'Description=ddbackup daily' '' '[Timer]' "OnCalendar=*-*-* $BACKUP_TIME:00" 'Persistent=true' '' '[Install]' 'WantedBy=timers.target' > "$UNIT.timer"
      chmod 644 "$UNIT".{timer,service}
      systemctl daemon-reload; systemctl enable ddbackup.timer; systemctl restart ddbackup.timer
      systemctl list-timers ddbackup.timer --no-pager ;;
    remove)
      if [[ -f $UNIT.timer ]]; then systemctl disable --now ddbackup.timer; fi
      rm -f "$UNIT".{timer,service}; systemctl daemon-reload ;;
    status) systemctl status ddbackup.timer --no-pager || :; journalctl -u ddbackup.service -n 15 --no-pager ;;
    *) die 'timer install|remove|status' ;;
  esac
}
dashboard() {
  local last='нет отправок' active='выключен' stamp
  if [[ -s $DATA/last_ok ]]; then stamp=$(<"$DATA/last_ok"); last=$(date -d "@$stamp" '+%F %T' 2>/dev/null) || last='неизвестно'; fi
  if systemctl is-active --quiet ddbackup.timer 2>/dev/null; then active='активен'; fi
  title "$(hostname)   $(date '+%H:%M %Z')"
  printf '  Таймер: %s   |   Последняя копия: %s\n' "$active" "$last"
  if [[ ! -f $CONF ]]; then echo '  Первый запуск: ddbackup setup'; fi
}
status() {
  dashboard; load
  printf '  %s | %s | %s\n' "$HOST_LABEL" "$BACKUP_TIME" "$TARGET"
  if [[ $TARGET == telegram ]]; then printf '  Прокси: %s | %s МиБ | удаление через %s дн. (лимит Telegram: 48 ч)\n' "$PROXY_MODE" "$CHUNK_MB" "$RETENTION_DAYS"; fi
  if [[ -s $KEY_FILE ]]; then echo '  Ключ: есть'; else echo '  Ключ: отсутствует!'; fi
  if [[ -f $STATE ]]; then printf '  В учёте: %s\n' "$(wc -l < "$STATE")"; fi
  if [[ -s $DATA/manual.tsv ]]; then printf '  Проверьте вручную: %s/manual.tsv\n' "$DATA"; fi
  systemctl list-timers ddbackup.timer --no-pager 2>/dev/null || :
  title 'Пути'; cat "$PATHS"; title 'Исключения'; cat "$EXCL"
}
install_script() {
  mkdir -p /usr/local/bin
  TMP=$(mktemp "$SELF.XXXXXX")
  if [[ $1 == update || ! -f $0 ]]; then
    curl -q -fsSL --proto '=https' --proto-redir '=https' -m 60 "$URL" -o "$TMP"
  else cp -- "$0" "$TMP"; fi
  grep -q '^#!/usr/bin/env bash' "$TMP" && bash -n "$TMP" || die 'Некорректный скрипт'
  chmod 755 "$TMP"; mv -fT "$TMP" "$SELF"; TMP=
  printf 'Установлено: %s\n' "$SELF"
}
restore() {
  local src=${1:-} dest=${2:-} key=${3:-} scope=${4:-all} choice opts=()
  (( $# <= 4 )) || die 'Слишком много аргументов restore'
  if [[ -z $src ]]; then
    if [[ -d $DATA/out ]]; then find "$DATA/out" -maxdepth 1 -type f -name '*.enc' -print; fi
    ask src 'Путь к доверенному архиву или части (Enter: назад)'
    [[ -n $src ]] || return 0
    ask dest 'Новый каталог' "$DATA/restore-$(date +%Y%m%d-%H%M%S)"
    if [[ -f $CONF ]]; then read_config; fi
    ask key 'Ключ' "$KEY_FILE"
    pick 'Восстановление' 123 0 "$dest" 'Всё' 'Только файлы' 'Только системный снимок'
    case $choice in 0) return 0 ;; 2) scope=files ;; 3) scope=system ;; esac
  fi
  case $scope in
    all) : ;; files) opts=(--anchored --exclude=_system) ;; system) opts=(_system) ;;
    *) die 'Режим: all, files или system' ;;
  esac
  [[ -n $dest && ! -e $dest && ! -L $dest ]] || die 'Укажите новый каталог восстановления'
  lock
  WORK=$(mktemp -d /var/tmp/ddbackup.XXXXXXXX)
  decrypt "$src" "$key" "$WORK/archive.tar.gz"
  mkdir -m 700 -- "$dest"
  tar -xzf "$WORK/archive.tar.gz" --no-same-owner --no-same-permissions -C "$dest" "${opts[@]}"
  log "Восстановлено ($scope): $dest"
}
test_target() {
  local remote destinations=()
  case $TARGET in
    telegram) test_message ;;
    local) mkdir -p "$DATA/out"; TMP=$(mktemp "$DATA/out/.test.XXXXXXXX"); df -h "$DATA/out" ;;
    s3) require rclone
        IFS=, read -ra destinations <<< "$REMOTES"
        for remote in "${destinations[@]}"; do
          printf 'S3: %s\n' "$remote"
          rclone size "$remote"
        done ;;
  esac
}
usage() {
  title 'Справка'
  printf '%s\n' '  ddbackup backup                  по настройкам: локально, Telegram или S3' '  ddbackup target                  выбор назначения' '  ddbackup restore [архив.enc новый_каталог [ключ [all|files|system]]]'
  printf '%s\n' '  ddbackup                         интерактивная панель' '  ddbackup setup | edit | status | logs | test' '  ddbackup run [--no-send]         отправить или оставить локально' '  ddbackup timer install|remove|status' '  ddbackup decrypt файл.enc[.part0000] [ключ] [выход.tar.gz]' '  ddbackup install | update | uninstall'
}
leave_screen() {
  trap - WINCH
  printf '\033[0m\033[?25h\033[?1049l'
  trap cleanup EXIT
}
cell() {
  local text=$3 width=$4 pad
  text=${text:0:width}
  printf -v pad '%*s' "$((width-${#text}))" ''
  printf -v frame '%s\033[%d;%dH%s%s%s\033[0m' "$frame" "$1" "$2" "${5:-}" "$text" "$pad"
}
draw_menu() {
  local LC_ALL=C.UTF-8
  local rows cols frame=$'\e[?25l\e[H\e[2J' bar i y style marker start=0
  read -r rows cols < <(stty size) || { rows=24; cols=80; }
  if (( rows < 8 || cols < 24 )); then
    printf '%sУвеличьте окно (24x8)' "$frame"; return
  fi
  local w=$((cols-4)) n=$((rows-19)) h text len
  local dim=${GREEN:+$'\e[90m'} bold=${GREEN:+$'\e[1m'}
  local names=('Копия' 'Расписание' 'Назначение' 'Шифрование' 'Диск сервера' 'Прокси')
  local values=("$last" "$active" "$config" "$encryption" "$disk" "$route")
  (( w <= 62 )) || w=62
  (( n <= 6 )) || n=6
  printf -v bar '%*s' "$((w-2))" ''; bar=${bar// /─}
  if (( n>0 && w>=38 )); then
    cell 1 3 "╭${bar}╮" "$w" "$GREEN"
    cell 2 3 '│  DDBACKUP' 11 "$GREEN"
    cell 2 16 "$server" "$((w-15))" "$dim"
    cell 2 "$((w+2))" '│' 1 "$GREEN"
    cell 3 3 "├${bar}┤" "$w" "$GREEN"
    for ((i=0;i<n;i++)); do
      y=$((4+i))
      cell "$y" 3 '│' 1 "$GREEN"
      cell "$y" 6 "${names[i]}" 14 "$dim"
      cell "$y" 20 "${values[i]}" "$((w-19))" "$bold"
      cell "$y" "$((w+2))" '│' 1 "$GREEN"
    done
    cell "$((y+1))" 3 "╰${bar}╯" "$w" "$GREEN"
    y=$((y+3))
  else
    cell 1 3 "DDBACKUP  $server" "$w" "$GREEN"; y=3
  fi
  h=$((rows-y-1))
  if (( pos >= h )); then start=$((pos-h+1)); fi
  for ((i=start; i<${#labels[@]} && i<start+h; i++)); do
    if (( h>=16 && (i==4 || i==10 || i==12) )); then ((++y)); fi
    case $i in 0|1|2|3) style=$GREEN ;; 10) style=${GREEN:+$'\e[33m'} ;; 11) style=$RED ;; *) style= ;; esac
    if (( i == pos )); then cell "$y" 3 '▸' 1 "$GREEN"; style=${GREEN:+$'\e[1;97;42m'}; fi
    text=" ${keys:i:1}. ${labels[i]} "; len=${#text}
    (( len <= w-2 )) || len=$((w-2))
    cell "$y" 5 "$text" "$len" "$style"; ((++y))
  done
  cell "$((rows-1))" 3 '↑↓  Enter  q: выход   ·   Выбор по номеру   ·   ddbackup' "$w" "$dim"
  printf '%s' "$frame"
}
menu() {
  [[ -t 0 && -t 1 && ${TERM:-dumb} != dumb ]] || { usage; return; }
  local c f k out action args seq pos=0 dirty=1 server active last config stamp
  local keys=123456789dux0 disk encryption route choice
  local labels=('Создать резервную копию' 'Восстановить из копии' 'Что копировать' 'Куда сохранять' 'Расписание и хранение' 'Настройки' 'Журнал' 'Проверить назначение' 'Статус' 'Расшифровать архив' 'Обновить скрипт' 'Удалить ddbackup' 'Выход')
  server=$(hostname)
  trap 'leave_screen; cleanup' EXIT
  trap 'dirty=1' WINCH
  printf '\033[?1049h'
  while :; do
    active='выключен'; last='ещё не было'; config='не заданы'
    if systemctl is-active --quiet ddbackup.timer 2>/dev/null; then active='активен'; fi
    config='не настроен'; route='не задан'; encryption='нет ключа'
    disk=$(df -h / | awk 'NR==2 {print $3 " из " $2 " (" $5 ")"}') || disk='нет данных'
    if [[ -f $CONF ]] && (load) 2>/dev/null; then
      read_config
      case $TARGET in local) config="Локально: $DATA/out" ;; s3) config="S3: $REMOTES" ;; telegram) config="Telegram: $CHAT_ID${THREAD_ID:+ · топик $THREAD_ID}" ;; esac
      if [[ -s $KEY_FILE ]]; then encryption='AES-256-CBC'; fi
      if [[ $active == активен ]]; then active="ежедневно $BACKUP_TIME $(date +%Z)"; fi
      case $PROXY_MODE in none) route='напрямую' ;; auto) route='автоматически' ;; proxy) route='всегда' ;; esac
    fi
    if [[ -s $DATA/last_ok ]]; then stamp=$(<"$DATA/last_ok"); last=$(date -d "@$stamp" '+%d.%m.%Y %H:%M' 2>/dev/null) || last='неизвестно'; fi
    dirty=1
    while :; do
      if ((dirty)); then dirty=0; draw_menu; fi
      if IFS= read -rsn1 -t 0.3 c; then :; elif (( $? > 128 )); then continue; else return 0; fi
      if [[ $c == $'\e' ]]; then
        IFS= read -rsn2 -t 0.15 seq || continue
        case $seq in '[A'|OA) c=k ;; '[B'|OB) c=j ;; *) continue ;; esac
      fi
      dirty=1
      case $c in
        k) pos=$(( (pos+${#labels[@]}-1)%${#labels[@]} )); continue ;;
        j) pos=$(( (pos+1)%${#labels[@]} )); continue ;;
        '') c=${keys:pos:1} ;;
        q|0) return 0 ;;
        [1-9uxd]) seq=${keys%%"$c"*}; pos=${#seq} ;;
        *) continue ;;
      esac
      break
    done
    printf '\033[H\033[2J\033[?25h'
    title "${labels[pos]}"
    case $c in
      1) pick 'Создать копию' 12 0 "$config" 'По настройкам' 'Только локально'
         case $choice in 1) args=(run);; 2) args=(run --no-send);; *) continue;; esac ;;
      2) args=(restore) ;; 3) args=(edit) ;; 4) args=(target) ;; 6) args=(setup) ;; 8) args=(test) ;;
      5) pick 'Расписание' 1234 0 "$active" 'Изменить настройки' 'Включить таймер' 'Выключить таймер' 'Состояние таймера'
         case $choice in 1) args=(setup);; 2) args=(timer install);; 3) args=(timer remove);; 4) args=(timer status);; *) continue;; esac ;;
      d) ask f 'Архив или любая часть (Enter: назад)'; [[ -n $f ]] || continue
         ask k 'Ключ' "$ETC/key"; ask out 'Выход (Enter: рядом с архивом)'; args=(decrypt "$f" "$k" "$out") ;;
      9) args=(status) ;; 7) args=(logs) ;;
      u) yesno 'Заменить установленный скрипт версией из сети?' || continue; args=(update) ;;
      x) yesno 'Удалить команду и таймер, оставив ключ и данные?' || continue; args=(uninstall) ;;
      0|q) return ;; *) echo 'Нет такого пункта'; continue ;;
    esac
    # Отдельный Bash: условие if не отключает errexit внутри операции.
    if bash "$0" "${args[@]}"; then
      printf '\n%s  Готово%s\n' "$GREEN" "$RESET"
      if [[ $c == x ]]; then return; fi
      if [[ $c == u ]]; then leave_screen; exec "$SELF"; fi
    else printf '\n%s  Операция не завершена (%s)%s\n' "$RED" "$?" "$RESET"; fi
    ask c 'Enter для возврата'
  done
}
if [[ $0 == /dev/fd/* && -z ${DDB_NO_BOOTSTRAP:-} ]]; then
  root; install_script install; exec "$SELF" "$@"
fi
case ${1:-menu} in
  help|-h|--help) usage; exit ;;
  decrypt) shift; decrypt "$@"; exit ;;
esac
root
case ${1:-menu} in
  menu) menu ;;
  target) setup target ;;
  restore) shift; restore "$@" ;;
  setup) setup ;;
  run|backup) shift; run "$@" ;;
  status) status ;;
  logs) tail -n 40 "$LOG" ;;
  test) load; test_target ;;
  edit) load; lock; "${EDITOR:-nano}" "$PATHS" "$EXCL" ;;
  timer) shift; timer "$@" ;;
  install|update) install_script "$1" ;;
  uninstall) lock; if [[ -f $UNIT.timer || -f $UNIT.service ]]; then timer remove; fi; rm -f "$SELF"; echo "Оставлены $ETC и $DATA" ;;
  *) usage; exit 2 ;;
esac
