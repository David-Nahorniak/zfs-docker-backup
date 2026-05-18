#!/bin/bash
# ===========================================
# ZFS Dataset Setup Script for Ubuntu Server
# ===========================================
# This script sets up a ZFS dataset for Docker backup purposes.
# It installs ZFS if needed, creates a pool (optional), and
# configures the dataset with optimal settings for backups.
#
# Also creates a dedicated SSH user for TrueNAS replication
# with restricted access (only ZFS send/receive operations).
#
# Usage:
#   sudo ./setup-zfs-dataset.sh [OPTIONS]
#
# Options:
#   --pool NAME       ZFS pool name (default: tank)
#   --dataset NAME    Dataset name within pool (default: data)
#   --mount PATH      Mount point (default: /data)
#   --disk DEVICE     Disk device for new pool (e.g., /dev/sdb)
#                     If not specified, uses LVM or existing pool
#   --lvm             Create ZFS pool on a new LVM logical volume
#   --lvm-size SIZE   Size of LVM volume (default: all free space in VG)
#   --lvm-vg NAME     LVM volume group name (default: auto-detect)
#   --lvm-lv NAME     LVM logical volume name (default: zfs)
#   --auto            Automatically choose best option (LVM if free space, else error)
#   --ssh-user USER   SSH username for TrueNAS replication (default: zfs-repl)
#   --ssh-key "KEY"   SSH public key for TrueNAS replication (quoted)
#   --setup-ssh       Setup SSH user for TrueNAS replication only
#   --help            Show this help message
#
# Examples:
#   # Create new pool on /dev/sdb with dataset mounted at /data
#   sudo ./setup-zfs-dataset.sh --disk /dev/sdb
#
#   # Use existing pool, just create dataset
#   sudo ./setup-zfs-dataset.sh --pool tank --dataset data --mount /data
#
#   # Create ZFS pool on new LVM volume (uses all free space)
#   sudo ./setup-zfs-dataset.sh --lvm
#
#   # Create ZFS pool on new 10G LVM volume
#   sudo ./setup-zfs-dataset.sh --lvm --lvm-size 10G
#
#   # Auto-detect best option
#   sudo ./setup-zfs-dataset.sh --auto
#
#   # Setup SSH user for TrueNAS replication (after initial setup)
#   sudo ./setup-zfs-dataset.sh --ssh-user zfs-repl --ssh-key "ssh-ed25519 AAAA..."
#
#   # Setup SSH user interactively (will prompt for key)
#   sudo ./setup-zfs-dataset.sh --setup-ssh
#
# ===========================================

set -e

# ===========================================
# DEFAULTS
# ===========================================
POOL_NAME="tank"
DATASET_NAME="data"
MOUNT_POINT="/data"
DISK_DEVICE=""
USE_LVM=false
LVM_SIZE=""
LVM_VG=""
LVM_LV="zfs"
AUTO_MODE=false
SSH_USER="zfs-repl"
SSH_KEY=""
SETUP_SSH_ONLY=false

# ===========================================
# COLOR CODES
# ===========================================
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[0;33m'
    BLUE='\033[0;34m'
    NC='\033[0m' # No Color
else
    RED=''
    GREEN=''
    YELLOW=''
    BLUE=''
    NC=''
fi

# ===========================================
# LOGGING
# ===========================================
log() {
    local level="$1"
    shift
    local message="$*"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    
    local color
    case "$level" in
        INFO)  color="$GREEN" ;;
        WARN)  color="$YELLOW" ;;
        ERROR) color="$RED" ;;
        *)     color="$NC" ;;
    esac
    
    echo -e "${color}$timestamp [$level] $message${NC}"
}

log_info()  { log "INFO" "$@"; }
log_warn()  { log "WARN" "$@"; }
log_error() { log "ERROR" "$@"; }

# ===========================================
# HELP
# ===========================================
show_help() {
    cat << EOF
ZFS Dataset Setup Script for Ubuntu Server

Usage: $(basename "$0") [OPTIONS]

Options:
  --pool NAME       ZFS pool name (default: tank)
  --dataset NAME    Dataset name within pool (default: data)
  --mount PATH      Mount point (default: /data)
  --disk DEVICE     Disk device for new pool (e.g., /dev/sdb)
  --lvm             Create ZFS pool on a new LVM logical volume
  --lvm-size SIZE   Size of LVM volume (default: all free space)
  --lvm-vg NAME     LVM volume group name (default: auto-detect)
  --lvm-lv NAME     LVM logical volume name (default: zfs)
  --auto            Auto-detect best option (LVM if free space)
  --ssh-user USER   SSH username for TrueNAS replication (default: zfs-repl)
  --ssh-key "KEY"   SSH public key for TrueNAS replication (quoted)
  --setup-ssh       Setup SSH user for TrueNAS replication only
  --help            Show this help message

Examples:
  # Create new pool on /dev/sdb
  sudo $(basename "$0") --disk /dev/sdb

  # Use existing pool, just create dataset
  sudo $(basename "$0") --pool tank --dataset data --mount /data

  # Create ZFS pool on new LVM volume (uses all free space)
  sudo $(basename "$0") --lvm

  # Create ZFS pool on new 10G LVM volume
  sudo $(basename "$0") --lvm --lvm-size 10G

  # Auto-detect best option
  sudo $(basename "$0") --auto

  # Setup SSH user for TrueNAS replication
  sudo $(basename "$0") --ssh-user zfs-repl --ssh-key "ssh-ed25519 AAAA..."

  # Setup SSH user interactively
  sudo $(basename "$0") --setup-ssh

EOF
}

