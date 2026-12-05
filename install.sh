#!/usr/bin/env bash
#
# install.sh — установка sing-box-extended (SFA) в Linux c systemd
# Репозиторий: https://github.com/shtorm-7/sing-box-extended
# Лицензия: MIT (см. LICENSE в этом репозитории)
#
# Использование:
#   sudo ./install.sh [install|update|uninstall|status]
#                     [--remove-apt|--keep-apt]  (для install)
#                     [--purge|--keep-config]    (для uninstall)
#
#   Запуск без аргументов в интерактивном терминале показывает меню:
#     [1] Установить / обновить до последней версии
#     [2] Удалить (спросит, сохранять ли конфиг)
#     [q] Выйти
#   Без терминала по умолчанию выполняется установка.
#
# Команды:
#     install    — установка последней версии;
#                  при повторном запуске проверяет наличие нового релиза
#                  и обновляет, если он есть
#     update     — обновить до последней версии и перезапустить сервис
#     uninstall  — удалить бинарник и systemd-юнит; спросит, удалять ли
#                  также конфиг и данные в /etc/sing-box (подчистую)
#     status     — показать статус сервиса и версию
#
# Флаги install (если оригинальный sing-box установлен через apt):
#   --remove-apt — не спрашивать: удалить apt-пакет и установить Extended
#   --keep-apt   — не спрашивать: ничего не трогать, Extended не ставить
#
# Флаги uninstall:
#   --purge       — не спрашивать: удалить всё подчистую (включая /etc/sing-box)
#   --keep-config — не спрашивать: оставить конфиг и данные в /etc/sing-box
#
# После установки команда `sing-box` доступна как в оригинале:
#   sing-box run -c /path/to/config.json
#   sing-box version
#   systemctl start|stop|restart|status sing-box
#
set -euo pipefail

REPO="shtorm-7/sing-box-extended"
API_URL="https://api.github.com/repos/${REPO}/releases/latest"
FALLBACK_TAG="v1.14.6-extended-2.7.4"   # запасной тег, если GitHub API недоступен
RAW_URL="https://raw.githubusercontent.com/ZloZloe39/SIng-box-Extended-install/main/install.sh"

BIN_DIR="/usr/local/bin"
BIN_PATH="${BIN_DIR}/sing-box"
CONFIG_DIR="/etc/sing-box"
CONFIG_FILE="${CONFIG_DIR}/config.json"
VERSION_FILE="${CONFIG_DIR}/version"   # тег последнего установленного релиза
UNIT_PATH="/etc/systemd/system/sing-box.service"

RED='\033[0;31m'; GRN='\033[0;32m'; YLW='\033[0;33m'; NC='\033[0m'
info()  { echo -e "${GRN}[+][${NC}] $*"; }
note()  { echo -e "${YLW}[!][${NC}] $*"; }
fail()  { echo -e "${RED}[-][${NC}] $*" >&2; exit 1; }

# ---------------------------------------------------------------- проверки
need_root() {
    if [[ ${EUID} -ne 0 ]]; then
        echo -e "${RED}[-][${NC}] Нужны права root. Запустите, например:" >&2
        echo -e "      sudo bash <(curl -Ls ${RAW_URL}) $*" >&2
        exit 1
    fi
}

have() { command -v "$1" >/dev/null 2>&1; }

check_systemd() {
    if ! have systemctl || [[ ! -d /run/systemd/system ]]; then
        fail "systemd не обнаружен (скрипт рассчитан на systemd-системы: Debian/Ubuntu, RHEL, Arch и т.п.)"
    fi
}

# ---------------------------------------------------------------- архитектура
detect_arch() {
    local m
    m="$(uname -m)"
    case "${m}" in
        x86_64|amd64)      echo "amd64" ;;
        aarch64|arm64)     echo "arm64" ;;
        armv7l|armv7hl)    echo "armv7" ;;
        armv6l)            echo "armv6" ;;
        i386|i686|x86)     echo "386" ;;
        riscv64)           echo "riscv64" ;;
        s390x)             echo "s390x" ;;
        loongarch64)       echo "loong64" ;;
        *) fail "Неподдерживаемая архитектура: ${m}" ;;
    esac
}

