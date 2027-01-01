#!/bin/sh

# ============================================================
# Xray TProxy installer for OpenWrt
# Compatible with BusyBox ash
# Encoding: UTF-8 (без поломки консоли под dropbear/openssh)
# ============================================================

PATH="/usr/sbin:/usr/bin:/sbin:/bin"
umask 022

# --- Кодировка: гарантируем UTF-8, чтобы русские символы не ломали консоль ---
export LANG="${LANG:-C.UTF-8}"
export LC_CTYPE="${LC_CTYPE:-C.UTF-8}"

# -------------------- Цвета --------------------

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
light_blue='\033[0;94m'
reset='\033[0m'

# -------------------- Вывод --------------------

print_error() {
    printf "  ${red}Ошибка:${reset} %s\n" "$1" >&2
}

print_success() {
    printf "  ${green}%s${reset}\n" "$1"
}

print_warning() {
    printf "  ${yellow}%s${reset}\n" "$1"
}

print_info() {
    printf "  %s\n" "$1"
}

# -------------------- Проверка root --------------------

if [ "$(id -u)" != "0" ]; then
    print_error "Скрипт должен запускаться от имени root."
    exit 1
fi

# -------------------- Определение пакетного менеджера --------------------

if command -v opkg >/dev/null 2>&1; then
    pkg_manager="opkg"
elif command -v apk >/dev/null 2>&1; then
    pkg_manager="apk"
else
    print_error "Не найден пакетный менеджер opkg или apk."
    exit 1
fi

print_info "Пакетный менеджер: ${yellow}$pkg_manager${reset}"

# -------------------- Архитектура --------------------

arch="$(uname -m)"

case "$arch" in
    x86_64|amd64)
        xray_arch="64"
        ;;
    aarch64|arm64)
        xray_arch="arm64-v8a"
        ;;
    armv7l|armv7*)
        xray_arch="arm32-v7a"
        ;;
    armv6l)
        xray_arch="arm32-v6"
        ;;
    i386|i486|i586|i686)
        xray_arch="32"
        ;;
    mipsel*)
        xray_arch="mips32le"
        ;;
    mips*)
        xray_arch="mips32"
        ;;
    *)
        xray_arch=""
        ;;
esac

print_info "Архитектура: ${yellow}$arch${reset} (xray: ${yellow}$xray_arch${reset})"

# -------------------- Путь к скрипту (используется для задачи cron автообновления geo-файлов) --------------------

install_script_path="$0"
if command -v readlink >/dev/null 2>&1; then
    _script_resolved="$(readlink -f -- "$0" 2>/dev/null)"
    [ -n "$_script_resolved" ] && [ -f "$_script_resolved" ] && install_script_path="$_script_resolved"
elif command -v realpath >/dev/null 2>&1; then
    _script_resolved="$(realpath -- "$0" 2>/dev/null)"
    [ -n "$_script_resolved" ] && [ -f "$_script_resolved" ] && install_script_path="$_script_resolved"
