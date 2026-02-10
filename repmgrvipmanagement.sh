#!/bin/bash
#
# Repmgr Floating VIP Manager
# Manages a floating VIP based on PostgreSQL primary node detection
# To be called from repmgr event_notification_command
#
# Usage: manage_vip.sh <event_type> <node_id> <success_status>

set -euo pipefail

# ============================================================================
# CONFIGURATION - CUSTOMIZE THESE VALUES
# ============================================================================

# Node IP Addresses
NODE1_IP="192.168.121.82"   # Primary candidate node1
NODE2_IP="192.168.121.194"  # Primary candidate node2
NODE3_IP="192.168.121.172"  # Witness node

# Floating VIP Configuration
FLOATING_VIP="192.168.121.100"
VIP_NETMASK="32"
VIP_INTERFACE="eth0"

# PostgreSQL Configuration
PGDATA="/var/lib/pgsql/15/data"
PGPORT="5432"
PGUSER="postgres"

# Repmgr Configuration
REPMGR_CONF="/var/lib/pgsql"
REPMGR_BIN="/usr/pgsql-15/bin/repmgr"
REPMGR_USER="postgres"

# Paths
PSQL_BIN="/usr/pgsql-15/bin/psql"
IP_BIN="/usr/sbin/ip"
ARPING_BIN="/usr/bin/arping"

# Logging
LOG_FILE="/var/log/repmgr/vip_manager.log"
MAX_LOG_SIZE=10485760  # 10MB

EMAILS="pankaj.shishodia@esteltelecom.com"

# ============================================================================
# FUNCTIONS
# ============================================================================



log_message() {
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$timestamp] $1" | tee -a "$LOG_FILE"
}

rotate_log() {
    if [[ -f "$LOG_FILE" ]] && [[ $(stat -f%z "$LOG_FILE" 2>/dev/null || stat -c%s "$LOG_FILE" 2>/dev/null) -gt $MAX_LOG_SIZE ]]; then
        mv "$LOG_FILE" "${LOG_FILE}.old"
        log_message "Log rotated"
    fi
}

get_local_ip() {
    hostname -I | awk '{print $1}'
}

send_notification() {
  . "$REP_MGR_CUSTOM_CONF_PATH"
  EMAIL_BODY=$1
  EMAIL_SUBJECT=$2
  echo "$EMAIL_BODY" | mailx -s "$EMAIL_SUBJECT" $EMAILS
}

# Check for split-brain and remove VIP from both nodes if detected
check_and_handle_split_brain() {
    local local_ip=$(get_local_ip)
    local remote_ip=""

    # Determine remote node
    if [[ "$local_ip" == "$NODE1_IP" ]]; then
        remote_ip="$NODE2_IP"
    elif [[ "$local_ip" == "$NODE2_IP" ]]; then
        remote_ip="$NODE1_IP"
    else
        return 0  # Not a primary candidate node
    fi

    log_message "Checking for split-brain scenario..."

    # Check if local node is primary
    local local_is_primary=false
    if $PSQL_BIN -U "$PGUSER" -p "$PGPORT" -tAc "SELECT pg_is_in_recovery();" 2>/dev/null | grep -q "^f$"; then
        local_is_primary=true
        log_message "Local node ($local_ip): NOT in recovery"
    fi

    # Check if remote node is primary
    local remote_is_primary=false
    if ssh -o BatchMode=yes -o ConnectTimeout=3 "$REPMGR_USER@$remote_ip" \
        "$PSQL_BIN -U $PGUSER -p $PGPORT -tAc \"SELECT pg_is_in_recovery();\"" 2>/dev/null | grep -q "^f$"; then
        remote_is_primary=true
        log_message "Remote node ($remote_ip): NOT in recovery"
    fi

    # If both are primary - SPLIT BRAIN DETECTED
    if [[ "$local_is_primary" == "true" ]] && [[ "$remote_is_primary" == "true" ]]; then
        log_message "🚨 SPLIT-BRAIN DETECTED! Both nodes think they are primary!"
        log_message "Removing VIP from BOTH nodes as safety measure..."

        # Remove VIP from local node
        remove_vip

        # Remove VIP from remote node
        ssh -o BatchMode=yes -o ConnectTimeout=3 "$REPMGR_USER@$remote_ip" \
            "sudo $IP_BIN addr del $FLOATING_VIP/$VIP_NETMASK dev $VIP_INTERFACE 2>/dev/null || true"

        MSG='VIP_REMOVED'

        log_message "VIP removed from remote node $remote_ip"

        log_message "⚠ MANUAL INTERVENTION REQUIRED - Resolve split-brain before restoring VIP"

        if ["$MSG" == "VIP_REMOVED" ]
            
            then
                                     
                BODY=`echo -e "Hi DBAs \n ALERT-LEVEL : CRITICAL \n ALERT-TYPE : Standby Promote \n HOST-NAME : $NODE \n ALERT-TITLE : VIP is removed because two primary nodes were detected. \n ALERT-DETAILS : VIP is not assigned to any nodes. Please refer script logs \n"`
                SUBJECT="CRITICAL:VIP is removed because two primary nodes were detected .Please refer script logs"
                send_notification "$BODY" "$SUBJECT"
                              
        fi

        return 1  # Split-brain detected
    fi

    return 0  # No split-brain
}