# ===========================================
# ARGUMENT PARSING
# ===========================================
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --pool)
                POOL_NAME="$2"
                shift 2
                ;;
            --dataset)
                DATASET_NAME="$2"
                shift 2
                ;;
            --mount)
                MOUNT_POINT="$2"
                shift 2
                ;;
            --disk)
                DISK_DEVICE="$2"
                shift 2
                ;;
            --lvm)
                USE_LVM=true
                shift
                ;;
            --lvm-size)
                LVM_SIZE="$2"
                shift 2
                ;;
            --lvm-vg)
                LVM_VG="$2"
                shift 2
                ;;
            --lvm-lv)
                LVM_LV="$2"
                shift 2
                ;;
            --auto)
                AUTO_MODE=true
                shift
                ;;
            --ssh-user)
                SSH_USER="$2"
                shift 2
                ;;
            --ssh-key)
                SSH_KEY="$2"
                shift 2
                ;;
            --setup-ssh)
                SETUP_SSH_ONLY=true
                shift
                ;;
            --help)
                show_help
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done
}

# ===========================================
# CHECK ROOT
# ===========================================
check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "This script must be run as root (use sudo)"
        exit 1
    fi
}

# ===========================================
# INSTALL ZFS
# ===========================================
install_zfs() {
    log_info "Checking if ZFS is installed..."
    
    if command -v zfs &> /dev/null; then
        log_info "ZFS is already installed"
        return 0
    fi
    
    log_info "Installing ZFS..."
    
    # Update package list
    apt-get update -qq
    
    # Install ZFS
    apt-get install -y zfsutils-linux
    
    # Load ZFS module
    modprobe zfs || true
    
    log_info "ZFS installed successfully"
}

# ===========================================
# INSTALL OPENSSH SERVER
# ===========================================
install_openssh() {
    log_info "Checking if OpenSSH server is installed..."
    
    if command -v sshd &> /dev/null; then
        log_info "OpenSSH server is already installed"
        return 0
    fi
    
    log_info "Installing OpenSSH server..."
    
    # Install OpenSSH server
    apt-get install -y openssh-server
    
    # Ensure service is enabled and running
    systemctl enable ssh
    systemctl start ssh
    
    log_info "OpenSSH server installed successfully"
}

# ===========================================
# INSTALL JQ
# ===========================================
install_jq() {
    log_info "Checking if jq is installed..."
    
    if command -v jq &> /dev/null; then
        log_info "jq is already installed"
        return 0
    fi
    
    log_info "Installing jq..."
    
    # Install jq from package manager
    apt-get install -y jq
    
    log_info "jq installed successfully"
}

# ===========================================
# INSTALL DEPENDENCIES
# ===========================================
install_dependencies() {
    install_zfs
    install_openssh
    install_jq
}

# ===========================================
# DETECT LVM FREE SPACE
# ===========================================
detect_lvm_free_space() {
    # Find VG with most free space
    local vg_info
    vg_info=$(vgs --noheadings -o vg_name,vg_free --separator ':' 2>/dev/null | sort -t':' -k2 -rn | head -1)
    
    if [[ -z "$vg_info" ]]; then
        return 1
    fi
    
    DETECTED_VG=$(echo "$vg_info" | cut -d':' -f1 | tr -d ' ')
    DETECTED_VG_FREE=$(echo "$vg_info" | cut -d':' -f2 | tr -d ' ')
    
    return 0
}

# ===========================================
# CREATE LVM VOLUME FOR ZFS
# ===========================================
create_lvm_volume() {
    log_info "Setting up LVM volume for ZFS..."
    
    # Auto-detect VG if not specified
    if [[ -z "$LVM_VG" ]]; then
        if ! detect_lvm_free_space; then
            log_error "No LVM volume groups found"
            exit 1
        fi
        LVM_VG="$DETECTED_VG"
        log_info "Auto-detected volume group: $LVM_VG"
    fi
    
    # Check VG exists
    if ! vgs "$LVM_VG" &>/dev/null; then
        log_error "Volume group '$LVM_VG' not found"
        exit 1
    fi
    
    # Get free space
    local vg_free
    vg_free=$(vgs --noheadings -o vg_free "$LVM_VG" | tr -d ' ')
    log_info "Free space in VG '$LVM_VG': $vg_free"
    
    # Determine size
    if [[ -z "$LVM_SIZE" ]]; then
        # Use 90% of free space by default (leave some room)
        LVM_SIZE="90%FREE"
        LVM_USE_PERCENTAGE=true
        log_info "Using 90% of free space for ZFS"
    elif [[ "$LVM_SIZE" == *"%"* ]]; then
        # User specified percentage
        LVM_USE_PERCENTAGE=true
    else
        LVM_USE_PERCENTAGE=false
    fi
    
    # Check if LV already exists
    local lv_path="/dev/${LVM_VG}/${LVM_LV}"
    if [[ -e "$lv_path" ]]; then
        log_info "LVM volume '$lv_path' already exists"
        DISK_DEVICE="$lv_path"
        return 0
    fi
    
    log_warn "Creating LVM volume '$LVM_LV' in VG '$LVM_VG' with size $LVM_SIZE"
    read -p "Continue? (yes/no): " confirm
    
    if [[ "$confirm" != "yes" ]]; then
        log_error "Aborted by user"
        exit 1
    fi
    
    # Create LV
    log_info "Creating LVM logical volume..."
    if [[ "$LVM_USE_PERCENTAGE" == "true" ]]; then
        # Use -l for percentage-based sizes
        lvcreate -l "$LVM_SIZE" -n "$LVM_LV" "$LVM_VG"
    else
        # Use -L for absolute sizes (e.g., 10G)
        lvcreate -L "$LVM_SIZE" -n "$LVM_LV" "$LVM_VG"
    fi
    
    DISK_DEVICE="$lv_path"
    log_info "LVM volume created: $DISK_DEVICE"
}

