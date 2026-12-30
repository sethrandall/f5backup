#!/bin/bash
# F5Backup legacy-to-4.0 upgrade. Run from a complete release checkout.
set -Eeuo pipefail
umask 077

# -------------------- Defaults --------------------
BASE_DIR=/opt/f5backup
BACKUP_USER=f5backup
BACKUP_GROUP=f5backup
WEB_GROUP=www-data
PYTHON_INTERPRETER=python3.15
APP_VERSION=$(<"$SOURCE_DIR/VERSION")
INSTALLED_VERSION=""
NON_INTERACTIVE=no
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(dirname -- "$SCRIPT_DIR")
SOURCE_DIR="$REPO_DIR/src"
INSTALL_DIR="$SCRIPT_DIR"
INSTALL_SCRIPT="$INSTALL_DIR/install.sh"
METADATA_DIR=/etc/f5backup
UNIT_DIR=/etc/systemd/system
ARCHIVE_DIR=""
ARCHIVE_FILE=""
ARCHIVE_VERIFIED=no
INSTALL_ALLOWANCE_BYTES=$((250 * 1024 * 1024))
LEGACY_UNITS=(f5backup.service backupapi.service)
LEGACY_INIT_SCRIPTS=(/etc/init.d/f5backup /etc/init.d/backupapi)
UNITS=(f5backup-api.service f5backup.service f5backup.timer)
RESTORE_DIRS=(db devices log .keystore)
STAGE="argument parsing"
VALIDATION_ERRORS=0
DETECTED_INIT_SCRIPTS=()
DETECTED_SYSTEMD_UNITS=()

declare -A PROVIDED=()

validation_error() {
    printf 'ERROR: %s\n' "$*" >&2
    VALIDATION_ERRORS=$((VALIDATION_ERRORS + 1))
}

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    if (( VALIDATION_ERRORS > 0 )); then
        VALIDATION_ERRORS=$((VALIDATION_ERRORS + 1))
        printf 'Validation failed with %s error(s). Correct the above errors and try again.\n' "$VALIDATION_ERRORS" >&2
    fi
    recovery_message
    exit 1
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

stage() {
    STAGE="$1"
    printf '\n--- %s ---\n' "$STAGE"
}

recovery_message() {
    if [[ "$ARCHIVE_VERIFIED" == yes ]]; then
        printf 'Verified legacy archive: %s\nInspect the installation before retrying. Manual recovery may be required.\n' "$ARCHIVE_FILE" >&2
    elif [[ -n "$ARCHIVE_FILE" ]]; then
        printf 'Archive not verified: %s\nDo not use it for recovery without validation.\n' "$ARCHIVE_FILE" >&2
    fi
}

trap 'rc=$?; printf "ERROR: %s failed at line %s (exit %s).\n" "$STAGE" "$LINENO" "$rc" >&2; recovery_message; exit "$rc"' ERR

usage() {
    cat <<'HELP'
Usage: update.sh [options]

Upgrade a legacy F5Backup installation to 4.0.
  --base-dir PATH       Existing application directory
  --backup-user USER    Backup service account
  --backup-group GROUP  Backup service group
  --web-group GROUP     Web/PHP runtime group
  --python COMMAND      Python interpreter
  --archive-dir PATH    Existing directory for the legacy archive (required)
  --non-interactive     Use supplied values and defaults without prompting
  --help                Show this help

Prevent UI access and make an independent backup before running.
Backup credentials must be reentered after upgrading.
HELP
}

prompt() {
    local variable="$1" label="$2" answer
    [[ ${PROVIDED[$variable]:-no} == yes ]] && return 0
    read -r -p "$label [${!variable}]: " answer || fail "Input cancelled."
    if [[ -n "$answer" ]]; then
        printf -v "$variable" '%s' "$answer"
    fi
}

