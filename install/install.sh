#!/bin/bash
# F5Backup fresh installation. Run from a complete release checkout.
# Web server configuration and upgrades are deliberately administrator-managed.
set -Eeuo pipefail
umask 027

# -------------------- Defaults --------------------
BASE_DIR=/opt/f5backup
BACKUP_USER=f5backup
BACKUP_GROUP=f5backup
WEB_GROUP=www-data
PYTHON_INTERPRETER=python3.15
APP_VERSION=""
NON_INTERACTIVE=no
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(dirname -- "$SCRIPT_DIR")
SOURCE_DIR="$REPO_DIR/src"
INSTALL_DIR="$SCRIPT_DIR"
METADATA_DIR=/etc/f5backup
UNIT_DIR=/etc/systemd/system
UNITS=(f5backup-api.service f5backup.service f5backup.timer)
STAGE="argument parsing"
declare -A PROVIDED=()

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

stage() {
    STAGE="$1"
    printf '\n--- %s ---\n' "$STAGE"
}

trap 'printf "ERROR: %s failed at line %s (exit %s). Installation may be incomplete. Inspect before retrying.\n" "$STAGE" "$LINENO" "$?" >&2' ERR

usage() {
    cat <<'HELP'
Usage: install.sh [options]

Fresh installation only. Existing installations will not be overwritten.

  --base-dir PATH       Application directory (default /opt/f5backup)
  --backup-user USER    Service account (default f5backup)
  --backup-group GROUP  Service group (default f5backup)
  --web-group GROUP     Existing web/PHP runtime group (default www-data)
  --python COMMAND      Python interpreter (default python3.15)
  --version VERSION     Release version, if no VERSION file is supplied
  --non-interactive     Use supplied values and defaults without prompting
  --help                Show this help

No web server, PHP configuration, firewall or SELinux policy is modified.
HELP
}