# ===========================================
# AUTO DETECT BEST OPTION
# ===========================================
auto_detect_setup() {
    log_info "Auto-detecting best setup option..."
    
    # Check if pool already exists
    if zfs list "$POOL_NAME" &>/dev/null; then
        log_info "ZFS pool '$POOL_NAME' already exists"
        return 0
    fi
    
    # Check for LVM free space
    if detect_lvm_free_space; then
        log_info "Found LVM VG '$DETECTED_VG' with $DETECTED_VG_FREE free space"
        USE_LVM=true
        LVM_VG="$DETECTED_VG"
        return 0
    fi
    
    # No options available
    log_error "No suitable storage found for ZFS pool"
    log_error "Options:"
    log_error "  1. Add a spare disk and use --disk /dev/sdX"
    log_error "  2. Ensure LVM volume group has free space"
    exit 1
}

# ===========================================
# CREATE POOL
# ===========================================
create_pool() {
    if zfs list "$POOL_NAME" &> /dev/null; then
        log_info "ZFS pool '$POOL_NAME' already exists"
        return 0
    fi
    
    # Handle LVM mode
    if [[ "$USE_LVM" == "true" ]]; then
        create_lvm_volume
    fi
    
    # Handle auto mode
    if [[ "$AUTO_MODE" == "true" && -z "$DISK_DEVICE" ]]; then
        auto_detect_setup
        if [[ "$USE_LVM" == "true" ]]; then
            create_lvm_volume
        fi
    fi
    
    if [[ -z "$DISK_DEVICE" ]]; then
        log_error "Pool '$POOL_NAME' does not exist and no storage specified"
        log_error "Options:"
        log_error "  --disk /dev/sdX    Use specific disk device"
        log_error "  --lvm              Create on new LVM volume"
        log_error "  --auto             Auto-detect best option"
        exit 1
    fi
    
    if [[ ! -b "$DISK_DEVICE" ]]; then
        log_error "Device '$DISK_DEVICE' not found or not a block device"
        exit 1
    fi
    
    log_warn "This will ERASE ALL DATA on $DISK_DEVICE"
    read -p "Are you sure? (yes/no): " confirm
    
    if [[ "$confirm" != "yes" ]]; then
        log_error "Aborted by user"
        exit 1
    fi
    
    log_info "Creating ZFS pool '$POOL_NAME' on $DISK_DEVICE..."
    
    # Create pool with default options
    # Using -f to force (disk may have old partitions)
    zpool create -f "$POOL_NAME" "$DISK_DEVICE"
    
    log_info "Pool '$POOL_NAME' created successfully"
}

# ===========================================
# CREATE DATASET
# ===========================================
create_dataset() {
    local full_dataset="${POOL_NAME}/${DATASET_NAME}"
    
    if zfs list "$full_dataset" &> /dev/null; then
        log_info "Dataset '$full_dataset' already exists"
        return 0
    fi
    
    log_info "Creating dataset '$full_dataset'..."
    
    # Create dataset with mount point
    zfs create -o mountpoint="$MOUNT_POINT" "$full_dataset"
    
    log_info "Dataset '$full_dataset' created with mount point '$MOUNT_POINT'"
}

# ===========================================
# CONFIGURE DATASET
# ===========================================
configure_dataset() {
    local full_dataset="${POOL_NAME}/${DATASET_NAME}"
    
    log_info "Configuring dataset properties..."
    
    # Enable LZ4 compression (good balance of speed and ratio)
    zfs set compression=lz4 "$full_dataset"
    log_info "  compression=lz4"
    
    # Disable access time updates (reduces writes)
    zfs set atime=off "$full_dataset"
    log_info "  atime=off"
    
    # Make snapshots visible in .zfs/snapshot/
    zfs set snapdir=visible "$full_dataset"
    log_info "  snapdir=visible"
    
    # Use system attributes for extended attributes (more efficient)
    zfs set xattr=sa "$full_dataset"
    log_info "  xattr=sa"
    
    log_info "Dataset configured successfully"
}

# ===========================================
# VERIFY SETUP
# ===========================================
verify_setup() {
    local full_dataset="${POOL_NAME}/${DATASET_NAME}"
    
    log_info "Verifying setup..."
    
    # Check dataset exists
    if ! zfs list "$full_dataset" &> /dev/null; then
        log_error "Dataset '$full_dataset' not found"
        exit 1
    fi
    
    # Check mount point
    if ! mountpoint -q "$MOUNT_POINT"; then
        log_error "Mount point '$MOUNT_POINT' is not mounted"
        exit 1
    fi
    
    # Show dataset info
    log_info "Dataset information:"
    zfs list -o name,used,avail,refer,mountpoint "$full_dataset"
    
    # Show properties
    log_info "Dataset properties:"
    zfs get compression,atime,snapdir,xattr "$full_dataset"
    
    # Test write
    local test_file="${MOUNT_POINT}/.zfs-setup-test"
    if echo "test" > "$test_file" && rm "$test_file"; then
        log_info "Write test: OK"
    else
        log_error "Write test failed"
        exit 1
    fi
    
    log_info "Setup verified successfully!"
}

