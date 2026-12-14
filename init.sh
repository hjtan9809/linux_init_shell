#!/usr/bin/env bash
set -Eeuo pipefail
umask 022

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd -- "$SCRIPT_DIR"

ASSUME_YES=0
DO_REBOOT=1
DO_FSTAB=1

usage() {
    cat <<'EOF'
Usage: ./init.sh [options]

  -y, --yes          run the basic setup without asking
  -n, --no-reboot    do not reboot at the end
      --skip-fstab   leave /etc/fstab untouched
  -h, --help         show this help
EOF
}

while (( $# )); do
    case "$1" in
        -y|--yes)       ASSUME_YES=1 ;;
        -n|--no-reboot) DO_REBOOT=0 ;;
        --skip-fstab)   DO_FSTAB=0 ;;
        -h|--help)      usage; exit 0 ;;
        *)              printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

LOG_DIR="$SCRIPT_DIR/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/init-$(date +%Y%m%d-%H%M%S).log"

exec 3>&1
log()  { printf '%s\n' "$*" | tee -a "$LOG_FILE" >&3; }
warn() { printf 'Warning: %s\n' "$*" | tee -a "$LOG_FILE" >&3; }
die()  { printf 'Error: %s\n(log: %s)\n' "$*" "$LOG_FILE" | tee -a "$LOG_FILE" >&3; exit 1; }

run() {
    log "-> $*"
    "$@" >>"$LOG_FILE" 2>&1 || { warn "command failed: $*"; return 1; }
}

try() {
    if ! run "$@"; then
        warn "skipped non-essential step: $*"
    fi
    return 0
}

have() { command -v "$1" >/dev/null 2>&1; }

on_err() {
    local rc=$1 line=$2
    printf '!! aborted at line %s (exit %s)\n(log: %s)\n' "$line" "$rc" "$LOG_FILE" \
        | tee -a "$LOG_FILE" >&3
}
trap 'on_err $? $LINENO' ERR

if [[ "$(id -u)" -eq 0 ]]; then
    echo "Run this script as a regular user, not as root." >&2
    exit 1
fi

[[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
. /etc/os-release
case "${ID:-}${ID_LIKE:-}" in
    *opensuse*|*suse*) ;;
    *) die "this script targets openSUSE only (found ID=${ID:-unknown}); nothing was changed" ;;
esac
log "System: ${PRETTY_NAME:-openSUSE}"

if [[ "${ID:-}" != "opensuse-tumbleweed" ]]; then
    warn "not Tumbleweed (${ID:-?}); repository URLs and package names assume Tumbleweed"
fi

log "Administrator rights are required. Enter your sudo password once:"
sudo -v || die "sudo authorization failed"

( while true; do sudo -n true 2>/dev/null || exit; sleep 50; done ) &
SUDO_KEEPALIVE_PID=$!
cleanup() {
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
}
trap 'cleanup' EXIT

detect_nvidia() {
    local mods
    mods="$(lsmod 2>/dev/null | awk 'NR>1{print $1}')" || true
    if grep -qxE 'nvidia|nvidia_drm|nouveau' <<<"$mods"; then
        return 0
    fi
    if have lspci && lspci -nn 2>/dev/null | grep -qiE '\[10de:'; then
        return 0
    fi
    return 1
}
IS_NVIDIA=0
if detect_nvidia; then IS_NVIDIA=1; fi
log "NVIDIA detected: $([[ $IS_NVIDIA -eq 1 ]] && echo yes || echo no)"

retry_backoff() {
    local max=$1; shift
    local n=0 delay=2
    until "$@"; do
        n=$((n + 1))
        if (( n >= max )); then
            return 1
        fi
        sleep "$delay"
        delay=$((delay * 2))
    done
}

repo_exists() {
    local alias=$1
    [[ -f "/etc/zypp/repos.d/${alias}.repo" ]] && return 0
    zypper -n lr 2>/dev/null | awk -v a="$alias" '$1 == a { found = 1 } END { exit !found }'
}

