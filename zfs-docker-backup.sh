#!/bin/bash
# ===========================================
# ZFS Docker Backup Script
# ===========================================
# This script performs automated backups of Docker Compose projects
# using ZFS snapshots. TrueNAS pulls snapshots via replication task.
#
# Features:
# - Parallel container stop/start
# - ZFS atomic snapshots
# - TrueNAS replication-ready (SSH pull)
# - Gotify + UptimeKuma notifications
# - Comprehensive logging
# ===========================================

set -o pipefail

# ===========================================
# DEFAULT CONFIGURATION
# ===========================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/backup.conf"
DRY_RUN=false
VERBOSE=false
NO_PUSH=false

# State tracking
CONTAINERS_STOPPED=false
CURRENT_PHASE="INIT"
ERROR_MSG=""
START_TIME=0
STOP_TIME=0
SNAPSHOT_NAME=""
DOWNTIME=0
TRANSFERRED_SIZE=""

# Exit codes
EXIT_LOCK_FAILED=1
EXIT_STOP_FAILED=2
EXIT_SNAPSHOT_FAILED=3
EXIT_START_FAILED=4
EXIT_CLEANUP_FAILED=5
EXIT_UNKNOWN=10

# ===========================================
# COLOR CODES (for terminal output)
# ===========================================
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[0;33m'
    BLUE='\033[0;34m'
    CYAN='\033[0;36m'
    NC='\033[0m' # No Color
else
    RED=''
    GREEN=''
    YELLOW=''
    BLUE=''
    CYAN=''
    NC=''
fi

# ===========================================
# LOGGING SYSTEM
# ===========================================
LOG_DIR="/var/log/zfs-backup"
LOG_FILE=""

# Initialize logging
init_logging() {
    mkdir -p "$LOG_DIR"
    LOG_FILE="$LOG_DIR/backup-$(date +%Y%m%d-%H%M%S).log"
    
    # Clean old logs
    find "$LOG_DIR" -name "backup-*.log" -type f -mtime +${LOG_RETENTION_DAYS:-30} -delete 2>/dev/null || true
}

# Log function - outputs to both file and terminal
log() {
    local level="$1"
    shift
    local message="$*"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    
    local level_str
    local color
    case "$level" in
        DEBUG) level_str="DEBUG"; color="$CYAN" ;;
        INFO)  level_str="INFO";  color="$GREEN" ;;
        WARN)  level_str="WARN";  color="$YELLOW" ;;
        ERROR) level_str="ERROR"; color="$RED" ;;
        *)     level_str="INFO";  color="$NC" ;;
    esac
    
    # Skip DEBUG messages unless verbose mode
    if [[ "$level" == "DEBUG" && "$VERBOSE" != "true" ]]; then
        return
    fi
    
    local log_line="$timestamp [$level_str] $message"
    
    # Always write to log file
    echo "$log_line" >> "$LOG_FILE"
    
    # Write to terminal with colors if interactive
    if [[ -t 1 ]]; then
        echo -e "${color}$log_line${NC}"
    fi
}

log_header() {
    local message="$1"
    local line
    line=$(printf '%*s' ${#message} | tr ' ' '═')
    log "INFO" "$line"
    log "INFO" "$message"
    log "INFO" "$line"
}

log_separator() {
    log "INFO" "───────────────────────────────────────────────────────────────"
}

# ===========================================
# ARGUMENT PARSING
# ===========================================
show_help() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS]

ZFS Docker Backup - Automated backup script for Docker Compose projects
Creates ZFS snapshots for TrueNAS replication (pull-based backup)

Options:
  --dry-run       Show what would happen without making changes
  --verbose       Increase output verbosity (show DEBUG logs)
  --no-push       Skip UptimeKuma and Gotify notifications
  --config FILE   Use alternative config file
                  (default: /opt/zfs-backup/backup.conf)
  --help          Show this help message

Exit Codes:
  0   Success
  1   Lock acquisition failed (another instance running)
  2   Docker Compose stop failed
  3   ZFS snapshot failed
  4   Docker Compose start failed
  5   Snapshot cleanup failed
  10  Unknown error

Examples:
  $(basename "$0")                    # Normal backup
  $(basename "$0") --dry-run          # Test without changes
  $(basename "$0") --verbose          # Detailed output
  $(basename "$0") --config /etc/backup-custom.conf

EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            --verbose)
                VERBOSE=true
                shift
                ;;
            --no-push)
                NO_PUSH=true
                shift
                ;;
            --config)
                CONFIG_FILE="$2"
                shift 2
                ;;
            --help)
                show_help
                exit 0
                ;;
            *)
                log "ERROR" "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done
}