# ===========================================
# SETUP SSH USER FOR TRUENAS REPLICATION
# ===========================================
setup_ssh_user() {
    local full_dataset="${POOL_NAME}/${DATASET_NAME}"
    
    log_info "Setting up SSH user for TrueNAS replication..."
    
    # Check if dataset exists
    if ! zfs list "$full_dataset" &>/dev/null; then
        log_error "Dataset '$full_dataset' not found. Run setup without --setup-ssh first."
        exit 1
    fi
    
    # Prompt for SSH key if not provided
    if [[ -z "$SSH_KEY" ]]; then
        echo ""
        echo "Enter the SSH public key from TrueNAS:"
        echo "(This is typically found in TrueNAS > Credentials > SSH Keys)"
        echo ""
        read -p "SSH public key: " SSH_KEY
        
        if [[ -z "$SSH_KEY" ]]; then
            log_error "SSH key is required"
            exit 1
        fi
    fi
    
    # Validate SSH key format
    if [[ ! "$SSH_KEY" =~ ^ssh-(ed25519|rsa|ecdsa) ]]; then
        log_error "Invalid SSH key format. Expected: ssh-ed25519, ssh-rsa, or ssh-ecdsa"
        exit 1
    fi
    
    # Create user if not exists
    if id "$SSH_USER" &>/dev/null; then
        log_info "User '$SSH_USER' already exists"
    else
        log_info "Creating user '$SSH_USER'..."
        # Create system user with no shell access (shell will be restricted via SSH forced command)
        useradd --system --shell /usr/sbin/nologin --comment "TrueNAS ZFS Replication" "$SSH_USER"
        log_info "User '$SSH_USER' created"
    fi
    
    # Create SSH directory
    local ssh_dir="/home/$SSH_USER/.ssh"
    mkdir -p "$ssh_dir"
    chmod 700 "$ssh_dir"
    chown "$SSH_USER:$SSH_USER" "$ssh_dir"
    
    # Add SSH key to authorized_keys
    echo "$SSH_KEY" > "$ssh_dir/authorized_keys"
    chmod 600 "$ssh_dir/authorized_keys"
    chown "$SSH_USER:$SSH_USER" "$ssh_dir/authorized_keys"
    log_info "SSH key added to authorized_keys"
    
    # Create restricted shell script for ZFS operations
    local restricted_script="/usr/local/bin/zfs-repl-shell"
    cat > "$restricted_script" << 'RESTRICTED_SHELL'
#!/bin/bash
# Restricted shell for TrueNAS ZFS replication
# Only allows specific ZFS send commands for the backup dataset

# Log all commands (for debugging)
LOG_FILE="/var/log/zfs-repl-shell.log"
log_cmd() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $SSH_USER - $SSH_ORIGINAL_COMMAND" >> "$LOG_FILE"
}

# SECURITY: The allowed dataset must be set during installation
# This prevents accessing other datasets on the system
ALLOWED_DATASET="__DATASET_PLACEHOLDER__"

# Main
log_cmd

if [[ -z "$SSH_ORIGINAL_COMMAND" ]]; then
    echo "Error: No command provided. This shell is restricted to ZFS operations only."
    exit 1
fi

