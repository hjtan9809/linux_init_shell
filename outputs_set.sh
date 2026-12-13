#!/usr/bin/env bash
set -Eeuo pipefail

NIRI_CONFIG="${HOME}/.config/niri/config.kdl"
XRESOURCES="${HOME}/.Xresources"
KMSCON_CONF="/etc/kmscon/kmscon.conf"

DRY_RUN=0
SCALE_OVERRIDE=""

usage() {
    cat <<'EOF'
Usage: ./outputs_set.sh [options]

      --dry-run        print the result without touching any file
      --scale <value>  force a scale factor (1 / 1.25 / 1.5 / 2)
  -h, --help           show this help
EOF
}

while (( $# )); do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --scale)   shift; SCALE_OVERRIDE="${1:-}"; [[ -n "$SCALE_OVERRIDE" ]] || { echo "--scale requires a value" >&2; exit 2; } ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

if [[ "$(id -u)" -eq 0 ]]; then
    echo "Run this script as a regular user, not as root." >&2
    exit 1
fi

command -v niri >/dev/null 2>&1 || { echo "Error: niri not found" >&2; exit 1; }
command -v perl >/dev/null 2>&1 || { echo "Error: perl not found (zypper install perl)" >&2; exit 1; }
niri msg outputs >/dev/null 2>&1 || { echo "Error: niri msg outputs failed (is niri running?)" >&2; exit 1; }

echo "Administrator rights are required. Enter your sudo password once:"
sudo -v || exit 1

PARSED="$(
    niri msg outputs | perl -ne '
        if (/^Output\s+"((?:[^"\\]|\\.)*)"\s+\(([^)]+)\)/) {
            $out = $2;
            next;
        }
        next unless defined $out;
        while (/\b(\d{3,5})x(\d{3,5})@(\d+(?:\.\d+)?)\b/g) {
            my ($w, $h, $r) = ($1, $2, $3);
            my $area = $w * $h;
            if (!exists $best{$out} || $area > $best{$out}[3]
                || ($area == $best{$out}[3] && $r > $best{$out}[2])) {
                $best{$out} = [$w, $h, $r, $area];
            }
        }
        END {
            for my $o (sort keys %best) {
                my ($w, $h, $r) = @{$best{$o}};
                $r =~ s/0+\z//; $r =~ s/\.\z//;
                printf "%s|%dx%d|%s\n", $o, $w, $h, $r;
            }
        }
    '
)"

if [[ -z "${PARSED}" ]]; then
    echo "Error: no output could be parsed from niri msg outputs" >&2
    exit 1
fi

declare -A OUT_RES OUT_HZ OUT_SCALE
MAX_SCALE="0"
MAX_SCALE_RES=""

pick_scale() {
    local w=$1
    if [[ -n "$SCALE_OVERRIDE" ]]; then
        printf '%s' "$SCALE_OVERRIDE"
        return
    fi
    if   (( w >= 3840 )); then printf '2'
    elif (( w >= 2560 )); then printf '1.5'
    elif (( w >= 1920 )); then printf '1'
    else                       printf ''
    fi
}

while IFS='|' read -r name res hz; do
    [[ -z "${name}" ]] && continue
    w="${res%x*}"
    scale="$(pick_scale "$w")"

    OUT_RES["$name"]="$res"
    OUT_HZ["$name"]="$hz"
    OUT_SCALE["$name"]="$scale"

    if [[ -n "$scale" ]] && awk -v a="$scale" -v b="$MAX_SCALE" 'BEGIN{exit !(a>b)}'; then
        MAX_SCALE="$scale"
        MAX_SCALE_RES="$res"
    fi
done <<< "$PARSED"

echo "== Detected outputs =="
for name in $(printf '%s\n' "${!OUT_RES[@]}" | sort); do
    printf '  %-12s %s@%s  scale=%s\n' \
        "$name" "${OUT_RES[$name]}" "${OUT_HZ[$name]}" "${OUT_SCALE[$name]:-none}"
done
echo "  max scale: ${MAX_SCALE}  (${MAX_SCALE_RES:-none})"
echo

