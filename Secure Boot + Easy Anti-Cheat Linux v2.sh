#!/usr/bin/env bash

set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

detect_system_lang() {
    local sys_lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
    sys_lang="${sys_lang//\"/}"
    sys_lang="${sys_lang//\'/}"
    if [[ "$sys_lang" == pl* ]]; then
        echo "pl"
    else
        echo "en"
    fi
}
SCRIPT_LANG="$(detect_system_lang)"

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLU=$'\e[34m'; RST=$'\e[0m'
_pick_msg() { [[ "$SCRIPT_LANG" == "pl" ]] && echo "$1" || echo "$2"; }
info() { local m; m="$(_pick_msg "$1" "$2")"; echo "${GRN}[+]${RST} $m"; }
warn() { local m; m="$(_pick_msg "$1" "$2")"; echo "${YLW}[!]${RST} $m"; }
die()  { local m; m="$(_pick_msg "$1" "$2")"; echo "${RED}[x]${RST} $m" >&2; exit 1; }

SUDO_KEEPALIVE_PID=""
DO_REBOOT=0
REBOOT_TO_FIRMWARE=0

EFI_GLOBAL_GUID="8be4df61-93ca-11d2-aa0d-00e098032b8c"
EFIVARS_DIR="/sys/firmware/efi/efivars"

request_firmware_setup_on_reboot() {
    local sup_var="$EFIVARS_DIR/OsIndicationsSupported-$EFI_GLOBAL_GUID"
    local ind_var="$EFIVARS_DIR/OsIndications-$EFI_GLOBAL_GUID"
    local byte

    [[ -r "$sup_var" ]] || return 1
    byte=$(tail -c +5 "$sup_var" 2>/dev/null | head -c 1 | od -An -tu1 | tr -d ' \n' || true)
    [[ "$byte" =~ ^[0-9]+$ ]] || return 1
    (( (byte & 1) == 1 )) || return 1

    if sudo test -e "$ind_var"; then
        sudo chattr -i "$ind_var" 2>/dev/null || true
    fi
    printf '\x07\x00\x00\x00\x01\x00\x00\x00' | sudo tee "$ind_var" >/dev/null 2>&1 || return 1
    return 0
}

cleanup_on_exit() {
    local exit_code=$?
    if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
        wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
    if [[ "$exit_code" -eq 0 && "${DO_REBOOT:-0}" == "1" ]]; then
        if [[ "${REBOOT_TO_FIRMWARE:-0}" == "1" ]]; then
            if ! request_firmware_setup_on_reboot; then
                warn "Firmware nie obsługuje automatycznego wejścia do UEFI - użyj klawisza BIOS/UEFI przy starcie." \
                     "Firmware does not support automatic reboot into UEFI - use your BIOS/UEFI hotkey on startup."
            fi
        fi
        sudo reboot
    else
        sudo -k 2>/dev/null || true
    fi
}
trap cleanup_on_exit EXIT

MODE=""
ACTION=""
LABEL="Void Linux"
GRUB_ID="void_grub"
SIGN_DKMS="auto"
WITH_FWUPD=1
USE_MICROSOFT=1
FIRMWARE_BUILTIN="auto"
SKIP_SYNC=0
NO_FIRMWARE_SETUP=0
SIGNED_COUNT=0

POSTINST_HOOK="/etc/kernel.d/post-install/99-sbctl"
POSTRM_HOOK="/etc/kernel.d/post-remove/99-sbctl"
DKMS_CONF_DIR="/etc/dkms/framework.conf.d"
DKMS_SBCTL_CONF="$DKMS_CONF_DIR/99-void-sbctl.conf"
SBCTL_DB_KEY="/var/lib/sbctl/keys/db/db.key"
SBCTL_DB_PEM="/var/lib/sbctl/keys/db/db.pem"
SBCTL_DB_DER="/var/lib/sbctl/keys/db/db.der"

usage() {
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        cat <<EOF
Użycie: $0 [opcje]
  --mode=grub|refind|limine|efistub|zfsbootmenu   wymuś tryb rozruchu (domyślnie autodetekcja)
  --secureboot                                    konfiguruj Secure Boot przez sbctl (bez pytania)
  --eac-audit                                     uruchom audyt wymagań Easy Anti-Cheat Linux v2 (bez zmian)
  --label=NAZWA                                   etykieta wpisu EFISTUB (domyślnie "Void Linux")
  --sign-dkms                                     podpisz moduły DKMS kluczem db z sbctl (bez pytania)
  --no-dkms                                       pomiń konfigurację podpisywania DKMS
  --no-fwupd                                      pomiń podpisywanie i konfigurację fwupd
  --no-microsoft                                  nie dodawaj kluczy Microsoft przy rejestracji
  --no-firmware-builtin                           nie używaj --firmware-builtin
  --firmware-builtin                              wymuś --firmware-builtin
  --skip-sync                                     pomiń synchronizację repozytoriów (xbps-install -S)
  --no-firmware-setup                             zamiast restartu do UEFI wykonaj zwykły restart
  -h, --help                                      pomoc
EOF
    else
        cat <<EOF
Usage: $0 [options]
  --mode=grub|refind|limine|efistub|zfsbootmenu   force boot mode (autodetected by default)
  --secureboot                                    configure Secure Boot via sbctl (skip prompt)
  --eac-audit                                     run Easy Anti-Cheat Linux v2 requirements audit (read-only)
  --label=NAME                                    EFISTUB entry label (default "Void Linux")
  --sign-dkms                                     sign DKMS modules with sbctl db key (skip prompt)
  --no-dkms                                       skip DKMS signing setup
  --no-fwupd                                      skip fwupd signing and configuration
  --no-microsoft                                  do not enroll Microsoft keys
  --no-firmware-builtin                           do not use --firmware-builtin
  --firmware-builtin                              force --firmware-builtin
  --skip-sync                                     skip repository sync (xbps-install -S)
  --no-firmware-setup                             perform a regular reboot instead of rebooting into UEFI
  -h, --help                                      help
EOF
    fi
}

for arg in "$@"; do
    case "$arg" in
        --mode=*) MODE="${arg#--mode=}" ;;
        --secureboot|--no-eac) ACTION="secureboot" ;;
        --eac-audit|--eac) ACTION="eac-audit" ;;
        --label=*) LABEL="${arg#--label=}" ;;
        --sign-dkms) SIGN_DKMS="yes" ;;
        --no-dkms) SIGN_DKMS="no" ;;
        --no-fwupd) WITH_FWUPD=0 ;;
        --no-microsoft) USE_MICROSOFT=0 ;;
        --no-firmware-builtin) FIRMWARE_BUILTIN="no" ;;
        --firmware-builtin) FIRMWARE_BUILTIN="yes" ;;
        --skip-sync) SKIP_SYNC=1 ;;
        --no-firmware-setup) NO_FIRMWARE_SETUP=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage; die "Nieznana opcja: $arg" "Unknown option: $arg" ;;
    esac