is_musl() {
    # Alpine и другие musl-дистрибутивы -> musl-сборка
    if have ldd && ldd --version 2>&1 | grep -qi 'musl'; then return 0; fi
    if [[ -f /lib/ld-musl-x86_64.so.1 || -f /lib/ld-musl-aarch64.so.1 ]]; then return 0; fi
    if [[ -f /etc/alpine-release ]]; then return 0; fi
    return 1
}

download() { # download <url> <outfile>
    local url="$1" out="$2"
    if have curl; then
        curl -fL --retry 3 --connect-timeout 30 -o "${out}" "${url}"
    elif have wget; then
        wget -q --tries=3 --timeout=30 -O "${out}" "${url}"
    else
        fail "Нужен curl или wget для скачивания (установите один из них)"
    fi
}

# ---------------------------------------------------------------- версия
RELEASE_JSON_FILE=""   # кэш JSON последнего релиза (скачивается один раз за запуск)
trap 'rm -f "${RELEASE_JSON_FILE:-}"' EXIT

fetch_release_json() { # скачивает ответ API в временный файл; кэш в RELEASE_JSON_FILE
    [[ -n "${RELEASE_JSON_FILE}" && -s "${RELEASE_JSON_FILE}" ]] && return 0
    have curl || return 1
    local f
    f="$(mktemp /tmp/sb-release.XXXXXX)" || return 1
    if curl -fsSL --connect-timeout 15 \
        -H 'User-Agent: sing-box-extended-installer' \
        -o "${f}" "${API_URL}" 2>/dev/null; then
        RELEASE_JSON_FILE="${f}"
        return 0
    fi
    rm -f "${f}"
    return 1
}

# get_latest_tag — результат в переменной LATEST_TAG.
# Вызывается без подшела, чтобы кэш JSON (RELEASE_JSON_FILE) сохранялся между вызовами.
get_latest_tag() {
    local tag=""
    if fetch_release_json && [[ -s "${RELEASE_JSON_FILE}" ]]; then
        tag="$(grep -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' "${RELEASE_JSON_FILE}" \
            | head -n1 | sed 's/.*"\(.*\)"$/\1/')" || true
    fi
    if [[ -z "${tag}" ]]; then
        note "GitHub API недоступен, использую известную версию: ${FALLBACK_TAG}"
        tag="${FALLBACK_TAG}"
    fi
    LATEST_TAG="${tag}"
}

# get_asset_digest <имя-ассета> -> "sha256:<hex>" или пустая строка.
# GitHub API отдаёт поле digest для каждого ассета релиза — официальная контрольная сумма.
# Весь JSON читается одной записью (RS="\f" — символ формы в JSON не встречается),
# поэтому работает и с компактным, и с отформатированным ответом API.
get_asset_digest() {
    fetch_release_json || return 0
    [[ -s "${RELEASE_JSON_FILE}" ]] || return 0
    awk -v aname="$1" '
        BEGIN { RS = "\f" }
        {
            esc = aname
            gsub(/\./, "\\.", esc)
            p = match($0, "\"name\"[ \t]*:[ \t]*\"" esc "\"")
            if (p == 0) exit
            tail = substr($0, p)
            # первый "digest" после поля name принадлежит тому же объекту ассета
            if (match(tail, /"digest"[ \t]*:[ \t]*"sha256:[0-9a-f]+"/)) {
                m = substr(tail, RSTART, RLENGTH)
                match(m, /sha256:[0-9a-f]+/)
                print substr(m, RSTART, RLENGTH)
            }
        }' "${RELEASE_JSON_FILE}"
}

# verify_checksum <путь> <имя-ассета> -> 0 если всё ок (или проверка невозможна), 1 при несовпадении.
verify_checksum() {
    local path="$1" name="$2" expected actual
    if ! have sha256sum; then
        note "sha256sum не найден — пропускаю проверку контрольной суммы"
        return 0
    fi
    expected="$(get_asset_digest "${name}")" || true
    if [[ -z "${expected}" ]]; then
        note "Контрольная сумма для ${name} не найдена в GitHub API — пропускаю проверку"
        return 0
    fi
    actual="sha256:$(sha256sum "${path}" | awk '{print $1}')"
    if [[ "${actual}" != "${expected}" ]]; then
        echo -e "${RED}[-][${NC}] Контрольная сумма НЕ совпадает для ${name}!" >&2
        echo "    ожидалось (GitHub): ${expected}" >&2
        echo "    получено:           ${actual}" >&2
        return 1
    fi
    info "Контрольная сумма OK (${actual})"
    return 0
}