add_zypper_repo() {
    local alias=$1 url=$2 prio=$3
    shift 3
    if repo_exists "$alias"; then
        log "repository already present, skipping: $alias"
        return 0
    fi
    run sudo zypper ar -p "$prio" "$@" "$url" "$alias" \
        || warn "failed to add repository: $alias"
}

add_repo_file() {
    local url=$1 alias=$2
    if repo_exists "$alias"; then
        log "repository already present, skipping: $alias"
        return 0
    fi
    run sudo zypper -n ar "$url" || warn "failed to add repository: $alias"
}

restore_rpmsave() {
    local f
    shopt -s nullglob
    for f in /etc/zypp/repos.d/*.rpmsave; do
        run sudo mv -f -- "$f" "${f%.rpmsave}"
    done
    shopt -u nullglob
}

PKGS=(
    niri noctalia noctalia-greeter greetd xwayland-satellite
    xdg-desktop-portal xdg-desktop-portal-gtk xdg-desktop-portal-gnome
    xdg-user-dirs bluez
    firefox ghostty fish git wl-clipboard fastfetch eza nano gawk perl
    qalculate-data upower playerctl ddcutil
    google-noto-fonts google-noto-coloremoji-fonts google-noto-sans-cjk-fonts
    google-noto-sans-sc-mono-fonts google-noto-serif-sc-fonts
    fira-code-fonts nerdfonts-symbolsonly-fonts
    adw-gtk3-theme papirus-icon-theme bibata-cursor-theme luciole
    steam gamemode mangohud
    clamav lynis gnome-keyring seahorse oo7
    cockpit-ws cockpit-ws-selinux cockpit-snapshots cockpit-bootloader
    cockpit-firewalld cockpit-networkmanager cockpit-repos
    cockpit-selinux cockpit-storaged cockpit-system
    power-profiles-daemon mihomo plymouth
    code
)

install_software() {
    log "== Repositories =="
    try sudo zypper -n remove 'openSUSE-repos-*'
    restore_rpmsave
    run sudo zypper -n mr -da || warn "failed to disable existing repositories, continuing"

    add_zypper_repo mirror-oss            'https://mirrors.cernet.edu.cn/opensuse/tumbleweed/repo/oss/' 98 -cfg
    add_zypper_repo mirror-non-oss        'https://mirrors.cernet.edu.cn/opensuse/tumbleweed/repo/non-oss/' 98 -cfg
    add_zypper_repo mirror-factory-update 'https://mirrors.cernet.edu.cn/opensuse/update/tumbleweed/' 98 -cfg
    add_zypper_repo packman-essentials    'https://mirrors.ustc.edu.cn/packman/suse/openSUSE_Tumbleweed' 90 -cf

    if have rpm; then
        run sudo rpm --import https://packages.microsoft.com/keys/microsoft.asc \
            || warn "failed to import the Microsoft key; the VS Code repository may not verify"
    fi
    if [[ ! -f /etc/zypp/repos.d/vscode.repo ]]; then
        printf '%s\n' \
            '[code]' \
            'name=Visual Studio Code' \
            'baseurl=https://packages.microsoft.com/yumrepos/vscode' \
            'enabled=1' \
            'autorefresh=1' \
            'type=rpm-md' \
            'gpgcheck=1' \
            'gpgkey=https://packages.microsoft.com/keys/microsoft.asc' \
            | sudo tee /etc/zypp/repos.d/vscode.repo >/dev/null
        log "added repository: code"
    else
        log "repository already present, skipping: code"
    fi

    add_repo_file 'https://download.opensuse.org/repositories/X11:common:Factory/openSUSE_Tumbleweed/X11:common:Factory.repo' 'X11:common:Factory'
    add_repo_file 'https://download.opensuse.org/repositories/home:neifua:Noctalia/openSUSE_Tumbleweed/home:neifua:Noctalia.repo' 'home:neifua:Noctalia'
    add_repo_file 'https://download.opensuse.org/repositories/git:contrib-fedora:-profile:factory/openSUSE_Factory/git:contrib-fedora:-profile:factory.repo' 'git:contrib-fedora:-profile:factory'

    if [[ "$IS_NVIDIA" -eq 1 ]]; then
        add_repo_file 'https://download.nvidia.com/opensuse/tumbleweed/NVIDIA.repo' 'NVIDIA'
    fi

    log "== Refreshing metadata =="
    retry_backoff 3 sudo zypper -n --gpg-auto-import-keys refresh \
        || die "repository refresh failed; check network or mirror URLs"

    log "== Installing packages =="
    if ! retry_backoff 3 sudo zypper -n --gpg-auto-import-keys --auto-agree-with-licenses \
            install "${PKGS[@]}" >>"$LOG_FILE" 2>&1; then
        warn "bulk install failed, retrying one package at a time"
        local p
        local -a failed=()
        for p in "${PKGS[@]}"; do
            sudo zypper -n --gpg-auto-import-keys --auto-agree-with-licenses \
                install "$p" >>"$LOG_FILE" 2>&1 || failed+=("$p")
        done
        if (( ${#failed[@]} )); then
            warn "could not install: ${failed[*]}"
        fi
    fi

    log "== Flatpak =="
    try sudo zypper -n install flatpak
    run sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo \
        || warn "failed to add Flathub"
    try sudo flatpak remote-modify flathub --url=https://mirrors.cernet.edu.cn/flathub
    try sudo flatpak install -y flathub \
        com.usebottles.bottles io.github.linx_systems.ClamUI \
        org.gtk.Gtk3theme.adw-gtk3 org.gtk.Gtk3theme.adw-gtk3-dark
    try flatpak override --user \
        --filesystem=~/Games \
        --filesystem=~/.local/share/Steam/compatibilitytools.d \
        com.usebottles.bottles

    log "== Removing ibus =="
    run sudo zypper -n remove ibus ibus-gtk ibus-dict-emoji ibus-sunpinyin libibus-1_0-5 \
        || warn "could not remove every ibus package (some may not be installed)"

    log "== Vendor switch to Packman =="
    run sudo zypper -n dist-upgrade --from packman-essentials --allow-vendor-change \
        || warn "Packman upgrade failed; some codecs may still be the openSUSE builds"

    if [[ "${LANG:-}" == *zh_CN* ]]; then
        log "== Chinese locale additions =="
        try sudo zypper -n install kmscon-pango fcitx5 fcitx5-rime fcitx5-gtk fcitx5-qt
        try sudo flatpak install -y flathub com.tencent.WeChat
        try flatpak override --user \
            --env=QT_IM_MODULE=text-input-unstable-v3 \
            --filesystem=~/.local/share/fcitx5:ro \
            com.tencent.WeChat
    fi

    if [[ "$IS_NVIDIA" -eq 1 ]]; then
        log "== NVIDIA driver =="
        try sudo zypper -n --gpg-auto-import-keys --auto-agree-with-licenses \
            install openSUSE-repos-NVIDIA nvidia-open-driver-G07-signed-kmp-meta
    fi
}

fix_fstab() {
    local bak tmp
    bak="/etc/fstab.bak.$(date +%Y%m%d-%H%M%S)"
    run sudo cp -a /etc/fstab "$bak" || die "cannot back up /etc/fstab; aborting"
    log "backed up /etc/fstab -> $bak"

    tmp="$(mktemp)"
    awk '
        /^[[:space:]]*#/ { print; next }
        NF < 4          { print; next }
        $2 == "/boot/efi" { print; next }
        {
            if ($3 == "btrfs" || $3 == "ext4") {
                n = split($4, a, ",")
                keep = ""
                for (i = 1; i <= n; i++) {
                    t = a[i]
                    if (t == "" || t == "defaults" || t == "atime" || t == "noatime" \
                        || t == "relatime" || t == "strictatime" || t ~ /^compress=/)
                        continue
                    keep = (keep == "" ? t : keep "," t)
                }
                base = "defaults,noatime"
                if ($3 == "btrfs") base = base ",compress=zstd:1"
                $4 = (keep == "" ? base : base "," keep)
            }
            print
        }
    ' /etc/fstab >"$tmp"

    if ! diff -u /etc/fstab "$tmp" >/dev/null 2>&1; then
        log "pending fstab changes:"
        diff -u /etc/fstab "$tmp" | tee -a "$LOG_FILE" >&3 || true
    else
        log "fstab already up to date"
        rm -f "$tmp"
        return 0
    fi

    if have findmnt; then
        if ! sudo findmnt --verify --tab-file "$tmp" --verbose >>"$LOG_FILE" 2>&1; then
            rm -f "$tmp"
            die "generated fstab failed validation; original left untouched (backup: $bak)"
        fi
    fi

    run sudo install -m 0644 -o root -g root "$tmp" /etc/fstab \
        || { rm -f "$tmp"; die "cannot write /etc/fstab"; }
    rm -f "$tmp"

    if ! sudo mount -a >>"$LOG_FILE" 2>&1; then
        warn "mount -a failed, rolling back fstab"
        sudo cp -a "$bak" /etc/fstab
        die "rolled back /etc/fstab (backup: $bak); check the disks"
    fi
    log "fstab updated; compress takes effect on the next mount or reboot"
}

backup_home_overwrites() {
    local rel src dst stamp dir
    stamp="$(date +%Y%m%d-%H%M%S)"
    dir="$HOME/.config-backup-$stamp"
    while IFS= read -r -d '' src; do
        rel="${src#"$SCRIPT_DIR"/}"
        dst="$HOME/${rel#*/}"
        if [[ -e "$dst" ]]; then
            mkdir -p "$dir/$(dirname "${rel#*/}")"
            cp -a "$dst" "$dir/${rel#*/}" 2>/dev/null || true
        fi
    done < <(find "$SCRIPT_DIR/home_base" "$SCRIPT_DIR/home_add_zh" -type f -print0 2>/dev/null)
    if [[ -d "$dir" ]]; then
        log "previous files backed up to: $dir"
    fi
}