# Check if PostgreSQL is in recovery mode (standby)
check_pg_recovery() {
    local result
    result=$($PSQL_BIN -U "$PGUSER" -p "$PGPORT" -tAc "SELECT pg_is_in_recovery();" 2>/dev/null || echo "error")

    if [[ "$result" == "f" ]]; then
        return 0  # Not in recovery = primary
    else
        return 1  # In recovery or error = not primary
    fi
}

# Get repmgr node role
get_repmgr_role() {
    local role timeout_pid
    role=$($REPMGR_BIN -f "$REPMGR_CONF" node check --role 2>/dev/null) & timeout_pid=$!

    (sleep 3 && kill $timeout_pid 2>/dev/null) &
    timeout_watcher=$!

    if wait $timeout_pid 2>/dev/null; then
        role=$(cat /proc/$timeout_pid/comm 2>/dev/null || echo "")
        kill $timeout_watcher 2>/dev/null
    else
        role=""
    fi
    echo "$role"
}

# Get cluster primary from repmgr
get_cluster_primary_ip() {
    local primary_node
    primary_node=$($REPMGR_BIN -f "$REPMGR_CONF" cluster show --csv 2>/dev/null | grep 'primary' | head -1 | cut -d',' -f3 || echo "")
    echo "$primary_node"
}

# Verify this node is truly primary using multiple checks
is_this_node_primary() {
    local checks_passed=0
    local total_checks=3

    if check_pg_recovery; then
        log_message "✓ Check 1 passed: pg_is_in_recovery() = false"
        ((checks_passed++))
    else
        log_message "✗ Check 1 failed: Node is in recovery mode"
    fi

    local repmgr_role=$(get_repmgr_role)
    if [[ "$repmgr_role" == "OK (node is primary)" ]]; then
        log_message "✓ Check 2 passed: repmgr role = primary"
        ((checks_passed++))
    else
        log_message "✗ Check 2 failed: repmgr role = $repmgr_role"
    fi

    local cluster_primary=$(get_cluster_primary_ip)
    local local_ip=$(get_local_ip)
    if [[ "$cluster_primary" == "$local_ip" ]] || [[ -z "$cluster_primary" && $checks_passed -ge 1 ]]; then
        log_message "✓ Check 3 passed: Cluster primary = $cluster_primary (local: $local_ip)"
        ((checks_passed++))
    else
        log_message "✗ Check 3 failed: Cluster primary = $cluster_primary (local: $local_ip)"
    fi

    if [[ $checks_passed -ge 2 ]]; then
        log_message "Primary verification: $checks_passed/$total_checks checks passed - NODE IS PRIMARY"
        return 0
    else
        log_message "Primary verification: $checks_passed/$total_checks checks passed - NODE IS NOT PRIMARY"
        return 1
    fi
}