# ---------------------------------------------------------------- версии
# version_ge A B -> 0, если A >= B (сравнение тегов вида v1.14.3-extended-2.7.3)
version_ge() {
    local a="${1#v}" b="${2#v}"
    [[ "$(printf '%s\n%s\n' "${b}" "${a}" | sort -rV | head -n1)" == "${a}" ]]
}

save_version() { # save_version <tag>
    mkdir -p "${CONFIG_DIR}"
    echo "$1" > "${VERSION_FILE}"
}

ensure_running() {
    if [[ -f "${CONFIG_FILE}" ]] && "${BIN_PATH}" check -c "${CONFIG_FILE}" >/dev/null 2>&1; then
        if systemctl is-active --quiet sing-box.service; then
            info "Перезапускаю сервис с новой версией..."
            systemctl restart sing-box.service
        else
            info "Конфиг валиден. Запускаю сервис..."
            systemctl enable --now sing-box.service
        fi
        sleep 1
        systemctl --no-pager --lines=5 status sing-box.service || true
    else
        note "Конфиг ещё не готов (или невалиден) — сервис НЕ запущен."
        note "После заполнения конфига: systemctl start sing-box"
    fi
}

# ---------------------------------------------------------------- установка бинарника
install_binary() {
    local tag="$1" arch="$2" variant="" file tmp bin
    is_musl && variant="-musl"
    # в ассетах этого форка версия без префикса v: sing-box-1.14.3-extended-...-linux-amd64.tar.gz
    file="sing-box-${tag#v}-linux-${arch}${variant}.tar.gz"
    local url="https://github.com/${REPO}/releases/download/${tag}/${file}"

    info "Версия : ${tag}"
    info "Архитектура: linux-${arch}${variant}"
    info "Скачиваю: ${url}"

    tmp="$(mktemp -d /tmp/sing-box-ext.XXXXXX)"

    download "${url}" "${tmp}/${file}" || { rm -rf "${tmp}"; fail "Не удалось скачать: ${url}"; }
    # сверка контрольной суммы с digest из GitHub API (официальный sha256 ассета)
    verify_checksum "${tmp}/${file}" "${file}" \
        || { rm -rf "${tmp}"; fail "Контрольная сумма не совпала — файл повреждён или подменён. Установка прервана."; }
    tar -xzf "${tmp}/${file}" -C "${tmp}" || { rm -rf "${tmp}"; fail "Не удалось распаковать архив"; }

    # ищем исполняемый файл sing-box в архиве (обычно лежит в корне)
    bin="$(find "${tmp}" -maxdepth 2 -type f -name 'sing-box' | head -n1)"
    [[ -n "${bin}" ]] || { rm -rf "${tmp}"; fail "В архиве не найден бинарник sing-box"; }

    install -m 0755 "${bin}" "${BIN_PATH}"
    rm -rf "${tmp}"
    info "Установлено: ${BIN_PATH}"

    # проверка запускаемости (glibc/musl, архитектура)
    if ! "${BIN_PATH}" version >/dev/null 2>&1; then
        note "Бинарник не запустился. Если ошибка glibc — попробуйте musl-вариант вручную:"
        note "  ${url/-glibc/-musl}"
        fail "Проверьте совместимость бинарника с вашей системой"
    fi
    info "Версия : $(${BIN_PATH} version | head -n1)"
}

# ---------------------------------------------------------------- конфиг
install_config() {
    mkdir -p "${CONFIG_DIR}"
    if [[ ! -f "${CONFIG_FILE}" ]]; then
        cat > "${CONFIG_FILE}" <<'EOF'
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "dns": {
    "servers": [
      { "tag": "google", "address": "tls://8.8.8.8" }
    ],
    "rules": [
      { "outbound": "any", "server": "google" }
    ]
  },
  "inbounds": [
    {
      "type": "mixed",
      "tag": "mixed-in",
      "listen": "127.0.0.1",
      "listen_port": 2080
    }
  ],
  "outbounds": [
    { "type": "direct", "tag": "direct" },
    { "type": "block", "tag": "block" },
    { "type": "dns",    "tag": "dns-out" }
  ]
}
EOF
        chmod 0644 "${CONFIG_FILE}"
        info "Создан стартовый конфиг: ${CONFIG_FILE} (замените на свой)"
    else
        note "Конфиг уже существует, не трогаю: ${CONFIG_FILE}"
    fi
}