done

case "$MODE" in
    ""|grub|refind|limine|efistub|zfsbootmenu) ;;
    *) die "Nieprawidłowy tryb: $MODE" "Invalid mode: $MODE" ;;
esac

[[ $EUID -ne 0 ]] || die "Nie uruchamiaj skryptu jako root. Uruchom jako zwykły użytkownik z sudo." \
                         "Do not run this script as root. Run it as a regular user with sudo."
command -v sudo >/dev/null 2>&1 || die "Brak polecenia sudo." "sudo command not found."
[[ -d /sys/firmware/efi ]] || die "System nie jest uruchomiony w trybie UEFI." "The system is not booted in UEFI mode."
command -v xbps-install >/dev/null 2>&1 || die "To nie jest Void Linux (brak xbps-install)." "This is not Void Linux (xbps-install not found)."

if [[ "$(uname -m)" != "x86_64" ]]; then
    die "Ten skrypt obsługuje wyłącznie architekturę x86_64." \
        "This script supports x86_64 architecture only."
fi

if [[ -r /etc/os-release ]] && ! grep -qiE '^ID="?void"?' /etc/os-release; then
    warn "Nie wykryto Void Linux w /etc/os-release - kontynuuję na własną odpowiedzialność." \
         "Void Linux was not detected in /etc/os-release - continuing at your own risk."
fi

detect_board_vendor() {
    local v=""
    if [[ -r /sys/devices/virtual/dmi/id/board_vendor ]]; then
        v="$(cat /sys/devices/virtual/dmi/id/board_vendor 2>/dev/null || true)"
    fi
    if [[ -z "$v" && -r /sys/devices/virtual/dmi/id/sys_vendor ]]; then
        v="$(cat /sys/devices/virtual/dmi/id/sys_vendor 2>/dev/null || true)"
    fi
    echo "$v"
}

is_steam_deck() {
    local p=""
    if [[ -r /sys/devices/virtual/dmi/id/product_name ]]; then
        p="$(cat /sys/devices/virtual/dmi/id/product_name 2>/dev/null || true)"
    fi
    grep -qiE '^(Jupiter|Galileo|Steam Deck)$' <<< "$p"
}

if is_steam_deck; then
    die "Steam Deck nie ma standardowego przełącznika Secure Boot w UEFI - przerywam ze względów bezpieczeństwa." \
        "Steam Deck has no standard Secure Boot toggle in UEFI - aborting for safety."
fi

BOARD_VENDOR="$(detect_board_vendor)"
IS_ASUS=0
IS_GIGABYTE=0
IS_MSI=0
if grep -qiE 'asus|asustek' <<< "$BOARD_VENDOR"; then
    IS_ASUS=1
elif grep -qi 'gigabyte' <<< "$BOARD_VENDOR"; then
    IS_GIGABYTE=1
elif grep -qiE 'msi|micro-star' <<< "$BOARD_VENDOR"; then
    IS_MSI=1
fi

ask_yes_no() {
    local prompt_pl="$1" prompt_en="$2" choice=""
    echo -en "${BLU}==> $(_pick_msg "$prompt_pl" "$prompt_en")${RST}"
    if [[ -r /dev/tty ]]; then
        read -r choice < /dev/tty || return 1
    else
        read -r choice || return 1
    fi
    case "$choice" in
        [YyTt]*) return 0 ;;
        *) return 1 ;;
    esac
}

ask_action() {
    local choice=""
    while true; do
        if [[ "$SCRIPT_LANG" == "pl" ]]; then
            echo "${BLU}==> Wybierz tryb dla Void Linux:${RST}"
            echo "  1) Konfiguracja Secure Boot (sbctl + hooki /etc/kernel.d + DKMS)"
            echo "  2) Audyt wymagań Easy Anti-Cheat (Linux v2) - tylko odczyt, bez zmian"
            echo -en "${BLU}==> Wybór [1/2]: ${RST}"
        else
            echo "${BLU}==> Choose mode for Void Linux:${RST}"
            echo "  1) Configure Secure Boot (sbctl + /etc/kernel.d hooks + DKMS)"
            echo "  2) Easy Anti-Cheat (Linux v2) requirements audit - read-only"
            echo -en "${BLU}==> Choice [1/2]: ${RST}"
        fi
        if [[ -r /dev/tty ]]; then
            read -r choice < /dev/tty || die "Przerwano wybór trybu." "Mode selection aborted."
        else
            read -r choice || die "Przerwano wybór trybu." "Mode selection aborted."
        fi
        case "$choice" in
            1)
                ACTION="secureboot"
                info "Wybrano: konfiguracja Secure Boot." "Selected: Secure Boot setup."
                return 0
                ;;
            2)
                ACTION="eac-audit"
                info "Wybrano: audyt wymagań Easy Anti-Cheat (Linux v2)." \
                     "Selected: Easy Anti-Cheat (Linux v2) requirements audit."
                return 0
                ;;
            *)
                warn "Wpisz 1 lub 2." "Enter 1 or 2."
                ;;
        esac
    done
}

print_uefi_setup_mode_hints() {
    if [[ $IS_ASUS -eq 1 ]]; then
        warn "ASUS: Boot -> Secure Boot -> Secure Boot Mode: Custom -> Key Management -> Delete all Secure Boot Variables." \
             "ASUS: Boot -> Secure Boot -> Secure Boot Mode: Custom -> Key Management -> Delete all Secure Boot Variables."
    elif [[ $IS_MSI -eq 1 ]]; then
        warn "MSI: Secure Boot Mode: Custom, kompatybilność: Maximum Security, następnie usuń klucze w Key Management." \
             "MSI: Secure Boot Mode: Custom, compatibility: Maximum Security, then delete keys in Key Management."
    elif [[ $IS_GIGABYTE -eq 1 ]]; then
        warn "Gigabyte: wybierz Reset to Setup Mode, odrzuć 'Reset without saving', zapisz (Save & Exit) i wybierz bootloader w Boot Override." \
             "Gigabyte: select Reset to Setup Mode, reject 'Reset without saving', Save & Exit and pick your bootloader in Boot Override."
    else
        warn "W UEFI przełącz Secure Boot w tryb Setup Mode (Reset to Setup Mode / wyczyść klucze) i pozostaw Secure Boot wyłączony." \
             "In UEFI switch Secure Boot to Setup Mode (Reset to Setup Mode / clear keys) and keep Secure Boot disabled."
    fi
}