# ===========================================
# CONFIGURATION LOADING
# ===========================================
load_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        log "ERROR" "Configuration file not found: $CONFIG_FILE"
        exit 1
    fi
    
    # Security: Check config file permissions (should be owned by root and not world-writable)
    local config_perms config_owner
    if [[ -n "$(command -v stat)" ]]; then
        config_perms=$(stat -c '%a' "$CONFIG_FILE" 2>/dev/null || stat -f '%Lp' "$CONFIG_FILE" 2>/dev/null)
        config_owner=$(stat -c '%U' "$CONFIG_FILE" 2>/dev/null || stat -f '%Su' "$CONFIG_FILE" 2>/dev/null)
        
        if [[ "$config_perms" =~ [0-7][0-7][2367]$ ]]; then
            log "WARN" "Config file is world-writable! This is a security risk."
        fi
        
        if [[ "$config_owner" != "root" && -n "$config_owner" ]]; then
            log "WARN" "Config file is not owned by root (owner: $config_owner). This is a security risk."
        fi
    fi
    
    # shellcheck source=backup.conf
    source "$CONFIG_FILE"
    
    # Validate required variables
    local missing=()
    [[ -z "$ZFS_DATASET" ]] && missing+=("ZFS_DATASET")
    [[ -z "$DATA_DIR" ]] && missing+=("DATA_DIR")
    [[ -z "$UPTIMEKUMA_PUSH_URL" ]] && missing+=("UPTIMEKUMA_PUSH_URL")
    [[ -z "$GOTIFY_URL" ]] && missing+=("GOTIFY_URL")
    [[ -z "$GOTIFY_TOKEN" ]] && missing+=("GOTIFY_TOKEN")
    
    if [[ ${#missing[@]} -gt 0 ]]; then
        log "ERROR" "Missing required configuration variables: ${missing[*]}"
        exit 1
    fi
    
    # Set defaults
    [[ -z "$LOCAL_SNAPSHOT_RETENTION" ]] && LOCAL_SNAPSHOT_RETENTION=7
    [[ -z "$STOP_TIMEOUT" ]] && STOP_TIMEOUT=300
    [[ -z "$LOG_RETENTION_DAYS" ]] && LOG_RETENTION_DAYS=30
    [[ -z "$GOTIFY_PRIORITY" ]] && GOTIFY_PRIORITY=8
    [[ -z "$LOCK_FILE" ]] && LOCK_FILE="/var/run/zfs-backup.lock"
    
    # Initialize arrays if not set
    [[ -z "${PROJECTS+x}" ]] && PROJECTS=()
    [[ -z "${PRE_HOOKS+x}" ]] && PRE_HOOKS=()
    [[ -z "${POST_HOOKS+x}" ]] && POST_HOOKS=()
    
    # Security: Validate project paths to prevent path traversal
    validate_project_paths
    
    log "INFO" "Config: $CONFIG_FILE"
    log "INFO" "Mode: $([ "$DRY_RUN" == "true" ] && echo "DRY-RUN" || echo "NORMAL") (dry-run=$DRY_RUN)"
    log "INFO" "ZFS Dataset: $ZFS_DATASET"
    log "INFO" "Projects: ${#PROJECTS[@]} total"
    log "DEBUG" "Projects list: ${PROJECTS[*]}"
}

# ===========================================
# PATH VALIDATION
# ===========================================
validate_project_paths() {
    # Validate that all project paths are legitimate
    for project_def in "${PROJECTS[@]}"; do
        local project="${project_def%%:*}"
        local dir="${project_def#*:}"
        
        # Security: Check for path traversal attempts
        if [[ "$dir" =~ \.\. ]]; then
            log "ERROR" "Security: Path traversal detected in project '$project': $dir"
            exit 1
        fi
        
        # Security: Check for absolute path (must start with /)
        if [[ ! "$dir" =~ ^/ ]]; then
            log "ERROR" "Security: Relative path not allowed for project '$project': $dir (must be absolute)"
            exit 1
        fi
        
        # Security: Check that path exists and is a directory
        if [[ ! -d "$dir" ]]; then
            log "ERROR" "Project directory does not exist: $dir (project: $project)"
            exit 1
        fi
        
        # Security: Check for symlink attacks (resolve and verify)
        local resolved_dir
        resolved_dir=$(cd "$dir" 2>/dev/null && pwd -P)
        if [[ -z "$resolved_dir" ]]; then
            log "ERROR" "Cannot resolve project directory: $dir (project: $project)"
            exit 1
        fi
        
        # Optional: Warn if path is outside DATA_DIR (but don't block)
        if [[ -n "$DATA_DIR" && "$resolved_dir" != "$DATA_DIR"* ]]; then
            log "WARN" "Project '$project' path is outside DATA_DIR: $resolved_dir"
        fi
    done
    
    log "DEBUG" "All project paths validated successfully"
}

# ===========================================
# LOCK MANAGEMENT
# ===========================================
LOCK_FD=""

acquire_lock() {
    log "INFO" "Attempting to acquire lock: $LOCK_FILE"
    
    # Create lock file directory if needed
    local lock_dir
    lock_dir=$(dirname "$LOCK_FILE")
    if [[ ! -d "$lock_dir" ]]; then
        mkdir -p "$lock_dir" 2>/dev/null || {
            log "ERROR" "Cannot create lock directory: $lock_dir"
            exit $EXIT_LOCK_FAILED
        }
    fi
    
    # Open lock file
    exec 200>"$LOCK_FILE"
    
    # Try to acquire lock (non-blocking)
    if ! flock -n 200; then
        log "ERROR" "Another instance is already running (lock file: $LOCK_FILE)"
        exit $EXIT_LOCK_FAILED
    fi
    
    LOCK_FD=200
    log "INFO" "Lock acquired: $LOCK_FILE (PID: $$)"
}

release_lock() {
    if [[ -n "$LOCK_FD" ]]; then
        flock -u "$LOCK_FD" 2>/dev/null || true
        rm -f "$LOCK_FILE" 2>/dev/null || true
        log "DEBUG" "Lock released"
    fi
}

# ===========================================
# NOTIFICATION FUNCTIONS
# ===========================================
send_gotify() {
    local title="$1"
    local message="$2"
    local priority="${3:-$GOTIFY_PRIORITY}"
    
    # Include hostname in notification title
    local hostname
    hostname=$(cat /etc/hostname 2>/dev/null || hostnamectl --static 2>/dev/null || echo "unknown")
    title="[${hostname}] ${title}"
    
    if [[ "$NO_PUSH" == "true" ]]; then
        log "DEBUG" "[NO-PUSH] Would send Gotify: $title"
        return 0
    fi
    
    if [[ "$DRY_RUN" == "true" ]]; then
        log "INFO" "[DRY-RUN] Would send Gotify: $title"
        return 0
    fi
    
    log "DEBUG" "Sending Gotify notification: $title"
    
    # Escape JSON strings
    local escaped_title escaped_message
    escaped_title=$(echo "$title" | jq -Rs .)
    escaped_message=$(echo "$message" | jq -Rs .)
    
    local response
    response=$(curl -s -w "\n%{http_code}" -X POST \
        "${GOTIFY_URL}/message?token=${GOTIFY_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "{\"title\":${escaped_title},\"message\":${escaped_message},\"priority\":${priority}}" \
        2>&1)
    
    local http_code
    http_code=$(echo "$response" | tail -1)
    
    if [[ "$http_code" != "200" ]]; then
        log "WARN" "Failed to send Gotify notification (HTTP $http_code)"
        return 1
    fi
    
    log "DEBUG" "Gotify notification sent successfully"
    return 0
}

# URL encode function (pure bash, no external dependencies)
urlencode() {
    local string="$1"
    local strlen=${#string}
    local encoded=""
    local pos c o
    
    for (( pos=0 ; pos<strlen ; pos++ )); do
        c=${string:$pos:1}
        case "$c" in
            [-_.~a-zA-Z0-9] ) o="$c" ;;
            * ) printf -v o '%%%02X' "'$c" ;;
        esac
        encoded+="$o"
    done
    echo "$encoded"
}

send_uptimekuma() {
    local status="$1"
    local message="$2"
    
    if [[ "$NO_PUSH" == "true" ]]; then
        log "DEBUG" "[NO-PUSH] Would send UptimeKuma: $status - $message"
        return 0
    fi
    
    if [[ "$DRY_RUN" == "true" ]]; then
        log "INFO" "[DRY-RUN] Would send UptimeKuma: $status - $message"
        return 0
    fi
    
    log "DEBUG" "Sending UptimeKuma push: $status - $message"
    
    # URL encode the message using pure bash
    local encoded_message
    encoded_message=$(urlencode "$message")
    
    local url="${UPTIMEKUMA_PUSH_URL}?status=${status}&msg=${encoded_message}"
    
    # Security: Redact sensitive token from URL in logs
    local redacted_url
    redacted_url=$(echo "$url" | sed -E 's|(api/push/)[^?]+|\1***REDACTED***|g')
    log "DEBUG" "UptimeKuma URL: $redacted_url"
    
    local response
    response=$(curl -s -w "\n%{http_code}" "$url" 2>&1)
    
    local http_code
    http_code=$(echo "$response" | tail -1)
    
    if [[ "$http_code" != "200" ]]; then
        log "WARN" "Failed to send UptimeKuma push (HTTP $http_code)"
        return 1
    fi
    
    log "DEBUG" "UptimeKuma push sent successfully"
    return 0
}

notify_success() {
    local duration=$(( $(date +%s) - START_TIME ))
    local duration_str
    duration_str=$(format_duration "$duration")
    local downtime_str
    downtime_str=$(format_duration "$DOWNTIME")
    
    # Short message for UptimeKuma
    local uk_message="✅ Backup OK | ${duration_str} | Downtime ${downtime_str} | Snapshot ready for TrueNAS replication"
    
    # Only send UptimeKuma on success (Gotify is only for failures)
    send_uptimekuma "up" "$uk_message"
}

notify_failure() {
    local phase="$1"
    local error="$2"
    
    # Short message for UptimeKuma
    local uk_message="❌ Backup FAILED | Phase: $phase | $error"
    
    # Detailed message for Gotify
    local recovery="Containers running (not affected)"
    if [[ "$CONTAINERS_STOPPED" == "true" ]]; then
        recovery="All containers restarted"
    fi
    
    local gotify_message="Phase: $phase
Error: $error
Recovery: $recovery"
    
    send_uptimekuma "down" "$uk_message"
    send_gotify "❌ Backup FAILED" "$gotify_message"
}

# ===========================================
# UTILITY FUNCTIONS
# ===========================================

# Convert human-readable size to bytes
size_to_bytes() {
    local size="$1"
    local num unit
    num=$(echo "$size" | grep -oP '[\d.]+')
    unit=$(echo "$size" | grep -oP '[KMGT]?B?' | tr '[:lower:]' '[:upper:]')
    
    case "$unit" in
        K|KB|KIB) echo "$(awk "BEGIN {printf \"%.0f\", $num * 1024}")" ;;
        M|MB|MIB) echo "$(awk "BEGIN {printf \"%.0f\", $num * 1024 * 1024}")" ;;
        G|GB|GIB) echo "$(awk "BEGIN {printf \"%.0f\", $num * 1024 * 1024 * 1024}")" ;;
        T|TB|TIB) echo "$(awk "BEGIN {printf \"%.0f\", $num * 1024 * 1024 * 1024 * 1024}")" ;;
        *) echo "$(awk "BEGIN {printf \"%.0f\", $num}")" ;;
    esac
}

