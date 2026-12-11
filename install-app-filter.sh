#!/bin/bash
#
# Install an OpenVPN client-connect filter that only allows clients whose
# IV_GUI_VER matches one of the configured app package names.
#
# Usage:
#   sudo ./install-app-filter.sh
#   sudo ./install-app-filter.sh --apps "com.example.app,com.example.app2"
#   sudo ./install-app-filter.sh --apps "com.example.app" --no-restart
#   sudo ./install-app-filter.sh --apps "com.example.app" --replace
#   sudo ./install-app-filter.sh --dry-run --apps "com.example.app"
#
# Re-running without --replace merges new package names into the existing
# allowlist. Editing /etc/openvpn/allowed_apps.txt takes effect on the next
# connection without a restart.
#
# APP FILTER_ROOT=/some/dir is a test-only override used by the test suite.

set -euo pipefail

APP_NAME="install-app-filter.sh"
INSTALL_DIR="/etc/openvpn"
CONF="$INSTALL_DIR/server.conf"
CHECKER="$INSTALL_DIR/app-filter.sh"
ALLOWLIST="$INSTALL_DIR/allowed_apps.txt"
BACKUP_DIR="$INSTALL_DIR/backups"
SERVICE="openvpn@server"
CC_LINE="client-connect $CHECKER"
PACKAGE_RE='^[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)+$'

ROOT="${APPFILTER_ROOT:-}"
TARGET="${ROOT%/}"
INSTALL_DIR_FS="$TARGET$INSTALL_DIR"
CONF_FS="$TARGET$CONF"
CHECKER_FS="$TARGET$CHECKER"
ALLOWLIST_FS="$TARGET$ALLOWLIST"
BACKUP_DIR_FS="$TARGET$BACKUP_DIR"

APPS_INPUT=""
REPLACE=0
DRY_RUN=0
RESTART_MODE="ask"
TMP_ALLOW=""
TMP_CHECKER=""

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    if [ -n "$TMP_ALLOW" ]; then rm -f "$TMP_ALLOW"; fi
    if [ -n "$TMP_CHECKER" ]; then rm -f "$TMP_CHECKER"; fi
    return 0
}
trap cleanup EXIT

usage() {
    cat <<'EOF'
Install an OpenVPN app-package filter (client-connect script).

Options:
  --apps "pkg1,pkg2"  Package names to allow (comma or space separated).
  --replace           Replace the allowlist instead of merging into it.
  --dry-run           Show what would change without writing anything.
  --restart           Restart OpenVPN after installing.
  --no-restart        Do not restart OpenVPN.
  -h, --help          Show this help.

Without --apps, the installer prompts for package names.
Without --restart/--no-restart, it asks interactively (default: no).
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --apps)
            [ $# -ge 2 ] || die "--apps requires a value"
            APPS_INPUT+=" $2"
            shift 2
            ;;
        --apps=*)
            APPS_INPUT+=" ${1#*=}"
            shift
            ;;
        --replace)
            REPLACE=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --restart)
            RESTART_MODE="yes"
            shift
            ;;
        --no-restart)
            RESTART_MODE="no"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            while [ $# -gt 0 ]; do
                APPS_INPUT+=" $1"
                shift
            done
            ;;
        -*)
            die "unknown option: $1 (use --help)"
            ;;
        *)
            APPS_INPUT+=" $1"
            shift
            ;;
    esac
done

if [ -n "$TARGET" ]; then
    # Test mode: fake root, never touch systemd.
    RESTART_MODE="no"
else
    [ "$(id -u)" -eq 0 ] || die "run this script as root"
    command -v openvpn >/dev/null 2>&1 || die "openvpn is not installed"
fi

[ -f "$CONF_FS" ] || die "OpenVPN config not found: $CONF_FS"

if [ -z "${APPS_INPUT// /}" ]; then
    if [ -t 0 ]; then
        echo "Enter one or more Android package names."
        echo "Example: com.example.app, com.example.app2"
        printf '> '
        read -r APPS_INPUT || true
    else
        die 'no package names given; use --apps "com.example.app,com.example.app2"'
    fi
fi

APPS_INPUT="${APPS_INPUT//,/ }"
read -r -a RAW_APPS <<< "$APPS_INPUT"

declare -A SEEN=()
NEW_PACKAGES=()

