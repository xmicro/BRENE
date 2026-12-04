#!/system/bin/sh
# Stateless Android settings driver. No BRENE policy or persistent preferences.
FEATURES="developer_options usb_debugging wireless_debugging disable_child_process_restrictions show_refresh_rate logger_buffer_size"
PHANTOM=settings_enable_monitor_phantom_procs
PHANTOM_PROP=persist.sys.fflag.override.$PHANTOM

fail() { echo "$*" >&2; exit 1; }
valid_bool() { [ "$1" = 0 ] || [ "$1" = 1 ]; }
valid_size() {
    # AOSP logd accepts 64 KiB to 256 MiB; 32768 is the Settings Off marker.
    case "$1" in 32768) return 0;; ''|0*|*[!0-9]*) return 1;; esac
    [ "${#1}" -le 9 ] && [ "$1" -ge 65536 ] && [ "$1" -le 268435456 ]
}
valid_value() {
    if [ "$1" = logger_buffer_size ]; then valid_size "$2"; else valid_bool "$2"; fi
}
setting_key() {
    case "$1" in
        developer_options) echo development_settings_enabled;;
        usb_debugging) echo adb_enabled;;
        wireless_debugging) echo adb_wifi_enabled;;
        *) return 1;;
    esac
}

log_default() {
    size=$(getprop ro.logd.size) || return 1
    if [ -z "$size" ]; then
        if [ "$(getprop ro.config.low_ram)" = true ]; then size=65536; else size=262144; fi
    fi
    printf '%s\n' "$size"
}

# Normalize vendor properties using byte counts or K/M suffixes.
log_size() {
    case "$1" in
        *[Kk]) number=${1%?}; factor=1024;;
        *[Mm]) number=${1%?}; factor=1048576;;
        *) number=$1; factor=1;;
    esac
    case "$number" in ''|0*|*[!0-9]*) return 1;; esac
    [ "${#number}" -le 9 ] || return 1
    [ "$number" -le "$((268435456 / factor))" ] || return 1
    bytes=$((number * factor))
    valid_size "$bytes" && printf '%s\n' "$bytes"
}

# SettingsLib uses a single values array, and fewer titles on low-RAM devices.
# The overlay shell prints one resource array element per line.
lookup_array() {
    cmd overlay lookup --user current com.android.settings "com.android.settings:array/$1" 2>/dev/null
}

fallback_presets() {
    printf '32768\tOff\n65536\t64 KiB\n262144\t256 KiB\n1048576\t1 MiB\n'
    if [ "$1" != true ]; then printf '4194304\t4 MiB\n8388608\t8 MiB\n'; fi
}

logger_presets() {
    low_ram=$(getprop ro.config.low_ram)
    titles_array=select_logd_size_titles
    [ "$low_ram" = true ] && titles_array=select_logd_size_lowram_titles
    values=$(lookup_array select_logd_size_values) && titles=$(lookup_array "$titles_array") || {
        fallback_presets "$low_ram"; return;
    }
    # Pair entries by index; reject incomplete or malformed overlay responses.
    # On low-RAM AOSP, the titles are a prefix of the full values array.
    presets=$(printf '%s\n' "$values" | LOGGER_TITLES="$titles" awk -v low="$low_ram" '
        BEGIN { n = split(ENVIRON["LOGGER_TITLES"], label, "\n"); if (n < 2) bad = 1 }
        NR <= n {
            if ($0 !~ /^[1-9][0-9]*$/ || ($0 != 32768 && ($0 < 65536 || $0 > 268435456)) || seen[$0]++ || label[NR] == "") bad = 1
            print $0 "\t" label[NR]
        }
        END { if (bad || NR < n || (low != "true" && NR != n)) exit 1 }
    ') || { fallback_presets "$low_ram"; return; }
    printf '%s\n' "$presets"
}

read_feature() {
    case "$1" in
        developer_options|usb_debugging|wireless_debugging)
            value=$(settings get global "$(setting_key "$1")") || return 1
            case "$value" in 0|1) echo "$value";; null) echo 0;; *) return 1;; esac;;
        show_refresh_rate)
            reply=$(service call SurfaceFlinger 1034 i32 2) || return 1
            # Accept whitespace differences, but require a single boolean word.
            reply=$(printf '%s' "$reply" | tr -d '[:space:]') || return 1
            case "$reply" in
                'Result:Parcel(00000000)'|"Result:Parcel(00000000'....')") echo 0;;
                'Result:Parcel(00000001)'|"Result:Parcel(00000001'....')") echo 1;;
                *) return 1;;
            esac;;
        disable_child_process_restrictions)
            value=$(settings get global "$PHANTOM") || return 1
            if [ "$value" = null ] || [ -z "$value" ]; then
                value=$(getprop "$PHANTOM_PROP") || return 1
            fi
            case "$value" in true|TRUE|True|'') echo 0;; false|FALSE|False) echo 1;; *) return 1;; esac;;
        logger_buffer_size)
            tags=$(getprop persist.log.tag) || return 1
            case "$tags" in Settings|Settings,*) echo 32768; return;; esac
            value=$(getprop persist.logd.size) || return 1
            [ -n "$value" ] || value=$(log_default) || return 1
            log_size "$value";;
        *) return 1;;
    esac
}