print_uefi_enable_hints() {
    if [[ $IS_ASUS -eq 1 ]]; then
        warn "ASUS: aby włączyć Secure Boot ustaw Boot -> Secure Boot -> OS Type: Windows UEFI Mode oraz Secure Boot Mode: Custom." \
             "ASUS: to enable Secure Boot set Boot -> Secure Boot -> OS Type: Windows UEFI Mode and Secure Boot Mode: Custom."
    elif [[ $IS_MSI -eq 1 ]]; then
        warn "MSI: ustaw Secure Boot Mode: Custom, Maximum Security i włącz Secure Boot." \
             "MSI: set Secure Boot Mode: Custom, Maximum Security and enable Secure Boot."
    fi
}

if [[ -z "$ACTION" ]]; then
    ask_action
fi

sudo -v

(
    set +e
    trap - ERR
    while kill -0 "$$" 2>/dev/null; do
        sleep 50
        kill -0 "$$" 2>/dev/null || exit 0
        sudo -n -v 2>/dev/null || exit 0
    done
) </dev/null >/dev/null 2>&1 &
SUDO_KEEPALIVE_PID=$!

find_files() {
    { sudo find "$1" -mindepth "$3" -maxdepth "$3" -type f -iname "$2" 2>/dev/null || true; } | sort
}