# ---------------------------------------------------------------- systemd-юнит
unit_content() {
    cat <<EOF
[Unit]
Description=sing-box extended (SFA) - universal proxy platform
Documentation=https://github.com/${REPO}
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_PATH} run -c ${CONFIG_FILE}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
# Capabilities: TUN/BPF (tun inbound, bpf routing) + binding to ports below 1024
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_SYS_TIME CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
}

install_unit() {
    unit_content > "${UNIT_PATH}"
    chmod 0644 "${UNIT_PATH}"
    info "Systemd-юнит: ${UNIT_PATH}"

    systemctl daemon-reload
}

# ---------------------------------------------------------------- ремонт/синхронизация с версией скрипта
# sync_installation [force_restart]
# Приводит установку в соответствие актуальной версии скрипта без повторной
# скачки бинарника:
#   - конфиг — создаётся только если отсутствует (пользовательский не затирается);
#   - systemd-юнит — сравнивается с новым, при расхождении перезаписывается.
# Если юнит изменился (или force_restart=1) — daemon-reload и рестарт/запуск сервиса.
sync_installation() {
    local force_restart="${1:-0}" changed=0 tmp
    install_config

    tmp="$(mktemp)"
    unit_content > "${tmp}"
    if [[ ! -f "${UNIT_PATH}" ]] || ! cmp -s "${tmp}" "${UNIT_PATH}"; then
        mv "${tmp}" "${UNIT_PATH}" && chmod 0644 "${UNIT_PATH}"
        changed=1
        info "Systemd-юнит обновлён: ${UNIT_PATH}"
    else
        rm -f "${tmp}"
        note "Systemd-юнит уже соответствует актуальной версии скрипта"
    fi

    if [[ "${changed}" -eq 1 || "${force_restart}" -eq 1 ]]; then
        systemctl daemon-reload
        ensure_running
    fi
}

# ---------------------------------------------------------------- apt-пакет (оригинальный sing-box)
handle_apt_package() {
    # Если оригинальный sing-box стоит как apt-пакет — спрашиваем, удалять ли его.
    # Конфиг /etc/sing-box в обоих случаях сохраняется:
    #   - apt-get remove (не purge!) не трогает /etc;
    #   - скрипт существующий config.json никогда не перезаписывает.
    have dpkg-query || return 0
    local status ans="${APT_ANSWER:-}"
    status="$(dpkg-query -W -f='${Status}' sing-box 2>/dev/null || true)"
    [[ "${status}" == *"install ok installed"* ]] || return 0

    echo
    note "Обнаружен оригинальный sing-box, установленный через apt (пакет 'sing-box')."
    if [[ -z "${ans}" ]]; then
        # читаем строго с /dev/tty: при запуске bash <(curl ...) stdin занят самим скриптом
        [[ -r /dev/tty && -w /dev/tty ]] || fail \
            "Нечем задать вопрос (нет интерактивного терминала). Повторите с флагом --remove-apt (удалить apt-версию) или --keep-apt (не трогать)."
        echo "  [y] Удалить apt-версию и установить sing-box-extended"
        echo "  [n] Ничего не трогать (Extended не будет установлен)"
        echo "Конфиг ${CONFIG_FILE} сохранится в любом случае."
        printf "Ваш выбор: "
        read -r ans < /dev/tty || fail "Не удалось прочитать ответ с терминала"
    else
        note "Ответ взят из флага: ${ans}"
    fi

    case "${ans}" in
        [yY]*)
            have apt-get || fail "Найден dpkg, но нет apt-get для удаления пакета"
            info "Удаляю apt-пакет 'sing-box' (конфиг в ${CONFIG_DIR} сохраню)..."
            DEBIAN_FRONTEND=noninteractive apt-get remove -y sing-box \
                || fail "Не удалось удалить apt-пакет 'sing-box'"
            ;;
        *)
            note "Хорошо, установленную версию не трогаю. Extended не будет установлен."
            exit 0
            ;;
    esac
}