# Check if VIP is already assigned to this interface
has_vip() {
    sudo $IP_BIN addr show "$VIP_INTERFACE" | grep -q "$FLOATING_VIP/$VIP_NETMASK"
    return $?
}

# Add VIP to interface
add_vip() {
    log_message "Adding VIP $FLOATING_VIP to $VIP_INTERFACE"

    if has_vip; then
        log_message "VIP already assigned to this node"
        return 0
    fi

    if sudo $IP_BIN addr add "$FLOATING_VIP/$VIP_NETMASK" dev "$VIP_INTERFACE" 2>/dev/null; then
        log_message "✓ VIP successfully added"
        update_arp_tables
        return 0
    else
        log_message "✗ Failed to add VIP"
        return 1
    fi
}

# Remove VIP from interface
remove_vip() {
    log_message "Removing VIP $FLOATING_VIP from $VIP_INTERFACE"

    if ! has_vip; then
        log_message "VIP not assigned to this node"
        return 0
    fi

    if sudo $IP_BIN addr del "$FLOATING_VIP/$VIP_NETMASK" dev "$VIP_INTERFACE" 2>/dev/null; then
        log_message "✓ VIP successfully removed"
        return 0
    else
        log_message "✗ Failed to remove VIP (may not be assigned)"
        return 1
    fi
}

# Remove VIP from another node via SSH
remove_vip_remote() {
    local target_ip="$1"
    log_message "Attempting to remove VIP from remote node $target_ip"

    ssh -o BatchMode=yes -o ConnectTimeout=3 "$REPMGR_USER@$target_ip" \
        "sudo $IP_BIN addr del $FLOATING_VIP/$VIP_NETMASK dev $VIP_INTERFACE 2>/dev/null || true"

    if [[ $? -eq 0 ]]; then
        log_message "✓ VIP removed from remote node $target_ip"
    else
        log_message "✗ Failed to remove VIP from remote node $target_ip"
    fi
}

# Update ARP tables across network
update_arp_tables() {
    log_message "Updating ARP tables for $FLOATING_VIP"

    if command -v "$ARPING_BIN" &> /dev/null; then
        $ARPING_BIN -c 3 -A -I "$VIP_INTERFACE" "$FLOATING_VIP" &>/dev/null || true
        $ARPING_BIN -c 3 -U -I "$VIP_INTERFACE" "$FLOATING_VIP" &>/dev/null || true
        log_message "✓ ARP tables updated (gratuitous ARP sent)"
    else
        log_message "⚠ arping not available, ARP tables not updated"
    fi
}

# Main VIP management logic
manage_vip() {
    local event_type="$1"
    local local_ip=$(get_local_ip)

    log_message "========================================="
    log_message "Event triggered: $event_type"
    log_message "Local IP: $local_ip"

 # *** ADD THIS SPLIT-BRAIN CHECK HERE ***
    if ! check_and_handle_split_brain; then
        log_message "Split-brain detected - VIP management aborted"
        log_message "========================================="
        return 1
    fi

    if is_this_node_primary; then
        log_message "Decision: This node IS PRIMARY - ensuring VIP is assigned"
        add_vip

        # Remove VIP from other candidate node
        if [[ "$local_ip" == "$NODE1_IP" ]]; then
            remove_vip_remote "$NODE2_IP"
        elif [[ "$local_ip" == "$NODE2_IP" ]]; then
            remove_vip_remote "$NODE1_IP"
        fi
    else
        log_message "Decision: This node IS NOT PRIMARY - ensuring VIP is removed"
        remove_vip
    fi

    log_message "VIP management completed"
    log_message "========================================="
}


# ============================================================================
# MAIN EXECUTION
# ============================================================================

# Ensure log directory exists
mkdir -p $(dirname "$LOG_FILE")

# Get repmgr event parameters
EVENT_TYPE="${1:-manual}"
NODE_ID="${2:-unknown}"
SUCCESS="${3:-unknown}"
EVENT_DETAILS="${4:-}"

# Execute VIP management
manage_vip "$EVENT_TYPE" "$NODE_ID" "$SUCCESS"

exit 0
