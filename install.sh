#!/bin/bash
# ========================================
#  KOMPLEKSOWY SKRYPT KONFIGURACYJNY Void
# ========================================

set -Eeuo pipefail
export PATH="/usr/sbin:/sbin:$PATH"

detect_system_lang() {
    local sys_lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
    if [[ "$sys_lang" == pl* ]]; then
        echo "pl"
    else
        echo "en"
    fi
}
SCRIPT_LANG="$(detect_system_lang)"

INFO='\033[0;34m'
SUCCESS='\033[0;32m'
WARN='\033[0;33m'
ERR='\033[0;31m'
NC='\033[0m'

TMP_LOG="$(mktemp /tmp/install-log.XXXXXX)"
LOG_FILE="$HOME/install_error_$(date +%Y%m%d_%H%M%S).log"

FAILED_PACKAGES=()
QUIET_WARNS=0
SUDO_READY=0
SUDO_KEEPALIVE_PID=""
DO_REBOOT=0
SUDOERS_TMP=""
TEMP_SUDOERS="/etc/sudoers.d/99-temp-installer"
LSFG_TMP=""
LIBVIRT_NET_XML=""
LIBVIRT_NET_BAK=""
LIBVIRT_NET_RESTORE=0
OMZ_INSTALLER=""

exec 3>&1
exec >>"$TMP_LOG" 2>&1

cleanup_on_exit() {
    local exit_code=$?
    trap '' INT TERM HUP
    trap - ERR
    set +e

    if [ -n "$SUDO_KEEPALIVE_PID" ]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null
        pkill -P "$SUDO_KEEPALIVE_PID" 2>/dev/null
    fi

    if [ "$SUDO_READY" = "1" ] && [ "$LIBVIRT_NET_RESTORE" = "1" ] && [ -s "$LIBVIRT_NET_BAK" ]; then
        sudo -n virsh net-define "$LIBVIRT_NET_BAK" &>/dev/null
        sudo -n virsh net-start default &>/dev/null
        sudo -n virsh net-autostart default &>/dev/null
    fi

    rm -f "$SUDOERS_TMP" "$LIBVIRT_NET_XML" "$LIBVIRT_NET_BAK" "$OMZ_INSTALLER"
    rm -rf "$LSFG_TMP"

    if [ "$exit_code" -ne 0 ] || [ "${#FAILED_PACKAGES[@]}" -gt 0 ] || [ "$QUIET_WARNS" -gt 0 ]; then
        cp -f "$TMP_LOG" "$LOG_FILE" 2>/dev/null
    else
        rm -f "$HOME"/install_error_*.log
    fi

    {
        printf '\033[?7h'
        if [ "$exit_code" -ne 0 ] || [ "${#FAILED_PACKAGES[@]}" -gt 0 ]; then
            echo -e "\n"
        fi
        if [ "$exit_code" -ne 0 ]; then
            if [[ "$SCRIPT_LANG" == "pl" ]]; then
                echo -e "${ERR}[X] Wystąpił błąd (kod: $exit_code). Szczegółowy log zapisano w: $LOG_FILE${NC}"
            else
                echo -e "${ERR}[X] An error occurred (code: $exit_code). Detailed log saved to: $LOG_FILE${NC}"
            fi
        fi
    } >&3 2>/dev/null

    rm -f "$TMP_LOG"

    local do_reboot=0
    if [ "$exit_code" -eq 0 ] && [ "$DO_REBOOT" = "1" ]; then
        do_reboot=1
    fi
    if [ "$SUDO_READY" = "1" ]; then
        sudo -n sh -c 'rm -f "$1"; if [ "$2" = 1 ]; then reboot; fi' _ "$TEMP_SUDOERS" "$do_reboot"
    fi
}
trap cleanup_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