fi
case "$install_script_path" in
    /*) : ;;
    *) install_script_path="$(pwd)/$install_script_path" ;;
esac
[ -f "$install_script_path" ] || install_script_path=""

# -------------------- Скачивание файла --------------------

download_file() {
    url="$1"
    output="$2"

    if command -v curl >/dev/null 2>&1; then
        curl -fL --connect-timeout 15 --max-time 300 \
            "$url" -o "$output"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 30 -O "$output" "$url"
    else
        return 1
    fi
}

# -------------------- Утилиты: jsonfilter / unzip / сборка config --------------------

# Устанавливает утилиту jsonfilter, если её нет (нужна для разбора JSON GitHub API).
ensure_jsonfilter() {
    command -v jsonfilter >/dev/null 2>&1 && return 0

    print_warning "Утилита jsonfilter не найдена, устанавливаем..."

    if [ "$pkg_manager" = "opkg" ]; then
        opkg update >/dev/null 2>&1
        opkg install jsonfilter >/dev/null 2>&1 || return 1
    else
        apk add jsonfilter >/dev/null 2>&1 || return 1
    fi

    command -v jsonfilter >/dev/null 2>&1
}

# Проверяет наличие applet в busybox.
busybox_has_applet() {
    command -v busybox >/dev/null 2>&1 || return 1
    busybox --list 2>/dev/null | grep -qx "$1"
}

# Распаковка zip-архива: используем busybox unzip (без установки отдельного пакета).
do_unzip() {
    if command -v unzip >/dev/null 2>&1; then
        unzip "$@"
    elif busybox_has_applet unzip; then
        busybox unzip "$@"
    else
        return 127
    fi
}

# Гарантирует наличие утилиты unzip (сначала busybox, затем пакет).
ensure_unzip() {
    if command -v unzip >/dev/null 2>&1 || busybox_has_applet unzip; then
        return 0
    fi

    print_warning "Утилита unzip не найдена (busybox unzip недоступен), устанавливаем..."

    if [ "$pkg_manager" = "opkg" ]; then
        opkg update >/dev/null 2>&1
        opkg install unzip >/dev/null 2>&1 || return 1
    else
        apk add unzip >/dev/null 2>&1 || return 1
    fi

    command -v unzip >/dev/null 2>&1 || busybox_has_applet unzip
}

# Проверка валидности скачанного geo-файла (.dat).
# Невалидный файл (или скачивание с ошибкой) не должен заменять рабочий старый файл:
# невалидный сохраняем как *.broken, а в лог сообщаем, что пользователю нужно обновить файл вручную.
geodat_file_ok() {
    _file="$1"

    [ -f "$_file" ] || return 1

    _size="$(wc -c < "$_file" 2>/dev/null | tr -d '[:space:]')"
    [ -n "$_size" ] || return 1
    [ "$_size" -gt 1024 ] 2>/dev/null || return 1

    # HTML-страницы ошибок / редиректов не являются валидными geo-файлами.
    if head -c 512 "$_file" 2>/dev/null | grep -qi 'doctype\|<html'; then
        return 1
    fi

    return 0
}

# Сборка /etc/xray/config.json из шаблонов /etc/xray/confs/*.json.
# Шаблоны - отдельные JSON-объекты, поэтому объединяем их в один валидный JSON-объект,
# чтобы xray не выкидывал ошибку парсинга.
build_xray_config_json() {
    _cfg="/etc/xray/config.json"
    _tmp="${_cfg}.tmp.$$"

    # Защита от перезаписи при повторной установке: сохраняем текущий
    # config.json (мог быть отредактирован пользователем).
    [ -f "$_cfg" ] && cp -f "$_cfg" "$_cfg.bak" 2>/dev/null

    if ! ls /etc/xray/confs/*.json >/dev/null 2>&1; then
        print_warning "Шаблоны в /etc/xray/confs не найдены - ${_cfg} не создан."
        rm -f "$_tmp"
        return 1
    fi

    {
        printf "{\n"
        _first=1
        for _t in /etc/xray/confs/*.json; do
            [ -f "$_t" ] || continue
            _inner="$(sed -e '1d' -e '$d' "$_t" 2>/dev/null | sed -e '/^[[:space:]]*\/\//d')"
            [ -n "$_inner" ] || continue
            if [ "$_first" -eq 1 ]; then
                _first=0
            else
                printf ",\n"
            fi
            printf "%s" "$_inner"
        done
        printf "\n}\n"
    } > "$_tmp" || { rm -f "$_tmp"; return 1; }

    if ! mv -f "$_tmp" "$_cfg"; then
        print_error "Не удалось переместить ${_tmp} в ${_cfg}."
        rm -f "$_tmp"
        return 1
    fi
    print_success "Шаблон ${_cfg} собран из /etc/xray/confs."

    if [ -x /usr/bin/xray ]; then
        if /usr/bin/xray run -test -config "$_cfg" >/dev/null 2>&1; then
            return 0
        fi
        print_warning "Шаблон ${_cfg} не прошёл проверку xray (возможно, нужны подстановки YOUR_UUID / YOUR_PBK / ...)."
    fi

    return 0
}

# -------------------- Получение URL ассета из последнего релиза GitHub --------------------

# get_github_latest_asset <owner/repo> <asset_name> <out_var>
get_github_latest_asset() {
    repo="$1"
    asset="$2"
    out_var="$3"

    if ! command -v jsonfilter >/dev/null 2>&1; then
        ensure_jsonfilter || return 1
    fi

    api="https://api.github.com/repos/${repo}/releases/latest"
    rfile="/tmp/xray-gh-release.json"

    if ! download_file "$api" "$rfile"; then
        rm -f "$rfile"
        return 1
    fi

    i=0
    url=""
    name=""
    while [ "$i" -lt 100 ]; do
        name="$(jsonfilter -i "$rfile" -e "@.assets[${i}].name" 2>/dev/null)"
        [ -z "$name" ] && break
        if [ "$name" = "$asset" ]; then
            url="$(jsonfilter -i "$rfile" -e "@.assets[${i}].browser_download_url" 2>/dev/null)"
            break
        fi
        i=$((i + 1))
    done

    rm -f "$rfile"

    if [ -z "$url" ]; then
        return 1
    fi

    eval "${out_var}=\"\${url}\""
    return 0
}

# -------------------- Обновление geo-файлов --------------------

# Скачивает файлы geodat из последних релизов GitHub (как при установке,
# так и по задаче cron --update-geodat). Заменяет файлы атомарно (через .tmp),
# чтобы не оставить битый файл при обрыве связи.
update_geodat_files() {
    target_dir="$1"
    updated=0
    failed=0
    failed_list=""

    if ! mkdir -p "$target_dir"; then
        print_error "Не удалось создать каталог ${target_dir}."
        return 1
    fi

    if ! command -v jsonfilter >/dev/null 2>&1; then
        ensure_jsonfilter || {
            print_error "jsonfilter не найден, невозможно определить URL geo-файлов."
            return 1
        }
    fi

    printf "\n  Скачиваем geo-файлы в %s (последние релизы)...\n" "$target_dir"

    update_one_geodat() {
        _name="$1"
        _repo="$2"
        _asset="$3"
        _url=""
        _tmp="$target_dir/${_name}.tmp.$$"
        _broken="$target_dir/${_name}.broken"

        if ! get_github_latest_asset "$_repo" "$_asset" _url; then
            print_error "Не удалось получить URL geo-файла ${_name} (${_repo}/${_asset})."
            failed=$((failed + 1))
            failed_list="${failed_list} ${_name}"
            return 0
        fi

        rm -f "$_tmp"

        if ! download_file "$_url" "$_tmp" || ! geodat_file_ok "$_tmp"; then
            if [ -s "$_tmp" ]; then
                mv -f "$_tmp" "$_broken" 2>/dev/null
                print_error "Скачанный файл ${_name} не прошёл проверку валидности."
                print_error "Записан как ${_broken}: не заменяем рабочий ${_name}."
                print_error "Пользователь должен самостоятельно обновить файл ${_name}."
            else
                rm -f "$_tmp"
            fi
            print_error "Не удалось обновить geo-файл ${_name}."
            failed=$((failed + 1))
            failed_list="${failed_list} ${_name}"
            return 0
        fi

        if mv -f "$_tmp" "$target_dir/${_name}"; then
            print_success "geo-файл ${_name} обновлён."
            updated=$((updated + 1))
        else
            rm -f "$_tmp"
            print_error "Не удалось установить geo-файл ${_name}."
            failed=$((failed + 1))
            failed_list="${failed_list} ${_name}"
        fi
    }

    # geoip_v2fly.dat (v2fly/geoip -> geoip.dat)
    update_one_geodat "geoip_v2fly.dat" "v2fly/geoip" "geoip.dat"

    # geosite_v2fly.dat (v2fly/domain-list-community -> dlc.dat)
    update_one_geodat "geosite_v2fly.dat" "v2fly/domain-list-community" "dlc.dat"

    # geoip_zkeenip.dat (jameszeroX/zkeen-ip -> zkeenip.dat)
    update_one_geodat "geoip_zkeenip.dat" "jameszeroX/zkeen-ip" "zkeenip.dat"

    # geosite_zkeen.dat (jameszeroX/zkeen-domains -> zkeen.dat)
    update_one_geodat "geosite_zkeen.dat" "jameszeroX/zkeen-domains" "zkeen.dat"

    if [ "$updated" -gt 0 ]; then
        if [ "$failed" -gt 0 ]; then
            print_warning "Часть geo-файлов обновлена, часть не обновлена. Требует ручного обновления:${failed_list}"
        fi
        return 0
    fi

    if [ "$failed" -gt 0 ]; then
        print_error "Не удалось обновить ни один geo-файл (dat). Возможно, недоступен интернет."
    fi

    return 1
}

# -------------------- Задача cron автообновления geo-файлов --------------------

# Добавляет в /etc/crontabs/root задачу на ежедневное обновление geo-файлов
# в 04:00 по местному времени и запускает crond.
setup_cron_geodat() {
    script_path="$1"
    cron_file="/etc/crontabs/root"
    cron_entry="0 4 * * * \"$script_path\" --update-geodat >> /var/log/xray-geoupdate.log 2>&1"
    tmp=""

    [ -n "$script_path" ] || {
        print_warning "Не удалось определить путь к скрипту — задача cron автообновления geo-файлов не создана."
        print_info "Добавьте её вручную в /etc/crontabs/root (пример):"
        print_info "  0 4 * * * <путь к xray-tproxy-install.sh> --update-geodat >> /var/log/xray-geoupdate.log 2>&1"
        return 1
    }

    mkdir -p /etc/crontabs 2>/dev/null
    touch "$cron_file" 2>/dev/null || {
        print_warning "Не удалось создать $cron_file — задача cron автообновления geo-файлов не создана."
        return 1
    }

    tmp="/etc/crontabs/root.xray-tproxy.tmp.$$"
    awk 'index($0, "--update-geodat") == 0' "$cron_file" > "$tmp" 2>/dev/null || {
        rm -f "$tmp"
        print_warning "Не удалось обновить $cron_file."
        return 1
    }
    printf "%s\n" "$cron_entry" >> "$tmp"
    mv "$tmp" "$cron_file"
    chmod 644 "$cron_file" 2>/dev/null

    if [ -x /etc/init.d/cron ]; then
        /etc/init.d/cron enable >/dev/null 2>&1 || true
        /etc/init.d/cron start >/dev/null 2>&1 || true
    elif command -v crond >/dev/null 2>&1; then
        crond >/dev/null 2>&1 || true
    else
        print_warning "crond не найден — установите пакет cron и запустите crond, иначе автообновление geo-файлов не сработает."
    fi

    print_success "Задача cron автообновления geo-файлов создана: $cron_entry"
    return 0
}

# -------------------- Быстрый режим: только обновление geo-файлов --------------------

# Запускается задачей cron (--update-geodat): обновляет geo-файлы до
# последних версий и перезапускает xray-tproxy, чтобы новые базы вступили в силу.
if [ "$1" = "--update-geodat" ]; then
    printf "=== %s Запуск автообновления geo-файлов ===\n" "$(date '+%Y-%m-%d %H:%M:%S')"
    update_geodat_files /usr/share/xray
    rc=$?
    if [ "$rc" -eq 0 ]; then
        printf "=== %s Автообновление geo-файлов завершено успешно ===\n" "$(date '+%Y-%m-%d %H:%M:%S')"
    else
        printf "=== %s Автообновление geo-файлов завершено с ошибками ===\n" "$(date '+%Y-%m-%d %H:%M:%S')"
    fi
    if pidof xray >/dev/null 2>&1; then
        /etc/init.d/xray-tproxy restart >/dev/null 2>&1 || print_warning "Не удалось перезапустить xray-tproxy после обновления geo-файлов."
    fi
    exit "$rc"
fi

# -------------------- Удаление --------------------

remove_xray_tproxy() {
    printf "\n  Удаление xray-tproxy...\n\n"

    # 1. Остановить и отключить сервис.
    if [ -x /etc/init.d/xray-tproxy ]; then
        /etc/init.d/xray-tproxy stop >/dev/null 2>&1
        /etc/init.d/xray-tproxy disable >/dev/null 2>&1
    fi

    # 1.5. Удалить задачу cron автообновления geo-файлов.
    #    Перезаписываем crontab только если awk отработал успешно,
    #    иначе можно обнулить чужие задачи в /etc/crontabs/root.
    if [ -f /etc/crontabs/root ]; then
        tmp="/etc/crontabs/root.xray-tproxy.tmp.$$"
        if awk 'index($0, "--update-geodat") == 0' /etc/crontabs/root > "$tmp" 2>/dev/null; then
            mv "$tmp" /etc/crontabs/root
            chmod 644 /etc/crontabs/root 2>/dev/null
        else
            rm -f "$tmp"
            print_warning "Не удалось обновить /etc/crontabs/root — задача автообновления могла остаться."
        fi
    fi

    # 2. Убрать nftables-правила и policy routing.
    nft delete table ip xray_tproxy 2>/dev/null
    ip rule del fwmark 0x100/0x100 lookup 100 2>/dev/null
    ip route del local 0.0.0.0/0 dev lo table 100 2>/dev/null

    # 3. Удалить файлы, установленные скриптом.
    #    НЕ трогаем: dnscrypt-proxy2, nfqws2 и конфигурации xray
    #    (/etc/xray/confs, /etc/xray/config.json).
    rm -f /etc/init.d/xray-tproxy
    rm -f /usr/bin/xray
    rm -rf /usr/share/xray
    rm -rf /var/log/xray
    rm -f /etc/xray/tproxy.nft
    rm -f /etc/config/xray
    rm -f /etc/hotplug.d/dhcp/99-xray-tproxy
    rm -f /usr/sbin/xray-tproxy-apply
    rm -f /www/cgi-bin/xray-tproxy-apply
    rm -f /usr/share/luci/menu.d/xray-tproxy.json
    rm -f /usr/share/rpcd/acl.d/xray-tproxy.json
    rm -rf /www/luci-static/resources/view/xray-tproxy
    rm -rf /tmp/xray-install /tmp/xray-gh-release.json

    # 4. Удалить /etc/xray, если там ничего не осталось.
    rmdir /etc/xray 2>/dev/null

    printf "  ${green}xray-tproxy удален.${reset}\n"
    printf "  Для полной очистки выполните самостоятельно:\n"
    printf "    ${yellow}rm -rf /etc/xray/confs /etc/xray/config.json${reset}\n"
    printf "  dnscrypt-proxy2 и nfqws2 не удалены.\n\n"
}

# -------------------- Главное меню --------------------

while true; do
    printf "\n"
    printf "  ${light_blue}Xray TProxy Installer${reset}\n\n"
    printf "  Выберите действие:\n\n"
    printf "  1) Установка xray-tproxy (по умолчанию)\n"
    printf "  2) Удаление и полная очистка xray-tproxy\n\n"
    printf "  Выберите пункт меню [1]: "

    read -r action

    [ -z "$action" ] && action=1

    case "$action" in
        1)
            printf "\n  Выбрана ${light_blue}установка xray-tproxy${reset}\n"
            break
            ;;
        2)
            remove_xray_tproxy
            exit 0
            ;;
        *)
            printf "\n"
            print_error "Неверный выбор. Введите 1 или 2."
            ;;
    esac
done

# -------------------- Проверка интернета --------------------

check_internet() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 10 --max-time 15 \
            https://api.github.com/ \
            -o /dev/null 2>/dev/null
        return $?
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 15 -O /dev/null \
            https://api.github.com/ 2>/dev/null
        return $?
    fi

    return 1
}

offline=0

if ! check_internet; then
    printf "\n"
    printf "  ${red}Не удалось проверить доступность интернета.${reset}\n"
    printf "  Вы должны самостоятельно установить ядро Xray\n"
    printf "  под вашу архитектуру (${yellow}%s${reset}) и файлы geodat.\n\n" "$arch"

    printf "  Продолжить оффлайн-установку? [y/N]: "
    read -r offline_choice

    case "$offline_choice" in
        y|Y)
            offline=1
            print_warning "Продолжаем оффлайн-установку."
            ;;
        *)
            printf "\n"
            print_warning "Установка отменена."
            exit 0
            ;;
    esac
fi

# -------------------- Установка Xray --------------------

install_xray() {
    if [ -z "$xray_arch" ]; then
        print_error "Неизвестная архитектура: $arch"
        return 1
    fi

    if ! ensure_jsonfilter; then
        print_error "Не удалось установить утилиту jsonfilter."
        return 1
    fi

    if ! ensure_unzip; then
        print_error "Не удалось получить утилиту unzip."
        return 1
    fi

    while true; do
        printf "\n  Какую версию ${yellow}Xray${reset} вы хотите установить?\n\n"
        printf "  1) Последнюю стабильную версию (${light_blue}Stable${reset})\n"
        printf "  2) Последнюю предварительную версию (${light_blue}Alpha / Pre-release${reset})\n\n"
        printf "  Выберите пункт [1]: "

        read -r version_choice
        [ -z "$version_choice" ] && version_choice=1

        case "$version_choice" in
            1)
                release_api="https://api.github.com/repos/XTLS/Xray-core/releases/latest"
                release_type="stable"
                break
                ;;
            2)
                release_api="https://api.github.com/repos/XTLS/Xray-core/releases?per_page=30"
                release_type="prerelease"
                break
                ;;
            *)
                print_error "Неверный выбор."
                ;;
        esac
    done

    tmp_dir="/tmp/xray-install"
    mkdir -p "$tmp_dir" || return 1

    printf "\n  Получаем информацию о релизе Xray...\n"

    if ! download_file "$release_api" "$tmp_dir/releases.json"; then
        print_error "Не удалось получить информацию о релизах."
        return 1
    fi

    # Определяем тег релиза.
    if [ "$release_type" = "stable" ]; then
        release_index=""
        release_tag="$(jsonfilter -i "$tmp_dir/releases.json" \
            -e '@.tag_name')"
    else
        release_index=0
        release_tag=""

        while [ "$release_index" -lt 30 ]; do
            is_prerelease="$(jsonfilter -i "$tmp_dir/releases.json" \
                -e "@[${release_index}].prerelease")"

            if [ "$is_prerelease" = "true" ]; then
                release_tag="$(jsonfilter -i "$tmp_dir/releases.json" \
                    -e "@[${release_index}].tag_name")"
                break
            fi

            release_index=$((release_index + 1))
        done
    fi

    if [ -z "$release_tag" ]; then
        print_error "Не удалось определить версию Xray."
        return 1
    fi

    printf "  Выбрана версия: ${yellow}%s${reset}\n" "$release_tag"

    # Имя официального архива.
    asset_name="Xray-linux-${xray_arch}.zip"

    # Получаем URL архива из списка assets.
    asset_index=0
    asset_url=""

    while [ "$asset_index" -lt 100 ]; do
        if [ -n "$release_index" ]; then
            asset_name_check="$(jsonfilter -i "$tmp_dir/releases.json" \
                -e "@[${release_index}].assets[${asset_index}].name")"

            candidate_url="$(jsonfilter -i "$tmp_dir/releases.json" \
                -e "@[${release_index}].assets[${asset_index}].browser_download_url")"
        else
            asset_name_check="$(jsonfilter -i "$tmp_dir/releases.json" \
                -e "@.assets[${asset_index}].name")"

            candidate_url="$(jsonfilter -i "$tmp_dir/releases.json" \
                -e "@.assets[${asset_index}].browser_download_url")"
        fi

        [ -z "$asset_name_check" ] && break

        if [ "$asset_name_check" = "$asset_name" ]; then
            asset_url="$candidate_url"
            break
        fi

        asset_index=$((asset_index + 1))
    done

    if [ -z "$asset_url" ]; then
        print_error "Архив $asset_name не найден в релизе $release_tag."
        return 1
    fi

    printf "\n  Скачиваем ${yellow}%s${reset}...\n" "$asset_name"

    if ! download_file "$asset_url" "$tmp_dir/xray.zip"; then
        print_error "Не удалось скачать Xray."
        return 1
    fi

    mkdir -p "$tmp_dir/unpacked" || {
        print_error "Не удалось создать каталог ${tmp_dir}/unpacked."
        return 1
    }

    if ! do_unzip -o "$tmp_dir/xray.zip" xray \
        -d "$tmp_dir/unpacked" >/dev/null 2>&1; then
        print_error "Не удалось распаковать архив Xray."
        return 1
    fi

    if [ ! -f "$tmp_dir/unpacked/xray" ]; then
        print_error "В архиве отсутствует исполняемый файл xray."
        return 1
    fi

    # Установка бинарника в /usr/bin (стандартное место для пользовательских демонов в OpenWrt).
    # ВАЖНО: в BusyBox OpenWrt нет applet'а install (CONFIG_INSTALL=n), поэтому cp + chmod.
    cp -f "$tmp_dir/unpacked/xray" /usr/bin/xray || return 1
    chmod 0755 /usr/bin/xray || return 1

    if ! /usr/bin/xray version >/dev/null 2>&1; then
        print_error "Xray не запускается. Возможно, бинарник несовместим с архитектурой."
        rm -f /usr/bin/xray
        return 1
    fi

    rm -rf "$tmp_dir"

    print_success "Xray успешно установлен в /usr/bin/xray."
    /usr/bin/xray version

    return 0
}

# -------------------- Запуск установки Xray --------------------

if [ "$offline" -eq 0 ]; then
    install_xray || exit 1
else
    print_warning "Пропущена установка ядра Xray (оффлайн-режим)."
fi

# -------------------- Создание каталогов --------------------

printf "\n  Создаём необходимые каталоги...\n"

mkdir -p /etc/xray || exit 1
mkdir -p /etc/xray/confs || exit 1
mkdir -p /usr/share/xray || exit 1
mkdir -p /var/log/xray || exit 1

touch /var/log/xray/access.log /var/log/xray/error.log || \
    print_warning "Не удалось создать файлы логов в /var/log/xray."

print_success "Каталоги успешно созданы."

# -------------------- IPv4 прокси-сервер в исключение роутинга --------------------

printf "\n  Добавить IPv4 прокси-сервера в исключение роутинга (рекомендуется):?\n"
printf "  Введите IPv4-адрес (или Enter для пропуска): "
read -r proxy_ipv4

proxy_ipv4_set=0

validate_ipv4() {
    ip="$1"
    [ -z "$ip" ] && return 1
    case "$ip" in
        ''|*[!0-9.]*) return 1 ;;
    esac
    # Разбиваем на октеты.
    old_ifs="$IFS"
    IFS=.
    set -- $ip
    IFS="$old_ifs"
    [ $# -eq 4 ] || return 1
    for octet do
        [ -n "$octet" ] || return 1
        case "$octet" in
            ''|*[!0-9]*) return 1 ;;
        esac
        [ "$octet" -ge 0 ] 2>/dev/null || return 1
        [ "$octet" -le 255 ] 2>/dev/null || return 1
        # Запрещаем ведущие нули, кроме самого "0".
        [ "$octet" = "0" ] || {
            [ "${octet#0}" = "$octet" ] || return 1
        }
    done
    return 0
}

if [ -z "$proxy_ipv4" ]; then
    print_warning "Пропущено добавление IPv4 прокси-сервера в исключение роутинга."
elif validate_ipv4 "$proxy_ipv4"; then
    proxy_ipv4_set=1
    print_success "IPv4 прокси сервера (${proxy_ipv4}) был добавлен в исключение роутинга."
else
    print_warning "Неверный формат IPv4-адреса («${proxy_ipv4}») — пропущено добавление в исключение роутинга."
fi

# -------------------- Определение LAN-подсети роутера --------------------

# Подсеть и интерфейс LAN берутся из конфигурации network (uci), чтобы правила
# TPROXY подходили к любой схеме сети, а не только к 192.168.1.0/24.
lan_ifname="$(uci -q get network.lan.device 2>/dev/null)"
[ -n "$lan_ifname" ] || lan_ifname="br-lan"

lan_ipaddr="$(uci -q get network.lan.ipaddr 2>/dev/null)"
lan_netmask="$(uci -q get network.lan.netmask 2>/dev/null)"

# Префикс маски: 255.255.255.0 -> 24.
mask_to_prefix() {
    _n=0
    for _octet in $(printf '%s' "$1" | tr '.' ' '); do
        case "$_octet" in
            255) _n=$((_n + 8)) ;;
            254) _n=$((_n + 7)) ;;
            252) _n=$((_n + 6)) ;;
            248) _n=$((_n + 5)) ;;
            240) _n=$((_n + 4)) ;;
            224) _n=$((_n + 3)) ;;
            192) _n=$((_n + 2)) ;;
            128) _n=$((_n + 1)) ;;
            0)   : ;;
            *)   return 1 ;;
        esac
    done
    printf '%s' "$_n"
}

# Адрес сети = IP AND маска (целочисленная арифметика BusyBox ash это умеет).
lan_subnet=""
if [ -n "$lan_ipaddr" ] && [ -n "$lan_netmask" ]; then
    _old_ifs="$IFS"
    IFS=.
    set -- $lan_ipaddr
    _ip_a="$1"; _ip_b="$2"; _ip_c="$3"; _ip_d="$4"
    set -- $lan_netmask
    _m_a="$1"; _m_b="$2"; _m_c="$3"; _m_d="$4"
    IFS="$_old_ifs"
    _prefix="$(mask_to_prefix "$lan_netmask")"
    if [ -n "$_prefix" ]; then
        lan_subnet="$((_ip_a & _m_a)).$((_ip_b & _m_b)).$((_ip_c & _m_c)).$((_ip_d & _m_d))/$_prefix"
    fi
fi

# Если маску определить не удалось — считаем стандартную /24.
if [ -z "$lan_subnet" ] && [ -n "$lan_ipaddr" ]; then
    lan_subnet="$(printf '%s' "$lan_ipaddr" | awk -F. '{ print $1 "." $2 "." $3 ".0/24" }')"
fi

[ -n "$lan_subnet" ] || lan_subnet="192.168.1.0/24"

# Проверка CIDR-строки вида 192.168.1.0/24.
validate_cidr() {
    _cidr="$1"
    _net="${_cidr%/*}"
    _pfx="${_cidr#*/}"
    [ "$_net" != "$_cidr" ] || return 1
    [ -n "$_pfx" ] || return 1
    case "$_pfx" in
        *[!0-9]*) return 1 ;;
    esac
    [ "$_pfx" -ge 0 ] 2>/dev/null || return 1
    [ "$_pfx" -le 32 ] 2>/dev/null || return 1
    validate_ipv4 "$_net"
}