write_log_size() {
    valid_size "$1" || return 1
    size=$1
    old_tags=$(getprop persist.log.tag) || return 1
    # Remove only the exact Settings marker; keep all unrelated tags intact.
    tags=$(printf '%s\n' "$old_tags" | awk -F, '{ for (i = 1; i <= NF; i++) if ($i != "Settings" && $i != "") { printf "%s%s", sep, $i; sep = "," } }') || return 1
    if [ "$size" = 32768 ]; then
        size=65536
        if [ -z "$(getprop persist.log.tag.snet_event_log)" ] && [ -z "$(getprop log.tag.snet_event_log)" ]; then
            setprop persist.log.tag.snet_event_log I || return 1
        fi
        tags="Settings${tags:+,$tags}"
    fi
    [ "$tags" = "$old_tags" ] || setprop persist.log.tag "$tags" || return 1
    default=$(log_default) || return 1
    if [ "$(log_size "$default")" = "$size" ]; then size=''; fi
    setprop persist.logd.size "$size" && setprop ctl.start logd-reinit
}

write_feature() {
    valid_value "$1" "$2" || return 1
    case "$1" in
        developer_options|usb_debugging|wireless_debugging)
            settings put global "$(setting_key "$1")" "$2";;
        show_refresh_rate)
            reply=$(service call SurfaceFlinger 1034 i32 "$2") || return 1
            normalized=$(printf '%s' "$reply" | tr -d '[:space:]') || return 1
            case "$normalized" in 'Result:Parcel(NULL)'|'Result:Parcel()'|'Result:Parcel(00000000)'|"Result:Parcel(00000000'....')") return 0;; *) printf '%s\n' "$reply" >&2; return 1;; esac;;
        disable_child_process_restrictions)
            # FeatureFlagUtils checks a global override before the persistent flag.
            # Preserve that precedence, while using the native persistent property.
            flag=true; [ "$2" = 1 ] && flag=false
            setprop "$PHANTOM_PROP" "$flag" || return 1
            override=$(settings get global "$PHANTOM") || return 1
            if [ "$override" != null ] && [ -n "$override" ]; then
                settings put global "$PHANTOM" "$flag" || return 1
            fi;;
        logger_buffer_size) write_log_size "$2";;
        *) return 1;;
    esac
}

known_feature() {
    case "$1" in
        developer_options|usb_debugging|wireless_debugging|show_refresh_rate|disable_child_process_restrictions|logger_buffer_size) return 0;;
        *) return 1;;
    esac
}

case "${1-}" in
    read-all)
        [ "$#" -eq 1 ] || fail 'Usage: read-all'
        status=0
        for feature in $FEATURES; do
            if value=$(read_feature "$feature"); then
                printf '%s=%s\n' "$feature" "$value"
            else
                printf '%s=\n' "$feature"
                printf 'Failed to read %s\n' "$feature" >&2
                status=1
            fi
        done
        exit "$status";;
    read)
        [ "$#" -eq 2 ] && known_feature "$2" || fail 'Usage: read <setting>'
        read_feature "$2" || fail "Failed to read $2";;
    write)
        [ "$#" -eq 3 ] && known_feature "$2" || fail 'Usage: write <setting> <value>'
        valid_value "$2" "$3" || fail "Invalid value for $2"
        write_feature "$2" "$3" || fail "Failed to write $2";;
    presets)
        [ "$#" -eq 2 ] && [ "$2" = logger_buffer_size ] || fail 'Usage: presets logger_buffer_size'
        logger_presets;;
    *) fail 'Unknown operation';;
esac