# ---------------------------------------------------------------- действия
do_install() {
    check_systemd
    handle_apt_package
    local tag arch installed
    get_latest_tag
    tag="${LATEST_TAG}"
    arch="$(detect_arch)"

    # повторный запуск: если стоит новая версия — починка/синхронизация, иначе выходим
    if [[ -x "${BIN_PATH}" && -f "${VERSION_FILE}" ]]; then
        installed="$(<"${VERSION_FILE}")"
        if version_ge "${installed}" "${tag}"; then
            info "Уже установлена последняя версия: ${installed}."
            note "Проверяю установку на соответствие актуальной версии скрипта (юнит, конфиг)..."
            sync_installation
            reset_hash
            return 0
        fi
        note "Доступна новая версия: ${installed} -> ${tag}. Обновляю..."
    elif [[ -x "${BIN_PATH}" ]]; then
        note "Обнаружена существующая установка: $("${BIN_PATH}" version | head -n1) — ставлю последнюю версию"
    fi

    install_binary "${tag}" "${arch}"
    save_version "${tag}"
    install_config
    install_unit
    ensure_running

    echo
    info "Готово! Команда доступна как в оригинале:"
    echo "      sing-box run -c /etc/sing-box/config.json   # вручную"
    echo "      sing-box version                            # версия"
    echo "      systemctl start|stop|restart|status sing-box"
    reset_hash
}

do_update() {
    check_systemd
    [[ -x "${BIN_PATH}" ]] || fail "sing-box не установлен, выполните сначала: $0 install"
    local tag arch cur
    get_latest_tag
    tag="${LATEST_TAG}"
    if [[ -f "${VERSION_FILE}" ]]; then
        cur="$(<"${VERSION_FILE}")"
        if version_ge "${cur}" "${tag}"; then
            info "Уже установлена последняя версия: ${cur}."
            note "Проверяю установку на соответствие актуальной версии скрипта (юнит, конфиг)..."
            sync_installation
            reset_hash
            return 0
        fi
        note "Доступна новая версия: ${cur} -> ${tag}"
    else
        cur="$("${BIN_PATH}" version | head -n1)"
        info "Текущая версия: ${cur}"
    fi
    arch="$(detect_arch)"
    install_binary "${tag}" "${arch}"
    save_version "${tag}"
    sync_installation 1   # конфиг + юнит; сервис перезапустится (бинарник новый)
    reset_hash
}

# ---------------------------------------------------------------- удаление
do_uninstall() {
    check_systemd
    local purge="${PURGE_ANSWER:-}"

    # вопрос: удалить подчистую (вместе с /etc/sing-box) или оставить конфиг
    if [[ -e "${CONFIG_DIR}" && -z "${purge}" ]]; then
        if [[ -r /dev/tty && -w /dev/tty ]]; then
            echo
            note "Обнаружены данные sing-box-extended: ${CONFIG_DIR}"
            # если рядом стоит apt-версия — у неё тот же каталог конфига
            if have dpkg-query && \
               [[ "$(dpkg-query -W -f='${Status}' sing-box 2>/dev/null || true)" == *"install ok installed"* ]]; then
                note "Внимание: на системе установлен оригинальный sing-box (apt) —"
                note "он тоже использует ${CONFIG_DIR}. Полное удаление затронет и его конфиг."
            fi
            echo "  [y] Удалить всё подчистую, включая конфиг и данные (${CONFIG_DIR})"
            echo "  [n] Оставить конфиг (стандартное удаление)"
            printf "Удалять также ${CONFIG_DIR}? [y/N]: "
            read -r purge < /dev/tty || fail "Не удалось прочитать ответ с терминала"
        else
            note "Нет интерактивного терминала — удаляю стандартно, ${CONFIG_DIR} сохраню."
            note "Для полного удаления подчистую: $0 uninstall --purge"
        fi
    elif [[ -e "${CONFIG_DIR}" && -n "${purge}" ]]; then
        note "Ответ взят из флага: ${purge}"
    fi

    systemctl disable --now sing-box.service 2>/dev/null || true
    rm -f "${UNIT_PATH}" "${VERSION_FILE}"
    systemctl daemon-reload
    rm -f "${BIN_PATH}"
    info "Удалены: ${BIN_PATH}, ${UNIT_PATH}, ${VERSION_FILE}"

    case "${purge}" in
        [yY]*)
            rm -rf "${CONFIG_DIR}"
            info "Удалено подчистую, включая ${CONFIG_DIR}"
            ;;
        *)
            note "Конфиг и данные сохранены в ${CONFIG_DIR} (удалите вручную: rm -rf ${CONFIG_DIR})"
            ;;
    esac

    # подсказка, если оригинальный sing-box всё ещё на месте
    if have dpkg-query && \
       [[ "$(dpkg-query -W -f='${Status}' sing-box 2>/dev/null || true)" == *"install ok installed"* ]]; then
        note "Оригинальный sing-box (apt) по-прежнему установлен — команда sing-box снова будет его"
    fi
    reset_hash
}