printf "\n  Обнаружена LAN-подсеть роутера: ${yellow}%s${reset} (интерфейс ${yellow}%s${reset}).\n" "$lan_subnet" "$lan_ifname"
printf "  Использовать её для правил TPROXY? [Y/n]: "
read -r lan_confirm

case "$lan_confirm" in
    n|N)
        printf "  Введите подсеть LAN вручную (пример: 192.168.1.0/24): "
        read -r lan_manual
        if validate_cidr "$lan_manual"; then
            lan_subnet="$lan_manual"
            print_success "Подсеть LAN: ${lan_subnet}"
        else
            print_warning "Неверный формат — остаётся обнаруженная подсеть ${lan_subnet}"
        fi
        ;;
    *)
        print_success "Подсеть LAN: ${lan_subnet} (интерфейс ${lan_ifname})"
        ;;
esac

# Настраивает dnsmasq (/etc/config/dhcp) на отправку DNS-запросов в dnscrypt-proxy2.
# Настройка выполняется через uci (а не дописыванием строк в конец файла), чтобы опции
# попадали в нужный раздел config dnsmasq и не ломали конфиг.
configure_dnsmasq_for_dnscrypt() {
    if [ ! -f /etc/config/dhcp ]; then
        print_warning "/etc/config/dhcp не найден - настройка dnsmasq пропущена."
        return 1
    fi

    if ! command -v uci >/dev/null 2>&1; then
        print_warning "uci не найден - настройка /etc/config/dhcp пропущена."
        return 1
    fi

    uci -q get dhcp.@dnsmasq[0] >/dev/null 2>&1 || uci -q add dhcp dnsmasq >/dev/null 2>&1
    uci -q set "dhcp.@dnsmasq[0].noresolv=1" >/dev/null 2>&1
    uci -q set "dhcp.@dnsmasq[0].cachesize=0" >/dev/null 2>&1
    uci -q del_list "dhcp.@dnsmasq[0].server=127.0.0.53" >/dev/null 2>&1
    uci -q add_list "dhcp.@dnsmasq[0].server=127.0.0.53" >/dev/null 2>&1
    if ! uci commit dhcp >/dev/null 2>&1; then
        print_error "uci commit dhcp не выполнен — изменения /etc/config/dhcp не сохранены."
        return 1
    fi

    /etc/init.d/dnsmasq restart >/dev/null 2>&1 || \
        print_warning "dnsmasq не перезапустился — настройки DNS применятся после следующего перезапуска dnsmasq."

    print_success "dnsmasq настроен: noresolv=1, server=127.0.0.53, cachesize=0."
    return 0
}

# -------------------- dnscrypt-proxy2 --------------------

if [ "$offline" -eq 1 ]; then
    print_warning "Оффлайн-режим: установка dnscrypt-proxy2 пропущена."
    dnscrypt_choice="n"
else
    printf "\n  Установить ${yellow}dnscrypt-proxy2${reset} (рекомендуется)? [Y/n]: "
    read -r dnscrypt_choice
    [ -z "$dnscrypt_choice" ] && dnscrypt_choice="y"
fi

dnscrypt_installed=0
dnscrypt_dns_switched=0

case "$dnscrypt_choice" in
    y|Y)
        if [ "$pkg_manager" = "opkg" ]; then
            opkg update && opkg install dnscrypt-proxy2 || {
                print_error "Не удалось установить dnscrypt-proxy2 через opkg."
            }
        else
            apk add dnscrypt-proxy2 || {
                print_error "Не удалось установить dnscrypt-proxy2 через apk."
            }
        fi

        if command -v dnscrypt-proxy >/dev/null 2>&1 || opkg list-installed dnscrypt-proxy2 >/dev/null 2>&1 || apk info -e dnscrypt-proxy2 >/dev/null 2>&1; then
            dnscrypt_installed=1
            print_success "dnscrypt-proxy2 установлен."
        else
            print_warning "dnscrypt-proxy2 не найден после установки."
        fi
        ;;
    *)
        print_warning "Пропущена установка dnscrypt-proxy2."
        ;;
esac

if [ "$dnscrypt_installed" -eq 1 ]; then
    # Включаем сервис.
    /etc/init.d/dnscrypt-proxy enable >/dev/null 2>&1 || true

    # Пишем конфигурационный файл dnscrypt-proxy2.
    mkdir -p /etc/dnscrypt-proxy2 || print_error "Не удалось создать каталог /etc/dnscrypt-proxy2."
    cat > /etc/dnscrypt-proxy2/dnscrypt-proxy.toml <<'EOF' || print_error "Не удалось записать /etc/dnscrypt-proxy2/dnscrypt-proxy.toml."
server_names = ['google', 'cloudflare']

listen_addresses = ['127.0.0.53:53']

max_clients = 250
ipv4_servers = true
ipv6_servers = false

dnscrypt_servers = false

doh_servers = true
odoh_servers = false
require_dnssec = false
require_nolog = true
require_nofilter = true
disabled_server_names = []
force_tcp = false
http3 = false
http3_probe = false
timeout = 5000
keepalive = 30
log_files_max_size = 10
log_files_max_age = 7
log_files_max_backups = 1
cert_refresh_delay = 240

bootstrap_resolvers = ['8.8.8.8:53', '8.8.4.4:53', '1.1.1.1:53']

ignore_system_dns = true
netprobe_timeout = 60
netprobe_address = '8.8.8.8:53'