update_kdl_block() {
    local file="$1" name="$2" block="$3"
    KDL_NAME="$name" KDL_BLOCK="$block" perl -0777 -e '
        my $name  = $ENV{KDL_NAME};
        my $block = $ENV{KDL_BLOCK};
        my $content = <STDIN>;
        my @lines = split /(?<=\n)/, $content;
        my @out;
        my $i = 0;
        my $done = 0;
        while ($i < @lines) {
            if (!$done && $lines[$i] =~ /^[ \t]*output[ \t]+"\Q$name\E"[ \t]*\{/) {
                my $depth = 0;
                my $j = $i;
                while ($j < @lines) {
                    my $l = $lines[$j];
                    my $oc = () = ($l =~ /\{/g);
                    my $cc = () = ($l =~ /\}/g);
                    $depth += $oc - $cc;
                    $j++;
                    last if $depth <= 0;
                }
                push @out, $block . "\n";
                $i = $j;
                $done = 1;
                next;
            }
            push @out, $lines[$i];
            $i++;
        }
        if (!$done) {
            if (@out && $out[-1] !~ /\n\z/) { $out[-1] .= "\n"; }
            push @out, "\n" unless @out && $out[-1] =~ /^\s*\z/;
            push @out, $block . "\n";
        }
        print @out;
    ' < "$file"
}

build_block() {
    local name="$1" res="$2" hz="$3" sc="$4"
    printf 'output "%s" {\n' "$name"
    printf '    mode "%s@%s"\n' "$res" "$hz"
    if [[ -n "$sc" ]]; then
        printf '    scale %s\n' "$sc"
    fi
    printf '    variable-refresh-rate on-demand=true\n'
    printf '}\n'
}

mkdir -p "$(dirname "$NIRI_CONFIG")"
new_config="$(mktemp "${NIRI_CONFIG%/*}/.config.kdl.XXXXXX")"
trap 'rm -f "$new_config" "${new_config}.tmp"' EXIT

if [[ -f "$NIRI_CONFIG" ]]; then
    cp -a "$NIRI_CONFIG" "$new_config"
else
    : > "$new_config"
fi

for name in $(printf '%s\n' "${!OUT_RES[@]}" | sort); do
    block="$(build_block "$name" "${OUT_RES[$name]}" "${OUT_HZ[$name]}" "${OUT_SCALE[$name]}")"
    update_kdl_block "$new_config" "$name" "$block" > "${new_config}.tmp"
    mv "${new_config}.tmp" "$new_config"
done

if niri validate --help >/dev/null 2>&1; then
    if ! niri validate -c "$new_config" >/dev/null 2>&1; then
        echo "Error: generated config failed niri validate; original left untouched." >&2
        niri validate -c "$new_config" 2>&1 | tail -20 >&2 || true
        exit 1
    fi
    echo "niri validate: passed"
else
    echo "Note: this niri build has no validate subcommand, skipping the syntax check"
fi

if (( DRY_RUN )); then
    echo "== dry-run: $NIRI_CONFIG would become =="
    cat "$new_config"
else
    if [[ -f "$NIRI_CONFIG" ]]; then
        bak="$NIRI_CONFIG.bak.$(date +%Y%m%d-%H%M%S)"
        cp -a "$NIRI_CONFIG" "$bak"
        echo "previous config backed up to $bak"
    fi
    mkdir -p "$(dirname "$NIRI_CONFIG")"
    if [[ -f "$NIRI_CONFIG" ]]; then
        install -m "$(stat -c %a "$NIRI_CONFIG")" "$new_config" "$NIRI_CONFIG"
    else
        install -m 0644 "$new_config" "$NIRI_CONFIG"
    fi
    echo "updated $NIRI_CONFIG"
    niri msg action load-config-file >/dev/null 2>&1 || echo "Note: reload with Mod+Shift+E or a new login"
fi

if [[ "$MAX_SCALE" != "0" ]]; then
    dpi=$(awk -v s="$MAX_SCALE" 'BEGIN{printf "%d", 96*s}')
    cursor_size=$(awk -v s="$MAX_SCALE" 'BEGIN{printf "%d", 24*s}')
    if (( DRY_RUN )); then
        echo "== dry-run: Xft.dpi=$dpi Xcursor.size=$cursor_size"
    else
        [[ -f "$XRESOURCES" ]] || : > "$XRESOURCES"
        if grep -q '^Xft\.dpi:[[:space:]]*[0-9]' "$XRESOURCES"; then
            sed -i "s|^Xft\.dpi:.*|Xft.dpi: $dpi|" "$XRESOURCES"
        else
            sed -i '/^Xft\.dpi:/d' "$XRESOURCES"
            printf 'Xft.dpi: %s\n' "$dpi" >> "$XRESOURCES"
        fi
        if grep -q '^Xcursor\.size:' "$XRESOURCES"; then
            sed -i "s|^Xcursor\.size:.*|Xcursor.size: $cursor_size|" "$XRESOURCES"
        else
            printf 'Xcursor.size: %s\n' "$cursor_size" >> "$XRESOURCES"
        fi
        echo "updated Xft.dpi: $dpi (Xcursor.size: $cursor_size)"
        if [[ -n "${DISPLAY:-}" ]] && command -v xrdb >/dev/null 2>&1; then
            xrdb -merge "$XRESOURCES" 2>/dev/null || true
        fi
    fi
fi

if [[ -f "$KMSCON_CONF" ]]; then
    new_font=""
    case "$MAX_SCALE" in
        2)         new_font=30 ;;
        1.5|1.50)  new_font=25 ;;
    esac
    if [[ -n "$new_font" ]]; then
        if (( DRY_RUN )); then
            echo "== dry-run: kmscon font-size=$new_font"
        else
            if sudo grep -qE '^[[:space:]]*font-size[[:space:]]*=' "$KMSCON_CONF"; then
                sudo sed -i -E "s|^([[:space:]]*font-size[[:space:]]*=[[:space:]]*).*|\1$new_font|" "$KMSCON_CONF"
            else
                printf 'font-size=%s\n' "$new_font" | sudo tee -a "$KMSCON_CONF" >/dev/null
            fi
            echo "updated kmscon font-size=$new_font"
        fi
    fi
fi

echo
echo "All done."