user_set() {
    backup_home_overwrites

    if [[ -d "$SCRIPT_DIR/home_base" ]]; then
        run cp -rf "$SCRIPT_DIR/home_base/." "$HOME/" || warn "failed to copy home_base"
    fi
    if [[ "${LANG:-}" == *zh_CN* && -d "$SCRIPT_DIR/home_add_zh" ]]; then
        run cp -rf "$SCRIPT_DIR/home_add_zh/." "$HOME/" || warn "failed to copy home_add_zh"
    fi

    try xdg-user-dirs-update

    try systemctl --user enable --now oo7-daemon

    if [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
        try gsettings set org.gnome.desktop.interface gtk-theme 'adw-gtk3'
        try gsettings set org.gnome.desktop.interface color-scheme 'prefer-dark'
    else
        warn "no DBus session, skipping gsettings (settings.ini still applies after login)"
    fi

    local profile="$HOME/.profile"
    local marker="# >>> NVIDIA Wayland/GBM environment variables >>>"
    local end_marker="# <<< NVIDIA Wayland/GBM environment variables <<<"
    if [[ "$IS_NVIDIA" -eq 1 ]] && ! grep -qF "$marker" "$profile" 2>/dev/null; then
        cat >> "$profile" <<EOF

${marker}
export LIBVA_DRIVER_NAME=nvidia
export __GLX_VENDOR_LIBRARY_NAME=nvidia
export GBM_BACKEND=nvidia-drm
export NVD_BACKEND=direct
export __GL_SHADER_DISK_CACHE_SIZE=4294967296
export CUDA_DISABLE_PERF_BOOST=1
${end_marker}
EOF
        log "NVIDIA environment block written to ~/.profile"
    fi
}

sys_set() {
    log "== System configuration =="

    sudo mkdir -p /root/.config/gtk-3.0 /root/.config/gtk-4.0
    if [[ -f "$HOME/.config/gtk-3.0/gtk.css" ]]; then
        run sudo install -m 0644 -o root -g root "$HOME/.config/gtk-3.0/gtk.css" /root/.config/gtk-3.0/gtk.css
    fi
    if [[ -f "$HOME/.config/gtk-3.0/settings.ini" ]]; then
        sed '/^[[:space:]]*gtk-modules[[:space:]]*=/d' "$HOME/.config/gtk-3.0/settings.ini" \
            | sudo tee /root/.config/gtk-3.0/settings.ini >/dev/null
        sudo chmod 0644 /root/.config/gtk-3.0/settings.ini
    fi
    if [[ -f "$HOME/.nanorc" ]]; then
        run sudo install -m 0644 -o root -g root "$HOME/.nanorc" /root/.nanorc
    fi

    if [[ "${LANG:-}" == *zh_CN* ]] && have kmscon; then
        run sudo ln -sf /usr/lib/systemd/system/kmsconvt@.service /etc/systemd/system/autovt@.service
        sudo mkdir -p /etc/kmscon
        printf '%s\n' \
            'mouse' \
            'multi-monitor=largest' \
            'font-engine=pango' \
            'font-name=Fira Code, Noto Sans Mono CJK SC, Symbols Nerd Font Mono' \
            'font-size=20' \
            | sudo tee /etc/kmscon/kmscon.conf >/dev/null
        log "kmscon configured for CJK text on the TTY"
    fi

    local pam_file=""
    for f in /etc/pam.d/greetd /usr/lib/pam.d/greetd; do
        [[ -f "$f" ]] && { pam_file="$f"; break; }
    done
    if [[ -n "$pam_file" ]]; then
        run sudo cp -a "$pam_file" "${pam_file}.bak.$(date +%Y%m%d-%H%M%S)"
        if ! sudo grep -qE '^[[:space:]]*auth[[:space:]]+optional[[:space:]]+pam_gnome_keyring\.so' "$pam_file"; then
            if sudo grep -qE '^[[:space:]]*auth[[:space:]]+required[[:space:]]+pam_env\.so' "$pam_file"; then
                sudo sed -i '0,/^[[:space:]]*auth[[:space:]]\+required[[:space:]]\+pam_env\.so/s//auth       optional       pam_gnome_keyring.so\n&/' "$pam_file"
            else
                sudo sed -i '0,/^[[:space:]]*auth[[:space:]]\+requisite[[:space:]]\+pam_nologin\.so/s//&\nauth       optional       pam_gnome_keyring.so/' "$pam_file"
            fi
            log "greetd PAM: pam_gnome_keyring added to auth"
        fi
        if ! sudo grep -qE '^[[:space:]]*session[[:space:]]+optional[[:space:]]+pam_gnome_keyring\.so.*auto_start' "$pam_file"; then
            printf '%s\n' 'session    optional       pam_gnome_keyring.so auto_start' | sudo tee -a "$pam_file" >/dev/null
            log "greetd PAM: pam_gnome_keyring auto_start added to session"
        fi
    else
        warn "greetd PAM configuration not found, skipping keyring integration"
    fi

    local fish_bin
    fish_bin="$(command -v fish || true)"
    if [[ -n "$fish_bin" ]] && grep -qx "$fish_bin" /etc/shells 2>/dev/null; then
        run sudo chsh -s "$fish_bin" "$(id -un)" || warn "chsh failed, login shell unchanged"
    else
        warn "fish is not listed in /etc/shells, skipping chsh"
    fi

    try sudo systemctl enable --now freshclam.timer
    try sudo systemctl enable --now cockpit.socket
    try sudo systemctl enable clamd
    try sudo systemctl enable --now power-profiles-daemon
    try sudo systemctl enable --now bluetooth

    if [[ -f /usr/bin/mihomo ]]; then
        run sudo setcap cap_net_bind_service,cap_net_admin=+ep /usr/bin/mihomo \
            || warn "setcap on mihomo failed; re-run it after a mihomo upgrade"
    fi

    if have getenforce && [[ "$(getenforce 2>/dev/null || echo Disabled)" != "Disabled" ]]; then
        try sudo setsebool -P antivirus_can_scan_system on
    else
        log "SELinux not enabled, skipping setsebool"
    fi

    if have plymouth-set-default-theme; then
        run sudo plymouth-set-default-theme -R bgrt || warn "failed to set the plymouth theme"
    else
        warn "plymouth is not installed, skipping the boot splash theme"
    fi
}

firewall_set() {
    log "== Firewall =="
    run sudo systemctl enable --now firewalld || warn "failed to start firewalld"

    run sudo firewall-cmd --permanent --zone=home --set-target=REJECT
    run sudo firewall-cmd --permanent --zone=home \
        --add-rich-rule='rule service name="ssh" accept limit value="6/m"'
    run sudo firewall-cmd --permanent --zone=home --add-service=http
    run sudo firewall-cmd --permanent --zone=home --add-service=https
    run sudo firewall-cmd --permanent --zone=home --add-service=mdns
    run sudo firewall-cmd --permanent --zone=home --add-port=53317/tcp
    run sudo firewall-cmd --permanent --zone=home --add-port=53317/udp
    run sudo firewall-cmd --permanent --zone=home --add-port=27031-27036/udp

    if ip link show mihomo >/dev/null 2>&1; then
        run sudo firewall-cmd --permanent --zone=trusted --add-interface=mihomo
    else
        warn "interface mihomo does not exist yet; once mihomo is running, execute:"
        warn "  sudo firewall-cmd --permanent --zone=trusted --add-interface=mihomo && sudo firewall-cmd --reload"
    fi

    run sudo firewall-cmd --reload
    run sudo firewall-cmd --set-default-zone=home
    run sudo firewall-cmd --reload
}

greetd_set() {
    log "== Display manager (greetd) =="
    local cfg=/etc/greetd/config.toml
    if [[ ! -f "$cfg" ]]; then
        warn "$cfg not found (greetd missing?), skipping"
        return 0
    fi

    run sudo cp -a "$cfg" "${cfg}.bak.$(date +%Y%m%d-%H%M%S)"

    sudo awk '
        /^[[:space:]]*\[/ { section = $0 }
        section ~ /default_session/ && /^[[:space:]]*command[[:space:]]*=/ {
            print "command = \"env XCURSOR_THEME=Bibata-Modern-Classic XCURSOR_SIZE=24 /usr/bin/noctalia-greeter-session\""
            next
        }
        { print }
    ' "$cfg" | sudo tee "${cfg}.new" >/dev/null
    run sudo install -m 0644 -o root -g root "${cfg}.new" "$cfg"
    sudo rm -f "${cfg}.new"

    local dm
    for dm in gdm sddm lightdm xdm lxdm; do
        if systemctl list-unit-files "${dm}.service" >/dev/null 2>&1 \
            && systemctl is-enabled "${dm}.service" >/dev/null 2>&1; then
            warn "disabling previous display manager: $dm"
            try sudo systemctl disable --now "${dm}.service"
        fi
    done

    run sudo systemctl set-default graphical.target
    try sudo systemctl enable greetd
    run sudo systemctl daemon-reload
}

main() {
    log "Log file: $LOG_FILE"

    if (( ASSUME_YES )); then
        log ">>> Starting basic setup (--yes)"
    else
        local ans=""
        read -r -p "Run the basic setup? (y/N) " ans || ans=""
        case "$ans" in
            y|Y) log ">>> Starting basic setup" ;;
            *)   log ">>> Basic setup skipped"; return 0 ;;
        esac
    fi

    install_software
    if (( DO_FSTAB )); then
        fix_fstab
    else
        log "skipping fstab, as requested"
    fi
    user_set
    sys_set
    firewall_set
    greetd_set

    log "Basic setup finished."
}

main

echo
if (( DO_REBOOT )); then
    ans=""
    read -r -p "Press Enter to reboot now, or n to cancel: " ans || ans="n"
    if [[ "$ans" == "n" || "$ans" == "N" ]]; then
        log "Reboot cancelled. Reboot manually, then run ./outputs_set.sh"
    else
        log "Rebooting..."
        sudo reboot
    fi
else
    log "--no-reboot given. Reboot manually, then run ./outputs_set.sh"
fi