block_ipv6 = false
block_unqualified = true
block_undelegated = true
reject_ttl = 10

cache = true
cache_size = 4096
cache_min_ttl = 2400
cache_max_ttl = 86400
cache_neg_min_ttl = 60
cache_neg_max_ttl = 600

[captive_portals]
[local_doh]
[query_log]
format = 'tsv'
[nx_log]
format = 'tsv'
[blocked_names]
[blocked_ips]
[allowed_names]
[allowed_ips]
[schedules]
[sources]

[sources.public-resolvers]
urls = [
 'https://raw.githubusercontent.com/DNSCrypt/dnscrypt-resolvers/master/v3/public-resolvers.md',
 'https://download.dnscrypt.info/resolvers-list/v3/public-resolvers.md',
]
cache_file = 'public-resolvers.md'
minisign_key = 'RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO3'
refresh_delay = 73
prefix = ''

[sources.relays]
urls = [
 'https://raw.githubusercontent.com/DNSCrypt/dnscrypt-resolvers/master/v3/relays.md',
 'https://download.dnscrypt.info/resolvers-list/v3/relays.md',
]
cache_file = 'relays.md'
minisign_key = 'RWQf6LRCGA9i53mlYecO4IzT51TGPpvWucNSCh1CBM0QTaLn73Y7GFO3'
refresh_delay = 73
prefix = ''

[broken_implementations]
fragments_blocked = [
 'cisco',
 'cisco-ipv6',
 'cisco-familyshield',
 'cisco-familyshield-ipv6',
 'cisco-sandbox',
 'cleanbrowsing-adult',
 'cleanbrowsing-adult-ipv6',
 'cleanbrowsing-family',
 'cleanbrowsing-family-ipv6',
 'cleanbrowsing-security',
 'cleanbrowsing-security-ipv6',
]

[doh_client_x509_auth]

[anonymized_dns]
skip_incompatible = false

[dns64]
[ip_encryption]
algorithm = "none"
key = ""

# [monitoring_ui]
# enabled = false
# listen_address = "127.0.0.1:8080"
# username = "admin"
# password = "changeme"
# tls_certificate = ""
# tls_key = ""
# enable_query_log = true
# privacy_level = 1

[static]
EOF
    print_success "Конфигурация dnscrypt-proxy2 записана в /etc/dnscrypt-proxy2/dnscrypt-proxy.toml."

    # Запускаем dnscrypt-proxy и переключаем на него dnsmasq только если он
    # действительно слушает 127.0.0.53:53. Иначе все DNS-запросы сети ушли бы
    # на мёртвый адрес и DNS отвалился бы до следующей перезагрузки.
    /etc/init.d/dnscrypt-proxy start >/dev/null 2>&1
    sleep 2
    if pidof dnscrypt-proxy >/dev/null 2>&1 || netstat -ln 2>/dev/null | grep -q '127\.0\.0\.53:53'; then
        dnscrypt_dns_switched=1
        configure_dnsmasq_for_dnscrypt
    else
        print_error "dnscrypt-proxy не запустился (или не слушает 127.0.0.53:53)."
        print_error "DNS не переключали — остаётся обычный dnsmasq, сеть работает как раньше."
        print_info "Подробности: logread | grep dnscrypt; повторный запуск: /etc/init.d/dnscrypt-proxy start"
    fi
else
    print_info "DNS остаётся на dnsmasq: /etc/config/dhcp не изменён (по умолчанию), dnsmasq слушает и сам отправляет запросы."
fi

# Готовит wget с поддержкой SSL для репозитория nfqws2:
# устанавливает wget-ssl и удаляет wget-nossl (если он установлен).
prepare_wget_ssl() {
    if [ "$pkg_manager" = "opkg" ]; then
        opkg update >/dev/null 2>&1

        if opkg list-installed 2>/dev/null | grep -q '^wget-nossl'; then
            opkg install wget-ssl >/dev/null 2>&1
            opkg remove wget-nossl >/dev/null 2>&1
        else
            opkg install wget-ssl >/dev/null 2>&1
        fi

        if opkg list-installed 2>/dev/null | grep -q '^wget-ssl'; then
            return 0
        fi
    else
        if apk info -e wget-nossl >/dev/null 2>&1; then
            apk add wget-ssl >/dev/null 2>&1
            apk del wget-nossl >/dev/null 2>&1
        else
            apk add wget-ssl >/dev/null 2>&1
        fi

        if apk info -e wget-ssl >/dev/null 2>&1; then
            return 0
        fi
    fi

    # Если пакет называется иначе, но wget уже создан с SSL - считаем успехом.
    if wget --version 2>/dev/null | grep -qi 'ssl'; then
        return 0
    fi

    return 1
}

# -------------------- nfqws2 --------------------

printf "\n  Установить ${yellow}nfqws2${reset} (по туториалу с GitHub)? [Y/n]: "
read -r nfqws_choice
[ -z "$nfqws_choice" ] && nfqws_choice="y"

case "$nfqws_choice" in
    y|Y)
        if [ "$offline" -eq 1 ]; then
            print_warning "Оффлайн-режим: установка nfqws2 пропущена."
        elif ! prepare_wget_ssl; then
            print_error "Не удалось подготовить wget-ssl / удалить wget-nossl."
            print_error "Установка nfqws2 пропущена - продолжаем установку xray-tproxy."
        else
            if [ "$pkg_manager" = "opkg" ]; then
                print_info "Установка nfqws2 через opkg (OpenWrt)..."
                wget -O /tmp/nfqws2-keenetic.pub "https://nfqws.github.io/nfqws2-keenetic/openwrt/nfqws2-keenetic.pub" 2>/dev/null && \
                    opkg-key add /tmp/nfqws2-keenetic.pub 2>/dev/null || true
                echo "src/gz nfqws2-keenetic https://nfqws.github.io/nfqws2-keenetic/openwrt" > /etc/opkg/nfqws2-keenetic.conf
                opkg update && opkg install nfqws2-keenetic || {
                    print_error "Не удалось установить nfqws2 через opkg."
                }
            else
                print_info "Установка nfqws2 через apk (OpenWrt 25.xx / snapshot)..."
                mkdir -p /etc/apk/keys 2>/dev/null
                wget -O /etc/apk/keys/nfqws2-keenetic.pem "https://nfqws.github.io/nfqws2-keenetic/openwrt/nfqws2-keenetic.pem" 2>/dev/null || true
                #apk читает либо /etc/apk/repositories.d/*.list, либо единый
                #/etc/apk/repositories — поддерживаем оба варианта.
                if [ -d /etc/apk/repositories.d ]; then
                    echo "https://nfqws.github.io/nfqws2-keenetic/openwrt/packages.adb" > /etc/apk/repositories.d/nfqws2-keenetic.list
                else
                    grep -qxF "https://nfqws.github.io/nfqws2-keenetic/openwrt/packages.adb" /etc/apk/repositories 2>/dev/null || \
                        echo "https://nfqws.github.io/nfqws2-keenetic/openwrt/packages.adb" >> /etc/apk/repositories
                fi
                apk --update-cache add nfqws2-keenetic || {
                    print_error "Не удалось установить nfqws2 через apk."
                }
            fi
            if command -v nfqws2 >/dev/null 2>&1 || opkg list-installed nfqws2-keenetic >/dev/null 2>&1 || apk info -e nfqws2-keenetic >/dev/null 2>&1; then
                print_success "nfqws2 установлен."
            else
                print_warning "nfqws2 не найден после установки."
            fi
        fi
        ;;
    *)
        print_warning "Пропущена установка nfqws2."
        ;;
esac


# -------------------- Автообновление geo-файлов --------------------

printf "\n  Включить автообновление geo-файлов (cron, ежедневно в 04:00)? [Y/n]: "
read -r geodat_autoupdate_choice
[ -z "$geodat_autoupdate_choice" ] && geodat_autoupdate_choice="y"

case "$geodat_autoupdate_choice" in
    n|N)
        geodat_autoupdate=0
        print_warning "Автообновление geo-файлов отключено."
        ;;
    *)
        geodat_autoupdate=1
        print_success "Автообновление geo-файлов включено (cron, ежедневно в 04:00)."
        ;;
esac

xray_installer_path="${install_script_path:-/usr/bin/xray-tproxy-install.sh}"

if [ -z "$install_script_path" ]; then
    print_warning "Путь к скрипту не определён (например, запуск через curl | sh)."
    print_warning "Для работы автообновления cron сохраните скрипт постоянно, например:"
    print_info "  cp xray-tproxy-install.sh /usr/bin/xray-tproxy-install.sh && chmod +x /usr/bin/xray-tproxy-install.sh"
fi

# -------------------- Init-скрипт /etc/init.d/xray-tproxy --------------------

_xray_init_tmp="/etc/init.d/xray-tproxy.tmp.$$"
_xray_init_out="/etc/init.d/xray-tproxy.tmp.$$.new"

cat > "$_xray_init_tmp" <<'EOF'
#!/bin/sh /etc/rc.common

USE_PROCD=1
START=99
STOP=15

NAME="xray-tproxy"
CONF="xray"
PROG="/usr/bin/xray"
NFT_TABLE="xray_tproxy"
NFT_FILE="/etc/xray/tproxy.nft"

# Путь к установщику (используется задачей cron автообновления geo-файлов).
XRAY_INSTALLER="__XRAY_INSTALLER__"

# Автообновление geo-файлов: 1 - включено, 0 - выключено.
# Чтобы изменить вручную: поправьте переменную и перезапустите сервис.
GEODAT_AUTOUPDATE="__GEODAT_AUTOUPDATE__"

GEODAT_CRON_FILE="/etc/crontabs/root"
GEODAT_CRON_ENTRY="0 4 * * * \"${XRAY_INSTALLER}\" --update-geodat >> /var/log/xray-geoupdate.log 2>&1"

# Записывает задачу cron автообновления geo-файлов (перезаписывает старые).
xray_geodat_cron_write() {
    [ -n "$XRAY_INSTALLER" ] || return 1
    [ "$GEODAT_AUTOUPDATE" = "1" ] || return 0
    # Не пишем cron-задачу, если файла установщика нет (например, запуск через
    # curl | sh): иначе получим ежедневно падающую задачу на несуществующий путь.
    if [ ! -f "$XRAY_INSTALLER" ]; then
        logger -t "$NAME" "Автообновление geo-файлов пропущено: файл установщика $XRAY_INSTALLER не найден"
        return 0
    fi

    local cron_file tmp
    cron_file="/etc/crontabs/root"
    tmp="${cron_file}.xray-tproxy.tmp.$$"

    mkdir -p /etc/crontabs 2>/dev/null
    touch "$cron_file" 2>/dev/null || { rm -f "$tmp"; return 1; }

    awk 'index($0, "--update-geodat") == 0' "$cron_file" > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    printf "%s\n" "$GEODAT_CRON_ENTRY" >> "$tmp" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$cron_file" 2>/dev/null || { rm -f "$tmp"; return 1; }
    chmod 644 "$cron_file" 2>/dev/null

    if [ -x /etc/init.d/cron ]; then
        /etc/init.d/cron enable >/dev/null 2>&1
        /etc/init.d/cron start >/dev/null 2>&1
    elif command -v crond >/dev/null 2>&1; then
        crond >/dev/null 2>&1
    fi
    return 0
}

# Удаляет задачу cron автообновления geo-файлов.
xray_geodat_cron_remove() {
    [ "$GEODAT_AUTOUPDATE" = "1" ] && return 0
    [ -f "/etc/crontabs/root" ] || return 0

    local cron_file tmp
    cron_file="/etc/crontabs/root"
    tmp="${cron_file}.xray-tproxy.tmp.$$"

    # Перезаписываем crontab только при успешном awk, иначе обнулим чужие задачи.
    if awk 'index($0, "--update-geodat") == 0' "$cron_file" > "$tmp" 2>/dev/null; then
        mv "$tmp" "$cron_file" 2>/dev/null
        chmod 644 "$cron_file" 2>/dev/null
    else
        rm -f "$tmp"
    fi
    return 0
}