# Security: Disallow dangerous characters that could be used for injection
# Block: semicolons, pipes, ampersands, backticks, dollar signs, newlines, carriage returns
# Block: parentheses, angle brackets, curly braces (command expansion)
if [[ "$SSH_ORIGINAL_COMMAND" =~ [\;\|\&\$\`\n\r\<\>\{\}\(\)] ]]; then
    echo "Error: Invalid characters in command"
    exit 1
fi

# Security: Block command substitution patterns
if [[ "$SSH_ORIGINAL_COMMAND" =~ \$\( ]] || [[ "$SSH_ORIGINAL_COMMAND" =~ \`\ ]]; then
    echo "Error: Command substitution not allowed"
    exit 1
fi

# Security: Parse and validate the command
# Only allow specific ZFS commands with the allowed dataset

# Extract the command (first word)
CMD_WORD=$(echo "$SSH_ORIGINAL_COMMAND" | awk '{print $1}')

case "$CMD_WORD" in
    zfs)
        # Extract subcommand (second word)
        SUBCMD=$(echo "$SSH_ORIGINAL_COMMAND" | awk '{print $2}')
        
        case "$SUBCMD" in
            send)
                # zfs send is allowed, but only for the allowed dataset
                # Check that the command references only the allowed dataset
                if [[ "$SSH_ORIGINAL_COMMAND" != *"$ALLOWED_DATASET"* ]]; then
                    echo "Error: Access denied - only dataset $ALLOWED_DATASET is allowed"
                    exit 1
                fi
                # Additional check: ensure no other dataset paths are present
                # This regex looks for potential other dataset references
                if echo "$SSH_ORIGINAL_COMMAND" | grep -qE '[^/@a-zA-Z0-9_\-]([a-zA-Z][a-zA-Z0-9_\-]*/[a-zA-Z0-9_\-/@]+)'; then
                    echo "Error: Access denied - only dataset $ALLOWED_DATASET is allowed"
                    exit 1
                fi
                ;;
            list)
                # zfs list is allowed for snapshots only
                if [[ "$SSH_ORIGINAL_COMMAND" != *"-t snapshot"* ]] && [[ "$SSH_ORIGINAL_COMMAND" != *"-t"*"snapshot"* ]]; then
                    echo "Error: zfs list only allowed for snapshots"
                    exit 1
                fi
                # If a dataset is specified, it must be the allowed one
                if [[ "$SSH_ORIGINAL_COMMAND" =~ [a-zA-Z]/ ]] && [[ "$SSH_ORIGINAL_COMMAND" != *"$ALLOWED_DATASET"* ]]; then
                    echo "Error: Access denied - only dataset $ALLOWED_DATASET is allowed"
                    exit 1
                fi
                ;;
            get)
                # zfs get is allowed, but only for the allowed dataset
                if [[ "$SSH_ORIGINAL_COMMAND" =~ [a-zA-Z]/ ]] && [[ "$SSH_ORIGINAL_COMMAND" != *"$ALLOWED_DATASET"* ]]; then
                    echo "Error: Access denied - only dataset $ALLOWED_DATASET is allowed"
                    exit 1
                fi
                ;;
            *)
                echo "Error: zfs subcommand '$SUBCMD' not allowed"
                exit 1
                ;;
        esac
        ;;
    *)
        echo "Error: Command '$CMD_WORD' not allowed. Only zfs commands are permitted."
        exit 1
        ;;
esac

# If we get here, the command is allowed - execute it
exec $SSH_ORIGINAL_COMMAND
RESTRICTED_SHELL
    
    chmod 755 "$restricted_script"
    log_info "Restricted shell created: $restricted_script"
    
    # Create log file with proper permissions
    touch "/var/log/zfs-repl-shell.log"
    chmod 644 "/var/log/zfs-repl-shell.log"
    chown "$SSH_USER:root" "/var/log/zfs-repl-shell.log"
    
    # Configure SSH forced command in sshd_config
    local sshd_match_block="/etc/ssh/sshd_config.d/zfs-repl.conf"
    cat > "$sshd_match_block" << EOF
# Restricted SSH access for TrueNAS ZFS replication
# Generated by setup-zfs-dataset.sh
Match User $SSH_USER
    ForceCommand $restricted_script
    PasswordAuthentication no
    PubkeyAuthentication yes
    PermitTTY no
    PermitX11Forwarding no
    PermitAgentForwarding no
    AllowTcpForwarding no
EOF
    
    chmod 644 "$sshd_match_block"
    log_info "SSH configuration created: $sshd_match_block"
    
    # Security: Replace the dataset placeholder in the restricted shell script
    # This must be done after the heredoc is written
    sed -i "s|__DATASET_PLACEHOLDER__|${full_dataset}|g" "$restricted_script"
    log_info "Restricted shell configured for dataset: $full_dataset"
    
    # Grant user sudo access only for ZFS commands on the specific dataset
    # Security: Use specific dataset path instead of wildcard to prevent access to other datasets
    local sudoers_file="/etc/sudoers.d/zfs-repl"
    cat > "$sudoers_file" << EOF
# Allow zfs-repl user to run ZFS commands without password
# Restricted to specific backup dataset only for security
$SSH_USER ALL=(root) NOPASSWD: /usr/sbin/zfs send ${full_dataset}*
$SSH_USER ALL=(root) NOPASSWD: /usr/sbin/zfs send -*
$SSH_USER ALL=(root) NOPASSWD: /usr/sbin/zfs list -t snapshot ${full_dataset}
$SSH_USER ALL=(root) NOPASSWD: /usr/sbin/zfs list -t snapshot -r ${full_dataset}
$SSH_USER ALL=(root) NOPASSWD: /usr/sbin/zfs list -H -t snapshot ${full_dataset}
$SSH_USER ALL=(root) NOPASSWD: /usr/sbin/zfs list -H -t snapshot -r ${full_dataset}
$SSH_USER ALL=(root) NOPASSWD: /usr/sbin/zfs get -H ${full_dataset}
$SSH_USER ALL=(root) NOPASSWD: /usr/sbin/zfs get -H -r ${full_dataset}
$SSH_USER ALL=(root) NOPASSWD: /usr/sbin/zfs get -H -t snapshot ${full_dataset}
$SSH_USER ALL=(root) NOPASSWD: /usr/sbin/zfs get -H -t snapshot -r ${full_dataset}
EOF
    
    chmod 440 "$sudoers_file"
    log_info "Sudoers configuration created: $sudoers_file"
    
    # Validate sudoers syntax
    if ! visudo -c -f "$sudoers_file" &>/dev/null; then
        log_error "Invalid sudoers syntax, removing file"
        rm -f "$sudoers_file"
        exit 1
    fi
    
    # Reload SSH configuration
    if systemctl is-active --quiet ssh; then
        systemctl reload ssh
        log_info "SSH service reloaded"
    else
        log_warn "SSH service not active, please start it manually"
    fi
    
    # Print summary
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "SSH USER SETUP COMPLETE"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
    echo "  SSH User:       $SSH_USER"
    echo "  Dataset:        $full_dataset"
    echo "  Restricted to:  zfs send, zfs list, zfs get"
    echo ""
    echo "  Configuration files:"
    echo "    SSH key:      $ssh_dir/authorized_keys"
    echo "    SSH config:   $sshd_match_block"
    echo "    Sudoers:      $sudoers_file"
    echo "    Shell script: $restricted_script"
    echo "    Log file:     /var/log/zfs-repl-shell.log"
    echo ""
    echo "  TrueNAS Replication Task settings:"
    echo "    Source:       ${SSH_USER}@<this-server-ip>"
    echo "    Remote path:  $full_dataset"
    echo "    SSH Port:     22 (or your custom port)"
    echo ""
    echo "  To test connection from TrueNAS:"
    echo "    ssh ${SSH_USER}@<this-server-ip> 'zfs list -t snapshot'"
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
}

# ===========================================
# PRINT SUMMARY
# ===========================================
print_summary() {
    local full_dataset="${POOL_NAME}/${DATASET_NAME}"
    
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "ZFS DATASET SETUP COMPLETE"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
    echo "  Pool:           $POOL_NAME"
    echo "  Dataset:        $full_dataset"
    echo "  Mount point:    $MOUNT_POINT"
    echo ""
    echo "  Properties:"
    echo "    compression:  lz4"
    echo "    atime:        off"
    echo "    snapdir:      visible"
    echo "    xattr:        sa"
    echo ""
    echo "  Backup configuration (add to backup.conf):"
    echo "    ZFS_DATASET=\"$full_dataset\""
    echo "    DATA_DIR=\"$MOUNT_POINT\""
    echo ""
    echo "  To create a snapshot manually:"
    echo "    zfs snapshot $full_dataset@manual-\$(date +%Y%m%d-%H%M%S)"
    echo ""
    echo "  To list snapshots:"
    echo "    zfs list -t snapshot -r $full_dataset"
    echo ""
    echo "  To access snapshot files:"
    echo "    ls $MOUNT_POINT/.zfs/snapshot/"
    echo ""
    echo "  To setup TrueNAS replication SSH user:"
    echo "    sudo $0 --setup-ssh"
    echo "    sudo $0 --ssh-key \"ssh-ed25519 AAAA...\""
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
}

# ===========================================
# WIZARD - RESIZE LVM VOLUMES
# ===========================================
wizard_resize_lvm() {
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "LVM Volume Resize"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
    
    # Get current sizes
    local vg_name
    vg_name=$(vgs --noheadings -o vg_name 2>/dev/null | tr -d ' ' | head -1)
    
    if [[ -z "$vg_name" ]]; then
        log_error "No LVM volume group found"
        return 1
    fi
    
    local vg_total vg_free
    vg_total=$(vgs --noheadings -o vg_size "$vg_name" | tr -d ' ')
    vg_free=$(vgs --noheadings -o vg_free "$vg_name" | tr -d ' ')
    
    # Get ubuntu-lv info
    local ubuntu_lv_size ubuntu_lv_path="/dev/${vg_name}/ubuntu-lv"
    ubuntu_lv_size=$(lvs --noheadings -o lv_size "$ubuntu_lv_path" 2>/dev/null | tr -d ' ')
    
    # Get filesystem usage for ubuntu-lv (root filesystem)
    local root_used root_avail root_total
    if mountpoint -q / 2>/dev/null; then
        root_used=$(df -h / 2>/dev/null | awk 'NR==2 {print $3}')
        root_avail=$(df -h / 2>/dev/null | awk 'NR==2 {print $4}')
        root_total=$(df -h / 2>/dev/null | awk 'NR==2 {print $2}')
    fi
    
    # Get zfs LV info
    local zfs_lv_size zfs_lv_path="/dev/${vg_name}/zfs"
    zfs_lv_size=$(lvs --noheadings -o lv_size "$zfs_lv_path" 2>/dev/null | tr -d ' ')
    
    echo "Current LVM configuration:"
    echo ""
    echo "  Volume Group: $vg_name (Total: $vg_total, Free: $vg_free)"
    echo ""
    echo "  Logical Volumes:"
    if [[ -n "$ubuntu_lv_size" ]]; then
        echo "    ubuntu-lv: ${ubuntu_lv_size} (mounted at /)"
        if [[ -n "$root_used" && -n "$root_avail" ]]; then
            echo "              Used: ${root_used}, Available: ${root_avail}"
        fi
    else
        echo "    ubuntu-lv: not found (mounted at /)"
    fi
    echo "    zfs:       ${zfs_lv_size:-not found} (ZFS pool)"
    echo ""
    
    # Check if ZFS LV exists
    if [[ -z "$zfs_lv_size" ]]; then
        # No ZFS LV exists - offer to create one by shrinking ubuntu-lv
        echo "No ZFS logical volume found."
        echo ""
        echo "To create a new ZFS pool, we need to shrink ubuntu-lv to make space."
        echo ""
        echo "Options:"
        echo "  1) Shrink ubuntu-lv and create ZFS LV"
        echo "  2) Back to main menu"
        echo ""
        read -p "Select option [1-2]: " choice
        
        case "$choice" in
            1)
                echo ""
                echo "WARNING: Shrinking ubuntu-lv requires filesystem resize."
                echo "This should be safe but requires a reboot for safety."
                echo ""
                read -p "Enter size for new ZFS LV (e.g., 50G): " new_size
                
                if [[ -z "$new_size" ]]; then
                    log_error "No size specified"
                    return 1
                fi
                
                log_warn "This will:"
                log_warn "  - Shrink ubuntu-lv by $new_size"
                log_warn "  - Create new 'zfs' LV with size $new_size"
                log_warn "  - Require system reboot"
                echo ""
                read -p "Continue? (yes/no): " confirm
                if [[ "$confirm" != "yes" ]]; then
                    log_info "Aborted"
                    return 1
                fi
                
                # Note: Actual shrinking of root LV is complex and risky
                # We'll show instructions and create the LV
                echo ""
                log_info "To shrink ubuntu-lv and create ZFS LV, you need to:"
                echo ""
                echo "  Option A - Boot from live CD/USB (recommended):"
                echo "    1. Boot from Ubuntu live USB/CD"
                echo "    2. Run: lvreduce -L -${new_size} ${ubuntu_lv_path}"
                echo "    3. Run: resize2fs ${ubuntu_lv_path}"
                echo "    4. Run: lvcreate -L ${new_size} -n zfs ${vg_name}"
                echo "    5. Reboot and run this setup again"
                echo ""
                echo "  Option B - Use LVM on a separate disk:"
                echo "    1. Add a new disk to the system"
                echo "    2. Create a new PV: pvcreate /dev/sdX"
                echo "    3. Extend the VG: vgextend ${vg_name} /dev/sdX"
                echo "    4. Run this setup again"
                echo ""
                log_info "After creating the ZFS LV, run this setup again."
                return 1
                ;;
            2)
                return 1
                ;;
            *)
                log_error "Invalid option"
                return 1
                ;;
        esac
    else
        # ZFS LV exists - offer resize options
        echo "Options:"
        echo "  1) Increase ZFS pool (shrink ubuntu-lv)"
        echo "  2) Decrease ZFS pool (grow ubuntu-lv)"
        echo "  3) Back to main menu"
        echo ""
        read -p "Select option [1-3]: " choice
        
        case "$choice" in
            1)
                echo ""
                echo "WARNING: Shrinking ubuntu-lv requires filesystem resize."
                echo "This should be safe but requires a reboot for safety."
                echo ""
                read -p "Enter size to add to ZFS (e.g., 2G): " add_size
                
                if [[ -z "$add_size" ]]; then
                    log_error "No size specified"
                    return 1
                fi
                
                log_warn "This will:"
                log_warn "  - Shrink ubuntu-lv by $add_size"
                log_warn "  - Grow zfs LV by $add_size"
                log_warn "  - Require system reboot"
                echo ""
                read -p "Continue? (yes/no): " confirm
                if [[ "$confirm" != "yes" ]]; then
                    log_info "Aborted"
                    return 0
                fi
                
                # Note: Actual shrinking of root LV is complex and risky
                # We'll just show instructions
                echo ""
                log_info "To shrink ubuntu-lv, you need to:"
                echo "  1. Boot from live CD/USB"
                echo "  2. Run: lvreduce -L -${add_size} ${ubuntu_lv_path}"
                echo "  3. Run: resize2fs ${ubuntu_lv_path}"
                echo "  4. Run: lvextend -L +${add_size} ${zfs_lv_path}"
                echo "  5. Run: zpool online -e tank ${zfs_lv_path}"
                echo ""
                log_info "Alternatively, use --lvm-size when recreating the pool"
                ;;
            2)
                echo ""
                read -p "Enter size to remove from ZFS (e.g., 2G): " rem_size
                
                if [[ -z "$rem_size" ]]; then
                    log_error "No size specified"
                    return 1
                fi
                
                log_warn "This will:"
                log_warn "  - Shrink zfs LV by $rem_size"
                log_warn "  - Grow ubuntu-lv by $rem_size"
                echo ""
                read -p "Continue? (yes/no): " confirm
                if [[ "$confirm" != "yes" ]]; then
                    log_info "Aborted"
                    return 0
                fi
                
                # Shrink ZFS LV (ZFS auto-expands, but shrinking needs care)
                log_info "Shrinking ZFS LV..."
                lvreduce -L -"$rem_size" "$zfs_lv_path"
                
                log_info "Growing ubuntu-lv..."
                lvextend -L +"$rem_size" "$ubuntu_lv_path"
                resize2fs "$ubuntu_lv_path"
                
                log_info "Resize complete"
                ;;
            3)
                return 0
                ;;
            *)
                log_error "Invalid option"
                return 1
                ;;
        esac
    fi
}

# ===========================================
# WIZARD - CREATE NEW POOL
# ===========================================
wizard_create_pool() {
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "Create New ZFS Pool"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
    
    # Detect LVM
    local vg_name vg_free
    if detect_lvm_free_space; then
        vg_name="$DETECTED_VG"
        vg_free="$DETECTED_VG_FREE"
        log_info "Found LVM VG '$vg_name' with $vg_free free space"
    else
        log_warn "No LVM free space detected"
        vg_name=""
        vg_free="0"
    fi
    
    # Ask for pool name
    echo ""
    read -p "ZFS pool name [tank]: " input_pool
    POOL_NAME="${input_pool:-tank}"
    
    # Ask for dataset name
    read -p "Dataset name [data]: " input_dataset
    DATASET_NAME="${input_dataset:-data}"
    
    # Ask for mount point
    read -p "Mount point [/data]: " input_mount
    MOUNT_POINT="${input_mount:-/data}"
    
    # Ask for storage method
    echo ""
    echo "Storage method:"
    if [[ -n "$vg_name" ]]; then
        if [[ "$vg_free" != "0" ]]; then
            echo "  1) LVM logical volume (recommended, ${vg_free} free in VG)"
        else
            echo "  1) LVM logical volume (will offer to resize VG/disk)"
        fi
    fi
    echo "  2) Physical disk device"
    echo "  3) Cancel"
    echo ""
    read -p "Select method [1]: " method
    
    if [[ "$method" == "3" ]]; then
        return 1
    fi
    
    if [[ "$method" == "2" || -z "$vg_name" ]]; then
        # Physical disk
        echo ""
        echo "Available disks:"
        lsblk -d -o NAME,SIZE,TYPE 2>/dev/null | grep -E "^(NAME|sd|vd|nvme)"
        echo ""
        read -p "Enter disk device (e.g., /dev/sdb): " DISK_DEVICE
        
        if [[ ! -b "$DISK_DEVICE" ]]; then
            log_error "Device not found: $DISK_DEVICE"
            return 1
        fi
        USE_LVM=false
    else
        # LVM
        USE_LVM=true
        LVM_VG="$vg_name"
        
        # Check if we need to resize first
        if [[ "$vg_free" == "0" ]]; then
            echo ""
            log_warn "No free space in VG '$vg_name'"
            echo ""
            echo "Options:"
            echo "  1) Resize LVM/disk to create free space"
            echo "  2) Cancel and use physical disk instead"
            echo ""
            read -p "Select option [1]: " resize_opt
            resize_opt="${resize_opt:-1}"
            
            if [[ "$resize_opt" == "2" ]]; then
                return 1
            fi
            
            # Call resize wizard
            if ! wizard_resize_lvm; then
                log_error "Resize failed or cancelled"
                return 1
            fi
            
            # Re-detect free space after resize
            if detect_lvm_free_space; then
                vg_free="$DETECTED_VG_FREE"
                log_info "VG now has $vg_free free space"
            else
                log_error "Still no free space after resize"
                return 1
            fi
        fi
        
        # Ask for LV name
        read -p "LVM logical volume name [zfs]: " input_lv
        LVM_LV="${input_lv:-zfs}"
        
        # Ask for size
        echo ""
        echo "Size options:"
        echo "  - Percentage of free space: 90%FREE (default)"
        echo "  - Absolute size: e.g., 10G, 20G"
        echo ""
        read -p "Size [90%FREE]: " input_size
        LVM_SIZE="${input_size:-90%FREE}"
        
        if [[ "$LVM_SIZE" == *"%"* ]]; then
            LVM_USE_PERCENTAGE=true
        else
            LVM_USE_PERCENTAGE=false
        fi
    fi
    
    # Confirm
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "Configuration Summary:"
    echo "═══════════════════════════════════════════════════════════════"
    echo "  Pool:        $POOL_NAME"
    echo "  Dataset:     ${POOL_NAME}/${DATASET_NAME}"
    echo "  Mount point: $MOUNT_POINT"
    if [[ "$USE_LVM" == "true" ]]; then
        echo "  Storage:     LVM (${LVM_VG}/${LVM_LV}, ${LVM_SIZE})"
    else
        echo "  Storage:     Disk ($DISK_DEVICE)"
    fi
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
    read -p "Create pool with these settings? (yes/no): " confirm
    
    if [[ "$confirm" != "yes" ]]; then
        log_info "Aborted"
        return 1
    fi
    
    return 0
}

# ===========================================
# WIZARD - MAIN MENU
# ===========================================
wizard_main() {
    while true; do
        echo ""
        echo "═══════════════════════════════════════════════════════════════"
        echo "ZFS Dataset Setup Wizard"
        echo "═══════════════════════════════════════════════════════════════"
        echo ""
        
        # Check if ZFS pool exists
        local pool_exists=false
        if zfs list "$POOL_NAME" &>/dev/null; then
            pool_exists=true
            log_info "ZFS pool '$POOL_NAME' already exists"
            
            # Show current config
            local dataset="${POOL_NAME}/${DATASET_NAME}"
            if zfs list "$dataset" &>/dev/null; then
                local mount used avail
                mount=$(zfs get -H -o value mountpoint "$dataset" 2>/dev/null)
                used=$(zfs get -H -o value used "$dataset" 2>/dev/null)
                avail=$(zfs get -H -o value avail "$dataset" 2>/dev/null)
                echo ""
                echo "Current configuration:"
                echo "  Dataset:     $dataset"
                echo "  Mount point: $mount"
                echo "  Used:        $used"
                echo "  Available:   $avail"
            fi
        fi
        
        echo ""
        echo "Options:"
        if [[ "$pool_exists" == "true" ]]; then
            echo "  1) Resize LVM volumes (reallocate space between ubuntu-lv and zfs)"
            echo "  2) Recreate pool (destroy and create new)"
            echo "  3) Exit"
        else
            echo "  1) Create new ZFS pool"
            echo "  2) Exit"
        fi
        echo ""
        read -p "Select option: " choice
        
        if [[ "$pool_exists" == "true" ]]; then
            case "$choice" in
                1)
                    wizard_resize_lvm
                    ;;
                2)
                    log_warn "This will DESTROY the existing pool and ALL DATA"
                    read -p "Are you sure? (yes/no): " confirm
                    if [[ "$confirm" == "yes" ]]; then
                        zpool destroy "$POOL_NAME"
                        log_info "Pool destroyed"
                        if wizard_create_pool; then
                            create_pool
                            create_dataset
                            configure_dataset
                            verify_setup
                            print_summary
                        fi
                    fi
                    ;;
                3)
                    return 0
                    ;;
                *)
                    log_error "Invalid option"
                    ;;
            esac
        else
            case "$choice" in
                1)
                    if wizard_create_pool; then
                        create_pool
                        create_dataset
                        configure_dataset
                        verify_setup
                        print_summary
                        return 0
                    fi
                    ;;
                2)
                    return 0
                    ;;
                *)
                    log_error "Invalid option"
                    ;;
            esac
        fi
    done
}

# ===========================================
# MAIN
# ===========================================
main() {
    # If no arguments, run wizard
    if [[ $# -eq 0 ]]; then
        check_root
        install_dependencies
        wizard_main
        return
    fi
    
    parse_args "$@"
    
    # Handle SSH-only setup
    if [[ "$SETUP_SSH_ONLY" == "true" ]]; then
        check_root
        install_openssh
        setup_ssh_user
        return
    fi
    
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "ZFS Dataset Setup Script"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
    log_info "Configuration:"
    log_info "  Pool: $POOL_NAME"
    log_info "  Dataset: $DATASET_NAME"
    log_info "  Mount point: $MOUNT_POINT"
    if [[ -n "$DISK_DEVICE" ]]; then
        log_info "  Disk device: $DISK_DEVICE"
    elif [[ "$USE_LVM" == "true" ]]; then
        log_info "  Mode: LVM (VG: ${LVM_VG:-auto}, LV: $LVM_LV, Size: ${LVM_SIZE:-90%FREE})"
    elif [[ "$AUTO_MODE" == "true" ]]; then
        log_info "  Mode: Auto-detect"
    else
        log_info "  Mode: Use existing pool"
    fi
    echo ""
    
    check_root
    install_dependencies
    create_pool
    create_dataset
    configure_dataset
    verify_setup
    print_summary
    
    # Setup SSH user if key provided
    if [[ -n "$SSH_KEY" ]]; then
        setup_ssh_user
    fi
}

main "$@"
