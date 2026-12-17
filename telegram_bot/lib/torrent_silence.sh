#!/bin/bash

torrent_silence_set() {
    local state_file=$1 duration=$2 now boot_id temp_file

    if [[ ! "$duration" =~ ^[0-9]+$ ]] ||
        (( duration < 1800 || duration > 21600 || duration % 1800 != 0 )); then
        echo "Invalid torrent notification silence duration" >&2
        return 1
    fi

    now=$(date +%s) || {
        echo "Unable to read the current time" >&2
        return 1
    }
    [[ -r /proc/sys/kernel/random/boot_id ]] || {
        echo "Unable to read the current NAS boot ID" >&2
        return 1
    }
    boot_id=$(</proc/sys/kernel/random/boot_id)
    temp_file=$(mktemp "$state_file.XXXXXX") || {
        echo "Unable to create torrent notification silence state" >&2
        return 1
    }

    if ! printf '%s %s\n' "$boot_id" "$((now + duration))" > "$temp_file" ||
        ! chmod 644 "$temp_file" ||
        ! mv -f -- "$temp_file" "$state_file"; then
        rm -f -- "$temp_file"
        echo "Unable to save torrent notification silence state" >&2
        return 1
    fi
}

torrent_silence_clear() {
    rm -f -- "$1" || {
        echo "Unable to cancel torrent notification silence state" >&2
        return 1
    }
}

torrent_silence_is_active() {
    local state_file=$1 saved_boot_id expires_at current_boot_id now

    [[ -r "$state_file" ]] || return 1
    IFS=' ' read -r saved_boot_id expires_at < "$state_file" || return 1
    [[ "$saved_boot_id" =~ ^[[:xdigit:]-]+$ && "$expires_at" =~ ^[0-9]+$ ]] || return 1
    [[ -r /proc/sys/kernel/random/boot_id ]] || {
        echo "Unable to read the current NAS boot ID; sending torrent notification normally" >&2
        return 2
    }

    current_boot_id=$(</proc/sys/kernel/random/boot_id)
    [[ "$saved_boot_id" == "$current_boot_id" ]] || return 1
    now=$(date +%s) || {
        echo "Unable to read the current time; sending torrent notification normally" >&2
        return 2
    }
    (( expires_at > now ))
}