start_service() {
   config_load "$CONF"

   local enabled
   config_get_bool enabled "enabled" "enabled" "0"
   [ "$enabled" -eq "1" ] || return 1

   # --- Получаем параметры конфигурации ---
   local confdir conffiles datadir dialer format

   config_get confdir "config" "confdir"
   config_get conffiles "config" "conffiles"
   config_get datadir "config" "datadir" "/usr/share/xray"
   config_get dialer "config" "dialer"
   config_get format "config" "format" "json"

   # --- 1. Проверка наличия конфигурации ---
   if [ -n "$confdir" ]; then
       if [ ! -d "$confdir" ]; then
           echo "Xray confdir does not exist: $confdir" >&2
           stop_service
           return 1
       fi
   elif [ -n "$conffiles" ]; then
       for i in $conffiles; do
           if [ ! -f "$i" ]; then
               echo "Xray config file does not exist: $i" >&2
               stop_service
               return 1
           fi
       done
   else
       echo "No Xray confdir or conffiles configured" >&2
       stop_service
       return 1
   fi

   # --- 2. Проверка синтаксиса конфигурации Xray ---
   local check_args=""

   if [ -n "$confdir" ]; then
       check_args="-confdir $confdir"
   else
       for i in $conffiles; do
           check_args="$check_args -config $i"
       done
   fi

   [ -n "$format" ] && check_args="$check_args -format $format"

   if ! "$PROG" run $check_args -test; then
       echo "Xray configuration test failed. Disabling TPROXY." >&2
       logger -t "$NAME" "Проверка конфигурации Xray не пройдена — TPROXY отключён"
       stop_service
       return 1
   fi

   # --- 3. Modules & logs ---
   modprobe nf_tproxy_ipv4 || {
       echo "Не удалось загрузить модуль nf_tproxy_ipv4 (modprobe)." >&2
       logger -t "$NAME" "modprobe nf_tproxy_ipv4 не выполнен"
       return 1
   }
   modprobe nft_tproxy || {
       echo "Не удалось загрузить модуль nft_tproxy (modprobe)." >&2
       logger -t "$NAME" "modprobe nft_tproxy не выполнен"
       return 1
   }

   mkdir -p /var/log/xray || echo "Не удалось создать /var/log/xray." >&2
   touch /var/log/xray/access.log /var/log/xray/error.log || \
       echo "Не удалось создать файлы логов в /var/log/xray." >&2

   # --- 4. Policy routing ---
   ip route replace local 0.0.0.0/0 dev lo table 100 || {
       echo "Не удалось добавить маршрут local 0.0.0.0/0 dev lo table 100." >&2
       logger -t "$NAME" "ip route replace (table 100) не выполнен"
   }

   if ! ip rule show | grep -q "fwmark 0x100/0x100 lookup 100"; then
       ip rule add pref 100 fwmark 0x100/0x100 lookup 100 || {
           echo "Не удалось добавить правило ip rule (fwmark 0x100 lookup 100)." >&2
           logger -t "$NAME" "ip rule add (fwmark 0x100 lookup 100) не выполнен"
       }
   fi

   # --- 5. nftables rules ---
   nft delete table ip "$NFT_TABLE" 2>/dev/null
   nft -f "$NFT_FILE" || {
       echo "Failed to load $NFT_FILE" >&2
       logger -t "$NAME" "не удалось загрузить правила из $NFT_FILE"
       stop_service
       return 1
   }

   # --- 6. Start Xray ---
   procd_open_instance "$NAME"
   procd_set_param command "$PROG" run

   [ -n "$confdir" ] && procd_append_param command -confdir "$confdir"

   if [ -n "$conffiles" ]; then
       for i in $conffiles; do
           procd_append_param command -config "$i"
       done
   fi

   [ -n "$format" ] && procd_append_param command -format "$format"
   [ -n "$dialer" ] && procd_set_param env XRAY_BROWSER_DIALER="$dialer"
   procd_set_param env XRAY_LOCATION_ASSET="$datadir"

   [ -n "$conffiles" ] && procd_set_param file $conffiles

   procd_set_param limits core="unlimited"
   procd_set_param limits nofile="1000000 1000000"
   procd_set_param stdout 1
   procd_set_param stderr 1
   procd_set_param respawn

   procd_close_instance

   # --- 7. Автообновление geo-файлов (cron) ---
   if [ "$GEODAT_AUTOUPDATE" = "1" ]; then
       xray_geodat_cron_write
   else
       xray_geodat_cron_remove
   fi
}

stop_service() {
   # 1. Убираем nft-правила
   nft delete table ip "$NFT_TABLE" 2>/dev/null

   # 2. Чистим policy routing (правило и маршрут в table 100)
   ip rule del fwmark 0x100/0x100 lookup 100 2>/dev/null
   ip route del local 0.0.0.0/0 dev lo table 100 2>/dev/null
}

reload_service() {
   stop
   start
}

service_triggers() {
   procd_add_reload_trigger "$CONF"
}
EOF


if sed -e "s|__XRAY_INSTALLER__|${xray_installer_path}|g" \
        -e "s|__GEODAT_AUTOUPDATE__|${geodat_autoupdate}|g" \
        "$_xray_init_tmp" > "$_xray_init_out" 2>/dev/null && \
   mv -f "$_xray_init_out" /etc/init.d/xray-tproxy; then
    chmod +x /etc/init.d/xray-tproxy
else
    rm -f "$_xray_init_tmp" "$_xray_init_out"
    print_warning "Не удалось подставить путь к скрипту и флаг автообновления в init-скрипт."
fi
rm -f "$_xray_init_tmp"
rm -f "$_xray_init_out"
print_success "Init-скрипт создан: /etc/init.d/xray-tproxy."

# -------------------- /etc/xray/tproxy.nft --------------------

if [ "$proxy_ipv4_set" -eq 1 ]; then
    nft_proxy_suffix=",
           ${proxy_ipv4}/32"
else
    nft_proxy_suffix=""
fi

nft_file_content() {
    cat <<EOF
table ip xray_tproxy {
   chain prerouting {
       type filter hook prerouting priority mangle + 10; policy accept;

       # Exclude private and reserved destinations
       ip daddr {
           0.0.0.0/8,
           10.0.0.0/8,
           100.64.0.0/10,
           127.0.0.0/8,
           169.254.0.0/16,
           172.16.0.0/12,
           192.0.0.0/24,
           192.168.0.0/16,
           198.18.0.0/15,
           224.0.0.0/4,
           240.0.0.0/4,
           255.255.255.255${nft_proxy_suffix}
       } return

       # Router-originated packets (already marked)
       meta mark & 0x00000100 == 0x00000100 meta l4proto tcp tproxy ip to :12345 accept

       meta mark & 0x00000100 == 0x00000100 meta l4proto udp tproxy ip to :12345 accept

       # LAN devices (подсеть и интерфейс определены при установке)
       iifname "$lan_ifname" ip saddr $lan_subnet meta l4proto tcp tproxy ip to :12345 meta mark set meta mark | 0x100 accept

       iifname "$lan_ifname" ip saddr $lan_subnet meta l4proto udp tproxy ip to :12345 meta mark set meta mark | 0x100 accept
   }

   chain output {
       type route hook output priority mangle; policy accept;

       # Do not proxy private and reserved destinations
       ip daddr {
           0.0.0.0/8,
           10.0.0.0/8,
           100.64.0.0/10,
           127.0.0.0/8,
           169.254.0.0/16,
           172.16.0.0/12,
           192.0.0.0/24,
           192.168.0.0/16,
           198.18.0.0/15,
           224.0.0.0/4,
           240.0.0.0/4,
           255.255.255.255${nft_proxy_suffix}
       } return

       # Xray outbound sockets: mark 255
       meta mark 0x000000ff return

       # Preserve NFQWS2-marked packets
       meta mark & 0x40000000 != 0 return

       # Do not mark packets already marked for TProxy
       meta mark & 0x00000100 != 0 return

       # Mark router-originated TCP and UDP
       meta l4proto tcp meta mark set meta mark | 0x00000100
       meta l4proto udp meta mark set meta mark | 0x00000100
   }
}
EOF
}

nft_file_content > /etc/xray/tproxy.nft
print_success "Правила nftables записаны в /etc/xray/tproxy.nft."

# -------------------- /etc/config/xray --------------------

# Защита от перезаписи при повторной установке: сохраняем существующий
# /etc/config/xray в .bak (политики устройств перенесём в новый конфиг ниже,
# после его перезаписи).
_xray_config_had_backup=0
if [ -f /etc/config/xray ] && cp -f /etc/config/xray /etc/config/xray.bak 2>/dev/null; then
    _xray_config_had_backup=1
    print_info "Существующий /etc/config/xray сохранён в /etc/config/xray.bak."
fi

printf "\n  Использовать папку с конфигурациями Xray (по умолчанию: Y) или один файл с конфигурацией? [Y/n]: "
read -r xray_conf_choice
[ -z "$xray_conf_choice" ] && xray_conf_choice="y"

case "$xray_conf_choice" in
    n|N)
        xray_use_confdir=0
        cat > /etc/config/xray <<'EOF'
config xray 'enabled'
	option enabled '1'
	option auto_add '1'
	option auto_add_policy 'proxy'

config xray 'config'
#    option confdir '/etc/xray/confs'
	option conffiles '/etc/xray/config.json'
	option datadir '/usr/share/xray'
	option dialer ''
	option format 'json'
EOF
        print_success "Конфигурация Xray записана в /etc/config/xray (один файл: /etc/xray/config.json)."
        ;;
    *)
        xray_use_confdir=1
        cat > /etc/config/xray <<'EOF'
config xray 'enabled'
	option enabled '1'
	option auto_add '1'
	option auto_add_policy 'proxy'

config xray 'config'
	option confdir '/etc/xray/confs'
#    list conffiles '/etc/xray/config.json'
	option datadir '/usr/share/xray'
	option dialer ''
	option format 'json'
EOF
        print_success "Конфигурация Xray записана в /etc/config/xray (папка: /etc/xray/confs)."
        ;;
esac

# Переносим политики устройств (config device) из резервной копии в свежий
# конфиг, чтобы повторная установка не теряла настройки LuCI.
if [ "$_xray_config_had_backup" -eq 1 ] && grep -q '^config device' /etc/config/xray.bak 2>/dev/null; then
    _devs="/tmp/xray-devices.$$"
    if awk '/^config[ \t]/ { p = ($0 ~ /^config[ \t]+device([ \t]|$)/) } p { print }' \
            /etc/config/xray.bak > "$_devs" 2>/dev/null && [ -s "$_devs" ]; then
        cat "$_devs" >> /etc/config/xray
        print_info "Политики устройств из старого конфига перенесены в новый /etc/config/xray."
    fi
    rm -f "$_devs"
fi

# -------------------- Интеграция с LuCI --------------------

printf "\n  Установить интеграцию с LuCI — страницу «Xray TProxy» с политиками для устройств? [Y/n]: "
read -r luci_choice
[ -z "$luci_choice" ] && luci_choice="y"

case "$luci_choice" in
    n|N)
        luci_integration=0
        print_warning "Интеграция с LuCI пропущена: политики по устройствам не настраиваются, весь трафик устройств идёт через прокси по общим правилам роутинга."
        ;;
    *)
        luci_integration=1
        print_success "Интеграция с LuCI будет установлена."
        ;;
esac

# -------------------- Скачивание geo-файлов и задача cron автообновления --------------------

if [ "$offline" -eq 1 ]; then
    print_warning "Пропущена загрузка geo-файлов (оффлайн-режим)."
else
    update_geodat_files /usr/share/xray || print_warning "Некоторые geo-файлы не удалось скачать."
fi

if [ "$geodat_autoupdate" -eq 1 ]; then
    if [ "$offline" -eq 1 ]; then
        print_warning "Оффлайн-режим: задача cron автообновления geo-файлов не создана."
    elif [ -n "$install_script_path" ] && [ -f "$install_script_path" ]; then
        setup_cron_geodat "$install_script_path"
    else
        print_warning "Не удалось определить путь к скрипту - задача cron автообновления geo-файлов не создана."
        print_info "Добавьте её вручную в /etc/crontabs/root (пример):"
        print_info "  0 4 * * * \"<путь к xray-tproxy-install.sh>\" --update-geodat >> /var/log/xray-geoupdate.log 2>&1"
    fi