# Calculate difference between two human-readable sizes
calculate_size_diff() {
    local current="$1"
    local previous="$2"
    
    local current_bytes prev_bytes diff_bytes
    current_bytes=$(size_to_bytes "$current")
    prev_bytes=$(size_to_bytes "$previous")
    
    if [[ -z "$current_bytes" || -z "$prev_bytes" ]]; then
        echo "unknown change"
        return
    fi
    
    diff_bytes=$((current_bytes - prev_bytes))
    
    # Format the difference
    if [[ $diff_bytes -eq 0 ]]; then
        echo "no change"
    elif [[ $diff_bytes -gt 0 ]]; then
        # Positive change (growth)
        local diff_human
        diff_human=$(bytes_to_human "$diff_bytes")
        echo "+$diff_human"
    else
        # Negative change (shrinkage)
        local abs_bytes=$(( -diff_bytes ))
        local diff_human
        diff_human=$(bytes_to_human "$abs_bytes")
        echo "-$diff_human"
    fi
}

# Convert bytes to human-readable format
bytes_to_human() {
    local bytes=$1
    local units=("B" "K" "M" "G" "T")
    local unit=0
    local size=$bytes
    
    while [[ $(awk "BEGIN {print ($size >= 1024)}") -eq 1 && $unit -lt 4 ]]; do
        size=$(awk "BEGIN {printf \"%.1f\", $size / 1024}")
        ((unit++))
    done
    
    echo "${size}${units[$unit]}"
}