for pkg in "${RAW_APPS[@]}"; do
    [ -n "$pkg" ] || continue
    if [[ ! "$pkg" =~ $PACKAGE_RE ]]; then
        die "invalid package name: $pkg"
    fi
    if [ -z "${SEEN[$pkg]:-}" ]; then
        SEEN[$pkg]=1
        NEW_PACKAGES+=("$pkg")
    fi
done

[ ${#NEW_PACKAGES[@]} -gt 0 ] || die "no valid package names given"

EXISTING_PACKAGES=()
if [ "$REPLACE" -eq 0 ] && [ -f "$ALLOWLIST_FS" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        case "$line" in
            ''|'#'*) continue ;;
        esac
        if [[ ! "$line" =~ $PACKAGE_RE ]]; then
            printf 'warning: ignoring invalid allowlist line: %s\n' "$line" >&2
            continue
        fi
        if [ -z "${SEEN[$line]:-}" ]; then
            SEEN[$line]=1
            EXISTING_PACKAGES+=("$line")
        fi
    done < "$ALLOWLIST_FS"
fi

FINAL_PACKAGES=()
if [ "$REPLACE" -eq 0 ] && [ ${#EXISTING_PACKAGES[@]} -gt 0 ]; then
    FINAL_PACKAGES+=("${EXISTING_PACKAGES[@]}")
fi
FINAL_PACKAGES+=("${NEW_PACKAGES[@]}")
[ ${#FINAL_PACKAGES[@]} -gt 0 ] || die "allowlist would be empty"

# Refuse to overwrite a different client-connect script.
if grep -Eq '^[[:space:]]*client-connect[[:space:]]+' "$CONF_FS"; then
    if ! grep -Fqx "$CC_LINE" "$CONF_FS"; then
        die "server.conf already has a different client-connect directive; refusing to change it"
    fi
    NEED_CC=0
else
    NEED_CC=1
fi

if grep -Eq '^[[:space:]]*script-security[[:space:]]+[2-9]([[:space:]]|$)' "$CONF_FS"; then
    NEED_SCRIPT_SECURITY=0
else
    NEED_SCRIPT_SECURITY=1
fi

if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] checker:   $CHECKER_FS"
    echo "[dry-run] allowlist: $ALLOWLIST_FS"
    echo "[dry-run] packages:"
    printf '  %s\n' "${FINAL_PACKAGES[@]}"
    if [ "$NEED_SCRIPT_SECURITY" -eq 1 ]; then
        echo "[dry-run] would add: script-security 2"
    fi
    if [ "$NEED_CC" -eq 1 ]; then
        echo "[dry-run] would add: $CC_LINE"
    fi
    if [ "$NEED_SCRIPT_SECURITY" -eq 0 ] && [ "$NEED_CC" -eq 0 ]; then
        echo "[dry-run] config already up to date"
    fi
    exit 0
fi

mkdir -p "$INSTALL_DIR_FS"

TMP_ALLOW="$(mktemp "${ALLOWLIST_FS}.XXXXXX")"
{
    printf '# OpenVPN app filter allowlist\n'
    printf '# One package name per line (without version). Blank/# lines are ignored.\n'
    printf '%s\n' "${FINAL_PACKAGES[@]}"
} > "$TMP_ALLOW"
chmod 644 "$TMP_ALLOW"
mv "$TMP_ALLOW" "$ALLOWLIST_FS"
TMP_ALLOW=""

TMP_CHECKER="$(mktemp "${CHECKER_FS}.XXXXXX")"
cat > "$TMP_CHECKER" <<'CHECKER_EOF'
#!/bin/sh
# OpenVPN client-connect app filter.
#
# Allows a client only when IV_GUI_VER is either:
#   - exactly an allowlisted package name, or
#   - <package>_<version>, where the version starts with a digit or v+digit.
#
# The allowlist is one package name per line. Blank lines and lines starting
# with # are ignored. If the allowlist file is missing, the filter fails open
# (allows the client) so deleting the file disables filtering.

ALLOWLIST="${APP_FILTER_ALLOWLIST:-/etc/openvpn/allowed_apps.txt}"
GUI="${IV_GUI_VER:-}"
AWK="${APP_FILTER_AWK:-/usr/bin/awk}"
TR="${APP_FILTER_TR:-/usr/bin/tr}"

log_reject() {
    msg="app-filter: rejected cn=${common_name:-unknown} gui=${GUI:-<none>} ip=${trusted_ip:-unknown}"
    printf '%s\n' "$msg" >&2
    if [ "${APP_FILTER_NO_LOG:-0}" != "1" ]; then
        if [ -x /usr/bin/logger ]; then
            /usr/bin/logger -t ovpn-app-filter "$msg" 2>/dev/null || true
        elif command -v logger >/dev/null 2>&1; then
            logger -t ovpn-app-filter "$msg" 2>/dev/null || true
        fi
    fi
}

if [ ! -e "$ALLOWLIST" ]; then
    printf 'app-filter: allowlist %s not found; allowing %s\n' \
        "$ALLOWLIST" "${common_name:-unknown}" >&2
    exit 0
fi

if [ ! -r "$ALLOWLIST" ]; then
    log_reject
    exit 1
fi

if [ -z "$GUI" ]; then
    log_reject
    exit 1
fi

if "$TR" -d '\r' < "$ALLOWLIST" | "$AWK" -v gui="$GUI" '
    { sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "") }
    /^$/ { next }
    /^#/ { next }
    $0 == gui { found = 1; exit }
    index(gui, $0 "_") == 1 {
        suffix = substr(gui, length($0) + 2)
        if (suffix ~ /^[0-9]/ || suffix ~ /^[vV][0-9]/) {
            found = 1
            exit
        }
    }
    END { exit(found ? 0 : 1) }
'; then
    exit 0
fi

log_reject
exit 1
CHECKER_EOF
chmod 755 "$TMP_CHECKER"
mv "$TMP_CHECKER" "$CHECKER_FS"
TMP_CHECKER=""

BACKUP_FILE=""
if [ "$NEED_SCRIPT_SECURITY" -eq 1 ] || [ "$NEED_CC" -eq 1 ]; then
    mkdir -p "$BACKUP_DIR_FS"
    chmod 700 "$BACKUP_DIR_FS"
    BACKUP_FILE="$BACKUP_DIR_FS/server.conf.$(date +%Y%m%d-%H%M%S).$$.bak"
    cp -a "$CONF_FS" "$BACKUP_FILE"

    if [ "$NEED_SCRIPT_SECURITY" -eq 1 ]; then
        printf '\n# Added by %s\nscript-security 2\n' "$APP_NAME" >> "$CONF_FS"
    fi
    if [ "$NEED_CC" -eq 1 ]; then
        printf '\n# Added by %s\n%s\n' "$APP_NAME" "$CC_LINE" >> "$CONF_FS"
    fi
fi

if [ -z "$TARGET" ]; then
    if [ "$RESTART_MODE" = "ask" ]; then
        if [ -t 0 ]; then
            printf '\nRestart %s now to activate? This disconnects current clients. [y/N]: ' "$SERVICE"
            read -r answer || true
            case "$answer" in
                y|Y|yes|YES) RESTART_MODE="yes" ;;
                *) RESTART_MODE="no" ;;
            esac
        else
            RESTART_MODE="no"
        fi
    fi

    if [ "$RESTART_MODE" = "yes" ]; then
        command -v systemctl >/dev/null 2>&1 || die "systemctl not found"
        echo "Restarting $SERVICE..."
        if ! systemctl restart "$SERVICE"; then
            if [ -n "$BACKUP_FILE" ]; then
                echo "Restart failed; restoring $BACKUP_FILE" >&2
                cp -a "$BACKUP_FILE" "$CONF_FS"
                systemctl restart "$SERVICE" || true
            fi
            die "OpenVPN restart failed"
        fi
        sleep 2
        if ! systemctl is-active --quiet "$SERVICE"; then
            if [ -n "$BACKUP_FILE" ]; then
                echo "OpenVPN is not active; restoring $BACKUP_FILE" >&2
                cp -a "$BACKUP_FILE" "$CONF_FS"
                systemctl restart "$SERVICE" || true
            fi
            die "OpenVPN is not active after restart"
        fi
        echo "OpenVPN restarted and active."
    fi
fi

echo
echo "App filter installed."
echo "  checker:   $CHECKER"
echo "  allowlist: $ALLOWLIST"
echo "  packages:"
printf '    %s\n' "${FINAL_PACKAGES[@]}"
if [ -n "$BACKUP_FILE" ]; then
    echo "  backup:    $BACKUP_FILE"
fi

if [ -z "$TARGET" ] && [ "$RESTART_MODE" != "yes" ]; then
    echo
    echo "Not restarted yet. It will activate on the next OpenVPN restart"
    echo "(the server also reboots daily at 03:30)."
fi

echo
echo "To add more packages later, add one package name per line to:"
echo "  $ALLOWLIST"
echo "No restart is needed for allowlist changes."