else
    print_info "Автообновление geo-файлов отключено (переменная GEODAT_AUTOUPDATE в /etc/init.d/xray-tproxy)."
fi

# -------------------- Ядерные модули --------------------

printf "\n  Устанавливаем ядерные модули для TPROXY...\n"

if [ "$pkg_manager" = "opkg" ]; then
    opkg update >/dev/null 2>&1
    opkg install kmod-nf-tproxy kmod-nft-tproxy || print_warning "Не удалось установить kmod-пакеты через opkg."
elif [ "$pkg_manager" = "apk" ]; then
    apk add kmod-nf-tproxy kmod-nft-tproxy || print_warning "Не удалось установить kmod-пакеты через apk."
fi

modprobe nf_tproxy_ipv4 2>/dev/null || print_warning "modprobe nf_tproxy_ipv4 не выполнен (модуль может быть уже загружен или отсутствовать)."
modprobe nft_tproxy 2>/dev/null || print_warning "modprobe nft_tproxy не выполнен (модуль может быть уже загружен или отсутствовать)."

print_success "Ядерные модули обработаны."

# -------------------- Конфигурационные файлы Xray в /etc/xray/confs --------------------

# Защита от перезаписи при повторной установке: существующие шаблоны могли
# быть отредактированы пользователем (реальные UUID/PBK/...) — сохраняем их.
_xray_confs_backed_up=0
for _t in /etc/xray/confs/01_log.json /etc/xray/confs/02_dns.json \
          /etc/xray/confs/03_inbounds.json /etc/xray/confs/04_outbounds.json \
          /etc/xray/confs/05_routing.json /etc/xray/confs/06_policy.json; do
    if [ -f "$_t" ] && cp -f "$_t" "$_t.bak" 2>/dev/null; then
        _xray_confs_backed_up=1
    fi
done
[ "$_xray_confs_backed_up" -eq 1 ] && \
    print_info "Существующие шаблоны в /etc/xray/confs сохранены рядом как *.bak."

cat > /etc/xray/confs/01_log.json <<'EOF' || print_error "Не удалось записать /etc/xray/confs/01_log.json."
{
 "log": {
   "access": "/var/log/xray/access.log",
   "error": "/var/log/xray/error.log",
   "dnsLog": false,
   "loglevel": "none"
 }
}
EOF

cat > /etc/xray/confs/02_dns.json <<'EOF' || print_error "Не удалось записать /etc/xray/confs/02_dns.json."
{
 "dns": {
   "servers": [
     "127.0.0.53"
   ]
 }
}
EOF

cat > /etc/xray/confs/03_inbounds.json <<'EOF' || print_error "Не удалось записать /etc/xray/confs/03_inbounds.json."
{
 "inbounds": [
   {
     "tag": "tproxy-in",
     "port": 12345,
     "protocol": "dokodemo-door",
     "settings": {
       "network": "tcp,udp",
       "followRedirect": true
     },
     "streamSettings": {
       "sockopt": {
         "tproxy": "tproxy"
       }
     },
     "sniffing": {
       "enabled": true,
       "routeOnly": true,
       "destOverride": [
         "http",
         "tls"
       ]
     }
   },
   {
     "tag": "force-proxy-in",
     "port": 12346,
     "protocol": "dokodemo-door",
     "settings": {
       "network": "tcp,udp",
       "followRedirect": true
     },
     "streamSettings": {
       "sockopt": {
         "tproxy": "tproxy"
       }
     },
     "sniffing": {
       "enabled": true,
       "routeOnly": true,
       "destOverride": [
         "http",
         "tls"
       ]
     }
   },
   {
     "tag": "block-in",
     "port": 12348,
     "protocol": "dokodemo-door",
     "settings": {
       "network": "tcp,udp",
       "followRedirect": true
     },
     "streamSettings": {
       "sockopt": {
         "tproxy": "tproxy"
       }
     }
   }
 ]
}
EOF

cat > /etc/xray/confs/04_outbounds.json <<'EOF' || print_error "Не удалось записать /etc/xray/confs/04_outbounds.json."
{
   "outbounds": [
     {
       "protocol": "vless",
       "tag": "proxy",
       "streamSettings": {
         "network": "xhttp",
         "realitySettings": {
           "fingerprint": "firefox",
           "mldsa65Verify": "",
           "publicKey": "YOUR_PBK",
           "serverName": "YOUR_SNI",
           "shortId": "YOUR_SID",
           "show": false,
           "spiderX": "/YOUR_SPX"
         },
         "security": "reality",
         "xhttpSettings": {
           "host": "YOUR_HOST",
           "mode": "auto",
           "path": "/",
           "xPaddingBytes": "100-1000"
         },
         "sockopt": {
           "mark": 255
         }
       },
       "settings": {
         "address": "YOUR_HOST_IP",
         "encryption": "none",
         "id": "YOUR_UUID",
         "level": 8,
         "port": 443
       }
     },
     {
       "protocol": "freedom",
       "streamSettings": {
         "sockopt": {
           "mark": 255
         }
       },
       "settings": {
         "domainStrategy": "AsIs",
         "noises": [],
         "redirect": ""
       },
       "tag": "direct"
     },
     {
       "protocol": "blackhole",
       "settings": {
         "response": {
           "type": "http"
         }
       },
       "tag": "block"
     }
   ]
}
EOF

cat > /etc/xray/confs/05_routing.json <<'EOF' || print_error "Не удалось записать /etc/xray/confs/05_routing.json."
{
 "routing": {
   "rules": [
//  Proccess name routing (dnscrypt -> direct)
     {
       "type": "field",
       "process": ["dnscrypt-proxy"],
       "outboundTag": "direct"
     },
//  Blocked devices (политика «block» в LuCI)
     {
       "type": "field",
       "inboundTag": ["block-in"],
       "outboundTag": "block"
     },
//  Block (ads and analytics) — для устройств с политикой «proxy» (force-proxy-in)
//  и для устройств без политики (tproxy-in)
     {
       "type": "field",
       "inboundTag": ["tproxy-in", "force-proxy-in"],
       "outboundTag": "block",
       "domain": [
         "appcenter.ms",
         "ext:geosite_v2fly.dat:category-ads"
       ]
     },

//  Direct connection | Domains (only geosite) — и для политики «proxy», и без политики
     {
       "type": "field",
       "inboundTag": ["tproxy-in", "force-proxy-in"],
       "outboundTag": "direct",
       "domain": [
         //  GEOSITE RU
         "ext:geosite_v2fly.dat:category-ru",
         "ext:geosite_v2fly.dat:category-ip-geo-detect",
//         "ext:geosite_v2fly.dat:private",

         //  YouTube
         "ext:geosite_zkeen.dat:youtube"
       ]
     },

// Direct connection | IPs (only geoip)
     {
       "type": "field",
       "inboundTag": ["tproxy-in", "force-proxy-in"],
       "outboundTag": "direct",
       "ip": [
         // GEOIP RU
//         "ext:geoip_v2fly.dat:private",
         "ext:geoip_v2fly.dat:RU",
         "ext:geoip_zkeenip.dat:RU",
//         YouTube IP
         "ext:geoip_zkeenip.dat:youtube"
       ]
     },

//  Direct connection | Torrent
     {
       "type": "field",
       "inboundTag": ["tproxy-in", "force-proxy-in"],
       "outboundTag": "direct",
       "protocol": ["bittorrent"]
     },

//  VPS connection (everything else) — устройства с политикой «proxy» и без политики
     {
       "type": "field",
       "inboundTag": ["tproxy-in", "force-proxy-in"],
       "outboundTag": "proxy"
     }
   ]
 }
}
EOF

cat > /etc/xray/confs/06_policy.json <<'EOF' || print_error "Не удалось записать /etc/xray/confs/06_policy.json."
{
 "policy": {
   "levels": {
     "0": {
       "uplinkOnly": 0,
       "downlinkOnly": 0
     }
   }
 }
}
EOF

print_success "Конфигурационные файлы Xray созданы в /etc/xray/confs."

if [ "$xray_use_confdir" -eq 0 ]; then
    printf "\n  Создаём ${yellow}/etc/xray/config.json${reset} из шаблонов...\n"
    build_xray_config_json
fi

# -------------------- Интеграция LuCI: политики устройств, автодобавление --------------------

if [ "$luci_integration" -eq 1 ]; then
    print_info "Устанавливаем интеграцию с LuCI и политики устройств..."

    mkdir -p /usr/sbin /www/cgi-bin /etc/hotplug.d/dhcp || \
        print_error "Не удалось создать каталоги /usr/sbin, /www/cgi-bin, /etc/hotplug.d/dhcp."
    mkdir -p /usr/share/luci/menu.d /usr/share/rpcd/acl.d || \
        print_error "Не удалось создать каталоги /usr/share/luci/menu.d, /usr/share/rpcd/acl.d."
    mkdir -p /www/luci-static/resources/view/xray-tproxy || \
        print_error "Не удалось создать каталог /www/luci-static/resources/view/xray-tproxy."

    # Параметры сети сохраняем в UCI — xray-tproxy-apply пересобирает
    # nft-правила по ним при смене политик устройств.
    uci -q set xray.enabled.lan_ifname "$lan_ifname"
    uci -q set xray.enabled.lan_subnet "$lan_subnet"
    uci -q set xray.enabled.proxy_ipv4 "${proxy_ipv4}"
    uci -q commit xray || \
        print_warning "Не удалось сохранить параметры сети в /etc/config/xray (uci commit xray)."

    # --- /usr/sbin/xray-tproxy-apply: пересборка роутинга по политикам устройств ---
    cat > /usr/sbin/xray-tproxy-apply <<'APPLY_EOF' || print_error "Не удалось записать /usr/sbin/xray-tproxy-apply."
#!/bin/sh
# ============================================================
# xray-tproxy-apply — пересборка правил nftables по политикам устройств
# из UCI (секции xray device).
#
# Конфиг Xray (05_routing.json / config.json) НЕ изменяется: политика
# устройства реализуется перенаправлением его трафика в нужный inbound
# (по образцу XKeen):
#   proxy  -> force-proxy-in (:12346) — через ядро Xray со всем набором правил
#            роутинга (реклама -> block, RU/YouTube -> direct, остальное -> VPS)
#   direct -> мимо tproxy (прямая маршрутизация)
#   block  -> block-in (:12348) — blackhole
#   без политики -> общие правила роутинга (:12345)
#
# Вызывается:
#   - LuCI (кнопка «Сохранить и применить» через CGI);
#   - dhcp-hotplug'ом при появлении новых устройств;
#   - вручную: /usr/sbin/xray-tproxy-apply [--no-reload]
# ============================================================

TPROXY_NFT="/etc/xray/tproxy.nft"
RELOAD=1
[ "$1" = "--no-reload" ] && RELOAD=0

if ! mkdir -p /etc/xray; then
    echo "xray-tproxy-apply: не удалось создать /etc/xray." >&2
    logger -t xray-tproxy "не удалось создать /etc/xray"
    exit 1
fi

# Параметры сети, сохранённые при установке в /etc/config/xray
LAN_IFNAME="$(uci -q get xray.enabled.lan_ifname 2>/dev/null)"
[ -n "$LAN_IFNAME" ] || LAN_IFNAME="br-lan"
LAN_SUBNET="$(uci -q get xray.enabled.lan_subnet 2>/dev/null)"
[ -n "$LAN_SUBNET" ] || LAN_SUBNET="192.168.1.0/24"
PROXY_IPV4="$(uci -q get xray.enabled.proxy_ipv4 2>/dev/null)"