_pick_msg() { [[ "$SCRIPT_LANG" == "pl" ]] && echo "$1" || echo "$2"; }
_log_write() { printf "\r\033[K" >&3 2>/dev/null || true; echo -e "$1" >&3 2>/dev/null || true; echo -e "$1"; cp -f "$TMP_LOG" "$LOG_FILE" 2>/dev/null || true; }
log_info()  { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${INFO}==> $m${NC}"; }
log_ok()    { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${SUCCESS}[OK] $m${NC}"; }
log_err()   { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${ERR}[X] ERROR: $m${NC}"; }
log_warn()  { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${WARN}[!] WARN: $m${NC}"; }
log_quiet() { local m; m="$(_pick_msg "$1" "$2")"; echo "[!] WARN: $m"; QUIET_WARNS=$(( QUIET_WARNS + 1 )); }

trap 'log_err "Błąd w linii $LINENO. Polecenie: $BASH_COMMAND" "Error at line $LINENO. Command: $BASH_COMMAND"' ERR

show_progress() {
    local step=$1
    local total=$2
    local msg=$3
    local percent=$(( step * 100 / total ))

    local cols
    cols=$(stty size </dev/tty 2>/dev/null || true)
    cols="${cols##* }"
    [[ "$cols" =~ ^[0-9]+$ ]] && (( cols > 0 )) || cols=80

    local bar_width=50
    local reserved=14
    if (( cols - reserved < bar_width )); then
        bar_width=$(( cols - reserved ))
        (( bar_width < 10 )) && bar_width=10
    fi

    local overhead=$(( bar_width + reserved ))
    local avail=$(( cols - overhead ))
    if (( avail < 5 )); then avail=5; fi
    if (( ${#msg} > avail )); then
        msg="${msg:0:$((avail - 3))}..."
    fi

    local filled=$(( percent * bar_width / 100 ))
    local empty=$(( bar_width - filled ))

    local bar_filled=""
    local bar_empty=""
    if [ $filled -gt 0 ]; then printf -v bar_filled '%*s' "$filled" ''; bar_filled="${bar_filled// /#}"; fi
    if [ $empty -gt 0 ]; then printf -v bar_empty '%*s' "$empty" ''; bar_empty="${bar_empty// /-}"; fi

    printf "\r\033[K[\033[1;32m%s\033[0;90m%s\033[0m] %3d%% | \033[1;36m%s\033[0m" "$bar_filled" "$bar_empty" "$percent" "$msg" >&3 2>/dev/null || true
}

if [[ "$SCRIPT_LANG" == "pl" ]]; then
    MSG_PHASE_1="[1/4] Przygotowywanie..."
    MSG_PHASE_2="[2/4] Instalacja..."
    MSG_PHASE_3="[3/4] Optymalizacja..."
    MSG_PHASE_4="[4/4] Finalizowanie..."
else
    MSG_PHASE_1="[1/4] Preparing..."
    MSG_PHASE_2="[2/4] Installing..."
    MSG_PHASE_3="[3/4] Optimizing..."
    MSG_PHASE_4="[4/4] Finalizing..."
fi

TOTAL_STEPS=12

if [[ "$EUID" -eq 0 ]]; then
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        echo -e "${ERR}[X] Nie uruchamiaj skryptu jako root. Uruchom jako zwykły użytkownik z sudo.${NC}" >&3 2>/dev/null || true
    else
        echo -e "${ERR}[X] Do not run this script as root. Run as a normal user with sudo.${NC}" >&3 2>/dev/null || true
    fi
    exit 1
fi

CURRENT_USER=$(whoami)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

printf '\033[?7h\n' >&3 2>/dev/null || true

if ! command -v sudo >/dev/null 2>&1 || ! command -v visudo >/dev/null 2>&1; then
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        echo -e "${ERR}[X] Brak sudo lub visudo – przerywam.${NC}" >&3 2>/dev/null || true
    else
        echo -e "${ERR}[X] sudo or visudo not found - aborting.${NC}" >&3 2>/dev/null || true
    fi
    exit 1
fi

sudo -v
SUDO_READY=1

(
    set +e
    trap - ERR
    while true; do
        sudo -n true
        sleep 60
        kill -0 "$$" 2>/dev/null || exit
    done
) &
SUDO_KEEPALIVE_PID=$!

SUDOERS_TMP="$(mktemp)"
echo "$CURRENT_USER ALL=(ALL) NOPASSWD: ALL" > "$SUDOERS_TMP"
if sudo visudo -cf "$SUDOERS_TMP" &>/dev/null; then
    sudo install -m 0440 -o root -g root "$SUDOERS_TMP" "$TEMP_SUDOERS"
else
    rm -f "$SUDOERS_TMP"
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        echo -e "${ERR}[X] Nieprawidłowa składnia pliku sudoers – przerywam.${NC}" >&3 2>/dev/null || true
    else
        echo -e "${ERR}[X] Invalid sudoers rule syntax - aborting.${NC}" >&3 2>/dev/null || true
    fi
    exit 1
fi
rm -f "$SUDOERS_TMP"

printf '\033[?7l' >&3 2>/dev/null || true

# =============================================================
#  ETAP 1/4: PRZYGOTOWYWANIE
# =============================================================
show_progress 0 $TOTAL_STEPS "$MSG_PHASE_1"

pkg_installed() {
    xbps-query "$1" &>/dev/null
}

retry_cmd() {
    local attempts="$1"; shift
    local delay=3
    local n=1
    until "$@"; do
        if (( n >= attempts )); then
            return 1
        fi
        sleep "$delay"
        delay=$(( delay * 2 ))
        n=$(( n + 1 ))
    done
}

install_xbps_pkgs() {
    local valid_pkgs=()
    local pkg
    for pkg in "$@"; do
        pkg_installed "$pkg" && continue
        if xbps-query -R "$pkg" &>/dev/null; then
            valid_pkgs+=("$pkg")
        else
            FAILED_PACKAGES+=("$pkg")
        fi
    done
    for pkg in "${valid_pkgs[@]}"; do
        retry_cmd 3 sudo xbps-install -y "$pkg" || FAILED_PACKAGES+=("$pkg")
    done
}

install_flatpak_apps() {
    local app
    for app in "$@"; do
        flatpak info "$app" &>/dev/null && continue
        retry_cmd 3 sudo flatpak install -y --noninteractive flathub "$app" || FAILED_PACKAGES+=("$app")
    done
}

enable_service() {
    if [ -d "/etc/sv/$1" ]; then
        sudo ln -sf "/etc/sv/$1" /var/service/
    else
        log_quiet "Pominięto usługę $1 (brak /etc/sv/$1)" "Skipped service $1 (/etc/sv/$1 not found)"
    fi
}

dconf_load() {
    dbus-run-session -- dconf load "$1" || true
}

sudo usermod -aG wheel,audio,video,input,bluetooth "$CURRENT_USER" 2>/dev/null || sudo usermod -aG wheel,audio,video,input "$CURRENT_USER"

retry_cmd 3 sudo xbps-install -Syu xbps || { log_err "Aktualizacja xbps nie powiodła się – przerywam." "xbps update failed - aborting."; exit 1; }
sudo xbps-install -Sy void-repo-nonfree void-repo-multilib void-repo-multilib-nonfree || log_quiet "Nie udało się dodać repozytoriów void-repo-*." "Failed to add void-repo-* repositories."
retry_cmd 3 sudo xbps-install -Syu || { log_err "Pełna aktualizacja systemu nie powiodła się – przerywam." "Full system update failed - aborting."; exit 1; }

install_xbps_pkgs pciutils curl xz tar

GPU_TYPE="unknown"
HYBRID_GPU=false
GPU_VENDORS=()
GPU_UNKNOWN_PKGS=(
    mesa mesa-32bit mesa-dri mesa-dri-32bit vulkan-loader vulkan-loader-32bit
    mesa-vaapi mesa-vaapi-32bit mesa-opencl
)
if command -v lspci &>/dev/null; then
    GPU_INFO=$(lspci | grep -i -E "vga|3d|display" || true)

    grep -qi "nvidia" <<< "$GPU_INFO"      && GPU_VENDORS+=("nvidia")
    grep -qi -E "\b(amd|ati)\b|advanced micro devices|radeon" <<< "$GPU_INFO" && GPU_VENDORS+=("amd")
    grep -qi "intel" <<< "$GPU_INFO"       && GPU_VENDORS+=("intel")

    TOTAL_KNOWN=${#GPU_VENDORS[@]}

    if [ -z "$GPU_INFO" ] || [ "$TOTAL_KNOWN" -eq 0 ]; then
        HYBRID_GPU=false
        install_xbps_pkgs "${GPU_UNKNOWN_PKGS[@]}"
    elif [ "$TOTAL_KNOWN" -ge 2 ]; then
        HYBRID_GPU=true
        GPU_TYPE="$(IFS=+; echo "${GPU_VENDORS[*]}")"
        echo "Wykryto hybrydowy układ graficzny (HYBRID_GPU=$HYBRID_GPU): $GPU_TYPE"
    else
        HYBRID_GPU=false
        GPU_TYPE="${GPU_VENDORS[0]}"
    fi
else
    install_xbps_pkgs "${GPU_UNKNOWN_PKGS[@]}"
fi

if [ -f "$SCRIPT_DIR/.update.sh" ]; then
    cp -af "$SCRIPT_DIR/.update.sh" ~/.update.sh
    chmod +x ~/.update.sh
fi

if [ -d "$SCRIPT_DIR/.local" ]; then
    mkdir -p ~/.local
    cp -afT "$SCRIPT_DIR/.local" ~/.local
fi

if [ -d "$SCRIPT_DIR/.config" ]; then
    mkdir -p ~/.config
    cp -afT "$SCRIPT_DIR/.config" ~/.config
fi

show_progress 1 $TOTAL_STEPS "$MSG_PHASE_1"

TO_REMOVE=(
    gnome-software cosmic-store discover parole
    konqueror plasma-browser-integration plasma-vault
    kontact kmail kontrast plasma-welcome
    kaddressbook kdepim-runtime akonadi akregator korganizer
    epiphany decibels rhythmbox showtime cosmic-player
    gnome-calendar gnome-clocks gnome-music gnome-user-docs
    gnome-contacts gnome-maps gnome-weather evolution
    evolution-ews evolution-data-server kwalletmanager
    elisa dragon transmission-gtk exaile mpv juk yelp
    totem pragha transmission-qt
)
PROTECTED_PKGS=(
    plasma-desktop plasma-workspace gnome-shell gnome-session gdm
    plasma-login-manager NetworkManager sudo cosmic-session
)
TO_REMOVE_RE="^($(IFS='|'; echo "${TO_REMOVE[*]}"))\$"
for meta in gnome gnome-apps gnome-core kde5 kde5-baseapps kde-plasma xfce4 mate cinnamon; do
    pkg_installed "$meta" || continue
    mapfile -t META_DEPS < <(
        xbps-query -x "$meta" 2>/dev/null \
        | sed -E 's/[<>=].*//' \
        | grep -Ev "$TO_REMOVE_RE" \
        | sort -u || true
    )
    for dep in "${META_DEPS[@]}"; do
        pkg_installed "$dep" && sudo xbps-pkgdb -m manual "$dep" || true
    done
    sudo xbps-remove -y "$meta" 2>/dev/null || true
done
for pkg in "${PROTECTED_PKGS[@]}"; do
    if pkg_installed "$pkg"; then
        sudo xbps-pkgdb -m manual "$pkg" || true
    fi
done

REMOVE_LIST=()
for pkg in "${TO_REMOVE[@]}"; do
    if pkg_installed "$pkg"; then
        REMOVE_LIST+=("$pkg")
    fi
done
if [ "${#REMOVE_LIST[@]}" -gt 0 ]; then
    if ! sudo xbps-remove -Ry "${REMOVE_LIST[@]}"; then
        REMOVE_PROGRESS=1
        while [ "$REMOVE_PROGRESS" -eq 1 ] && [ "${#REMOVE_LIST[@]}" -gt 0 ]; do
            REMOVE_PROGRESS=0
            REMOVE_LEFT=()
            for pkg in "${REMOVE_LIST[@]}"; do
                if sudo xbps-remove -Ry "$pkg"; then
                    REMOVE_PROGRESS=1
                else
                    REMOVE_LEFT+=("$pkg")
                fi
            done
            REMOVE_LIST=("${REMOVE_LEFT[@]}")
        done
        for pkg in "${REMOVE_LIST[@]}"; do
            log_quiet "Nie udało się usunąć pakietu: $pkg" "Could not remove package: $pkg"
        done
    fi
fi

ORPHAN_SIM="$(sudo xbps-remove -on 2>&1 || true)"
if grep -qwE "$(IFS='|'; echo "${PROTECTED_PKGS[*]}")" <<< "$ORPHAN_SIM"; then
    log_quiet "Pominięto usuwanie osieroconych pakietów (objęłoby pakiety pulpitu)." "Skipped orphan removal (it would affect desktop packages)."
else
    sudo xbps-remove -Ooy || log_quiet "Nie udało się usunąć osieroconych pakietów." "Orphan package removal failed."
fi

if pkg_installed plasma-desktop || pkg_installed plasma-workspace; then
    mkdir -p ~/.config
    cat > ~/.config/kwalletrc << 'KWALLET_EOF'
[Wallet]
Close When Idle=false
Close on Screensaver=false
Default Wallet=kdewallet
Enabled=false
First Use=false
Idle Timeout=10
Launch Manager=false
Leave Manager Open=false
Leave Open=true
Prompt on Open=false
Use One Wallet=true

[org.freedesktop.secrets]
apiEnabled=false
KWALLET_EOF
fi

rm -rf ~/.local/share/akonadi ~/.local/share/kmail2 ~/.local/share/local-mail ~/.local/share/contacts ~/.local/share/korganizer ~/.local/share/akregator ~/.local/share/kontact ~/.local/share/konqueror
rm -rf ~/.config/akonadi* ~/.config/kmail* ~/.config/kontact* ~/.config/korganizer* ~/.config/kaddressbook* ~/.config/akregator* ~/.config/emailidentities ~/.config/mailtransports
rm -rf ~/.cache/akonadi* ~/.cache/kmail* ~/.cache/kontact* ~/.cache/korganizer* ~/.cache/kaddressbook* ~/.cache/akregator* ~/.cache/konqueror*
rm -rf ~/.local/share/{gnome-software,epiphany,decibels,rhythmbox,showtime,parole,evolution,gnome-calendar,gnome-clocks,gnome-music,gnome-user-docs,gnome-contacts,gnome-maps,gnome-weather,yelp,dragonplayer,elisa,cosmic-store,cosmic-player,pragha,transmission,totem,exaile,mpv,juk}
rm -rf ~/.config/{gnome-software,epiphany,decibels,rhythmbox,showtime,parole,evolution,gnome-calendar,gnome-clocks,gnome-music,gnome-user-docs,gnome-contacts,gnome-maps,gnome-weather,yelp,dragonplayer,elisa,cosmic-store,cosmic-player,pragha,transmission,totem,exaile,mpv,juk}
rm -rf ~/.cache/{gnome-software,epiphany,decibels,rhythmbox,showtime,parole,evolution,gnome-calendar,gnome-clocks,gnome-music,gnome-user-docs,gnome-contacts,gnome-maps,gnome-weather,yelp,dragonplayer,elisa,cosmic-store,cosmic-player,pragha,transmission,totem,exaile,mpv,juk}
command -v dconf &>/dev/null && dbus-run-session -- dconf reset -f /org/gnome/evolution/ || true

show_progress 2 $TOTAL_STEPS "$MSG_PHASE_1"

sudo mkdir -p /etc/NetworkManager/conf.d
echo -e "[main]\ndns=default\nrc-manager=symlink" | sudo tee /etc/NetworkManager/conf.d/dns.conf > /dev/null
echo -e "[global-dns]\n\n[global-dns-domain-*]\nservers=1.1.1.2,1.0.0.2,2606:4700:4700::1112,2606:4700:4700::1002" | sudo tee /etc/NetworkManager/conf.d/global-dns.conf > /dev/null

show_progress 3 $TOTAL_STEPS "$MSG_PHASE_1"

# =============================================================
#  ETAP 2/4: INSTALACJA
# =============================================================
show_progress 4 $TOTAL_STEPS "$MSG_PHASE_2"

show_progress 5 $TOTAL_STEPS "$MSG_PHASE_2"

SYSTEM_PKGS=(
    elogind dbus polkit sudo chrony acpid NetworkManager nano partitionmanager
    bluez pipewire wireplumber alsa-utils alsa-pipewire libspa-bluetooth pulseaudio-utils pavucontrol
    dejavu-fonts-ttf liberation-fonts-ttf noto-fonts-ttf noto-fonts-emoji
    curl wget git xtools base-devel elfutils-devel xdg-utils xdg-user-dirs flatpak
    zsh zsh-syntax-highlighting zsh-autosuggestions fastfetch xhost
    virt-manager libvirt qemu dnsmasq edk2-ovmf dconf vim
    ufw geoclue2 snooze fuse octoxbps winetricks bleachbit gstreamer1
    wine gamemode gamescope MangoHud timeshift os-prober
    ntfs-3g btrfs-progs fwupd rsync mc unrar 7zip
    android-tools inxi zenity cdemu-client cdemu-daemon plymouth zramen
    qt6-base qt6-declarative
)

PKGS_32BIT=(
    libgcc-32bit gstreamer1-32bit libgamemode-32bit MangoHud-32bit
    alsa-plugins-32bit libXrandr-32bit alsa-pipewire-32bit libpulseaudio-32bit
    pipewire-32bit libXrender-32bit
)

PKGS_CODECS=(
    ffmpeg x264 gst-libav gst-plugins-good1 gst-plugins-bad1 gst-plugins-ugly1
)

for vendor in "${GPU_VENDORS[@]}"; do
    case "$vendor" in
        "nvidia")
            if xbps-query -R nvidia-open &>/dev/null; then
                SYSTEM_PKGS+=(nvidia-open)
            else
                SYSTEM_PKGS+=(nvidia)
            fi
            SYSTEM_PKGS+=(nvidia-libs-32bit nvidia-opencl mesa-dri vulkan-loader vulkan-loader-32bit)
            ;;
        "amd")    SYSTEM_PKGS+=(mesa mesa-32bit mesa-dri mesa-dri-32bit mesa-vulkan-radeon mesa-vulkan-radeon-32bit mesa-vaapi mesa-vaapi-32bit mesa-opencl vulkan-loader vulkan-loader-32bit) ;;
        "intel")  SYSTEM_PKGS+=(mesa mesa-32bit mesa-dri mesa-dri-32bit mesa-vulkan-intel mesa-vulkan-intel-32bit intel-media-driver mesa-vaapi mesa-vaapi-32bit mesa-opencl vulkan-loader vulkan-loader-32bit) ;;
    esac
done

KERNEL_HEADER_PKGS=()
for kpkg in linux linux-lts linux-mainline; do
    if pkg_installed "$kpkg" && xbps-query -R "${kpkg}-headers" &>/dev/null; then
        KERNEL_HEADER_PKGS+=("${kpkg}-headers")
    fi
done
RUNNING_KERNEL_HEADERS="linux$(uname -r | awk -F. '{print $1"."$2}')-headers"
if xbps-query -R "$RUNNING_KERNEL_HEADERS" &>/dev/null; then
    KERNEL_HEADER_PKGS+=("$RUNNING_KERNEL_HEADERS")
fi
if [ "${#KERNEL_HEADER_PKGS[@]}" -eq 0 ]; then
    KERNEL_HEADER_PKGS+=(linux-headers)
fi
SYSTEM_PKGS+=("${KERNEL_HEADER_PKGS[@]}")

if [ "${#SYSTEM_PKGS[@]}" -gt 0 ]; then
    readarray -t SYSTEM_PKGS < <(printf '%s\n' "${SYSTEM_PKGS[@]}" | awk '!seen[$0]++')
fi

install_xbps_pkgs "${SYSTEM_PKGS[@]}"
install_xbps_pkgs "${PKGS_32BIT[@]}"
install_xbps_pkgs "${PKGS_CODECS[@]}"

sudo depmod -a &>/dev/null || true

sudo mkdir -p /etc/pipewire/pipewire.conf.d /etc/alsa/conf.d
sudo ln -sf /usr/share/examples/wireplumber/10-wireplumber.conf /etc/pipewire/pipewire.conf.d/10-wireplumber.conf
sudo ln -sf /usr/share/examples/pipewire/20-pipewire-pulse.conf /etc/pipewire/pipewire.conf.d/20-pipewire-pulse.conf
sudo ln -sf /usr/share/alsa/alsa.conf.d/50-pipewire.conf /etc/alsa/conf.d/50-pipewire.conf
sudo ln -sf /usr/share/alsa/alsa.conf.d/99-pipewire-default.conf /etc/alsa/conf.d/99-pipewire-default.conf

# Autostart PipeWire (Void/runit nie ma usług użytkownika). Konfiguracje 10-wireplumber
# i 20-pipewire-pulse powyżej sprawiają, że sam pipewire uruchamia wireplumber i pipewire-pulse.
sudo mkdir -p /etc/xdg/autostart
if [ -f /usr/share/applications/pipewire.desktop ]; then
    sudo ln -sf /usr/share/applications/pipewire.desktop /etc/xdg/autostart/pipewire.desktop
else
    sudo tee /etc/xdg/autostart/pipewire.desktop > /dev/null << 'PW_EOF'
[Desktop Entry]
Type=Application
Name=PipeWire
Exec=pipewire
X-KDE-autostart-phase=1
NoDisplay=true
PW_EOF
fi

mkdir -p "$HOME/.config/autostart"
for f in /etc/xdg/autostart/gcdemu.desktop /etc/xdg/autostart/cdemu.desktop /usr/share/applications/gcdemu.desktop; do
    if [[ -f "$f" ]]; then
        cp -f "$f" "$HOME/.config/autostart/$(basename "$f")"
        if grep -q '^Hidden=' "$HOME/.config/autostart/$(basename "$f")"; then
            sed -i 's/^Hidden=.*/Hidden=true/' "$HOME/.config/autostart/$(basename "$f")" || true
        else
            echo "Hidden=true" >> "$HOME/.config/autostart/$(basename "$f")"
        fi
    fi
done
pkill -f gcdemu 2>/dev/null || true

setup_cdemu_context_menu() {
    local bin_dir="$HOME/.local/bin"
    local helper="$bin_dir/cdemu-helper.sh"
    local mime_type="application/x-cdemu-image"
    local ext_list_noiso="bin cue nrg mds mdf ccd cdi b6t b5t isz img"
    local mime_type_iso="application/x-cd-image"
    local ext_list_iso="iso"
    local ext_list="${ext_list_iso} ${ext_list_noiso}"
    local ext_glob_semi=""
    local e
    for e in $ext_list; do ext_glob_semi="${ext_glob_semi}*.${e};"; done

    mkdir -p "$bin_dir" "$HOME/.local/share/mime/packages"

    cat > "$HOME/.local/share/mime/packages/cdemu-images.xml" << XMLEOF
<?xml version="1.0" encoding="UTF-8"?>
<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">
  <mime-type type="${mime_type}">
    <comment>CD/DVD disc image (CDEmu)</comment>
    <comment xml:lang="pl">Obraz płyty CD/DVD (CDEmu)</comment>
$(for e in $ext_list_noiso; do echo "    <glob pattern=\"*.${e}\" weight=\"100\"/>"; done)
  </mime-type>
</mime-info>
XMLEOF

    if command -v update-mime-database >/dev/null 2>&1; then
        update-mime-database "$HOME/.local/share/mime" >/dev/null 2>&1 || true
    fi

    cat > "$helper" << 'HELPEREOF'
#!/bin/bash

set -uo pipefail

sys_lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
if [[ "$sys_lang" == pl* ]]; then
    HELPER_LANG="pl"
else
    HELPER_LANG="en"
fi

msg() { [[ "$HELPER_LANG" == "pl" ]] && echo "$1" || echo "$2"; }

ACTION="${1:-}"
shift || true

notify() {
    if have_notify=$(command -v notify-send 2>/dev/null); then
        "$have_notify" -i media-optical "CDEmu" "$1"
    else
        echo "$1"
    fi
}

if ! command -v cdemu >/dev/null 2>&1; then
    notify "$(msg "Nie znaleziono polecenia 'cdemu'. Zainstaluj cdemu-daemon i cdemu-client." "Command 'cdemu' not found. Please install cdemu-daemon and cdemu-client.")"
    exit 1
fi

if [ "$#" -eq 0 ]; then
    msg "Nie podano pliku obrazu." "No image file specified." >&2
    exit 1
fi

case "$ACTION" in
    mount)
        for IMAGE in "$@"; do
            DEV=$(cdemu status 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2=="False" {print $1; exit}')
            if [ -z "$DEV" ]; then
                notify "$(msg "Brak wolnych napędów CDEmu. Dodaj napęd: cdemu add-device" "No free CDEmu devices available. Add a device: cdemu add-device")"
                exit 1
            fi
            if cdemu load "$DEV" "$IMAGE"; then
                notify "$(msg "Zamontowano: $(basename "$IMAGE") (napęd $DEV)" "Mounted: $(basename "$IMAGE") (device $DEV)")"
            else
                notify "$(msg "Błąd montowania: $(basename "$IMAGE")" "Failed to mount: $(basename "$IMAGE")")"
            fi
        done
        ;;
    unmount)
        for IMAGE in "$@"; do
            BASE=$(basename "$IMAGE")
            DEV=$(cdemu status 2>/dev/null | awk -v b="$BASE" '$1 ~ /^[0-9]+$/ && $2=="True" && index($0,b) {print $1; exit}')
            if [ -z "$DEV" ]; then
                DEV=$(cdemu status 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2=="True" {print $1}')
                DEV=$(echo "$DEV" | head -n1)
            fi
            if [ -z "$DEV" ]; then
                notify "$(msg "Nie znaleziono zamontowanego obrazu: $BASE" "No mounted image found: $BASE")"
                continue
            fi
            if cdemu unload "$DEV"; then
                notify "$(msg "Odmontowano: $BASE (napęd $DEV)" "Unmounted: $BASE (device $DEV)")"
            else
                notify "$(msg "Błąd odmontowania: $BASE" "Failed to unmount: $BASE")"
            fi
        done
        ;;
    *)
        msg "Użycie: $0 {mount|unmount} plik_obrazu [plik_obrazu ...]" "Usage: $0 {mount|unmount} image_file [image_file ...]" >&2
        exit 1
        ;;
esac
HELPEREOF
    chmod +x "$helper"

    local native_integration=false

    if command -v dolphin >/dev/null 2>&1; then
        local kde_dir="$HOME/.local/share/kio/servicemenus"
        mkdir -p "$kde_dir"
        cat > "$kde_dir/cdemu.desktop" << KDEEOF
[Desktop Entry]
Type=Service
X-KDE-ServiceTypes=KonqPopupMenu/Plugin,FileManager/ServiceMenu
MimeType=${mime_type};
Actions=cdemuMount;cdemuUnmount;
X-KDE-Priority=TopLevel
X-KDE-Submenu=CDEmu

[Desktop Action cdemuMount]
Name=Mount image in CDEmu
Name[pl]=Zamontuj obraz w CDEmu
Icon=media-optical
Exec=${helper} mount %F

[Desktop Action cdemuUnmount]
Name=Unmount image from CDEmu
Name[pl]=Odmontuj obraz z CDEmu
Icon=media-eject
Exec=${helper} unmount %F
KDEEOF
        chmod +x "$kde_dir/cdemu.desktop"
        native_integration=true
    fi

    if command -v thunar >/dev/null 2>&1; then
        local uca="$HOME/.config/Thunar/uca.xml"
        local thunar_mount_name
        local thunar_unmount_name
        thunar_mount_name="$(_pick_msg "Zamontuj obraz w CDEmu" "Mount image in CDEmu")"
        thunar_unmount_name="$(_pick_msg "Odmontuj obraz z CDEmu" "Unmount image from CDEmu")"
        mkdir -p "$HOME/.config/Thunar"
        if [ ! -f "$uca" ]; then
            cat > "$uca" << 'UCABASEEOF'
<?xml version="1.0" encoding="UTF-8"?>
<actions>
</actions>
UCABASEEOF
        fi
        if ! grep -q "cdemu-helper.sh" "$uca" 2>/dev/null; then
            awk -v h="$helper" -v p="$ext_glob_semi" -v mn="$thunar_mount_name" -v un="$thunar_unmount_name" '
            /<\/actions>/ && !done {
                print "  <action>"
                print "    <icon>media-optical</icon>"
                print "    <name>" mn "</name>"
                print "    <unique-id>cdemu-mount-1</unique-id>"
                print "    <command>" h " mount %F</command>"
                print "    <patterns>" p "</patterns>"
                print "    <startup-notify/>"
                print "    <directories/>"
                print "    <audio-files/>"
                print "    <image-files/>"
                print "    <other-files/>"
                print "    <text-files/>"
                print "    <video-files/>"
                print "  </action>"
                print "  <action>"
                print "    <icon>media-eject</icon>"
                print "    <name>" un "</name>"
                print "    <unique-id>cdemu-unmount-1</unique-id>"
                print "    <command>" h " unmount %F</command>"
                print "    <patterns>" p "</patterns>"
                print "    <startup-notify/>"
                print "    <directories/>"
                print "    <audio-files/>"
                print "    <image-files/>"
                print "    <other-files/>"
                print "    <text-files/>"
                print "    <video-files/>"
                print "  </action>"
                done=1
            }
            { print }
            ' "$uca" > "${uca}.tmp" && mv -f "${uca}.tmp" "$uca" || rm -f "${uca}.tmp"
        fi
        native_integration=true
    fi

    if command -v nemo >/dev/null 2>&1; then
        local nemo_dir="$HOME/.local/share/nemo/actions"
        local nemo_ext="${ext_list// /;};"
        mkdir -p "$nemo_dir"
        cat > "$nemo_dir/cdemu-mount.nemo_action" << NEMOEOF
[Nemo Action]
Name=Mount image in CDEmu
Name[pl]=Zamontuj obraz w CDEmu
Comment=Mount selected disc image in a CDEmu virtual drive
Comment[pl]=Montuje wybrany obraz płyty w wirtualnym napędzie CDEmu
Exec=${helper} mount %F
Icon-Name=media-optical
Selection=NotNone
Extensions=${nemo_ext}
NEMOEOF
        cat > "$nemo_dir/cdemu-unmount.nemo_action" << NEMOEOF2
[Nemo Action]
Name=Unmount image from CDEmu
Name[pl]=Odmontuj obraz z CDEmu
Comment=Unmount selected disc image from CDEmu
Comment[pl]=Odmontowuje wybrany obraz płyty z CDEmu
Exec=${helper} unmount %F
Icon-Name=media-eject
Selection=NotNone
Extensions=${nemo_ext}
NEMOEOF2
        chmod +x "$nemo_dir/cdemu-mount.nemo_action" "$nemo_dir/cdemu-unmount.nemo_action"
        native_integration=true
    fi

    if command -v pcmanfm-qt >/dev/null 2>&1; then
        local lxqt_dir="$HOME/.local/share/file-manager/actions"
        mkdir -p "$lxqt_dir"
        cat > "$lxqt_dir/cdemu-mount.desktop" << LXQTEOF
[Desktop Entry]
Type=Action
Name=Mount image in CDEmu
Name[pl]=Zamontuj obraz w CDEmu
Icon=media-optical
Profiles=cdemuMountProfile;

[X-Action-Profile cdemuMountProfile]
MimeTypes=${mime_type};${mime_type_iso};
Exec=${helper} mount %F
LXQTEOF
        cat > "$lxqt_dir/cdemu-unmount.desktop" << LXQTEOF2
[Desktop Entry]
Type=Action
Name=Unmount image from CDEmu
Name[pl]=Odmontuj obraz z CDEmu
Icon=media-eject
Profiles=cdemuUnmountProfile;

[X-Action-Profile cdemuUnmountProfile]
MimeTypes=${mime_type};${mime_type_iso};
Exec=${helper} unmount %F
LXQTEOF2
        chmod +x "$lxqt_dir/cdemu-mount.desktop" "$lxqt_dir/cdemu-unmount.desktop"
        native_integration=true
    fi

    local app_dir="$HOME/.local/share/applications"
    if [ "$native_integration" = false ]; then
        mkdir -p "$app_dir"
        cat > "$app_dir/cdemu-mount.desktop" << APPEOF
[Desktop Entry]
Type=Application
Name=CDEmu — Mount image
Name[pl]=CDEmu — zamontuj obraz
Comment=Mount disc image in a CDEmu virtual drive
Comment[pl]=Montuje obraz płyty w wirtualnym napędzie CDEmu
Icon=media-optical
Exec=${helper} mount %F
Terminal=false
NoDisplay=true
MimeType=${mime_type};${mime_type_iso};
Categories=Utility;
APPEOF
        cat > "$app_dir/cdemu-unmount.desktop" << APPEOF2
[Desktop Entry]
Type=Application
Name=CDEmu — Unmount image
Name[pl]=CDEmu — odmontuj obraz
Comment=Unmount disc image from CDEmu
Comment[pl]=Odmontowuje obraz płyty z CDEmu
Icon=media-eject
Exec=${helper} unmount %F
Terminal=false
NoDisplay=true
MimeType=${mime_type};${mime_type_iso};
Categories=Utility;
APPEOF2
        chmod +x "$app_dir/cdemu-mount.desktop" "$app_dir/cdemu-unmount.desktop"
        if command -v update-desktop-database >/dev/null 2>&1; then
            update-desktop-database "$app_dir" >/dev/null 2>&1 || true
        fi
    else
        if [ -f "$app_dir/cdemu-mount.desktop" ] || [ -f "$app_dir/cdemu-unmount.desktop" ]; then
            rm -f "$app_dir/cdemu-mount.desktop" "$app_dir/cdemu-unmount.desktop"
            if command -v update-desktop-database >/dev/null 2>&1; then
                update-desktop-database "$app_dir" >/dev/null 2>&1 || true
            fi
        fi
    fi
}
setup_cdemu_context_menu

show_progress 6 $TOTAL_STEPS "$MSG_PHASE_2"

if command -v flatpak &>/dev/null; then
    retry_cmd 3 sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || true
    sudo flatpak config --system --set extra-languages pl || true
    sudo flatpak update --appstream || true

    install_flatpak_apps \
        org.mozilla.firefox \
        org.kde.ghostwriter \
        org.videolan.VLC \
        org.audacityteam.Audacity \
        org.mixxx.Mixxx \
        org.kde.kdenlive \
        fr.handbrake.ghb \
        com.discordapp.Discord \
        org.telegram.desktop \
        org.qbittorrent.qBittorrent \
        org.libreoffice.LibreOffice \
        org.kde.krita \
        org.gimp.GIMP \
        com.brave.Browser \
        com.google.Chrome \
        com.github.tchx84.Flatseal \
        it.mijorus.gearlever \
        io.github.Faugus.faugus-launcher \
        org.atheme.audacious \
        org.soundconverter.SoundConverter \
        ai.opencode.opencode \
        org.freedesktop.Platform.VulkanLayer.lsfgvk//24.08 \
        org.freedesktop.Platform.VulkanLayer.lsfgvk//25.08

    LSFG_APPS=(io.github.Faugus.faugus-launcher)
    mkdir -p "$HOME/.config/lsfg-vk"
    for appid in "${LSFG_APPS[@]}"; do
        flatpak override --user --filesystem="$HOME/.config/lsfg-vk:rw" "$appid" || true
        flatpak override --user --filesystem="$HOME/.local/share/Steam/steamapps/common:ro" "$appid" || true
        flatpak override --user --env=LSFGVK_CONFIG="$HOME/.config/lsfg-vk/conf.toml" "$appid" || true
    done
fi

show_progress 7 $TOTAL_STEPS "$MSG_PHASE_2"

LSFG_TMP="$(mktemp -d)"
LSFG_UA="Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0"
LSFG_BASE="https://builds.lsfg-vk.dev"
LSFG_INSTALLED=0
LSFG_URLS=()

if LSFG_HTML="$(curl -fsSL --retry 3 --retry-delay 2 -A "$LSFG_UA" -e "$LSFG_BASE/" "$LSFG_BASE/" 2>/dev/null)"; then
    mapfile -t LSFG_CANDIDATES < <(
        {
            { grep -oiE '(href|src)=["'\''][^"'\'']*lsfg-vk-[0-9]+(\.[0-9]+)*(-[A-Za-z0-9._-]+)?\.tar\.xz["'\'']' <<< "$LSFG_HTML" | sed -E 's/^(href|src)=["'\'']//I; s/["'\'']$//'; } || true
            grep -oiE '(https?://[^"'\'' <>[:space:]]+/)?lsfg-vk-[0-9]+(\.[0-9]+)*(-[A-Za-z0-9._-]+)?\.tar\.xz' <<< "$LSFG_HTML" || true
        } | awk 'NF && !seen[$0]++' | sort -rV || true
    )
    for c in "${LSFG_CANDIDATES[@]}"; do
        [[ -z "$c" ]] && continue
        case "$c" in
            http*://*) u="$c" ;;
            //*)       u="https:$c" ;;
            /*)        u="$LSFG_BASE$c" ;;
            *)         u="$LSFG_BASE/${c#./}" ;;
        esac
        LSFG_URLS+=("$u")
    done
fi

for LSFG_URL in "${LSFG_URLS[@]}"; do
    rm -f "$LSFG_TMP/lsfg-vk.tar.xz"
    if curl -fsSL --retry 3 --retry-delay 2 -A "$LSFG_UA" -e "$LSFG_BASE/" -o "$LSFG_TMP/lsfg-vk.tar.xz" "$LSFG_URL" 2>/dev/null; then
        if LSFG_TAR_LIST="$(tar -tf "$LSFG_TMP/lsfg-vk.tar.xz" 2>/dev/null)"; then
            if grep -qE '(^|/)bin/lsfg-vk-(ui|cli)$' <<< "$LSFG_TAR_LIST"; then
                BIN_LINE="$(grep -m1 -E '(^|/)bin/lsfg-vk-(ui|cli)$' <<< "$LSFG_TAR_LIST")"
                PREFIX="${BIN_LINE%bin/lsfg-vk-*}"
                PREFIX="${PREFIX#./}"
                STRIP=0
                if [[ -n "$PREFIX" ]]; then
                    STRIP="$(awk -F'/' '{print NF-1}' <<< "$PREFIX")"
                fi
                mkdir -p "$HOME/.local"
                if tar -xf "$LSFG_TMP/lsfg-vk.tar.xz" --strip-components="$STRIP" -C "$HOME/.local" 2>/dev/null; then
                    if [[ -x "$HOME/.local/bin/lsfg-vk-ui" || -x "$HOME/.local/bin/lsfg-vk-cli" ]]; then
                        LSFG_INSTALLED=1
                        break
                    fi
                fi
            fi
        fi
    fi
done

if [[ "$LSFG_INSTALLED" -eq 0 ]]; then
    FAILED_PACKAGES+=("lsfg-vk")
else
    for LSFG_BIN in lsfg-vk-ui lsfg-vk-cli; do
        if [[ -x "$HOME/.local/bin/$LSFG_BIN" ]]; then
            sudo ln -sf "$HOME/.local/bin/$LSFG_BIN" "/usr/local/bin/$LSFG_BIN" || true
        fi
    done
    mkdir -p "$HOME/.local/share/applications"
    for LSFG_DESKTOP in "$HOME"/.local/share/applications/*lsfg*.desktop; do
        [[ -f "$LSFG_DESKTOP" ]] || continue
        sed -i -E "s|^Exec=\"?lsfg-vk-ui|Exec=$HOME/.local/bin/lsfg-vk-ui|; /^TryExec=/d" "$LSFG_DESKTOP" || true
    done
    update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
    kbuildsycoca6 2>/dev/null || true
fi
rm -rf "$LSFG_TMP"

show_progress 8 $TOTAL_STEPS "$MSG_PHASE_2"

# =============================================================
#  ETAP 3/4: OPTYMALIZACJA
# =============================================================
show_progress 9 $TOTAL_STEPS "$MSG_PHASE_3"

sudo mkdir -p /etc/sysctl.d
echo "kernel.printk = 0 0 0 0" | sudo tee /etc/sysctl.d/20-quiet-printk.conf > /dev/null

CMDLINE="quiet splash loglevel=0 rd.udev.log_level=0 udev.log_level=0 vt.global_cursor_default=0 mitigations=off split_lock_detect=off"
if [[ "$GPU_TYPE" == *nvidia* ]]; then
    CMDLINE="$CMDLINE nvidia_drm.modeset=1"
fi

if [ -f /etc/default/grub ]; then
    CUR_CMDLINE=""
    if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
        CUR_CMDLINE="$(awk -F= '/^GRUB_CMDLINE_LINUX_DEFAULT=/{v=substr($0, index($0,"=")+1); gsub(/^["\047]|["\047]$/, "", v); last=v} END{print last}' /etc/default/grub 2>/dev/null || true)"
    fi
    NEW_CMDLINE="$CUR_CMDLINE"
    for arg in $CMDLINE; do
        KEPT_CMDLINE=""
        for word in $NEW_CMDLINE; do
            if [ "${word%%=*}" != "${arg%%=*}" ]; then
                KEPT_CMDLINE="${KEPT_CMDLINE:+$KEPT_CMDLINE }$word"
            fi
        done
        NEW_CMDLINE="${KEPT_CMDLINE:+$KEPT_CMDLINE }$arg"
    done

    if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
        sudo sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"$NEW_CMDLINE\"|" /etc/default/grub || true
    else
        echo "GRUB_CMDLINE_LINUX_DEFAULT=\"$NEW_CMDLINE\"" | sudo tee -a /etc/default/grub > /dev/null
    fi

    for kv in "GRUB_TIMEOUT=0" "GRUB_TIMEOUT_STYLE=hidden" "GRUB_GFXPAYLOAD_LINUX=keep" "GRUB_DISABLE_OS_PROBER=false"; do
        key="${kv%%=*}"
        if grep -qE "^#?${key}=" /etc/default/grub; then
            sudo sed -i -E "s|^#?${key}=.*|${kv}|" /etc/default/grub || true
        else
            echo "$kv" | sudo tee -a /etc/default/grub > /dev/null
        fi
    done
    for f in /etc/grub.d/10_linux /etc/grub.d/20_linux_xen; do
        [ -f "$f" ] && sudo sed -i '/echo.*\$message.*grub_quote/d' "$f" || true
    done
    if command -v grub-mkconfig &>/dev/null; then
        sudo grub-mkconfig -o /boot/grub/grub.cfg 2>/dev/null || true
    fi
else
    _pick_msg "Brak /etc/default/grub – pominięto argumenty jądra: $CMDLINE" "No /etc/default/grub - skipped kernel arguments: $CMDLINE"
fi

show_progress 10 $TOTAL_STEPS "$MSG_PHASE_3"

DRACUT_DRIVERS=""
for vendor in "${GPU_VENDORS[@]}"; do
    case "$vendor" in
        nvidia) DRACUT_DRIVERS+=" nvidia nvidia_modeset nvidia_uvm nvidia_drm" ;;
        amd)    DRACUT_DRIVERS+=" amdgpu" ;;
        intel)  DRACUT_DRIVERS+=" i915" ;;
    esac
done
sudo mkdir -p /etc/dracut.conf.d
if [ -n "$DRACUT_DRIVERS" ]; then
    echo "add_drivers+=\"$DRACUT_DRIVERS \"" | sudo tee /etc/dracut.conf.d/gpu.conf > /dev/null
fi
echo 'add_dracutmodules+=" plymouth "' | sudo tee /etc/dracut.conf.d/plymouth.conf > /dev/null
sudo plymouth-set-default-theme bgrt 2>/dev/null || true
sudo dracut --regenerate-all --force || true

show_progress 11 $TOTAL_STEPS "$MSG_PHASE_3"

enable_service dbus
enable_service elogind
enable_service bluetoothd
enable_service chronyd
enable_service acpid

if [ -d /etc/sv/zramen ]; then
    printf "export ZRAM_COMP_ALGORITHM='zstd'\nexport ZRAM_SIZE=50\nexport ZRAM_PRIORITY=32767\n" | sudo tee /etc/sv/zramen/conf > /dev/null
    sudo mkdir -p /etc/sysctl.d
    printf "vm.swappiness=180\nvm.page-cluster=0\n" | sudo tee /etc/sysctl.d/99-zram.conf > /dev/null
    grep -q '^exec >/dev/null 2>&1' /etc/sv/zramen/run || sudo sed -i '1a exec >/dev/null 2>\&1' /etc/sv/zramen/run || true
    sudo ln -sf /etc/sv/zramen /var/service/
fi

sudo mkdir -p /etc/cron.weekly
printf '#!/bin/sh\nfstrim -Av >/dev/null 2>&1\n' | sudo tee /etc/cron.weekly/fstrim > /dev/null
sudo chmod 755 /etc/cron.weekly/fstrim
enable_service snooze-weekly

sudo mkdir -p /etc/modprobe.d
echo "options btusb enable_autosuspend=0" | sudo tee /etc/modprobe.d/btusb.conf > /dev/null

sudo mkdir -p /etc/modules-load.d
echo "fuse" | sudo tee /etc/modules-load.d/fuse.conf > /dev/null
sudo modprobe fuse || true

enable_service libvirtd
enable_service virtlogd
enable_service virtlockd

for _ in $(seq 1 30); do
    sudo virsh list &>/dev/null && break
    sleep 1
done

LIBVIRT_NET="192.168.122.0/24"
if ip -4 -o addr show 2>/dev/null | awk '$2 != "virbr0" && $4 ~ /^192\.168\.122\./ {found=1} END {exit !found}'; then
    LIBVIRT_NET="192.168.150.0/24"
fi

if ! sudo virsh net-info default &>/dev/null; then
    sudo virsh net-define /usr/share/libvirt/networks/default.xml || true
fi

if [[ "$LIBVIRT_NET" == "192.168.150.0/24" ]]; then
    LIBVIRT_NET_XML="$(mktemp)"
    LIBVIRT_NET_BAK="$(mktemp)"
    if sudo virsh net-dumpxml default --inactive 2>/dev/null > "$LIBVIRT_NET_XML" && grep -q '192\.168\.122\.' "$LIBVIRT_NET_XML"; then
        cp -f "$LIBVIRT_NET_XML" "$LIBVIRT_NET_BAK"
        sed -i 's/192\.168\.122\./192.168.150./g' "$LIBVIRT_NET_XML" || true
        LIBVIRT_NET_RESTORE=1
        sudo virsh net-destroy default 2>/dev/null || true
        sudo virsh net-undefine default 2>/dev/null || true
        if ! sudo virsh net-define "$LIBVIRT_NET_XML"; then
            sudo virsh net-define "$LIBVIRT_NET_BAK" || true
        fi
        LIBVIRT_NET_RESTORE=0
    fi
    rm -f "$LIBVIRT_NET_XML" "$LIBVIRT_NET_BAK"
fi

sudo virsh net-start default 2>/dev/null || true
sudo virsh net-autostart default 2>/dev/null || true

if command -v ufw &>/dev/null; then
    [[ -f /etc/default/ufw ]] && sudo sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw || true
    UFW_STATUS="$(sudo ufw status 2>/dev/null || true)"
    UFW_WAS_ACTIVE=0
    if grep -q '^Status: active' <<< "$UFW_STATUS"; then
        UFW_WAS_ACTIVE=1
    fi
    if [ "$UFW_WAS_ACTIVE" -eq 0 ]; then
        sudo ufw default deny incoming || true
        sudo ufw default allow outgoing || true
    fi
    sudo ufw allow in  on virbr0 || true
    sudo ufw allow out on virbr0 || true
    sudo ufw allow from "$LIBVIRT_NET" || true
    if pkg_installed openssh || [[ -x /usr/bin/sshd ]] || [[ -x /usr/sbin/sshd ]] || [[ -e /var/service/sshd ]]; then
        SSHD_CFG="$(sudo sshd -T 2>/dev/null || true)"
        SSH_PORT="$(awk '$1 == "port" {print $2; exit}' <<< "$SSHD_CFG")"
        [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || SSH_PORT=22
        sudo ufw allow "$SSH_PORT/tcp" || true
    fi
    if [ "$UFW_WAS_ACTIVE" -eq 1 ]; then
        sudo ufw reload || true
    else
        sudo ufw --force enable || true
    fi
    enable_service ufw
fi

if command -v dconf &>/dev/null; then
    dconf_load /org/virt-manager/virt-manager/ <<'DCONF_EOF'
[/]
manager-window-height=297
manager-window-width=478
xmleditor-enabled=true

[confirm]
delete-storage=false
forcepoweroff=false

[connections]
autoconnect=['qemu:///system']
uris=['qemu:///system']

[conns/qemu:system]
window-size=(800, 600)

[details]
show-toolbar=true

[new-vm]
cpu-default='host-passthrough'
firmware='uefi'
graphics-type='spice'
storage-format='raw'

[stats]
enable-disk-poll=true
enable-memory-poll=true
enable-net-poll=true

[vmlist-fields]
disk-usage=false
network-traffic=false
DCONF_EOF
fi

for grp in libvirt kvm; do
    getent group "$grp" &>/dev/null && sudo usermod -aG "$grp" "$CURRENT_USER" || true
done

if command -v zsh &>/dev/null; then
    sudo chsh -s /usr/bin/zsh "$CURRENT_USER" || true

    if [ ! -d "$HOME/.oh-my-zsh" ]; then
        OMZ_INSTALLER="$(mktemp)"
        retry_cmd 3 curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh -o "$OMZ_INSTALLER" \
            && sh "$OMZ_INSTALLER" --unattended || true
        rm -f "$OMZ_INSTALLER"
        [ -d "$HOME/.oh-my-zsh" ] || FAILED_PACKAGES+=("oh-my-zsh")
    fi

    P10K_DIR="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}/themes/powerlevel10k"
    if [ ! -d "$P10K_DIR" ]; then
        retry_cmd 3 git clone --depth=1 https://github.com/romkatv/powerlevel10k.git "$P10K_DIR" || FAILED_PACKAGES+=("powerlevel10k")
    fi

    if [ -f ~/.zshrc ]; then
        sed -i 's|^ZSH_THEME=.*|ZSH_THEME="powerlevel10k/powerlevel10k"|' ~/.zshrc || true
        sed -i 's/^plugins=(.*/plugins=(git sudo)/' ~/.zshrc || true

        SHELL_LOCALE="${LC_ALL:-${LC_MESSAGES:-${LANG:-en_US.UTF-8}}}"
        if command -v locale &>/dev/null; then
            AVAILABLE_LOCALES="$(locale -a 2>/dev/null || true)"
            if ! grep -qiF "$SHELL_LOCALE" <<< "$AVAILABLE_LOCALES" && ! grep -qiF "${SHELL_LOCALE//UTF-8/utf8}" <<< "$AVAILABLE_LOCALES"; then
                SHELL_LOCALE="en_US.UTF-8"
            fi
        fi
        if ! grep -q "^export LC_ALL=" ~/.zshrc; then
            {
                echo ""
                echo "export LC_ALL=${SHELL_LOCALE}"
                echo "export LC_MESSAGES=${SHELL_LOCALE}"
            } >> ~/.zshrc
        fi

        for plugin_file in \
            /usr/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh \
            /usr/share/zsh/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh \
            /usr/share/zsh-autosuggestions/zsh-autosuggestions.zsh \
            /usr/share/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh; do
            if [ -f "$plugin_file" ] && ! grep -qF "$plugin_file" ~/.zshrc; then
                echo "source $plugin_file" >> ~/.zshrc
            fi
        done
    fi
fi

sudo rm -f /var/service/dhcpcd /var/service/wpa_supplicant
enable_service NetworkManager

# =============================================================
#  ETAP 4/4: CZYSZCZENIE
# =============================================================
show_progress 12 $TOTAL_STEPS "$MSG_PHASE_4"
printf '\n\n' >&3 2>/dev/null || true

if [ "${#FAILED_PACKAGES[@]}" -gt 0 ]; then
    log_warn "Nie udało się zainstalować: ${FAILED_PACKAGES[*]}" "Failed to install: ${FAILED_PACKAGES[*]}"
fi

if [[ "$SCRIPT_LANG" == "pl" ]]; then
    echo -e "${SUCCESS}[OK] KONFIGURACJA ZAKOŃCZONA SUKCESEM!${NC}" >&3 2>/dev/null || true
else
    echo -e "${SUCCESS}[OK] CONFIGURATION COMPLETED SUCCESSFULLY!${NC}" >&3 2>/dev/null || true
fi

# =============================================================
#  RESTART SYSTEMU
# =============================================================
if [[ "$SCRIPT_LANG" == "pl" ]]; then
    RESTART_PROMPT="Czy chcesz teraz zrestartować system? [T/N]: "
else
    RESTART_PROMPT="Do you want to restart the system now? [Y/N]: "
fi
echo -en "${INFO}==> ${RESTART_PROMPT}${NC}" >&3 2>/dev/null || true
RESTART_CHOICE=""
read -r RESTART_CHOICE < /dev/tty || RESTART_CHOICE=""
case "$RESTART_CHOICE" in
    [YyTt]*)
        DO_REBOOT=1
        ;;
esac
exit 0