do_status() {
    check_systemd
    if [[ -x "${BIN_PATH}" ]]; then
        info "Бинарник: $("${BIN_PATH}" version | head -n1) (${BIN_PATH})"
    else
        note "Бинарник не установлен"
    fi
    systemctl --no-pager status sing-box.service || true
}

# ---------------------------------------------------------------- hash -r
reset_hash() {
    # Чистим кэш путей команд bash, чтобы старая запись (например, на
    # /usr/bin/sing-box от apt-версии) не мешала после установки/удаления.
    # Если скрипт запущен как source install.sh — очищается пользовательский терминал;
    # как отдельный процесс (sudo bash install.sh) — только оболочку самого скрипта.
    hash -r 2>/dev/null || true
}

# ---------------------------------------------------------------- меню
show_menu() {
    echo
    echo "======================================"
    echo "   sing-box-extended (SFA) — установщик"
    echo "======================================"
    echo "  [1] Установить / обновить до последней версии"
    echo "  [2] Удалить"
    echo "  [q] Выйти"
}

# ---------------------------------------------------------------- main
cmd=""
APT_ANSWER=""
PURGE_ANSWER=""
for a in "$@"; do
    case "${a}" in
        --remove-apt)  APT_ANSWER="y" ;;
        --keep-apt)    APT_ANSWER="n" ;;
        --purge)       PURGE_ANSWER="y" ;;
        --keep-config) PURGE_ANSWER="n" ;;
        -h|--help|help) cmd="help" ;;
        *)
            if [[ -z "${cmd}" ]]; then cmd="${a}"; else fail "Неизвестный аргумент: ${a}"; fi
            ;;
    esac
done
# без аргументов: в терминале — меню, без терминала — установка (как раньше)
if [[ -z "${cmd}" ]]; then
    if [[ -r /dev/tty && -w /dev/tty ]]; then
        show_menu
        printf "Выбор: "
        read -r choice < /dev/tty || choice="q"
        case "${choice}" in
            1) cmd="install" ;;
            2) cmd="uninstall" ;;
            *) note "Выход."; exit 0 ;;
        esac
    else
        cmd="install"
    fi
fi

case "${cmd}" in
    install)   need_root; do_install ;;
    update)    need_root; do_update ;;
    uninstall) need_root; do_uninstall ;;
    status)    do_status ;;
    -h|--help|help)
        cat <<'HELP'
Использование: install.sh [install|update|uninstall|status]
                [--remove-apt|--keep-apt]   (для install)
                [--purge|--keep-config]     (для uninstall)

Без аргументов (в интерактивном терминале) — меню:
  [1] Установить / обновить до последней версии
  [2] Удалить (спросит, сохранять ли конфиг)
  [q] Выйти
Без терминала по умолчанию выполняется установка.

Команды:
  install    — скачать последнюю версию и установить
  update     — обновить до последней версии и перезапустить сервис
  uninstall  — удалить бинарник и systemd-юнит; спросит, удалять ли также
               конфиг и данные в /etc/sing-box (подчистую)
  status     — показать статус сервиса и версию

Флаги install (если оригинальный sing-box установлен через apt):
  --remove-apt   не спрашивать: удалить apt-пакет и установить Extended
  --keep-apt     не спрашивать: ничего не трогать, Extended не ставить

Флаги uninstall:
  --purge        не спрашивать: удалить всё подчистую (включая /etc/sing-box)
  --keep-config  не спрашивать: оставить конфиг и данные в /etc/sing-box

Быстрая установка одной командой:
  sudo bash <(curl -Ls https://raw.githubusercontent.com/ZloZloe39/SIng-box-Extended-install/main/install.sh)
HELP
        ;;
    *) fail "Неизвестная команда: ${cmd} (install|update|uninstall|status)" ;;
esac