while (( $# )); do
    case "$1" in
        --help) usage; exit 0 ;;
        --non-interactive) NON_INTERACTIVE=yes; shift; continue ;;
        --base-dir) variable=BASE_DIR ;;
        --backup-user) variable=BACKUP_USER ;;
        --backup-group) variable=BACKUP_GROUP ;;
        --web-group) variable=WEB_GROUP ;;
        --python) variable=PYTHON_INTERPRETER ;;
        --version) variable=APP_VERSION ;;
        *) fail "Unknown option: $1 (see --help)" ;;
    esac
    [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || fail "Missing value for $1"
    printf -v "$variable" '%s' "$2"
    PROVIDED[$variable]=yes
    shift 2
done

[[ $EUID -eq 0 ]] || fail "Run as root or with sudo."

# -------------------- Collect configuration --------------------
if [[ -z "$APP_VERSION" && -f "$SCRIPT_DIR/VERSION" ]]; then
    APP_VERSION=$(<"$SCRIPT_DIR/VERSION")
elif [[ -z "$APP_VERSION" && -f "$SOURCE_DIR/VERSION" ]]; then
    APP_VERSION=$(<"$SOURCE_DIR/VERSION")
fi

prompt() {
    local variable="$1" label="$2" answer
    [[ ${PROVIDED[$variable]:-no} == yes ]] && return 0
    read -r -p "$label [${!variable}]: " answer || fail "Input cancelled."
    if [[ -n "$answer" ]]; then
        printf -v "$variable" '%s' "$answer"
    fi
}

if [[ "$NON_INTERACTIVE" == no ]]; then
    [[ -t 0 ]] || fail "Interactive input unavailable; use --non-interactive."
    stage "Installation configuration"
    prompt BASE_DIR "Application directory"
    prompt BACKUP_USER "Backup service user"
    prompt BACKUP_GROUP "Backup service group"
    prompt WEB_GROUP "Web/PHP runtime group"
    prompt PYTHON_INTERPRETER "Python interpreter"
    if [[ -z "$APP_VERSION" ]]; then
        prompt APP_VERSION "Application release version"
    fi
fi

# Restrict paths and account names to safe, conventional values. This also
# keeps systemd template substitution and installation metadata unambiguous.
[[ "$BASE_DIR" =~ ^/[a-zA-Z0-9._/-]+$ && "$BASE_DIR" != / ]] || fail "Invalid application path."
[[ "$BASE_DIR" != */ && "$BASE_DIR" != *//* ]] || fail "Use a normalized path without a trailing slash."
[[ ! "$BASE_DIR" =~ (^|/)\.{1,2}(/|$) ]] || fail "Relative path components are not allowed."
for name in "$BACKUP_USER" "$BACKUP_GROUP" "$WEB_GROUP"; do
    [[ "$name" =~ ^[a-z_][a-z0-9_-]*$ ]] || fail "Invalid account/group name: $name"
done
[[ "$BACKUP_USER" != root && "$BACKUP_GROUP" != root && "$WEB_GROUP" != root ]] || fail "Root accounts/groups are not supported."
[[ "$BACKUP_GROUP" != "$WEB_GROUP" ]] || fail "Use separate backup and web groups to protect private application data."
[[ "$APP_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9.+_-]*$ ]] || fail "Supply a valid release version using VERSION or --version."

# -------------------- Preflight checks --------------------
stage "Prerequisite validation"
for command in sqlite3 openssl systemctl systemd-analyze runuser getent id useradd groupadd install find sed realpath stat; do
    command -v "$command" >/dev/null || fail "Required command not found: $command"
done
PYTHON_BIN=$(command -v "$PYTHON_INTERPRETER") || fail "Python interpreter not found."
PYTHON_BIN=$(realpath -e -- "$PYTHON_BIN")
[[ "$PYTHON_BIN" =~ ^/[a-zA-Z0-9._/-]+$ ]] || fail "Unsupported Python interpreter path."
"$PYTHON_BIN" -c 'import sys; sys.exit( not (3, 10) <= sys.version_info[:2] <= (3, 15))' || fail "This installer requires Python 3.15."
"$PYTHON_BIN" -c 'import venv' || fail "Python venv is unavailable. Install the appropriate venv package."
"$PYTHON_BIN" -c 'import ensurepip' || fail "Python ensurepip is unavailable. Install the appropriate venv/ensurepip package."
"$PYTHON_BIN" --version
echo -n "sqlite3 "
sqlite3 --version
VENV_DIR="$BASE_DIR/.venv_${PYTHON_INTERPRETER//./}"
VENV_PYTHON="$VENV_DIR/bin/$PYTHON_INTERPRETER"

# PHP CLI is only a proxy for the web runtime; it may not be installed.
if command -v php >/dev/null; then
    php -r 'exit(extension_loaded("pdo_sqlite") ? 0 : 1);' || fail "PHP CLI lacks PDO SQLite."
    printf 'PHP CLI PDO SQLite check passed.\n'
else
    warn "PHP CLI not found. Verify PHP and PDO SQLite in the web runtime before deploying the UI."
fi

[[ -d /run/systemd/system ]] || fail "A running systemd system is required."
for file in "$SOURCE_DIR/requirements.txt" "$SOURCE_DIR/api.py" "$SOURCE_DIR/f5backup.py" "$SOURCE_DIR/passwd.sh" "$SOURCE_DIR/lib/EncryptionManager.py" "$INSTALL_DIR/maindb.txt" "$INSTALL_DIR/uidb.txt" "$INSTALL_DIR/openssl.cnf"; do
    [[ -s "$file" ]] || fail "Missing or empty release file: $file"
done
for directory in lib ui redirect; do
    [[ -d "$SOURCE_DIR/$directory" ]] || fail "Missing release directory: $directory"
done
for unit in "${UNITS[@]}"; do
    [[ -s "$INSTALL_DIR/systemd/$unit" ]] || fail "Missing systemd template: $unit"
done
[[ -z $(find "$SOURCE_DIR" -type l -print -quit) ]] || fail "Unexpected symbolic link in release source."
echo "Validation passed..."

stage "Fresh installation safety checks"
BASE_DIR=$(realpath -m -- "$BASE_DIR")

[[ "$BASE_DIR" != "$REPO_DIR" ]] \
    || fail "Application directory cannot be the repository root."

[[ "$BASE_DIR" != "$SOURCE_DIR" && "$BASE_DIR" != "$SOURCE_DIR/"* ]] \
    || fail "Application directory cannot be within the source directory."

[[ ! -e "$METADATA_DIR" && ! -L "$METADATA_DIR" ]] \
    || fail "Installation metadata already exists: $METADATA_DIR"

if [[ -e "$BASE_DIR" ]]; then
    [[ -d "$BASE_DIR" ]] \
        || fail "Application path is not a directory."

    [[ -z $(find "$BASE_DIR" -mindepth 1 -maxdepth 1 -print -quit) ]] \
        || fail "Application directory is not empty."
fi

for unit in "${UNITS[@]}"; do
    [[ ! -e "$UNIT_DIR/$unit" && ! -L "$UNIT_DIR/$unit" ]] || fail "Existing systemd unit: $unit"
    load_state=$(systemctl show -p LoadState --value "$unit")
    [[ "$load_state" == not-found ]] || fail "Systemd already knows about $unit ($load_state)."
done

getent group "$WEB_GROUP" >/dev/null || fail "Web group does not exist: $WEB_GROUP"
[[ $(getent group "$WEB_GROUP" | cut -d: -f3) != 0 ]] || fail "Web group must not have GID 0."
if getent group "$BACKUP_GROUP" >/dev/null; then
    [[ $(getent group "$BACKUP_GROUP" | cut -d: -f3) != 0 ]] || fail "Backup group must not have GID 0."
fi

REUSE_USER=no
if getent passwd "$BACKUP_USER" >/dev/null; then
    REUSE_USER=yes
    [[ $(id -u "$BACKUP_USER") != 0 ]] || fail "Service user must not have UID 0."
    [[ $(id -gn "$BACKUP_USER") == "$BACKUP_GROUP" ]] || fail "Existing service user has a different primary group."
    account_shell=$(getent passwd "$BACKUP_USER" | cut -d: -f7)
    warn "Existing service account will be reused: $BACKUP_USER"
else
    [[ -x /bin/bash ]] || fail "Missing /bin/bash."
fi
echo "safety checks passed..."

stage "Installation summary"
printf '%-24s %s\n' 'Release:' "$APP_VERSION" 'Application directory:' "$BASE_DIR" 'Backup user:' "$BACKUP_USER" 'Backup group:' "$BACKUP_GROUP" 'Web group:' "$WEB_GROUP" 'Python:' "$PYTHON_BIN" 'Virtual environment:' "$VENV_DIR" 'Metadata:' "$METADATA_DIR/install.conf" 'Web configuration:' 'Manual (not modified)'
if [[ "$NON_INTERACTIVE" == no ]]; then
    read -r -p 'Proceed with fresh installation? [y/N]: ' answer
    [[ "$answer" == y || "$answer" == Y ]] || fail "Installation cancelled."
fi

# -------------------- Install application --------------------
stage "Service account and directories"
if ! getent group "$BACKUP_GROUP" >/dev/null; then
    groupadd --system "$BACKUP_GROUP"
fi
if [[ "$REUSE_USER" == no ]]; then
    useradd -r -s /bin/bash -g "$BACKUP_GROUP" "$BACKUP_USER"
fi
install -d -m 0755 -o root -g root "$BASE_DIR"
install -d -m 0700 -o root -g root "$METADATA_DIR"
# Record an incomplete installation early so failed runs cannot silently retry.
printf 'INSTALL_STATUS=incomplete\n' > "$METADATA_DIR/install.conf"
chmod 0600 "$METADATA_DIR/install.conf"

stage "Application files"
cp -R -- "$SOURCE_DIR/." "$BASE_DIR/"
for directory in devices db log pid; do
    install -d -m 0770 -o "$BACKUP_USER" -g "$BACKUP_GROUP" "$BASE_DIR/$directory"
done
install -d -m 0700 -o "$BACKUP_USER" -g "$BACKUP_GROUP" "$BASE_DIR/.keystore"

stage "Ownership and permissions"
# Keep the original service-account ownership model, but distinguish files
# from directories and restrict web access to the paths shared by the UI.
chown -R "$BACKUP_USER:$BACKUP_GROUP" "$BASE_DIR"
chown root:root "$BASE_DIR"
chmod 0755 "$BASE_DIR"
find "$BASE_DIR" -mindepth 1 -type d -exec chmod 0770 {} +
find "$BASE_DIR" -type f -exec chmod 0660 {} +
chmod 0700 "$BASE_DIR/.keystore"
find "$BASE_DIR" -maxdepth 1 -type f -name '*.py' -exec chmod 0740 {} +
chmod 0700 "$BASE_DIR/passwd.sh"
for directory in devices ui redirect; do
    chown -R "$BACKUP_USER:$WEB_GROUP" "$BASE_DIR/$directory"
    find "$BASE_DIR/$directory" -type d -exec chmod 2770 {} +
    find "$BASE_DIR/$directory" -type f -exec chmod 0660 {} +
done
chown "$BACKUP_USER:$WEB_GROUP" "$BASE_DIR/log"
chmod 2770 "$BASE_DIR/log"
# SQLite and keys remain private to the backend, as in the original installer.

as_backup() {
    runuser -u "$BACKUP_USER" -- "$@"
}

stage "Database initialization"
for database in main ui; do
    [[ ! -e "$BASE_DIR/db/$database.db" ]] || fail "Unexpected existing database: $database.db"
    as_backup sqlite3 -bail "$BASE_DIR/db/$database.db" < "$INSTALL_DIR/${database}db.txt"
    [[ $(as_backup sqlite3 "$BASE_DIR/db/$database.db" 'PRAGMA integrity_check;') == ok ]] || fail "Database integrity check failed: $database"
    chmod 0660 "$BASE_DIR/db/$database.db"
done

stage "API TLS certificate"
#------------- Generate self-signed API certificate -------------
# OpenSSL runs as the service account; root supplies the configuration on stdin.
as_backup openssl req -x509 -nodes \
    -config "$INSTALL_DIR/openssl.cnf" \
    -days 3650 \
    -newkey rsa:3072 \
    -keyout "$BASE_DIR/.keystore/f5backup.key" \
    -out "$BASE_DIR/.keystore/f5backup.crt"
chown "$BACKUP_USER:$BACKUP_GROUP" "$BASE_DIR/.keystore/f5backup.key" "$BASE_DIR/.keystore/f5backup.crt"
chmod 0400 "$BASE_DIR/.keystore/f5backup.key" "$BASE_DIR/.keystore/f5backup.crt"

stage "Python virtual environment"
# The application root is root-owned; create the venv directory for its owner.
install -d -m 0750 -o "$BACKUP_USER" -g "$BACKUP_GROUP" "$VENV_DIR"
as_backup "$PYTHON_BIN" -m venv "$VENV_DIR"
as_backup "$VENV_PYTHON" -m pip --version
as_backup "$VENV_PYTHON" -m pip install -r "$BASE_DIR/requirements.txt"
as_backup "$VENV_PYTHON" -m pip check

stage "Backup encryption key"
as_backup "$VENV_PYTHON" - "$BASE_DIR" <<'PYTHON'
import sys
from pathlib import Path

base_dir = Path(sys.argv[1])
sys.path.insert(0, str(base_dir))
from lib.EncryptionManager import EncryptionManager

EncryptionManager.generate_key(str(base_dir / '.keystore' / 'backup.key'))
PYTHON
[[ -s "$BASE_DIR/.keystore/backup.key" ]] || fail "Backup key generation failed."
chmod 0600 "$BASE_DIR/.keystore/backup.key"

# -------------------- Systemd --------------------
stage "Systemd unit configuration"
printf '%s\n' "$APP_VERSION" > "$BASE_DIR/VERSION"
chown root:root "$BASE_DIR/VERSION"
chmod 0644 "$BASE_DIR/VERSION"
for unit in "${UNITS[@]}"; do
    sed -e "s|%working_directory%|$BASE_DIR|g" \
        -e "s|%backup_user%|$BACKUP_USER|g" \
        -e "s|%backup_group%|$BACKUP_GROUP|g" \
        -e "s|%python_bin%|$VENV_PYTHON|g" \
        "$INSTALL_DIR/systemd/$unit" > "$UNIT_DIR/$unit"

    chmod 0644 "$UNIT_DIR/$unit"
    chown root:root "$UNIT_DIR/$unit"
done

systemd-analyze verify "${UNITS[@]/#/$UNIT_DIR/}"
systemctl daemon-reload
systemctl enable --now f5backup-api.service
systemctl enable --now f5backup.timer

stage "Installation validation"
systemctl is-active --quiet f5backup-api.service
systemctl is-active --quiet f5backup.timer
systemctl is-enabled --quiet f5backup-api.service
systemctl is-enabled --quiet f5backup.timer

stage "Installation metadata"
# Root-controlled metadata, separate from the service-owned application files.
# Values are data, not shell code; future update.sh should parse rather than source.
{
    printf '%s=%s\n' \
        INSTALL_STATUS complete \
        INSTALL_VERSION "$APP_VERSION" \
        CURRENT_VERSION "$APP_VERSION" \
        INSTALL_DATE "$(date -u +%FT%TZ)" \
        BASE_DIR "$BASE_DIR" \
        BACKUP_USER "$BACKUP_USER" \
        BACKUP_GROUP "$BACKUP_GROUP" \
        WEB_GROUP "$WEB_GROUP" \
        PYTHON_BIN "$PYTHON_BIN" \
        VENV_DIR "$VENV_DIR" \
        WEB_CONFIG_MANAGED no
} > "$METADATA_DIR/install.conf.tmp"
chmod 0600 "$METADATA_DIR/install.conf.tmp"
mv -- "$METADATA_DIR/install.conf.tmp" "$METADATA_DIR/install.conf"

stage "Installation completed"
printf 'Application: %s\nMetadata: %s/install.conf\n' "$BASE_DIR" "$METADATA_DIR"
cat <<'NEXT'
The API service and backup timer are enabled and active.

Remaining administrator actions:
  - Configure the web server using the F5Backup deployment documentation.
  - Verify PHP PDO SQLite in the actual web runtime.
  - Configure web TLS, firewall and SELinux/AppArmor policy as appropriate.
  - Verify UI access, configure backup credentials and test a backup.

No web server or PHP configuration has been modified.
NEXT