detect_esp() {
    local p
    for p in /boot/efi /efi /boot; do
        [[ -d "$p" ]] || continue
        sudo ls "$p" >/dev/null 2>&1 || true
        if findmnt -M "$p" -t vfat,msdos -no FSTYPE 2>/dev/null | grep -qxE 'vfat|msdos'; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

ESP=$(detect_esp) || die "Nie można wykryć partycji ESP." "Unable to detect the ESP partition."
info "ESP: $ESP" "ESP: $ESP"
if [[ -n "$BOARD_VENDOR" ]]; then
    info "Producent płyty głównej: $BOARD_VENDOR" "Motherboard vendor: $BOARD_VENDOR"
fi

run_eac_audit() {
    local arch="" tpm_ver="" kcfg="" krel="" sb_byte=""
    krel="$(uname -r)"
    if command -v xbps-uhelper >/dev/null 2>&1; then
        arch="$(xbps-uhelper arch 2>/dev/null || true)"
    fi

    echo
    info "Audyt wymagań Easy Anti-Cheat (Linux v2) dla Void Linux:" \
         "Easy Anti-Cheat (Linux v2) requirements audit for Void Linux:"
    echo

    if [[ "$arch" == *musl* ]] || ldd --version 2>&1 | grep -qi musl; then
        warn "Biblioteka C: musl ($arch) - BLOKADA (natywny demon EAC Linux v2 wymaga glibc)." \
             "C library: musl ($arch) - BLOCKER (native EAC Linux v2 daemon requires glibc)."
    else
        info "Biblioteka C: glibc (${arch:-x86_64}) - OK." \
             "C library: glibc (${arch:-x86_64}) - OK."
    fi

    if [[ ! -d /run/systemd/system ]]; then
        warn "System init: runit (brak systemd) - BLOKADA (demon Epic EAC v2 oczekuje aktywacji gniazda systemd i wymaga zewnętrznego wrappera pod runit)." \
             "Init system: runit (no systemd) - BLOCKER (Epic EAC v2 daemon expects systemd socket activation and needs an external runit wrapper)."
    else
        info "System init: systemd - OK." "Init system: systemd - OK."
    fi

    if [[ -r /sys/class/tpm/tpm0/tpm_version_major ]]; then
        tpm_ver="$(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null || true)"
    fi
    if [[ "$tpm_ver" == "2" || -e /dev/tpmrm0 ]]; then
        info "TPM 2.0: wykryto (/dev/tpmrm0) - OK." "TPM 2.0: detected (/dev/tpmrm0) - OK."
    else
        warn "TPM 2.0: brak - włącz AMD fTPM / Intel PTT w UEFI." \
             "TPM 2.0: missing - enable AMD fTPM / Intel PTT in UEFI."
    fi

    if [[ -e /sys/firmware/acpi/tables/DMAR || -e /sys/firmware/acpi/tables/IVRS ]] \
        || compgen -G "/sys/kernel/iommu_groups/*" >/dev/null 2>&1; then
        info "IOMMU: wykryto - OK." "IOMMU: detected - OK."
    else
        warn "IOMMU: wyłączone - włącz AMD-Vi / Intel VT-d w UEFI." \
             "IOMMU: disabled - enable AMD-Vi / Intel VT-d in UEFI."
    fi

    if [[ -r "$EFIVARS_DIR/SecureBoot-$EFI_GLOBAL_GUID" ]]; then
        sb_byte=$(tail -c +5 "$EFIVARS_DIR/SecureBoot-$EFI_GLOBAL_GUID" 2>/dev/null | od -An -tu1 | tr -d ' \n' || true)
    fi
    if [[ "$sb_byte" == "1" ]]; then
        info "Secure Boot (UEFI): włączony." "Secure Boot (UEFI): enabled."
    else
        warn "Secure Boot (UEFI): wyłączony." "Secure Boot (UEFI): disabled."
    fi

    warn "Podpis jądra: Void Linux nie dostarcza jądra podpisanego kluczem zaufanym przez Epic - własne klucze sbctl są przez EAC v2 odrzucane." \
         "Kernel signature: Void Linux does not ship an Epic-trusted signed kernel - custom sbctl keys are rejected by EAC v2."

    kcfg="/boot/config-$krel"
    if [[ -r "$kcfg" ]]; then
        if grep -qx 'CONFIG_BPF_LSM=y' "$kcfg"; then
            info "Jądro ($krel): CONFIG_BPF_LSM=y - OK." "Kernel ($krel): CONFIG_BPF_LSM=y - OK."
        else
            warn "Jądro ($krel): brak CONFIG_BPF_LSM=y." "Kernel ($krel): missing CONFIG_BPF_LSM=y."
        fi
        if grep -qx 'CONFIG_SECURITY_LOCKDOWN_LSM=y' "$kcfg"; then
            info "Jądro ($krel): CONFIG_SECURITY_LOCKDOWN_LSM=y - OK." "Kernel ($krel): CONFIG_SECURITY_LOCKDOWN_LSM=y - OK."
        else
            warn "Jądro ($krel): brak CONFIG_SECURITY_LOCKDOWN_LSM=y." "Kernel ($krel): missing CONFIG_SECURITY_LOCKDOWN_LSM=y."
        fi
    fi

    if command -v dkms >/dev/null 2>&1 && [[ -n "$(dkms status 2>/dev/null || true)" ]]; then
        warn "DKMS: wykryto lokalne moduły (np. NVIDIA) - moduły DKMS nie przejdą walidacji EAC v2." \
             "DKMS: local modules detected (e.g. NVIDIA) - DKMS modules will not pass EAC v2 attestation."
    fi

    echo
    info "Audyt zakończony - system nie został zmodyfikowany." \
         "Audit finished - no changes were made to the system."
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        echo "  Aby włączyć sam Secure Boot na Void Linux, uruchom: $0 --secureboot"
        echo "  Do gier z Easy Anti-Cheat Linux v2 na tym sprzęcie zalecany jest dual-boot z CachyOS, Fedorą, Ubuntu lub openSUSE."
    else
        echo "  To set up Secure Boot on Void Linux, run: $0 --secureboot"
        echo "  For Easy Anti-Cheat Linux v2 games on this machine, dual-booting CachyOS, Fedora, Ubuntu or openSUSE is recommended."
    fi
    exit 0
}

if [[ "$ACTION" == "eac-audit" ]]; then
    run_eac_audit
fi

xbps_install_pkgs() {
    local -a flags=(-y)
    if [[ $SKIP_SYNC -eq 0 ]]; then
        flags=(-Sy)
    fi
    info "Instalacja wymaganych pakietów ($*)..." "Installing required packages ($*)..."
    sudo xbps-install "${flags[@]}" "$@"
    SKIP_SYNC=1
}

xbps_install_pkgs sbctl efibootmgr openssl

detect_mode() {
    if [[ -n "$(find_files "$ESP/EFI/zbm" '*.efi' 1)" ]] \
        || [[ -n "$(find_files "$ESP/EFI/ZBM" '*.efi' 1)" ]] \
        || efibootmgr -v 2>/dev/null | grep -qi 'zfsbootmenu'; then
        echo zfsbootmenu
        return 0
    fi
    if sudo test -f /boot/limine.conf || sudo test -f "$ESP/limine.conf" \
        || [[ -n "$(find_files "$ESP/EFI/limine" '*.efi' 1)" ]] \
        || efibootmgr -v 2>/dev/null | grep -qi 'limine'; then
        echo limine
        return 0
    fi
    if [[ -n "$(find_files "$ESP/EFI/refind" 'refind_x64.efi' 1)" ]] \
        || efibootmgr -v 2>/dev/null | grep -qi 'refind'; then
        echo refind
        return 0
    fi
    if command -v grub-install >/dev/null 2>&1; then
        if [[ -n "$(find_files "$ESP/EFI" grubx64.efi 2)" ]] \
            || efibootmgr -v 2>/dev/null | grep -qi 'grubx64' \
            || sudo test -f /boot/grub/grub.cfg; then
            echo grub
            return 0
        fi
    fi
    if efibootmgr -v 2>/dev/null | grep -qiE 'vmlinuz|EFI.Linux.*\.efi'; then
        echo efistub
        return 0
    fi
    if [[ -n "$(find_files "$ESP" 'vmlinuz-*' 1)" ]] || [[ -n "$(find_files "$ESP/EFI/Linux" '*.efi' 1)" ]]; then
        echo efistub
        return 0
    fi
    return 1
}

if [[ -z "$MODE" ]]; then
    MODE=$(detect_mode) || die "Nie wykryto GRUB, rEFInd, Limine, ZFSBootMenu ani EFISTUB. Użyj --mode=." \
                               "Neither GRUB, rEFInd, Limine, ZFSBootMenu nor EFISTUB was detected. Use --mode=."
    info "Wykryty tryb: $MODE" "Detected mode: $MODE"
else
    info "Wymuszony tryb: $MODE" "Forced mode: $MODE"
fi

read_sbctl_status() {
    SB_STATUS="$(sudo env LC_ALL=C ESP_PATH="$ESP" sbctl status 2>/dev/null || true)"
    IS_INSTALLED=0
    IS_SETUP=0
    IS_SECURE_BOOT=0
    if grep -i 'Installed:' <<< "$SB_STATUS" | grep -qi 'sbctl is installed'; then
        IS_INSTALLED=1
    fi
    if grep -i 'Setup Mode:' <<< "$SB_STATUS" | grep -qi 'enabled'; then
        IS_SETUP=1
    fi
    if grep -i 'Secure Boot:' <<< "$SB_STATUS" | grep -qi 'enabled'; then
        IS_SECURE_BOOT=1
    fi
}

info "Stan początkowy sbctl:" "Initial sbctl status:"
sudo env ESP_PATH="$ESP" sbctl status || true
read_sbctl_status

if grep -i 'Vendor Keys:' <<< "$SB_STATUS" | grep -qE 'builtin-db.*builtin-db'; then
    warn "Wykryto zduplikowane wpisy builtin-db w Vendor Keys! Na płytach ASUS/Gigabyte powoduje to Secure Boot Violation." \
         "Duplicate builtin-db entries detected in Vendor Keys! On ASUS/Gigabyte boards this causes a Secure Boot Violation."
    warn "Wejdź w Setup Mode (usuń klucze w UEFI) i zarejestruj klucze ponownie bez --firmware-builtin." \
         "Re-enter Setup Mode (delete keys in UEFI) and enroll keys again without --firmware-builtin."
fi

if sudo test -f "$SBCTL_DB_KEY" || sudo test -f /usr/share/secureboot/keys/db/db.key; then
    info "Klucze sbctl już istnieją." "sbctl keys already exist."
else
    info "Tworzenie kluczy Secure Boot..." "Creating Secure Boot keys..."
    sudo env ESP_PATH="$ESP" sbctl create-keys
fi

sign_if_exists() {
    [[ -n "${1:-}" ]] || return 0
    if sudo test -f "$1"; then
        sudo env ESP_PATH="$ESP" sbctl sign -s "$1"
        SIGNED_COUNT=$((SIGNED_COUNT + 1))
    fi
    return 0
}

sign_bootx64_if_ours() {
    local boot_efi
    local -a boot_files
    mapfile -t boot_files < <(find_files "$ESP/EFI/BOOT" 'bootx64.efi' 1)
    for boot_efi in "${boot_files[@]}"; do
        [[ -n "$boot_efi" ]] || continue
        if sudo grep -aqiE 'GRUB|rEFInd|Limine|ZFSBootMenu' "$boot_efi" 2>/dev/null; then
            sign_if_exists "$boot_efi"
        fi
    done
}

esp_device_info() {
    local src pkname disk part
    src=$(findmnt -M "$ESP" -t vfat,msdos -no SOURCE 2>/dev/null | head -n1)
    [[ -n "$src" ]] || return 1
    src=$(readlink -f "$src")
    pkname=$(lsblk -no PKNAME "$src" 2>/dev/null | head -n1)
    [[ -n "$pkname" ]] || return 1
    disk="/dev/$pkname"
    if [[ -r "/sys/class/block/$(basename "$src")/partition" ]]; then
        part=$(cat "/sys/class/block/$(basename "$src")/partition")
    else
        part=$(lsblk -no PARTN "$src" 2>/dev/null | head -n1)
    fi
    [[ -b "$disk" && "$part" =~ ^[0-9]+$ ]] || return 1
    echo "$disk $part"
}

build_cmdline() {
    local c
    if [[ -s /etc/kernel/cmdline ]]; then
        c=$(grep -vE '^[[:space:]]*(#|$)' /etc/kernel/cmdline | tr '\n' ' ')
    else
        c=$(sed -E 's/(^| )BOOT_IMAGE=[^ ]*//g; s/(^| )initrd=[^ ]*//g' /proc/cmdline)
    fi
    echo "$c" | sed -E 's/[[:space:]]+/ /g; s/^ +| +$//g'
}

entry_exists() {
    efibootmgr -v 2>/dev/null | grep -qiF -- "File($1)"
}

configure_grub() {
    local f grub_efi_path grub_parent
    local -a grub_files

    xbps_install_pkgs grub-x86_64-efi

    grub_efi_path=$(sudo find "$ESP/EFI" -mindepth 2 -maxdepth 2 -type f -iname grubx64.efi ! -ipath "$ESP/EFI/BOOT/*" 2>/dev/null | head -n1 || true)
    if [[ -n "$grub_efi_path" ]]; then
        grub_parent="${grub_efi_path%/*}"
        GRUB_ID="${grub_parent##*/}"
    fi

    info "Instalacja GRUB na ESP ($ESP, ID: $GRUB_ID)..." "Installing GRUB on the ESP ($ESP, ID: $GRUB_ID)..."
    sudo grub-install --target=x86_64-efi --efi-directory="$ESP" \
        --bootloader-id="$GRUB_ID" --modules="tpm" --disable-shim-lock

    info "Generowanie konfiguracji GRUB..." "Generating GRUB configuration..."
    sudo grub-mkconfig -o /boot/grub/grub.cfg

    mapfile -t grub_files < <(sudo find "$ESP/EFI" -mindepth 2 -maxdepth 2 -type f -iname grubx64.efi ! -ipath "$ESP/EFI/Microsoft/*" 2>/dev/null | sort -u)
    for f in "${grub_files[@]}"; do
        sign_if_exists "$f"
    done
    sign_bootx64_if_ours
}

configure_refind() {
    local f
    local -a refind_files

    mapfile -t refind_files < <(find_files "$ESP/EFI/refind" 'refind_x64.efi' 1)
    for f in "${refind_files[@]}"; do
        sign_if_exists "$f"
    done
    sign_bootx64_if_ours
}

configure_zfsbootmenu() {
    local f
    local -a zbm_files

    mapfile -t zbm_files < <({
        find_files "$ESP/EFI/zbm" '*.efi' 1
        find_files "$ESP/EFI/ZBM" '*.efi' 1
    } | sort -u)
    for f in "${zbm_files[@]}"; do
        sign_if_exists "$f"
    done
    sign_bootx64_if_ours
}

configure_limine() {
    local limine_conf=""
    local cand line raw_path rel_path target_file hash new_line conf_hash f
    local -a limine_efis

    for cand in /boot/limine.conf "$ESP/limine.conf" "$ESP/EFI/limine/limine.conf"; do
        if sudo test -f "$cand"; then
            limine_conf="$cand"
            break
        fi
    done

    if [[ -n "$limine_conf" ]]; then
        line=$(sudo grep -E '^[[:space:]]*wallpaper:[[:space:]]*boot\(\):/' "$limine_conf" | head -n1 || true)
        if [[ -n "$line" ]]; then
            raw_path=$(printf '%s\n' "$line" | sed -E 's|^[[:space:]]*wallpaper:[[:space:]]*boot\(\):/||; s|[[:space:]]+$||')
            rel_path="${raw_path%%#*}"
            target_file=""
            if sudo test -f "/boot/$rel_path"; then
                target_file="/boot/$rel_path"
            elif sudo test -f "$ESP/$rel_path"; then
                target_file="$ESP/$rel_path"
            fi
            if [[ -n "$target_file" ]] && command -v b2sum >/dev/null 2>&1; then
                hash=$(sudo b2sum "$target_file" | awk '{print $1}')
                if [[ -n "$hash" ]]; then
                    new_line="wallpaper: boot():/${rel_path}#${hash}"
                    if [[ "$line" != "$new_line" ]]; then
                        info "Aktualizacja sumy BLAKE2B dla tapety Limine ($rel_path) w $limine_conf..." \
                             "Updating BLAKE2B hash for Limine wallpaper ($rel_path) in $limine_conf..."
                        sudo awk -v nl="$new_line" '
                            !done && $0 ~ /^[[:space:]]*wallpaper:[[:space:]]*boot\(\):\// { print nl; done=1; next }
                            { print }
                        ' "$limine_conf" | sudo tee "${limine_conf}.tmp" >/dev/null
                        sudo mv "${limine_conf}.tmp" "$limine_conf"
                    fi
                fi
            fi
        fi
    fi

    mapfile -t limine_efis < <({
        find_files "$ESP/EFI/limine" '*.efi' 1
        find_files "$ESP/EFI/BOOT" 'bootx64.efi' 1
    } | sort -u)

    conf_hash=""
    if [[ -n "$limine_conf" ]] && command -v b2sum >/dev/null 2>&1; then
        conf_hash=$(sudo b2sum "$limine_conf" | awk '{print $1}')
    fi

    for f in "${limine_efis[@]}"; do
        [[ -n "$f" ]] || continue
        if [[ "$f" == *"/EFI/BOOT/"* ]] && ! sudo grep -aqi 'Limine' "$f" 2>/dev/null; then
            continue
        fi
        if command -v limine >/dev/null 2>&1 && [[ -n "$conf_hash" ]]; then
            info "Rejestracja sumy BLAKE2B konfiguracji w $f..." \
                 "Enrolling BLAKE2B config checksum into $f..."
            sudo limine enroll-config "$f" "$conf_hash" || \
                warn "Nie udało się zapisać sumy konfiguracji w $f (sprawdź wersję Limine)." \
                     "Failed to enroll config checksum into $f (check Limine version)."
        fi
        sign_if_exists "$f"
    done
}

configure_efistub() {
    local esp_info disk part cmdline k name initrds loader uki ucode
    local -a ukis kernels

    if [[ "$ESP" != "/boot" ]] && compgen -G "/boot/vmlinuz-*" >/dev/null && [[ -z "$(find_files "$ESP" 'vmlinuz-*' 1)" ]]; then
        warn "Kernele leżą w /boot poza ESP - EFISTUB wymaga kernela na ESP." \
             "Kernels are in /boot outside the ESP - EFISTUB requires the kernel on the ESP."
        warn "Zamontuj ESP pod /boot lub użyj UKI (dracut)." \
             "Mount the ESP at /boot or use UKI (dracut)."
    fi

    esp_info=$(esp_device_info) || die "Nie udało się ustalić urządzenia partycji ESP ($ESP)." "Failed to determine the ESP partition device ($ESP)."
    read -r disk part <<< "$esp_info"
    cmdline=$(build_cmdline)
    [[ -n "$cmdline" ]] || die "Pusta linia poleceń kernela." "Empty kernel command line."
    info "Dysk ESP: $disk, partycja: $part" "ESP disk: $disk, partition: $part"
    info "Cmdline: $cmdline" "Cmdline: $cmdline"

    ucode=""
    if grep -q 'AuthenticAMD' /proc/cpuinfo 2>/dev/null; then
        sudo test -f "$ESP/amd-ucode.img" && ucode=" initrd=\\amd-ucode.img"
    elif grep -q 'GenuineIntel' /proc/cpuinfo 2>/dev/null; then
        sudo test -f "$ESP/intel-ucode.img" && ucode=" initrd=\\intel-ucode.img"
    fi

    mapfile -t ukis < <(find_files "$ESP/EFI/Linux" '*.efi' 1)
    for uki in "${ukis[@]}"; do
        loader="\\EFI\\Linux\\$(basename "$uki")"
        if entry_exists "$loader"; then
            info "Wpis dla $loader już istnieje." "Entry for $loader already exists."
            continue
        fi
        info "Tworzenie wpisu UEFI dla UKI: $loader" "Creating UEFI entry for UKI: $loader"
        sudo efibootmgr --create --disk "$disk" --part "$part" \
            --label "$LABEL ($(basename "$uki" .efi))" --loader "$loader" --quiet
    done

    mapfile -t kernels < <(find_files "$ESP" 'vmlinuz-*' 1)
    for k in "${kernels[@]}"; do
        name=${k##*/vmlinuz-}
        if ! sudo test -f "$ESP/initramfs-$name.img"; then
            warn "Brak $ESP/initramfs-$name.img - pomijam $k" "Missing $ESP/initramfs-$name.img - skipping $k"
            continue
        fi
        loader="\\vmlinuz-$name"
        initrds="$ucode initrd=\\initramfs-$name.img"
        if entry_exists "$loader"; then
            info "Wpis dla $loader już istnieje." "Entry for $loader already exists."
            continue
        fi
        info "Tworzenie wpisu UEFI dla kernela: $loader" "Creating UEFI entry for kernel: $loader"
        sudo efibootmgr --create --disk "$disk" --part "$part" \
            --label "$LABEL ($name)" --loader "$loader" \
            --unicode "$cmdline$initrds" --quiet
    done
}

install_void_kernel_hooks() {
    info "Instalacja hooków jądra Void Linux ($POSTINST_HOOK oraz $POSTRM_HOOK)..." \
         "Installing Void Linux kernel hooks ($POSTINST_HOOK and $POSTRM_HOOK)..."

    sudo install -d -m 755 /etc/kernel.d/post-install /etc/kernel.d/post-remove

    sudo tee "$POSTINST_HOOK" >/dev/null <<EOF
#!/bin/sh
set -eu
PKGNAME="\${1:-}"
VERSION="\${2:-}"
command -v sbctl >/dev/null 2>&1 || exit 0
ESP="$ESP"
MODE="$MODE"
if [ "\$MODE" != "limine" ] && [ "\$MODE" != "zfsbootmenu" ]; then
    if [ -n "\$VERSION" ] && [ -f "/boot/vmlinuz-\$VERSION" ]; then
        ESP_PATH="\$ESP" sbctl sign -s "/boot/vmlinuz-\$VERSION" || true
    fi
    if [ -n "\$VERSION" ] && [ "\$ESP" != "/boot" ] && [ -f "\$ESP/vmlinuz-\$VERSION" ]; then
        ESP_PATH="\$ESP" sbctl sign -s "\$ESP/vmlinuz-\$VERSION" || true
    fi
    if [ -d "\$ESP/EFI/Linux" ]; then
        for uki in "\$ESP"/EFI/Linux/*.efi; do
            [ -f "\$uki" ] || continue
            ESP_PATH="\$ESP" sbctl sign -s "\$uki" || true
        done
    fi
fi
ESP_PATH="\$ESP" sbctl sign-all || true
EOF
    sudo chmod 755 "$POSTINST_HOOK"

    sudo tee "$POSTRM_HOOK" >/dev/null <<EOF
#!/bin/sh
set -eu
PKGNAME="\${1:-}"
VERSION="\${2:-}"
command -v sbctl >/dev/null 2>&1 || exit 0
ESP="$ESP"
if [ -n "\$VERSION" ]; then
    ESP_PATH="\$ESP" sbctl remove-file "/boot/vmlinuz-\$VERSION" >/dev/null 2>&1 || true
    if [ "\$ESP" != "/boot" ]; then
        ESP_PATH="\$ESP" sbctl remove-file "\$ESP/vmlinuz-\$VERSION" >/dev/null 2>&1 || true
    fi
fi
EOF
    sudo chmod 755 "$POSTRM_HOOK"
}

kernel_has_unsigned_dkms() {
    local kver="$1"
    local dir ko signer
    local -a kos=()

    for dir in "/lib/modules/$kver/updates/dkms" "/usr/lib/modules/$kver/updates/dkms" "/lib/modules/$kver/extra" "/usr/lib/modules/$kver/extra"; do
        [[ -d "$dir" ]] || continue
        mapfile -t kos < <(sudo find "$dir" -type f \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' -o -name '*.ko.gz' \) 2>/dev/null || true)
        for ko in "${kos[@]}"; do
            [[ -n "$ko" ]] || continue
            signer=$(modinfo -F signer "$ko" 2>/dev/null || true)
            if [[ -z "$signer" ]]; then
                return 0
            fi
        done
    done
    return 1
}

configure_dkms_with_sbctl_key() {
    local dkms_out line mod ver kver force_rebuild=0
    local -A kernels_to_update=()
    local -a entries=()

    [[ "$SIGN_DKMS" != "no" ]] || return 0
    command -v dkms >/dev/null 2>&1 || return 0
    dkms_out="$(dkms status 2>/dev/null || true)"
    [[ -n "$dkms_out" ]] || return 0

    if [[ "$SIGN_DKMS" == "auto" ]]; then
        warn "Wykryto moduły DKMS (np. NVIDIA) - jeśli używasz lockdown=integrity lub module.sig_enforce=1, moduły muszą być podpisane." \
             "DKMS modules detected (e.g. NVIDIA) - if you use lockdown=integrity or module.sig_enforce=1, modules must be signed."
        if ! ask_yes_no "Skonfigurować DKMS do podpisywania modułów kluczem db z sbctl i przebudować moduły? [T/N]: " \
                        "Configure DKMS to sign modules with sbctl's db key and rebuild them? [Y/N]: "; then
            return 0
        fi
    fi

    if ! sudo test -f "$SBCTL_DB_KEY" || ! sudo test -f "$SBCTL_DB_PEM"; then
        warn "Brak plików $SBCTL_DB_KEY lub $SBCTL_DB_PEM - pomijam konfigurację DKMS." \
             "Missing $SBCTL_DB_KEY or $SBCTL_DB_PEM - skipping DKMS configuration."
        return 0
    fi

    if ! sudo test -f "$SBCTL_DB_DER"; then
        info "Konwersja certyfikatu sbctl db do formatu DER ($SBCTL_DB_DER) dla DKMS..." \
             "Converting sbctl db certificate to DER ($SBCTL_DB_DER) for DKMS..."
        sudo openssl x509 -in "$SBCTL_DB_PEM" -outform DER -out "$SBCTL_DB_DER"
        sudo chmod 644 "$SBCTL_DB_DER"
        force_rebuild=1
    fi

    if ! sudo test -f "$DKMS_SBCTL_CONF"; then
        sudo install -d -m 755 "$DKMS_CONF_DIR"
        printf 'mok_signing_key="%s"\nmok_certificate="%s"\n' "$SBCTL_DB_KEY" "$SBCTL_DB_DER" \
            | sudo tee "$DKMS_SBCTL_CONF" >/dev/null
        sudo chmod 644 "$DKMS_SBCTL_CONF"
        force_rebuild=1
        info "Zapisano konfigurację podpisywania DKMS w $DKMS_SBCTL_CONF." \
             "Saved DKMS signing configuration to $DKMS_SBCTL_CONF."
    fi

    mapfile -t entries < <(awk '
        /: installed/ {
            gsub(/, +/, ",")
            split($0, fields, ",")
            m = split(fields[1], a, "/")
            if (m == 2) {
                mod = a[1]; ver = a[2]; kver = fields[2]
            } else {
                mod = fields[1]; ver = fields[2]; kver = fields[3]
            }
            if (mod != "" && ver != "" && kver != "") print mod "\t" ver "\t" kver
        }
    ' <<< "$dkms_out")

    for line in "${entries[@]}"; do
        IFS=$'\t' read -r mod ver kver <<< "$line"
        if [[ "$force_rebuild" -eq 1 ]] || kernel_has_unsigned_dkms "$kver"; then
            info "Przebudowywanie i podpisywanie modułu DKMS: $mod/$ver dla jądra $kver..." \
                 "Rebuilding and signing DKMS module: $mod/$ver for kernel $kver..."
            if sudo dkms build --force -m "$mod" -v "$ver" -k "$kver" \
                && sudo dkms install --force -m "$mod" -v "$ver" -k "$kver"; then
                kernels_to_update["$kver"]=1
            else
                warn "Nie udało się przebudować modułu DKMS $mod/$ver dla $kver." \
                     "Failed to rebuild DKMS module $mod/$ver for $kver."
            fi
        fi
    done

    if command -v dracut >/dev/null 2>&1; then
        for kver in "${!kernels_to_update[@]}"; do
            info "Regenerowanie initramfs dla jądra $kver (dracut --force)..." \
                 "Regenerating initramfs for kernel $kver (dracut --force)..."
            sudo dracut --force --kver "$kver"
        done
    fi
}

configure_fwupd() {
    local fwupd_efi="/usr/libexec/fwupd/efi/fwupdx64.efi"
    local fwupd_signed="/usr/libexec/fwupd/efi/fwupdx64.efi.signed"
    local fwupd_conf="/etc/fwupd/fwupd.conf"

    [[ $WITH_FWUPD -eq 1 ]] || return 0
    if ! sudo test -f "$fwupd_efi" && sudo test -f /usr/lib/fwupd/efi/fwupdx64.efi; then
        fwupd_efi="/usr/lib/fwupd/efi/fwupdx64.efi"
        fwupd_signed="/usr/lib/fwupd/efi/fwupdx64.efi.signed"
    fi
    sudo test -f "$fwupd_efi" || return 0

    info "Podpisywanie i konfiguracja fwupd dla Secure Boot..." \
         "Signing and configuring fwupd for Secure Boot..."
    sudo env ESP_PATH="$ESP" sbctl sign -s -o "$fwupd_signed" "$fwupd_efi"
    SIGNED_COUNT=$((SIGNED_COUNT + 1))

    if sudo test -f "$fwupd_conf"; then
        if sudo grep -qE '^[[:space:]]*\[uefi_capsule\]' "$fwupd_conf"; then
            if sudo grep -qE '^[[:space:]]*#?[[:space:]]*DisableShimForSecureBoot=' "$fwupd_conf"; then
                sudo sed -i -E 's|^[[:space:]]*#?[[:space:]]*DisableShimForSecureBoot=.*|DisableShimForSecureBoot=true|' "$fwupd_conf"
            else
                sudo awk '
                    /^[[:space:]]*\[uefi_capsule\]/ { print; print "DisableShimForSecureBoot=true"; next }
                    { print }
                ' "$fwupd_conf" | sudo tee "${fwupd_conf}.tmp" >/dev/null
                sudo mv "${fwupd_conf}.tmp" "$fwupd_conf"
            fi
        else
            printf '\n[uefi_capsule]\nDisableShimForSecureBoot=true\n' | sudo tee -a "$fwupd_conf" >/dev/null
        fi
    else
        sudo mkdir -p /etc/fwupd
        printf '[uefi_capsule]\nDisableShimForSecureBoot=true\n' | sudo tee "$fwupd_conf" >/dev/null
    fi
}

case "$MODE" in
    grub)        configure_grub ;;
    refind)      configure_refind ;;
    limine)      configure_limine ;;
    zfsbootmenu) configure_zfsbootmenu ;;
    efistub)     configure_efistub ;;
esac

if [[ "$MODE" != "limine" && "$MODE" != "zfsbootmenu" ]]; then
    info "Podpisywanie kerneli i UKI..." "Signing kernels and UKI..."
    mapfile -t to_sign < <({
        find_files "$ESP" 'vmlinuz-*' 1
        find_files /boot 'vmlinuz-*' 1
        find_files "$ESP/EFI/Linux" '*.efi' 1
        find_files /boot/EFI/Linux '*.efi' 1
    } | sort -u)
    for f in "${to_sign[@]}"; do
        sign_if_exists "$f"
    done
fi

configure_fwupd
install_void_kernel_hooks
configure_dkms_with_sbctl_key

(( SIGNED_COUNT > 0 )) || die "Nie znaleziono żadnych plików EFI ani jąder do podpisania - przerywam przed rejestracją kluczy." \
                              "No EFI binaries or kernels found to sign - aborting before enrolling keys."

ENROLL_ARGS=()
if [[ $USE_MICROSOFT -eq 1 ]]; then
    ENROLL_ARGS+=(--microsoft)
fi

USE_BUILTIN=0
case "$FIRMWARE_BUILTIN" in
    yes) USE_BUILTIN=1 ;;
    no)  USE_BUILTIN=0 ;;
    auto)
        if [[ $IS_ASUS -eq 1 || $IS_GIGABYTE -eq 1 ]]; then
            USE_BUILTIN=0
            warn "Wykryto płytę główną ASUS/Gigabyte - pomijam --firmware-builtin, aby uniknąć błędu Secure Boot Violation." \
                 "ASUS/Gigabyte motherboard detected - omitting --firmware-builtin to avoid Secure Boot Violation."
        else
            USE_BUILTIN=1
        fi
        ;;
esac

if [[ $USE_BUILTIN -eq 1 ]]; then
    ENROLL_ARGS+=(--firmware-builtin)
fi

if [[ $IS_SETUP -eq 1 ]]; then
    info "Setup Mode aktywny - rejestracja kluczy (${ENROLL_ARGS[*]:-bez dodatkowych flag})..." \
         "Setup Mode is active - enrolling keys (${ENROLL_ARGS[*]:-no extra flags})..."
    if ! sudo env ESP_PATH="$ESP" sbctl enroll-keys "${ENROLL_ARGS[@]}"; then
        if [[ $USE_BUILTIN -eq 1 ]]; then
            warn "Firmware nie obsługuje --firmware-builtin - ponawiam rejestrację bez tej flagi..." \
                 "Firmware does not support --firmware-builtin - retrying without it..."
            FALLBACK_ARGS=()
            for a in "${ENROLL_ARGS[@]}"; do
                [[ "$a" == "--firmware-builtin" ]] || FALLBACK_ARGS+=("$a")
            done
            sudo env ESP_PATH="$ESP" sbctl enroll-keys "${FALLBACK_ARGS[@]}"
        else
            die "Nie udało się zarejestrować kluczy Secure Boot." "Failed to enroll Secure Boot keys."
        fi
    fi
elif [[ $IS_SECURE_BOOT -eq 1 ]]; then
    info "Secure Boot jest już włączony - pomijam rejestrację kluczy." \
         "Secure Boot is already enabled - skipping key enrollment."
elif [[ $IS_INSTALLED -eq 1 ]]; then
    info "Klucze sbctl są już zarejestrowane - pomijam ponowną rejestrację." \
         "sbctl keys are already enrolled - skipping re-enrollment."
else
    warn "Firmware nie jest w Setup Mode - klucze nie zostały zarejestrowane." \
         "Firmware is not in Setup Mode - keys have not been enrolled."
    print_uefi_setup_mode_hints
    if (( ${#ENROLL_ARGS[@]} > 0 )); then
        warn "Po włączeniu Setup Mode uruchom ponownie ten skrypt lub wykonaj: sudo sbctl enroll-keys ${ENROLL_ARGS[*]}" \
             "After enabling Setup Mode run this script again or execute: sudo sbctl enroll-keys ${ENROLL_ARGS[*]}"
    else
        warn "Po włączeniu Setup Mode uruchom ponownie ten skrypt lub wykonaj: sudo sbctl enroll-keys" \
             "After enabling Setup Mode run this script again or execute: sudo sbctl enroll-keys"
    fi
fi

case "$MODE" in
    grub)
        warn "GRUB: plik grub.cfg nie jest chroniony przez Secure Boot. Po aktualizacji pakietu grub uruchom ponownie ten skrypt." \
             "GRUB: grub.cfg is not protected by Secure Boot. After a grub package update, run this script again."
        ;;
    refind)
        warn "rEFInd: po ręcznym uruchomieniu refind-install wykonaj 'sudo sbctl sign-all'." \
             "rEFInd: after running refind-install manually, execute 'sudo sbctl sign-all'."
        ;;
    limine)
        warn "Limine: przy Limine >= 11.2.0 po każdej zmianie limine.conf zapisz sumę BLAKE2B (limine enroll-config) i podpisz plik EFI." \
             "Limine: with Limine >= 11.2.0 re-enroll the BLAKE2B checksum (limine enroll-config) and re-sign the EFI binary after editing limine.conf."
        ;;
    zfsbootmenu)
        warn "ZFSBootMenu: po regeneracji obrazu ZFSBootMenu wykonaj 'sudo sbctl sign-all'." \
             "ZFSBootMenu: after regenerating the ZFSBootMenu image, run 'sudo sbctl sign-all'."
        ;;
    efistub)
        warn "EFISTUB: dla pełnej ochrony użyj UKI (dracut --uefi) w $ESP/EFI/Linux." \
             "EFISTUB: for full protection use UKI (dracut --uefi) in $ESP/EFI/Linux."
        ;;
esac

echo
info "Weryfikacja podpisów:" "Verifying signatures:"
sudo env ESP_PATH="$ESP" sbctl --esp "$ESP" verify || true
echo
sudo env ESP_PATH="$ESP" sbctl status || true
read_sbctl_status
echo

if [[ $IS_SECURE_BOOT -eq 0 ]]; then
    if [[ $IS_INSTALLED -eq 1 ]]; then
        info "Gotowe. Zrestartuj komputer do UEFI i włącz Secure Boot." \
             "Done. Reboot into UEFI and enable Secure Boot."
        print_uefi_enable_hints
    else
        info "Klucze nie zostały jeszcze zarejestrowane. Zrestartuj komputer do UEFI, włącz Setup Mode i uruchom skrypt ponownie." \
             "Keys have not been enrolled yet. Reboot into UEFI, enable Setup Mode and run this script again."
    fi
else
    info "Gotowe. Secure Boot jest włączony." "Done. Secure Boot is enabled."
fi

if [[ "$SCRIPT_LANG" == "pl" ]]; then
    echo "  Sprawdzenie po starcie: sudo sbctl status"
    echo "  Hooki jądra: $POSTINST_HOOK oraz $POSTRM_HOOK"
    echo "  Odzyskiwanie: wyłącz Secure Boot w UEFI."
else
    echo "  Check after boot: sudo sbctl status"
    echo "  Kernel hooks: $POSTINST_HOOK and $POSTRM_HOOK"
    echo "  Recovery: disable Secure Boot in UEFI."
fi
echo

if [[ $IS_SECURE_BOOT -eq 0 && $NO_FIRMWARE_SETUP -eq 0 ]]; then
    REBOOT_TO_FIRMWARE=1
    if ask_yes_no "Czy chcesz teraz zrestartować system do ustawień UEFI? [T/N]: " \
                  "Do you want to reboot into UEFI firmware settings now? [Y/N]: "; then
        DO_REBOOT=1
    fi
else
    REBOOT_TO_FIRMWARE=0
    if ask_yes_no "Czy chcesz teraz zrestartować system? [T/N]: " \
                  "Do you want to restart the system now? [Y/N]: "; then
        DO_REBOOT=1
    fi
fi
exit 0