read_metadata() {
    local key value variable
    local file="$METADATA_DIR/install.conf"
    [[ -e "$METADATA_DIR" || -L "$METADATA_DIR" ]] || return 0
    [[ -d "$METADATA_DIR" && ! -L "$METADATA_DIR" && -f "$file" && ! -L "$file" ]] \
        || fail "Existing metadata is invalid; inspect it manually."
    [[ $(stat -c '%u:%a' "$METADATA_DIR") == 0:700 && $(stat -c '%u:%a' "$file") == 0:600 ]] \
        || fail "Unsafe metadata ownership or permissions."
    [[ $(sed -n 's/^INSTALL_STATUS=//p' "$file") == complete ]] \
        || fail "Existing installation metadata is not complete."
    [[ -z $(find "$METADATA_DIR" -mindepth 1 -maxdepth 1 ! -name install.conf -print -quit) ]] \
        || fail "Unexpected files in metadata directory."
    while IFS='=' read -r key value; do
        case "$key" in
            BASE_DIR|BACKUP_USER|BACKUP_GROUP|WEB_GROUP) variable="$key" ;;
            *) continue ;;
        esac
        if [[ ${PROVIDED[$variable]:-no} != yes && -n "$value" ]]; then
            printf -v "$variable" '%s' "$value"
        fi
    done < "$file"
}

# Read mountinfo directly; its fifth field is the escaped mount path.
check_mounts() {
    local a b c d target rest
    while read -r a b c d target rest; do
        printf -v target '%b' "$target"
        [[ "$target" != "$BASE_DIR/"* ]] || fail "Nested mount: $target"
    done < /proc/self/mountinfo
}

check_legacy_processes() {
    local pid cwd arg
    local proc
    for proc in /proc/[0-9]*; do
        pid=${proc##*/}
        [[ -r "$proc/cmdline" ]] || continue
        cwd=$(readlink "$proc/cwd" 2>/dev/null) || cwd=""
        while IFS= read -r -d '' arg; do
            case "$arg" in
                "$BASE_DIR/api.py"|"$BASE_DIR/f5backup.py") fail "Legacy process still running: PID $pid" ;;
                api.py|f5backup.py|./api.py|./f5backup.py)
                    [[ "$cwd" != "$BASE_DIR" ]] || fail "Legacy process still running: PID $pid" ;;
            esac
        done < "$proc/cmdline" 2>/dev/null || true
    done
}


