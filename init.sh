#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$(id -u)" -eq 0 ]]; then
    echo "Please run this script as a regular user, not directly as root." >&2
    exit 1
fi

echo "Admin rights are required to perform system configuration, please enter your sudo password once:"
sudo -v || exit 1

( while true; do sudo -n true 2>/dev/null || exit; sleep 60; done ) &
SUDO_KEEPALIVE_PID=$!
trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT


SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

IS_NVIDIA=0
if lsmod | grep -qE '^(nvidia|nouveau)'; then
    IS_NVIDIA=1
fi

retry_backoff() {
    local max=$1
    shift
    local n=0 delay=2

    until "$@"; do
        n=$((n + 1))
        if [ "$n" -ge "$max" ]; then
            return 1
        fi
        sleep "$delay"
        delay=$((delay * 2))
    done
}

install_software() {
    sudo zypper remove openSUSE-repos-* || true
    sudo for file in /etc/zypp/repos.d/*.rpmsave; do mv $file `echo $file | sed -s "s/\.rpmsave//"`; done
    sudo zypper mr -da
    sudo zypper ar -p 99 -cfg 'https://mirrors.cernet.edu.cn/opensuse/tumbleweed/repo/oss/' mirror-oss
    sudo zypper ar -p 99 -cfg 'https://mirrors.cernet.edu.cn/opensuse/tumbleweed/repo/non-oss/' mirror-non-oss
    sudo zypper ar -p 99 -cfg 'https://mirrors.cernet.edu.cn/opensuse/update/tumbleweed/' mirror-factory-update
    sudo zypper ar -cfp 90 'https://mirrors.ustc.edu.cn/packman/suse/openSUSE_Tumbleweed' packman-essentials
    sudo rpm --import https://packages.microsoft.com/keys/microsoft.asc &&
    echo -e "[code]\nname=Visual Studio Code\nbaseurl=https://packages.microsoft.com/yumrepos/vscode\nenabled=1\nautorefresh=1\ntype=rpm-md\ngpgcheck=1\ngpgkey=https://packages.microsoft.com/keys/microsoft.asc" | sudo tee /etc/zypp/repos.d/vscode.repo > /dev/null
    sudo zypper addrepo https://download.opensuse.org/repositories/X11:common:Factory/openSUSE_Tumbleweed/X11:common:Factory.repo
    sudo zypper addrepo https://download.opensuse.org/repositories/home:neifua:Noctalia/openSUSE_Tumbleweed/home:neifua:Noctalia.repo
    sudo zypper addrepo https://download.opensuse.org/repositories/git:contrib-fedora:-profile:factory/openSUSE_Factory/git:contrib-fedora:-profile:factory.repo

    retry_backoff 5 sudo zypper --gpg-auto-import-keys --non-interactive in firefox git fish ghostty wl-clipboard fastfetch steam gamemode mangohud adw-gtk3-theme papirus-icon-theme google-noto-fonts google-noto-coloremoji-fonts google-noto-sans-cjk-fonts google-noto-sans-sc-mono-fonts google-noto-serif-sc-fonts fira-code-fonts nerdfonts-symbolsonly-fonts mihomo ddcutil power-profiles-daemon glib2 glib2-devel libboost_filesystem1_92_0 qalculate-data upower gnome-keyring seahorse eza noctalia-greeter xdg-desktop-portal-gtk xdg-desktop-portal-gnome xorg-x11-fonts-core xwayland-satellite flatpak code bibata-cursor-theme luciole clamav lynis playerctl distribution-logos-openSUSE-icons cockpit-ws-selinux cockpit-snapshots cockpit-ws cockpit-bootloader cockpit-firewalld cockpit-networkmanager cockpit-repos  cockpit-selinux cockpit-storaged cockpit-system
    sudo zypper --non-interactive in --no-recommends bluez niri noctalia
    sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
    sudo flatpak remote-modify flathub --url=https://mirrors.cernet.edu.cn/flathub
    sudo flatpak install -y flathub com.usebottles.bottles io.github.linx_systems.ClamUI org.gtk.Gtk3theme.adw-gtk3 org.gtk.Gtk3theme.adw-gtk3-dark
    flatpak override --user --filesystem=~/Games com.usebottles.bottles
    flatpak override --user --filesystem=~/.local/share/Steam/compatibilitytools.d: com.usebottles.bottles
    sudo zypper rm --clean-deps ibus vim-data-common ibus-dict-emoji ibus-gtk-32bit  ibus-sunpinyin libibus-1_0-5
    sudo zypper dist-upgrade --from packman-essentials --allow-vendor-change

    if [[ "${LANG:-}" == *zh_CN* ]]; then
        sudo zypper --non-interactive in kmscon-pango
        sudo zypper --non-interactive in --no-recommends fcitx5-rime rebootmgr
        sudo flatpak -y install flathub com.tencent.WeChat
        flatpak override --user  --env=QT_IM_MODULE=text-input-unstable-v3 --filesystem=~/.local/share/fcitx5:ro com.tencent.WeChat
    fi

    if [[ "$IS_NVIDIA" -eq 1 ]]; then
        sudo zypper addrepo https://download.nvidia.com/opensuse/tumbleweed NVIDIA
        sudo zypper --non-interactive --gpg-auto-import-keys --auto-agree-with-licenses in nvidia-open-driver-G07-signed-kmp-meta
    fi
}

fix_fstab() {
    sudo cp -a /etc/fstab "/etc/fstab.bak.$(date +%F)"
    sudo gawk -i inplace '
        BEGIN { OFS=" " }
        /^[[:space:]]*#/ { print; next }
        NF < 4 { print; next }
        {
            if ($3 == "btrfs") {
                keep = ""
                n = split($4, a, ",")
                for (i = 1; i <= n; i++)
                    if (a[i] ~ /^subvol=/ || a[i] ~ /^subvolid=/) keep = keep "," a[i]
                $4 = "defaults,noatime,compress=zstd:1" keep
            } else if ($3 == "ext4") {
                $4 = "defaults,noatime"
            }
            print
        }
    ' /etc/fstab
    sudo mount -a
}

user_set() {
    if [[ -d "$SCRIPT_DIR/home_base" ]]; then
        cp -rf "$SCRIPT_DIR/home_base/." "$HOME/"
    fi
    if [[ "${LANG:-}" == *zh_CN* && -d "$SCRIPT_DIR/home_add_zh" ]]; then
        cp -rf "$SCRIPT_DIR/home_add_zh/." "$HOME/"
        flatpak override --user  --env=QT_IM_MODULE=text-input-unstable-v3 --filesystem=~/.local/share/fcitx5:ro com.tencent.WeChat
    fi

    systemctl --user enable --now oo7-daemon

    gsettings set org.gnome.desktop.interface gtk-theme 'adw-gtk3'
    gsettings set org.gnome.desktop.interface color-scheme 'prefer-dark'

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
export __GL_SHADER_DISK_CACHE_SIZE=48000000000
export CUDA_DISABLE_PERF_BOOST=1
${end_marker}
EOF
    fi
}

sys_set() {
    sudo mkdir -p /root/.config
    sudo ln -sfn "$HOME/.config/gtk-3.0" /root/.config/gtk-3.0
    sudo ln -sfn "$HOME/.config/gtk-4.0" /root/.config/gtk-4.0
    sudo ln -sfn "$HOME/.nanorc" /root/.nanorc

    if [[ "${LANG:-}" == *zh_CN* ]]; then
        sudo ln -sf /usr/lib/systemd/system/kmsconvt@.service /etc/systemd/system/autovt@.service
        sudo mkdir -p /etc/kmscon
        printf 'mouse\nmulti-monitor=largest\nfont-engine=pango\nfont-name=Fira Code, Noto Sans Mono CJK SC, Symbols Nerd Font Mono\nfont-size=20\n' |
            sudo tee /etc/kmscon/kmscon.conf >/dev/null
    fi


    if ! sudo grep -qE "^[[:space:]]*auth[[:space:]]+optional[[:space:]]+pam_gnome_keyring\.so" /usr/lib/pam.d/greetd; then
        sudo sed -i "/^[[:space:]]*auth[[:space:]]\+requisite[[:space:]]\+pam_nologin\.so/a auth       optional       pam_gnome_keyring.so" /usr/lib/pam.d/greetd
    fi
    if ! sudo grep -qE "^[[:space:]]*session[[:space:]]+optional[[:space:]]+pam_gnome_keyring\.so.*auto_start" /usr/lib/pam.d/greetd; then
        printf "%s\n" "session    optional       pam_gnome_keyring.so auto_start" | sudo tee -a /usr/lib/pam.d/greetd >/dev/null
    fi


    sudo chsh -s "$(command -v fish)" "$USER"
    sudo systemctl enable --now freshclam.timer
    sudo systemctl enable --now cockpit.socket
    sudo systemctl enable --now clamd
    sudo setcap cap_net_bind_service,cap_net_admin=+ep /usr/bin/mihomo
    sudo setsebool -P antivirus_can_scan_system on
    sudo plymouth-set-default-theme -R bgrt
}

firewall_set() {
    sudo firewall-cmd --permanent --zone=home --set-target=REJECT
    sudo firewall-cmd --permanent --zone=home --add-rich-rule='rule service name="ssh" accept limit value="3/m"'
    sudo firewall-cmd --permanent --zone=home --add-service=http
    sudo firewall-cmd --permanent --zone=home --add-service=https
    sudo firewall-cmd --permanent --zone=home --add-port=53317/tcp
    sudo firewall-cmd --permanent --zone=home --add-port=53317/udp
    sudo firewall-cmd --permanent --zone=home --add-port=27031-27036/udp
    sudo firewall-cmd --zone=trusted --add-interface=mihomo --permanent
    sudo systemctl enable --now firewalld
    sudo firewall-cmd --reload
    sudo firewall-cmd --set-default-zone=home
}

greetd_set() {
    sudo sed -i 's|^[[:space:]]*command[[:space:]]*=.*$|command = "env XCURSOR_THEME=Bibata-Modern-Classic XCURSOR_SIZE=24 /usr/bin/noctalia-greeter-session"|' /etc/greetd/config.toml
    sudo mkdir -p /etc/systemd/system/multi-user.target.wants
    sudo ln -sf /usr/lib/systemd/system/greetd.service /etc/systemd/system/multi-user.target.wants/greetd.service
    sudo systemctl daemon-reload
    sudo systemctl enable greetd
}

read -p "Do you want to do basic setup?(y/N) " ans
    case "$ans" in
        y|Y)
            echo ">>> Start basic setup."
            install_software
            fix_fstab
            user_set
            sys_set
            firewall_set
            greetd_set
            ;;
        *) echo ">>> skipped basic setup." ;;
    esac

echo
read -r -p "Press Enter to reboot, or press Ctrl C to cancel..."
sudo reboot