# Простая проверка IPv4 (без ведущих пробелов/мусора), чтобы не генерить
# невалидные nft-правила из ошибочных значений UCI.
validate_ipv4() {
    _v_ip="$1"
    case "$_v_ip" in
        ''|*[!0-9.]*) return 1 ;;
    esac
    _v_old_ifs="$IFS"
    IFS=.
    set -- $_v_ip
    IFS="$_v_old_ifs"
    [ $# -eq 4 ] || return 1
    for _v_o do
        case "$_v_o" in
            ''|*[!0-9]*) return 1 ;;
        esac
        [ "$_v_o" -le 255 ] 2>/dev/null || return 1
    done
    return 0
}

# Исключения (приватные/служебные сети) + IPv4 прокси-сервера при наличии
EXCLUDES="0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4, 255.255.255.255"
[ -n "$PROXY_IPV4" ] && EXCLUDES="$EXCLUDES, $PROXY_IPV4/32"

# Правила для устройств из UCI: трафик с IP устройства направляется
# в нужный inbound (XKeen-подход, конфиг Xray не меняется)
dev_rules=""
_i=0
while true; do
    # Перебираем все секции конфига xray. Имена анонимных секций — вида
    # cfgXXXXXX (а не «device...»), поэтому фильтр по префиксу не работает:
    # устройством считаем любую секцию, в которой есть опция mac.
    _sec="$(uci -q show xray 2>/dev/null | sed -n 's|^xray\.\([^.=]*\)\..*$|\1|p' | sort -u | sed -n "$((_i + 1))p")"
    [ -n "$_sec" ] || break
    _i=$((_i + 1))
    [ -n "$(uci -q get xray.${_sec}.mac 2>/dev/null)" ] || continue
    _ip="$(uci -q get xray.${_sec}.ip)"
    _policy="$(uci -q get xray.${_sec}.policy)"
    _name="$(uci -q get xray.${_sec}.name)"
    case "$_policy" in
        proxy|direct|block) : ;;
        *) _policy="proxy" ;;
    esac
    [ -n "$_ip" ] || continue
    if ! validate_ipv4 "$_ip"; then
        echo "xray-tproxy-apply: устройство ${_name:-$_sec} пропущено — некорректный IP: $_ip" >&2
        continue
    fi
    case "$_policy" in
        proxy)
            _rules="       iifname \"$LAN_IFNAME\" ip saddr $_ip meta l4proto tcp tproxy ip to :12346 meta mark set meta mark | 0x100 accept
       iifname \"$LAN_IFNAME\" ip saddr $_ip meta l4proto udp tproxy ip to :12346 meta mark set meta mark | 0x100 accept"
            ;;
        direct)
            _rules="       iifname \"$LAN_IFNAME\" ip saddr $_ip return"
            ;;
        block)
            _rules="       iifname \"$LAN_IFNAME\" ip saddr $_ip meta l4proto tcp tproxy ip to :12348 meta mark set meta mark | 0x100 accept
       iifname \"$LAN_IFNAME\" ip saddr $_ip meta l4proto udp tproxy ip to :12348 meta mark set meta mark | 0x100 accept"
            ;;
    esac
    dev_rules="${dev_rules}
       # Устройство: ${_name:-$_ip} (политика: $_policy)
$_rules"
done

_tmp_nft="${TPROXY_NFT}.tmp.$$"

cat > "$_tmp_nft" <<EOF
table ip xray_tproxy {
   chain prerouting {
       type filter hook prerouting priority mangle + 10; policy accept;

       # Exclude private and reserved destinations
       ip daddr {
           $EXCLUDES
       } return

       # Per-device policies (UCI xray device / LuCI «Xray TProxy»)
$dev_rules

       # Router-originated packets (already marked)
       meta mark & 0x00000100 == 0x00000100 meta l4proto tcp tproxy ip to :12345 accept

       meta mark & 0x00000100 == 0x00000100 meta l4proto udp tproxy ip to :12345 accept

       # LAN devices (подсеть и интерфейс определены при установке)
       iifname "$LAN_IFNAME" ip saddr $LAN_SUBNET meta l4proto tcp tproxy ip to :12345 meta mark set meta mark | 0x100 accept

       iifname "$LAN_IFNAME" ip saddr $LAN_SUBNET meta l4proto udp tproxy ip to :12345 meta mark set meta mark | 0x100 accept
   }

   chain output {
       type route hook output priority mangle; policy accept;

       # Do not proxy private and reserved destinations
       ip daddr {
           $EXCLUDES
       } return

       # Xray outbound sockets: mark 255
       meta mark 0x000000ff return

       # Preserve NFQWS2-marked packets
       meta mark & 0x40000000 != 0 return

       # Do not mark packets already marked for TProxy
       meta mark & 0x00000100 != 0 return

       # Mark router-originated TCP and UDP
       meta l4proto tcp meta mark set meta mark | 0x00000100
       meta l4proto udp meta mark set meta mark | 0x00000100
   }
}
EOF

if [ ! -s "$_tmp_nft" ]; then
    echo "xray-tproxy-apply: не удалось записать $_tmp_nft." >&2
    logger -t xray-tproxy "не удалось записать $_tmp_nft"
    exit 1
fi

if [ "$RELOAD" -eq 1 ]; then
    # Смена политики применяется сразу: перезагружаем только nftables,
    # Xray не перезапускается (он уже слушает порты 12345/12346/12348).
    #
    # Важно: сначала проверяем новые правила (nft -c) и трогаем рабочую
    # таблицу только если они валидны. Иначе одна опечатка в UCI полностью
    # выключила бы TPROXY (таблица удалена, а загружать нечего).
    if ! nft -c -f "$_tmp_nft" 2>/dev/null; then
        echo "xray-tproxy-apply: новые правила невалидны — оставлены прежние." >&2
        logger -t xray-tproxy "новые правила невалидны — оставлены прежние"
        rm -f "$_tmp_nft"
        exit 1
    fi
    nft delete table ip xray_tproxy 2>/dev/null
    if ! nft -f "$_tmp_nft"; then
        echo "xray-tproxy-apply: не удалось загрузить новые правила." >&2
        logger -t xray-tproxy "не удалось загрузить новые правила"
        rm -f "$_tmp_nft"
        exit 1
    fi
fi

mv -f "$_tmp_nft" "$TPROXY_NFT"
exit 0
APPLY_EOF
    chmod +x /usr/sbin/xray-tproxy-apply || \
        print_error "Не удалось выдать права +x на /usr/sbin/xray-tproxy-apply."

    # --- CGI-точка для кнопки LuCI ---
    cat > /www/cgi-bin/xray-tproxy-apply <<'CGI_EOF' || print_error "Не удалось записать /www/cgi-bin/xray-tproxy-apply."
#!/bin/sh
# CGI: пересобирает правила роутинга Xray и перезапускает сервис.
echo "Content-Type: application/json"
echo ""

rc=0
out="$(/usr/sbin/xray-tproxy-apply 2>&1)" || rc=1
out_esc="$(printf '%s' "$out" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n' ' ')"

if [ "$rc" -eq 0 ]; then
    printf '{"ok":true,"output":"%s"}\n' "$out_esc"
else
    printf '{"ok":false,"output":"%s"}\n' "$out_esc"
fi
exit 0
CGI_EOF
    chmod +x /www/cgi-bin/xray-tproxy-apply || \
        print_error "Не удалось выдать права +x на /www/cgi-bin/xray-tproxy-apply."

    # --- dhcp-hotplug: автодобавление новых устройств в политику ---
    cat > /etc/hotplug.d/dhcp/99-xray-tproxy <<'HOTPLUG_EOF' || print_error "Не удалось записать /etc/hotplug.d/dhcp/99-xray-tproxy."
#!/bin/sh
# Автодобавление новых DHCP-клиентов в политику xray.
# Работает, когда в /etc/config/xray включён флаг auto_add (страница LuCI «Xray TProxy»).
#
# Вызывается dnsmasq через /usr/lib/dnsmasq/dhcp-script.sh. Имена переменных
# окружения различаются по версиям OpenWrt:
#   - 21.02+ (procd hotplug-dispatch): ACTION, MACADDR, IPADDR, HOSTNAME;
#   - более старые сборки:             ACTION, MAC, IP, NAME.
# Поддерживаются оба варианта. ACTION от dnsmasq: add (новая аренда),
# update (продление/смена аренды), remove (аренда удалена — игнорируем).

[ -n "$ACTION" ] || exit 0

_mac="${MACADDR:-$MAC}"
_ip="${IPADDR:-$IP}"
_host="${HOSTNAME:-$NAME}"

[ -n "$_mac" ] && [ -n "$_ip" ] || exit 0

# Нормализуем MAC в нижний регистр для стабильного сравнения.
_mac="$(printf '%s' "$_mac" | tr 'A-F' 'a-f')"

case "$ACTION" in
    add|update) : ;;
    *) exit 0 ;;
esac

# Имя устройства: hostname из DHCP, иначе — IP.
_name="$_host"
[ "$_name" = "*" ] && _name=""
[ -n "$_name" ] || _name="$_ip"

# Ищем уже известную секцию с таким MAC. Имена анонимных секций UCI — вида
# cfgXXXXXX, устройство определяем по наличию опции mac.
_sec=""
for _s in $(uci -q show xray 2>/dev/null | sed -n 's|^xray\.\([^.=]*\)\..*$|\1|p' | sort -u); do
    _m="$(uci -q get xray.${_s}.mac 2>/dev/null)"
    [ -n "$_m" ] || continue
    if [ "$(printf '%s' "$_m" | tr 'A-F' 'a-f')" = "$_mac" ]; then
        _sec="$_s"
        break
    fi
done

if [ -n "$_sec" ]; then
    # Устройство уже известно: обновляем IP/имя, если аренда изменилась.
    _cur_ip="$(uci -q get xray.${_sec}.ip 2>/dev/null)"
    _cur_name="$(uci -q get xray.${_sec}.name 2>/dev/null)"
    _changed=0
    if [ "$_cur_ip" != "$_ip" ]; then
        uci set xray.${_sec}.ip="$_ip"
        _changed=1
    fi
    if [ -z "$_cur_name" ] && [ "$_name" != "$_ip" ]; then
        uci set xray.${_sec}.name="$_name"
        _changed=1
    fi
    if [ "$_changed" -eq 1 ]; then
        uci commit xray || logger -t xray-tproxy "uci commit xray не выполнен (обновление устройства $_sec)"
        if [ -x /usr/sbin/xray-tproxy-apply ]; then
            /usr/sbin/xray-tproxy-apply >/dev/null 2>&1 || \
                logger -t xray-tproxy "xray-tproxy-apply завершился с ошибкой (обновление устройства $_sec)"
        fi
    fi
    exit 0
fi

# Новое устройство: добавляем только при включённом auto_add.
auto_add="$(uci -q get xray.enabled.auto_add 2>/dev/null)"
[ "$auto_add" = "1" ] || exit 0

policy="$(uci -q get xray.enabled.auto_add_policy 2>/dev/null)"
case "$policy" in
    proxy|direct|block) : ;;
    *) policy="proxy" ;;
esac

_new_sec="$(uci add xray device)"
if [ -z "$_new_sec" ]; then
    logger -t xray-tproxy "uci add xray device не выполнен (добавление устройства $_mac)"
    exit 1
fi
uci set xray.${_new_sec}.mac="$_mac"
uci set xray.${_new_sec}.ip="$_ip"
uci set xray.${_new_sec}.name="$_name"
uci set xray.${_new_sec}.policy="$policy"
uci commit xray || logger -t xray-tproxy "uci commit xray не выполнен (добавление устройства $_mac)"

if [ -x /usr/sbin/xray-tproxy-apply ]; then
    /usr/sbin/xray-tproxy-apply >/dev/null 2>&1 || \
        logger -t xray-tproxy "xray-tproxy-apply завершился с ошибкой (добавление устройства $_mac)"