main() {
    local variable answer unit file directory load_state name
    while (( $# )); do
        case "$1" in
            --help) usage; exit 0 ;;
            --non-interactive) NON_INTERACTIVE=yes; shift; continue ;;
            --base-dir) variable=BASE_DIR ;;
            --backup-user) variable=BACKUP_USER ;;
            --backup-group) variable=BACKUP_GROUP ;;
            --web-group) variable=WEB_GROUP ;;
            --python) variable=PYTHON_INTERPRETER ;;
            --archive-dir) variable=ARCHIVE_DIR ;;
            *) fail "Unknown option: $1 (see --help)" ;;
        esac
        [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || fail "Missing value for $1"
        printf -v "$variable" '%s' "$2"
        PROVIDED[$variable]=yes
        shift 2
    done

    [[ $EUID -eq 0 ]] || fail "Run as root or with sudo."
    

    stage "Installation discovery"
    read_metadata
    if [[ "$NON_INTERACTIVE" == no ]]; then
        [[ -t 0 ]] || fail "Interactive input unavailable."
        prompt BASE_DIR "Application directory"
        prompt BACKUP_USER "Backup service user"
        prompt BACKUP_GROUP "Backup service group"
        prompt WEB_GROUP "Web/PHP runtime group"
        prompt PYTHON_INTERPRETER "Python interpreter"
        prompt ARCHIVE_DIR "Legacy archive destination"
    fi
    [[ "$APP_VERSION" == 4.0 ]] || fail "Only target release 4.0 is supported."
    [[ "$BASE_DIR" =~ ^/[a-zA-Z0-9._/-]+$ && "$BASE_DIR" != / ]] || fail "Invalid application path."
    [[ "$BASE_DIR" == "$(realpath -e -- "$BASE_DIR")" && -d "$BASE_DIR" ]] || fail "Use an existing canonical application directory."
    case "$BASE_DIR" in
        /bin|/boot|/dev|/etc|/home|/lib|/lib64|/media|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|/etc/*|/usr/*|/dev/*|/proc/*|/sys/*|/run/*|/boot/*) fail "Protected application path." ;;
    esac
    [[ "$BASE_DIR" != "$REPO_DIR" && "$REPO_DIR" != "$BASE_DIR/"* && "$BASE_DIR" != "$REPO_DIR/"* ]] || fail "Application and repository overlap."
    if [[ -f "$METADATA_DIR/install.conf" ]]; then
        [[ $(sed -n 's/^BASE_DIR=//p' "$METADATA_DIR/install.conf") == "$BASE_DIR" ]] || fail "Metadata points to another installation."
    fi
    for name in "$BACKUP_USER" "$BACKUP_GROUP" "$WEB_GROUP"; do
        [[ "$name" =~ ^[a-z_][a-z0-9_-]*$ ]] || validation_error "Invalid account/group name: $name"
    done
    [[ "$BACKUP_USER" != root && "$BACKUP_GROUP" != root && "$WEB_GROUP" != root ]] || validation_error "Root accounts/groups are not supported."
    [[ "$BACKUP_GROUP" != "$WEB_GROUP" ]] || validation_error "Use separate backup and web groups to protect private application data."


    # -------------------- Preflight checks --------------------
    stage "Prerequisite validation"
    for command in sqlite3 openssl systemctl systemd-analyze runuser getent id useradd groupadd install find sed realpath stat; do
        command -v "$command" >/dev/null || validation_error "Required command not found: $command"
    done
    PYTHON_BIN=$(command -v "$PYTHON_INTERPRETER") || fail "Python interpreter not found."
    PYTHON_BIN=$(realpath -e -- "$PYTHON_BIN")
    [[ "$PYTHON_BIN" =~ ^/[a-zA-Z0-9._/-]+$ ]] || fail "Unsupported Python interpreter path."
    "$PYTHON_BIN" -c 'import sys; sys.exit( not (3, 10) <= sys.version_info[:2] <= (3, 15))' || validation_error "F5Backup requires Python 3.10 through 3.15."
    "$PYTHON_BIN" -c 'import venv' || validation_error "Python venv is unavailable. Install the appropriate venv package."
    "$PYTHON_BIN" -c 'import ensurepip' || validation_error "Python ensurepip is unavailable. Install the appropriate venv/ensurepip package."
    "$PYTHON_BIN" --version

    if command -v sqlite3 >/dev/null; then
        echo -n "sqlite3 "
        sqlite3 --version
    fi
    VENV_DIR="$BASE_DIR/.venv_${PYTHON_INTERPRETER//./}"
    VENV_PYTHON="$VENV_DIR/bin/python3"

    # PHP CLI is only a proxy for the web runtime; it may not be installed.
    if command -v php >/dev/null; then
        php -r 'exit(extension_loaded("pdo_sqlite") ? 0 : 1);' || validation_error "PHP CLI lacks PDO SQLite."
        php -r 'exit(extension_loaded("curl") ? 0 : 1);' || validation_error "PHP curl extension is required."
    else
        warn "PHP CLI not found. Verify PHP and PDO SQLite in the web runtime before deploying the UI."
    fi

    [[ -d /run/systemd/system ]] || validation_error "A running systemd system is required."
    for file in "$SOURCE_DIR/requirements.txt" "$SOURCE_DIR/api.py" "$SOURCE_DIR/f5backup.py" "$SOURCE_DIR/passwd.sh" "$SOURCE_DIR/lib/EncryptionManager.py" "$INSTALL_DIR/maindb.txt" "$INSTALL_DIR/uidb.txt" "$INSTALL_DIR/openssl.cnf"; do
        [[ -s "$file" ]] || validation_error "Missing or empty release file: $file"
    done
    for directory in lib ui redirect; do
        [[ -d "$SOURCE_DIR/$directory" ]] || validation_error "Missing release directory: $directory"
    done

    for unit in "${UNITS[@]}"; do
        [[ -s "$INSTALL_DIR/systemd/$unit" ]] || validation_error "Missing systemd template: $unit"
    done
    
    [[ -z $(find "$SOURCE_DIR" -type l -print -quit) ]] || validation_error "Unexpected symbolic link in release source."
    [[ -f "$INSTALL_SCRIPT" ]] || validation_error "Missing install.sh."
    [[ "$PYTHON_INTERPRETER" =~ ^[a-zA-Z0-9._-]+$ ]] || validation_error "Use a Python command name, not a path (installer venv naming limitation)."
    
    getent passwd "$BACKUP_USER" >/dev/null || validation_error "Legacy service account not found."
    [[ $(id -u "$BACKUP_USER") != 0 && $(id -gn "$BACKUP_USER") == "$BACKUP_GROUP" ]] || validation_error "Invalid legacy service account/group."
    for name in "$BACKUP_GROUP" "$WEB_GROUP"; do
        getent group "$name" >/dev/null || validation_error "Missing group: $name"
        [[ $(getent group "$name" | cut -d: -f3) != 0 ]] || validation_error "Root group not supported."
    done
    for name in tar du df readlink sha256sum sync mktemp; do
        command -v "$name" >/dev/null || validation_error "Missing command: $name"
    done


    stage "Legacy installation validation"
    if [[ -f "$BASE_DIR/VERSION" ]]; then
        INSTALLED_VERSION=$(<"$BASE_DIR/VERSION")
    elif [[ -f "$BASE_DIR/version" ]]; then
        INSTALLED_VERSION=$(<"$BASE_DIR/version")
    else
        INSTALLED_VERSION=unknown
        warn "Legacy version file not found."
    fi
    
    [[ "$INSTALLED_VERSION" == unknown || "$INSTALLED_VERSION" =~ ^[123](\.[0-9]+)*$ ]] || fail "Unsupported installed version: $INSTALLED_VERSION"
    for file in api.py f5backup.py db/main.db db/ui.db .keystore/backup.key; do
        [[ -f "$BASE_DIR/$file" && ! -L "$BASE_DIR/$file" && -s "$BASE_DIR/$file" ]] || validation_error "Missing or invalid legacy file: $file"
    done

    for directory in "${RESTORE_DIRS[@]}"; do
        [[ -d "$BASE_DIR/$directory" && ! -L "$BASE_DIR/$directory" ]] || {
            validation_error "Missing or invalid legacy directory: $directory"
            continue
        }
        [[ -z $(find "$BASE_DIR/$directory" ! -type d ! -type f -print -quit) ]] || validation_error "Unsupported special file in $directory."
    done
    [[ ! -e "$BASE_DIR/.keystore/backup.key.legacy" ]] || validation_error "Legacy key destination already exists."
    check_mounts
    
    for file in "${LEGACY_INIT_SCRIPTS[@]}"; do
        [[ -e "$file" || -L "$file" ]] || continue

        [[ -f "$file" && ! -L "$file" ]] || {
            validation_error "Invalid legacy init script: $file"
            continue
        }

        grep -Fq "$BASE_DIR/" "$file" || {
            validation_error "Legacy init script does not reference application directory: $file"
            continue
        }

        DETECTED_INIT_SCRIPTS+=("$file")
        printf 'Detected legacy init script: %s\n' "$file"
    done

    # Discover native systemd units
    for unit in "${UNITS[@]}" backupapi.service; do
        load_state=$(systemctl show -p LoadState --value "$unit")
        [[ "$load_state" != not-found ]] || continue

        source_path=$(systemctl show -p SourcePath --value "$unit")
        fragment_path=$(systemctl show -p FragmentPath --value "$unit")

        # SysV-generated units are handled separately
        case "$source_path" in
            /etc/init.d/*|/etc/rc.d/init.d/*) continue ;;
        esac

        [[ -f "$fragment_path" ]] || {
            validation_error "Unable to locate systemd unit file: $unit"
            continue
        }

        [[ "$fragment_path" == "$UNIT_DIR/$unit" ]] || fail "Unexpected systemd unit path: $fragment_path"
        DETECTED_SYSTEMD_UNITS+=("$unit")
        printf 'Detected native systemd unit: %s\n' "$unit"
    done

    # Validate SysV registration tools only when required
    if (( ${#DETECTED_INIT_SCRIPTS[@]} > 0 )); then
        if ! command -v chkconfig >/dev/null && ! command -v update-rc.d >/dev/null; then
            validation_error "No supported SysV registration tool found."
        fi
    fi

    # Report installations without registered services
    if (( ${#DETECTED_INIT_SCRIPTS[@]} == 0 && ${#DETECTED_SYSTEMD_UNITS[@]} == 0 )); then
        warn "No recognized F5Backup services found."
        warn "Ensure all legacy F5Backup processes are stopped before upgrading."
    fi

    stage "Archive destination and disk space"
    [[ -n "$ARCHIVE_DIR" && -d "$ARCHIVE_DIR" ]] || fail "Supply an existing archive directory."
    ARCHIVE_DIR=$(realpath -e -- "$ARCHIVE_DIR") || fail "Unable to resolve archive directory."
    [[ "$ARCHIVE_DIR" != "$BASE_DIR" && "$ARCHIVE_DIR" != "$BASE_DIR/"* && "$ARCHIVE_DIR" != "$METADATA_DIR" && "$ARCHIVE_DIR" != "$METADATA_DIR/"* ]] || validation_error "Archive must be outside directories being removed."

    if (( VALIDATION_ERRORS > 0 )); then
        fail "Validation failed."
    fi

    local legacy_bytes persistent_bytes archive_bytes archive_free app_free same_fs
    legacy_bytes=$(du -sb -- "$BASE_DIR" | cut -f1)
    persistent_bytes=$(du -sb -- "${RESTORE_DIRS[@]/#/$BASE_DIR/}" | awk '{s+=$1} END {printf "%.0f\n",s}')
    # Allow for tar headers, padding and filesystem allocation; estimate only.
    archive_bytes=$((legacy_bytes + $(find "$BASE_DIR" -printf x | wc -c) * 2048 + 16 * 1024 * 1024))
    archive_free=$(df -B1 --output=avail "$ARCHIVE_DIR" | tail -1)
    app_free=$(df -B1 --output=avail "$BASE_DIR" | tail -1)
    same_fs=no
    [[ $(stat -c %d "$BASE_DIR") != "$(stat -c %d "$ARCHIVE_DIR")" ]] || same_fs=yes
    (( archive_free >= archive_bytes )) || validation_error "Insufficient space for legacy archive."
    local reclaimed_bytes required_bytes
    reclaimed_bytes=$(du -s -B1 -- "$BASE_DIR" | cut -f1)
    required_bytes=$((persistent_bytes + INSTALL_ALLOWANCE_BYTES))
    [[ "$same_fs" != yes ]] || required_bytes=$((required_bytes + archive_bytes))
    (( app_free + reclaimed_bytes >= required_bytes )) || validation_error "Insufficient estimated space for restored installation."

    if (( VALIDATION_ERRORS > 0 )); then
        fail "Validation failed."
    fi


    stage "Upgrade summary"
    printf '%-24s %s\n' 'Installed version:' "$INSTALLED_VERSION" 'Target version:' "$APP_VERSION" 'Application:' "$BASE_DIR" 'Archive destination:' "$ARCHIVE_DIR" 'Archive estimate (bytes):' "$archive_bytes" 'Backup user:' "$BACKUP_USER" 'Backup group:' "$BACKUP_GROUP" 'Web group:' "$WEB_GROUP" 'Python:' "$PYTHON_BIN"
    echo 'The legacy application will be removed after archive verification.'
    echo 'Prevent UI access and ensure an independent backup exists before proceeding.'
    echo 'Backup and AD User credentials must be reentered after upgrading.'
    echo 'Local accounts will not be affected by the upgrade.'
    if [[ "$NON_INTERACTIVE" == no ]]; then
        read -r -p 'Proceed with upgrade? [y/N]: ' answer
        [[ "$answer" == y || "$answer" == Y ]] || fail "Upgrade cancelled."
    fi


    # Stop native systemd timers first
    for unit in "${DETECTED_SYSTEMD_UNITS[@]}"; do
        if [[ "$unit" == *.timer ]]; then
            systemctl stop "$unit" || fail "Unable to stop timer: $unit"
        fi
    done

    # Stop native systemd services
    for unit in "${DETECTED_SYSTEMD_UNITS[@]}"; do
        systemctl stop "$unit" || fail "Unable to stop unit: $unit"

        if systemctl is-active --quiet "$unit"; then
            fail "Unit remains active: $unit"
        fi
    done

    # Stop legacy SysV services
    for file in "${DETECTED_INIT_SCRIPTS[@]}"; do
        name=$(basename "$file")
        service "$name" stop || fail "Unable to stop legacy service: $name"

        if systemctl is-active --quiet "$name.service"; then
            fail "Legacy service remains active: $name"
        fi
    done

    check_legacy_processes
    
    for file in main ui; do
        [[ $(sqlite3 -bail "$BASE_DIR/db/$file.db" 'PRAGMA integrity_check;') == ok ]] || fail "Legacy database integrity check failed: $file"
    done


    stage "Archive legacy installation"
    local -a archive_members=("${BASE_DIR#/}")
    local file link unit fragment_path

    # Preserve detected SysV init scripts
    for file in "${DETECTED_INIT_SCRIPTS[@]}"; do
        archive_members+=("${file#/}")
    done

    # Preserve SysV runlevel links
    for link in /etc/rc[0-6].d/[SK][0-9][0-9]f5backup \
                /etc/rc[0-6].d/[SK][0-9][0-9]backupapi \
                /etc/rc.d/rc[0-6].d/[SK][0-9][0-9]f5backup \
                /etc/rc.d/rc[0-6].d/[SK][0-9][0-9]backupapi; do
        [[ ! -L "$link" ]] || archive_members+=("${link#/}")
    done

    # Preserve detected native systemd unit files
    for unit in "${DETECTED_SYSTEMD_UNITS[@]}"; do
        fragment_path=$(systemctl show -p FragmentPath --value "$unit")
        [[ -f "$fragment_path" ]] || fail "Unable to locate systemd unit file: $unit"
        archive_members+=("${fragment_path#/}")
    done

    # Preserve systemd registration links
    for unit in "${DETECTED_SYSTEMD_UNITS[@]}"; do
        for link in "$UNIT_DIR"/*.wants/"$unit" "$UNIT_DIR"/*.requires/"$unit"; do
            [[ ! -L "$link" ]] || archive_members+=("${link#/}")
        done
    done

    # Preserve existing installation metadata
    [[ ! -d "$METADATA_DIR" ]] || archive_members+=("${METADATA_DIR#/}")

    check_mounts

    ARCHIVE_FILE=$(mktemp "$ARCHIVE_DIR/f5backup-legacy-$(date -u +%Y%m%d-%H%M%S)-XXXXXX.tar")
    tar --create --file="$ARCHIVE_FILE" --directory=/ --one-file-system --acls --xattrs --selinux "${archive_members[@]}"
    chmod 0600 "$ARCHIVE_FILE"
    
    
    stage "Verify legacy archive"
    tar --compare --file="$ARCHIVE_FILE" --directory=/
    tar --list --file="$ARCHIVE_FILE" >/dev/null
    sha256sum "$ARCHIVE_FILE" > "$ARCHIVE_FILE.sha256"
    sync -f "$ARCHIVE_FILE"
    ARCHIVE_VERIFIED=yes
    printf 'Verified archive: %s\n' "$ARCHIVE_FILE"


    stage "Remove legacy service registrations"
    # Remove SysV service registrations
    for file in "${DETECTED_INIT_SCRIPTS[@]}"; do
        name=$(basename "$file")
        if command -v chkconfig >/dev/null; then
            chkconfig --del "$name" || fail "Unable to remove SysV registration: $name"
        else
            update-rc.d -f "$name" remove || fail "Unable to remove SysV registration: $name"
        fi
        rm -f -- "$file"
    done

    # Remove native systemd service registrations
    for unit in "${DETECTED_SYSTEMD_UNITS[@]}"; do
        fragment_path=$(systemctl show -p FragmentPath --value "$unit")
        [[ "$fragment_path" == "$UNIT_DIR/$unit" ]] || fail "Unexpected systemd unit path: $fragment_path"
        systemctl disable "$unit" || fail "Unable to disable systemd unit: $unit"
        rm -f -- "$fragment_path"
    done

    systemctl daemon-reload


    stage "Clean legacy application directory"
    check_legacy_processes
    check_mounts
    sha256sum --check "$ARCHIVE_FILE.sha256"
    
    find "$BASE_DIR" -xdev -mindepth 1 -delete
    [[ -z $(ls -A -- "$BASE_DIR") ]] || fail "Application directory not empty."
    
    if [[ -d "$METADATA_DIR" ]]; then
        rm -- "$METADATA_DIR/install.conf"
        rmdir -- "$METADATA_DIR"
    fi


    stage "Install new application"
    bash "$INSTALL_SCRIPT" --non-interactive --no-start --base-dir "$BASE_DIR" \
        --backup-user "$BACKUP_USER" --backup-group "$BACKUP_GROUP" \
        --web-group "$WEB_GROUP" --python "$PYTHON_INTERPRETER"
    [[ $(sed -n 's/^INSTALL_STATUS=//p' "$METADATA_DIR/install.conf") == staged ]] || fail "Installer did not produce staged installation."


    stage "Restore legacy data"
    local new_key_hash
    new_key_hash=$(sha256sum "$BASE_DIR/.keystore/backup.key")
    # Restore the legacy key under a different name without touching the new key.
    tar --extract --to-stdout --file="$ARCHIVE_FILE" "${BASE_DIR#/}/.keystore/backup.key" > "$BASE_DIR/.keystore/backup.key.legacy"
    
    local -a restore_members=("${RESTORE_DIRS[@]/#/${BASE_DIR#/}/}")
    tar --extract --file="$ARCHIVE_FILE" --directory=/ --no-same-owner --no-same-permissions \
        --exclude="${BASE_DIR#/}/.keystore/backup.key" "${restore_members[@]}"
    
    [[ $(sha256sum "$BASE_DIR/.keystore/backup.key") == "$new_key_hash" ]] || fail "New backup key changed during restoration."


    stage "Restore ownership and permissions"
    # Shared application data
    for directory in db devices log; do
        chown -R "$BACKUP_USER:$WEB_GROUP" "$BASE_DIR/$directory"
        find "$BASE_DIR/$directory" -type d -exec chmod 2770 {} +
        find "$BASE_DIR/$directory" -type f -exec chmod 0660 {} +
    done

    # Private keystore
    chown -R "$BACKUP_USER:$BACKUP_GROUP" "$BASE_DIR/.keystore"
    find "$BASE_DIR/.keystore" -type d -exec chmod 0700 {} +
    find "$BASE_DIR/.keystore" -type f -exec chmod 0400 {} +
    chmod 0600 "$BASE_DIR/.keystore/backup.key"



    stage "Restored data validation"
    for file in main ui; do
        [[ $(runuser -u "$BACKUP_USER" -- sqlite3 -bail "$BASE_DIR/db/$file.db" 'PRAGMA integrity_check;') == ok ]] || fail "Restored database integrity check failed: $file"
    done
    [[ -s "$BASE_DIR/.keystore/backup.key.legacy" ]] || warn "Legacy key restoration failed. The original key remains in the upgrade archive."
    [[ $(sha256sum "$BASE_DIR/.keystore/backup.key") == "$new_key_hash" ]] || fail "New backup key validation failed."


    stage "Enable and start services"
    systemctl enable --now f5backup-api.service
    systemctl enable --now f5backup.timer


    stage "Upgrade validation"
    for unit in f5backup-api.service f5backup.timer; do
        systemctl is-active --quiet "$unit"
        systemctl is-enabled --quiet "$unit"
    done

    sed -i 's/^INSTALL_STATUS=staged$/INSTALL_STATUS=complete/' "$METADATA_DIR/install.conf"
    printf '%s=%s\n' PREVIOUS_VERSION "$INSTALLED_VERSION" UPGRADE_DATE "$(date -u +%FT%TZ)" >> "$METADATA_DIR/install.conf"


    stage "Upgrade completed"
    printf 'Application: %s\nMetadata: %s/install.conf\nLegacy archive: %s\n' "$BASE_DIR" "$METADATA_DIR" "$ARCHIVE_FILE"
    cat <<'NEXT'
The API service and backup timer are enabled and active.

Remaining administrator actions:
  - Restore UI access and verify the web/PHP runtime.
  - Reenter backup credentials. Legacy encrypted credentials are not migrated.
  - Test a backup and verify existing backup history.
  - Retain the legacy archive securely until the upgrade is validated.

No web server or PHP configuration has been modified.
NEXT
}

main "$@"