format_duration() {
    local seconds=$1
    local minutes=$(( seconds / 60 ))
    local secs=$(( seconds % 60 ))
    
    if [[ $minutes -gt 0 ]]; then
        echo "${minutes}m ${secs}s"
    else
        echo "${secs}s"
    fi
}

# ===========================================
# TRAP HANDLER
# ===========================================
cleanup_trap() {
    local exit_code=$?
    
    log "ERROR" "Script interrupted or failed! Running emergency cleanup..."
    
    # Emergency restart if containers were stopped
    if [[ "$CONTAINERS_STOPPED" == "true" ]]; then
        log "WARN" "Containers were stopped, attempting emergency restart..."
        emergency_restart
    fi
    
    # Release lock
    release_lock
    
    # Send failure notification
    if [[ "$NO_PUSH" != "true" && "$DRY_RUN" != "true" ]]; then
        notify_failure "$CURRENT_PHASE" "$ERROR_MSG"
    fi
    
    exit ${exit_code:-$EXIT_UNKNOWN}
}

emergency_restart() {
    log "WARN" "EMERGENCY: Restarting all containers..."
    parallel_start
    log "INFO" "Emergency restart completed."
}

# ===========================================
# HOOK FUNCTIONS
# ===========================================

# Security: Validate hook command to prevent injection
# Only allows specific safe patterns
validate_hook_command() {
    local command="$1"
    
    # Block dangerous characters and patterns
    # Allow: alphanumeric, spaces, dashes, underscores, slashes, dots, colons
    # Block: backticks, dollar signs, semicolons, pipes, ampersands, redirects, newlines
    if [[ "$command" =~ [\`\$\;\|\&\<\>\n\r] ]]; then
        return 1
    fi
    
    # Block command substitution patterns
    if [[ "$command" =~ \$\( ]]; then
        return 1
    fi
    
    # Block common dangerous commands
    local dangerous_cmds=("rm -rf" "mkfs" "dd if=" "chmod -R 777" "chown -R" "> /dev/sd" "wget" "curl -o")
    for dangerous in "${dangerous_cmds[@]}"; do
        if [[ "$command" == *"$dangerous"* ]]; then
            return 1
        fi
    done
    
    return 0
}

run_pre_hooks() {
    CURRENT_PHASE="PRE_HOOKS"
    log_separator
    log "INFO" "PHASE 1: Pre-backup hooks"
    
    if [[ ${#PRE_HOOKS[@]} -eq 0 ]]; then
        log "INFO" "  No pre-hooks configured"
        return 0
    fi
    
    for hook in "${PRE_HOOKS[@]}"; do
        local project="${hook%%:*}"
        local command="${hook#*:}"
        
        # Security: Validate hook command
        if ! validate_hook_command "$command"; then
            log "ERROR" "  $project: Pre-hook contains potentially dangerous characters or commands - SKIPPED"
            log "DEBUG" "  $project: Rejected command: $command"
            continue
        fi
        
        log "INFO" "  $project: Running pre-hook: $command"
        
        if [[ "$DRY_RUN" == "true" ]]; then
            log "INFO" "[DRY-RUN] Would run pre-hook for $project: $command"
            continue
        fi
        
        local start
        start=$(date +%s)
        
        # Security: Use bash -c with single argument instead of eval
        # This prevents command injection through variable expansion
        if bash -c "$command" >> "$LOG_FILE" 2>&1; then
            local duration=$(( $(date +%s) - start ))
            log "INFO" "  $project: Pre-hook completed (${duration}s)"
        else
            log "WARN" "  $project: Pre-hook failed (continuing anyway)"
        fi
    done
}

run_post_hooks() {
    CURRENT_PHASE="POST_HOOKS"
    log_separator
    log "INFO" "PHASE 4b: Post-backup hooks"
    
    if [[ ${#POST_HOOKS[@]} -eq 0 ]]; then
        log "INFO" "  No post-hooks configured"
        return 0
    fi
    
    for hook in "${POST_HOOKS[@]}"; do
        local project="${hook%%:*}"
        local command="${hook#*:}"
        
        # Security: Validate hook command
        if ! validate_hook_command "$command"; then
            log "ERROR" "  $project: Post-hook contains potentially dangerous characters or commands - SKIPPED"
            log "DEBUG" "  $project: Rejected command: $command"
            continue
        fi
        
        log "INFO" "  $project: Running post-hook: $command"
        
        if [[ "$DRY_RUN" == "true" ]]; then
            log "INFO" "[DRY-RUN] Would run post-hook for $project: $command"
            continue
        fi
        
        local start
        start=$(date +%s)
        
        # Security: Use bash -c with single argument instead of eval
        if bash -c "$command" >> "$LOG_FILE" 2>&1; then
            local duration=$(( $(date +%s) - start ))
            log "INFO" "  $project: Post-hook completed (${duration}s)"
        else
            log "WARN" "  $project: Post-hook failed (continuing anyway)"
        fi
    done
}

# ===========================================
# DOCKER COMPOSE FUNCTIONS
# ===========================================
stop_project() {
    local project="$1"
    local dir="$2"
    local start_time
    start_time=$(date +%s)
    
    log "INFO" "  [PARALLEL] Stopping: $project"
    
    # Get list of containers for this project (for debug logging)
    local containers
    containers=$(cd "$dir" 2>/dev/null && docker compose ps -q 2>/dev/null | xargs -r docker inspect --format='{{.Name}}' 2>/dev/null | sed 's/^//')
    
    if [[ -n "$containers" ]]; then
        log "DEBUG" "  $project: Containers to stop:$(echo "$containers" | tr '\n' ', ' | sed 's/,$//')"
    else
        log "DEBUG" "  $project: No running containers found"
    fi
    
    if [[ "$DRY_RUN" == "true" ]]; then
        return 0
    fi
    
    if cd "$dir" && docker compose down --timeout "$STOP_TIMEOUT" >> "$LOG_FILE" 2>&1; then
        local duration=$(( $(date +%s) - start_time ))
        # Check if containers were force-killed (duration close to timeout)
        if [[ $duration -ge $((STOP_TIMEOUT - 5)) ]]; then
            log "WARN" "  $project: Stopped (likely force-killed after ${STOP_TIMEOUT}s timeout, total: ${duration}s)"
            log "DEBUG" "  $project: Stop result: SUCCESS (force-killed)"
        else
            log "INFO" "  $project: Stopped successfully (${duration}s)"
            log "DEBUG" "  $project: Stop result: SUCCESS"
        fi
        return 0
    else
        log "ERROR" "  $project: Failed to stop!"
        log "DEBUG" "  $project: Stop result: FAILED"
        return 1
    fi
}

start_project() {
    local project="$1"
    local dir="$2"
    local start_time
    start_time=$(date +%s)
    
    log "INFO" "  [PARALLEL] Starting: $project"
    
    # Get list of containers that should be started (from compose config)
    local containers
    containers=$(cd "$dir" 2>/dev/null && docker compose config --services 2>/dev/null | sed 's/^/  /')
    
    if [[ -n "$containers" ]]; then
        log "DEBUG" "  $project: Services to start:$(echo "$containers" | tr '\n' ',' | sed 's/,$//')"
    else
        log "DEBUG" "  $project: No services defined in compose file"
    fi
    
    if [[ "$DRY_RUN" == "true" ]]; then
        return 0
    fi
    
    if cd "$dir" && docker compose up -d >> "$LOG_FILE" 2>&1; then
        local duration=$(( $(date +%s) - start_time ))
        log "INFO" "  $project: Started successfully (${duration}s)"
        
        # Get actual running containers after start
        local running_containers
        running_containers=$(cd "$dir" && docker compose ps --status running -q 2>/dev/null | xargs -r docker inspect --format='{{.Name}}' 2>/dev/null | sed 's/^//')
        if [[ -n "$running_containers" ]]; then
            log "DEBUG" "  $project: Start result: SUCCESS - Running containers:$(echo "$running_containers" | tr '\n' ', ' | sed 's/,$//')"
        else
            log "DEBUG" "  $project: Start result: SUCCESS - No containers reported running"
        fi
        return 0
    else
        log "ERROR" "  $project: Failed to start!"
        log "DEBUG" "  $project: Start result: FAILED"
        return 1
    fi
}

parallel_stop() {
    CURRENT_PHASE="STOP"
    log_separator
    log "INFO" "PHASE 2: Stopping Docker Compose projects (parallel)"
    
    if [[ ${#PROJECTS[@]} -eq 0 ]]; then
        log "WARN" "  No projects configured to stop"
        return 0
    fi
    
    local pids=()
    local failed=()
    local project_names=()
    local start_time
    start_time=$(date +%s)
    
    # Launch all stops in parallel
    for project_def in "${PROJECTS[@]}"; do
        local project="${project_def%%:*}"
        local dir="${project_def#*:}"
        
        project_names+=("$project")
        
        if [[ "$DRY_RUN" == "true" ]]; then
            log "INFO" "[DRY-RUN] Would stop project: $project ($dir)"
        else
            stop_project "$project" "$dir" &
            pids+=($!)
        fi
    done
    
    if [[ "$DRY_RUN" == "true" ]]; then
        return 0
    fi
    
    # Wait for all
    for i in "${!pids[@]}"; do
        if ! wait "${pids[$i]}"; then
            failed+=("${project_names[$i]}")
        fi
    done
    
    STOP_TIME=$(date +%s)
    DOWNTIME=$(( STOP_TIME - start_time ))
    
    if [[ ${#failed[@]} -gt 0 ]]; then
        log "ERROR" "${#failed[@]} of ${#PROJECTS[@]} projects failed to stop: ${failed[*]}"
        log "DEBUG" "Stop phase result: FAILED - ${#failed[@]} failures, $(( ${#PROJECTS[@]} - ${#failed[@]} )) succeeded"
        ERROR_MSG="Failed to stop: ${failed[*]}"
        CONTAINERS_STOPPED=true  # Some may be stopped
        return 1
    fi
    
    log "INFO" "All ${#PROJECTS[@]} projects stopped. Longest wait: $(format_duration $DOWNTIME)"
    log "DEBUG" "Stop phase result: SUCCESS - All ${#PROJECTS[@]} projects stopped successfully"
    CONTAINERS_STOPPED=true
    return 0
}

parallel_start() {
    CURRENT_PHASE="START"
    log_separator
    log "INFO" "PHASE 4: Starting Docker Compose projects (parallel)"
    
    if [[ ${#PROJECTS[@]} -eq 0 ]]; then
        log "WARN" "  No projects configured to start"
        return 0
    fi
    
    local pids=()
    local failed=()
    local project_names=()
    local start_time
    start_time=$(date +%s)
    
    # Launch all starts in parallel
    for project_def in "${PROJECTS[@]}"; do
        local project="${project_def%%:*}"
        local dir="${project_def#*:}"
        
        project_names+=("$project")
        
        if [[ "$DRY_RUN" == "true" ]]; then
            log "INFO" "[DRY-RUN] Would start project: $project"
        else
            start_project "$project" "$dir" &
            pids+=($!)
        fi
    done
    
    if [[ "$DRY_RUN" == "true" ]]; then
        return 0
    fi
    
    # Wait for all
    for i in "${!pids[@]}"; do
        if ! wait "${pids[$i]}"; then
            failed+=("${project_names[$i]}")
        fi
    done
    
    local duration=$(( $(date +%s) - start_time ))
    DOWNTIME=$(( DOWNTIME + duration ))
    
    if [[ ${#failed[@]} -gt 0 ]]; then
        log "ERROR" "${#failed[@]} of ${#PROJECTS[@]} projects failed to start: ${failed[*]}"
        log "DEBUG" "Start phase result: FAILED - ${#failed[@]} failures, $(( ${#PROJECTS[@]} - ${#failed[@]} )) succeeded"
        ERROR_MSG="Failed to start: ${failed[*]}"
        return 1
    fi
    
    log "INFO" "All ${#PROJECTS[@]} projects started. Longest wait: $(format_duration $duration)"
    log "DEBUG" "Start phase result: SUCCESS - All ${#PROJECTS[@]} projects started successfully"
    CONTAINERS_STOPPED=false
    return 0
}

# ===========================================
# ZFS SNAPSHOT FUNCTIONS
# ===========================================
create_snapshot() {
    CURRENT_PHASE="SNAPSHOT"
    log_separator
    log "INFO" "PHASE 3: Creating ZFS snapshot"
    
    SNAPSHOT_NAME="${ZFS_DATASET}@backup-$(date +%Y%m%d-%H%M%S)"
    
    log "INFO" "  Snapshot: $SNAPSHOT_NAME"
    
    if [[ "$DRY_RUN" == "true" ]]; then
        log "INFO" "[DRY-RUN] Would create snapshot: $SNAPSHOT_NAME"
        return 0
    fi
    
    local start
    start=$(date +%s)
    
    if zfs snapshot "$SNAPSHOT_NAME" >> "$LOG_FILE" 2>&1; then
        local duration=$(( $(date +%s) - start ))
        
        # Get snapshot size info
        # - referenced: total data accessible through this snapshot
        # - used: data unique to this snapshot (not shared with live dataset or other snapshots)
        local referenced unique
        referenced=$(zfs list -H -o referenced "$SNAPSHOT_NAME" 2>/dev/null || echo "unknown")
        unique=$(zfs list -H -o used "$SNAPSHOT_NAME" 2>/dev/null || echo "unknown")
        
        # Compare with previous snapshot to show data change
        local prev_snapshot prev_referenced data_change
        prev_snapshot=$(zfs list -H -t snapshot -o name -S creation "$ZFS_DATASET" 2>/dev/null | grep "@backup-" | head -2 | tail -1)
        if [[ -n "$prev_snapshot" && "$prev_snapshot" != "$SNAPSHOT_NAME" ]]; then
            prev_referenced=$(zfs list -H -o referenced "$prev_snapshot" 2>/dev/null || echo "0")
            # Calculate difference (both values are human-readable like "57.6G")
            data_change=$(calculate_size_diff "$referenced" "$prev_referenced")
            log "INFO" "  Snapshot created successfully (${duration}s)"
            log "INFO" "  Snapshot size: $referenced total ($data_change since last backup)"
            log "DEBUG" "  Previous snapshot: $prev_snapshot ($prev_referenced)"
        else
            log "INFO" "  Snapshot created successfully (${duration}s)"
            log "INFO" "  Snapshot size: $referenced total (first backup)"
        fi
        return 0
    else
        log "ERROR" "  Failed to create snapshot: $SNAPSHOT_NAME"
        ERROR_MSG="zfs snapshot failed"
        return 1
    fi
}

cleanup_snapshots() {
    CURRENT_PHASE="CLEANUP"
    log_separator
    log "INFO" "PHASE 6: Cleaning old snapshots"
    
    if [[ "$DRY_RUN" == "true" ]]; then
        log "INFO" "[DRY-RUN] Would clean snapshots beyond retention limit ($LOCAL_SNAPSHOT_RETENTION)"
        return 0
    fi
    
    # Get list of backup snapshots (oldest first)
    local snapshots
    snapshots=$(zfs list -H -t snapshot -o name -S creation "$ZFS_DATASET" 2>/dev/null | grep "@backup-" || true)
    
    if [[ -z "$snapshots" ]]; then
        log "INFO" "  No backup snapshots found"
        return 0
    fi
    
    # Count snapshots
    local count
    count=$(echo "$snapshots" | wc -l)
    
    log "INFO" "  Found $count backup snapshots (retention: $LOCAL_SNAPSHOT_RETENTION)"
    
    if [[ $count -le $LOCAL_SNAPSHOT_RETENTION ]]; then
        log "INFO" "  No snapshots to clean (within retention limit)"
        return 0
    fi
    
    # Calculate how many to destroy
    local to_destroy=$(( count - LOCAL_SNAPSHOT_RETENTION ))
    local destroyed=0
    
    # Get snapshots to destroy (oldest ones - they're at the end of the list)
    local to_destroy_list
    to_destroy_list=$(echo "$snapshots" | tail -n "$to_destroy")
    
    for snapshot in $to_destroy_list; do
        if zfs destroy "$snapshot" >> "$LOG_FILE" 2>&1; then
            log "INFO" "  Destroyed: $snapshot"
            ((destroyed++))
        else
            log "WARN" "  Failed to destroy: $snapshot"
        fi
    done
    
    log "INFO" "  Local snapshots: $(( count - destroyed )) kept, $destroyed destroyed"
    return 0
}

# ===========================================
# SUMMARY
# ===========================================
print_summary() {
    local status="$1"
    local duration=$(( $(date +%s) - START_TIME ))
    local duration_str
    duration_str=$(format_duration "$duration")
    local downtime_str
    downtime_str=$(format_duration "$DOWNTIME")
    
    log_separator
    log_header "BACKUP SUMMARY"
    
    if [[ "$status" == "success" ]]; then
        log "INFO" "  Status:           SUCCESS"
    else
        log "ERROR" "  Status:           FAILED"
        log "ERROR" "  Phase:            $CURRENT_PHASE"
        log "ERROR" "  Error:            $ERROR_MSG"
    fi
    
    log "INFO" "  Total duration:    $duration_str"
    log "INFO" "  Downtime:          $downtime_str"
    
    if [[ "$status" == "success" ]]; then
        log "INFO" "  Snapshot:          $SNAPSHOT_NAME"
        log "INFO" "  Ready for:         TrueNAS replication (pull)"
    fi
    
    log_separator
}

# ===========================================
# MAIN EXECUTION
# ===========================================
main() {
    # Parse arguments
    parse_args "$@"
    
    # Initialize logging
    init_logging
    
    # Print header
    log_header "ZFS Docker Backup — $([ "$DRY_RUN" == "true" ] && echo "DRY RUN MODE" || echo "Started")"
    
    # Record start time
    START_TIME=$(date +%s)
    
    # Load configuration
    load_config
    
    log "INFO" "Log file: $LOG_FILE"
    
    # Acquire lock
    acquire_lock
    
    # Set up trap handler
    trap cleanup_trap EXIT ERR INT TERM
    
    # Phase 1: Pre-backup hooks
    run_pre_hooks
    
    # Phase 2: Stop containers
    if ! parallel_stop; then
        print_summary "failure"
        exit $EXIT_STOP_FAILED
    fi
    
    # Phase 3: Create snapshot
    if ! create_snapshot; then
        print_summary "failure"
        exit $EXIT_SNAPSHOT_FAILED
    fi
    
    # Phase 4: Start containers
    if ! parallel_start; then
        print_summary "failure"
        exit $EXIT_START_FAILED
    fi
    
    # Phase 4b: Post-backup hooks
    run_post_hooks
    
    # Phase 5: Cleanup old snapshots
    if ! cleanup_snapshots; then
        print_summary "failure"
        exit $EXIT_CLEANUP_FAILED
    fi
    
    # Send success notification
    if [[ "$DRY_RUN" != "true" ]]; then
        notify_success
    else
        log "INFO" "[DRY-RUN] Would send notifications: UptimeKuma + Gotify"
    fi
    
    # Print summary
    print_summary "success"
    
    # Release lock
    release_lock
    
    # Disable trap
    trap - EXIT ERR INT TERM
    
    exit 0
}

# Run main
main "$@"