fi
exit 0
HOTPLUG_EOF
    chmod +x /etc/hotplug.d/dhcp/99-xray-tproxy || \
        print_error "Не удалось выдать права +x на /etc/hotplug.d/dhcp/99-xray-tproxy."

    # dnsmasq добавляет --dhcp-script только при старте, если обработчики
    # в /etc/hotplug.d/dhcp уже существуют — перезапускаем, чтобы подхватил.
    /etc/init.d/dnsmasq restart >/dev/null 2>&1 || true

    # --- Файлы LuCI ---
    cat > /usr/share/luci/menu.d/xray-tproxy.json <<'MENU_EOF' || print_error "Не удалось записать /usr/share/luci/menu.d/xray-tproxy.json."
{
	"admin/xray-tproxy": {
		"title": "Xray TProxy",
		"order": 65,
		"action": {
			"type": "view",
			"path": "xray-tproxy/overview"
		}
	}
}
MENU_EOF

    cat > /usr/share/rpcd/acl.d/xray-tproxy.json <<'ACL_EOF' || print_error "Не удалось записать /usr/share/rpcd/acl.d/xray-tproxy.json."
{
	"xray-tproxy": {
		"description": "Xray TProxy: devices, policies and auto-add",
		"read": {
			"uci": [ "xray" ],
			"ubus": {
				"dhcp": [ "v4leaselist", "v6leaselist" ],
				"file": {
					"read": [ "/tmp/dhcp.leases" ]
				}
			}
		},
		"write": {
			"uci": [ "xray" ]
		}
	}
}
ACL_EOF

    cat > /www/luci-static/resources/view/xray-tproxy/overview.js <<'VIEW_EOF' || print_error "Не удалось записать /www/luci-static/resources/view/xray-tproxy/overview.js."
'use strict';
'require view';
'require ui';
'require uci';
'require fs';
'require rpc';

var callLeases = rpc.declare({
	object: 'dhcp',
	method: 'v4leaselist',
	expect: { leases: [] }
});

var POLICIES = [
	['proxy', 'Через прокси (VPS)'],
	['direct', 'Напрямую (direct)'],
	['block', 'Блоковать (block)']
];

function normMac(mac) {
	return String(mac || '').toLowerCase();
}

function parseLeasesFile(text) {
	var out = [];
	String(text || '').split('\n').forEach(function (line) {
		var p = line.trim().split(/\s+/);
		if (p.length >= 4 && p[0])
			out.push({ mac: p[1], ip: p[2], name: p[3] === '*' ? '' : p[3] });
	});
	return out;
}

return view.extend({
	load: function () {
		var leases = callLeases().then(function (res) {
			return (res && res.leases) || [];
		}).catch(function () {
			// Резервный источник — файл lease'ов dnsmasq напрямую.
			return fs.read('/tmp/dhcp.leases').then(parseLeasesFile, function () { return []; });
		});

		return Promise.all([uci.load('xray'), leases]);
	},

	render: function (data) {
		// data[0] — результат uci.load('xray') (кэш uci уже заполнен,
		// сами данные читаем глобальным объектом uci), lease'ы — data[1].
		var leases = data[1] || [];

		// Известные устройства из UCI: mac -> имя секции
		var known = {};
		uci.sections('xray', 'device').forEach(function (s) {
			if (s.mac) known[normMac(s.mac)] = s['.name'];
		});

		// Строки таблицы: активные DHCP-lease'ы + устройства из UCI без активного lease'а
		var rows = [];
		var seen = {};
		leases.forEach(function (l) {
			var mac = normMac(l.mac);
			if (!mac || seen[mac]) return;
			seen[mac] = true;
			rows.push({ mac: mac, ip: l.ip || '', name: l.name || l.hostname || '', sec: known[mac] || '' });
		});
		uci.sections('xray', 'device').forEach(function (s) {
			var mac = normMac(s.mac);
			if (mac && seen[mac]) return;
			rows.push({ mac: mac || '', ip: s.ip || '', name: s.name || '', sec: s['.name'] });
		});

		var autoAdd = uci.get('xray', 'enabled', 'auto_add') === '1';
		var autoPolicy = uci.get('xray', 'enabled', 'auto_add_policy') || 'proxy';

		var mkSelect = function (current) {
			return E('select', POLICIES.map(function (o) {
				return E('option', { value: o[0], selected: o[0] === current }, o[1]);
			}));
		};

		var entries = [];

		var table = E('table', { 'class': 'table' });
		var tbody = E('tbody');
		table.appendChild(tbody);
		tbody.appendChild(E('tr', { 'class': 'tr table-titles' }, [
			E('th', { 'class': 'th' }, 'MAC-адрес'),
			E('th', { 'class': 'th' }, 'IP-адрес'),
			E('th', { 'class': 'th' }, 'Имя устройства'),
			E('th', { 'class': 'th' }, 'Политика xray'),
			E('th', { 'class': 'th' }, '')
		]));

		rows.forEach(function (r) {
			var policy = r.sec ? (uci.get('xray', r.sec, 'policy') || 'proxy') : 'proxy';
			var sel = mkSelect(policy);
			var entry = { mac: r.mac, ip: r.ip, name: r.name, sec: r.sec, sel: sel, tr: null };

			var removeBtn = E('button', {
				'class': 'btn cbi-button-remove',
				click: function () {
					if (!entry.sec) {
						ui.addNotification(null, E('p', 'Устройство ещё не добавлено в политику — нечего удалять.'));
						return;
					}
					uci.remove('xray', entry.sec);
					entry.sec = '';
					// Убираем запись из массива, иначе «Сохранить и применить»
					// создаст секцию заново.
					var idx = entries.indexOf(entry);
					if (idx >= 0) entries.splice(idx, 1);
					if (entry.tr) entry.tr.parentNode.removeChild(entry.tr);
					ui.addNotification(null, E('p', 'Устройство удалено из политики. Нажмите «Сохранить и применить».'));
				}
			}, 'Удалить');

			entry.tr = E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td left' }, entry.mac || '—'),
				E('td', { 'class': 'td left' }, entry.ip || '—'),
				E('td', { 'class': 'td left' }, entry.name || '—'),
				E('td', { 'class': 'td left' }, sel),
				E('td', { 'class': 'td right' }, removeBtn)
			]);

			tbody.appendChild(entry.tr);
			entries.push(entry);
		});

		if (!rows.length) {
			tbody.appendChild(E('tr', {}, E('td', { 'class': 'td left', 'colspan': 5 },
				'Устройства не найдены. Убедитесь, что DHCP-сервер (dnsmasq) запущен, и обновите страницу.')));
		}

		var autoAddCb = E('input', { type: 'checkbox' });
		autoAddCb.checked = autoAdd;
		var autoPolicySel = mkSelect(autoPolicy);

		var saveBtn = E('button', {
			'class': 'btn cbi-button-action',
			click: function () {
				entries.forEach(function (e) {
					if (!e.sec) e.sec = uci.add('xray', 'device');
					uci.set('xray', e.sec, 'mac', e.mac);
					uci.set('xray', e.sec, 'ip', e.ip);
					uci.set('xray', e.sec, 'name', e.name);
					uci.set('xray', e.sec, 'policy', e.sel.value);
				});

				uci.set('xray', 'enabled', 'auto_add', autoAddCb.checked ? '1' : '0');
				uci.set('xray', 'enabled', 'auto_add_policy', autoPolicySel.value);

				saveBtn.disabled = true;

				return uci.save().then(function () {
					return fetch('/cgi-bin/xray-tproxy-apply');
				}).then(function (res) {
					return res.json().catch(function () { return { ok: res.ok }; });
				}).then(function (json) {
					if (json && json.ok === false)
						throw new Error(json.output || 'неизвестная ошибка');
					ui.addNotification(null, E('p', 'Политика сохранена и применена.'));
					setTimeout(function () { window.location.reload(); }, 800);
				}).catch(function (err) {
					ui.addNotification(null, E('p', 'Ошибка: ' + err.message), 'error');
				}).finally(function () {
					saveBtn.disabled = false;
				});
			}
		}, 'Сохранить и применить');

		var refreshBtn = E('button', {
			'class': 'btn',
			click: function () { window.location.reload(); }
		}, 'Обновить список устройств');

		return E('div', {}, [
			E('h2', {}, 'Xray TProxy — политики устройств'),
			E('p', {}, [
				'Каждому устройству сети можно назначить политику: ',
				E('b', {}, 'через прокси'), ' (VPS), ',
				E('b', {}, 'напрямую'), ' или ',
				E('b', {}, 'блокировать'), '. ',
				'Устройства без политики идут по общим правилам роутинга Xray (по умолчанию — через прокси).'
			]),
			E('div', { style: 'margin-bottom:1em' }, [saveBtn, ' ', refreshBtn]),
			table,
			E('h3', {}, 'Новые устройства'),
			E('p', {}, [
				autoAddCb, ' автоматически добавлять новые устройства (DHCP) в политику с политикой по умолчанию: ',
				autoPolicySel
			]),
			E('p', {}, [
				'Флаг автодобавления хранится в /etc/config/xray (option auto_add) и выключается на этой же странице. ',
				'Изменения вступают в силу после нажатия «Сохранить и применить».'
			])
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
VIEW_EOF

    # Пересобираем nft-правила под обнаруженную подсеть (без перезагрузки таблицы).
    /usr/sbin/xray-tproxy-apply --no-reload >/dev/null 2>&1 || true

    print_success "Интеграция с LuCI установлена: страница «Xray TProxy» (меню LuCI)."
else
    print_info "Интеграция с LuCI пропущена — политики по устройствам не настраиваются."
fi

# -------------------- Проверка init-скрипта --------------------

printf "\n  Проверяем запуск init-скрипта /etc/init.d/xray-tproxy...\n"

if [ -x /usr/bin/xray ]; then
    /etc/init.d/xray-tproxy start >/dev/null 2>&1 && {
        print_success "Init-скрипт xray-tproxy запущен."
        /etc/init.d/xray-tproxy stop >/dev/null 2>&1
        print_success "Init-скрипт остановлен."
    } || {
        print_warning "Init-скрипт не запустился. Проверьте конфигурацию Xray."
    }
else
    print_warning "Xray не установлен, проверка запуска init-скрипта пропущена."
fi

# -------------------- Завершение --------------------

printf "\n"
printf "  ${green}Установка xray-tproxy завершена.${reset}\n\n"

printf "  Xray:        /usr/bin/xray\n"
printf "  Конфиг:      /etc/config/xray\n"
printf "  ConfDir:     /etc/xray/confs\n"
printf "  Geo-файлы:   /usr/share/xray\n"
printf "  nft rules:   /etc/xray/tproxy.nft\n"
printf "  Init-скрипт: /etc/init.d/xray-tproxy\n"
printf "  Логи:        /var/log/xray\n"
if [ "$geodat_autoupdate" -eq 1 ]; then
    printf "  Автообновление geo-файлов: включено (cron, ежедневно 04:00; выключить - GEODAT_AUTOUPDATE=\"0\" в /etc/init.d/xray-tproxy).\n"
else
    printf "  Автообновление geo-файлов: выключено (включить - GEODAT_AUTOUPDATE=\"1\" в /etc/init.d/xray-tproxy).\n"
fi

if [ "$dnscrypt_installed" -eq 1 ]; then
    if [ "$dnscrypt_dns_switched" -eq 1 ]; then
        printf "  dnscrypt:    /etc/dnscrypt-proxy2/dnscrypt-proxy.toml (включён, dnsmasq переключён на 127.0.0.53)\n"
    else
        printf "  dnscrypt:    /etc/dnscrypt-proxy2/dnscrypt-proxy.toml (установлен, но не запущен — DNS остался на dnsmasq)\n"
    fi
fi

if [ "$luci_integration" -eq 1 ]; then
    printf "  LuCI:        страница «Xray TProxy»: политики устройств и автодобавление новых (флаг auto_add в /etc/config/xray).\n"
fi

printf "\n  Отредактируйте конфигурацию Xray по адресу:\n"
if [ "$xray_use_confdir" -eq 0 ]; then
    printf "    config.json: /etc/xray/config.json\n"
else
    printf "    confdir:     /etc/xray/confs\n"
fi
printf "  Затем запустите: /etc/init.d/xray-tproxy enable && /etc/init.d/xray-tproxy start\n\n"

exit 0
