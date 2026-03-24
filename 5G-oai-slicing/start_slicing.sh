#!/bin/bash
# ============================================================
# 5G Network WITHOUT Slicing - Deployment Script
# ============================================================
# Mục đích: Chứng minh khi KHÔNG có Network Slicing,
# 2 UE dùng chung SMF/UPF/DNN → UE1 gửi tải nặng sẽ
# ảnh hưởng trực tiếp đến UE2 (không có cô lập tài nguyên).
#
# Topology:
#   UE1 (IMSI: 001010000000101) ─┐
#                                 ├─► SMF (oai-smf) ─► UPF (oai-upf) ─► Internet
#   UE2 (IMSI: 001010000000102) ─┘
#
# Cả 2 UE dùng chung: SST=1, DNN=oai, subnet 12.1.1.0/24
# ============================================================

set -e

# Configuration
NAMESPACE="blueprint"
BP_DIR="$(cd "$(dirname "$0")" && pwd)"
HELM_TIMEOUT="300s"

# Chart paths - dùng chart gốc (không phải slice1/slice2)
CHART_MYSQL="$BP_DIR/oai-5g-core/mysql"
CHART_NRF="$BP_DIR/oai-5g-core/oai-nrf"
CHART_UDR="$BP_DIR/oai-5g-core/oai-udr"
CHART_UDM="$BP_DIR/oai-5g-core/oai-udm"
CHART_AUSF="$BP_DIR/oai-5g-core/oai-ausf"
CHART_AMF="$BP_DIR/oai-5g-core/oai-amf"
CHART_SMF="$BP_DIR/oai-5g-core/oai-smf"   # chart chuẩn, KHÔNG phải oai-smf-slice1
CHART_UPF="$BP_DIR/oai-5g-core/oai-upf"   # chart chuẩn, KHÔNG phải oai-upf-slice1
CHART_GNB="$BP_DIR/oai-gnb"
CHART_UE="$BP_DIR/oai-nr-ue"              # dùng 1 chart, deploy 2 lần với --set khác nhau
CHART_FLEXRIC="$BP_DIR/oai-flexric"
CHART_FLEXRIC_BUILD="$BP_DIR/flexric-build"

# UE config - cả 2 dùng chung DNN, SST, không có SD riêng
UE1_IMSI="001010000000101"
UE2_IMSI="001010000000102"
UE1_IP="12.1.1.101"
UE2_IP="12.1.1.102"
SHARED_DNN="oai"
SHARED_SST="1"
SHARED_SD="16777215"    # 0xFFFFFF = không chỉ định slice cụ thể
UPF_GW="12.1.1.1"      # gateway của UPF trong subnet oai

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
log_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1"; }

# ============================================================
# Helpers
# ============================================================

wait_for_pod() {
    local pod_pattern=$1
    local max_wait=${2:-120}
    local counter=0
    log_info "Waiting for pod '$pod_pattern' to be Running..."
    while [ $counter -lt $max_wait ]; do
        if kubectl get pods -n $NAMESPACE 2>/dev/null | grep -q "$pod_pattern.*Running"; then
            log_success "Pod '$pod_pattern' is ready"
            return 0
        fi
        sleep 2
        counter=$((counter + 2))
    done
    log_error "Timeout waiting for pod '$pod_pattern'"
    return 1
}

wait_for_all_pods() {
    local max_wait=${1:-240}
    local counter=0
    log_info "Waiting for all pods in namespace '$NAMESPACE'..."
    while [ $counter -lt $max_wait ]; do
        local not_ready
        not_ready=$(kubectl get pods -n $NAMESPACE 2>/dev/null | grep -v "Running\|Completed\|NAME" | wc -l)
        if [ "$not_ready" -eq 0 ]; then
            local running
            running=$(kubectl get pods -n $NAMESPACE 2>/dev/null | grep "Running" | wc -l)
            if [ "$running" -gt 0 ]; then
                log_success "All $running pods are Running"
                return 0
            fi
        fi
        sleep 5
        counter=$((counter + 5))
        echo -ne "\r  Waiting... ($counter/$max_wait s)"
    done
    echo ""
    log_warning "Some pods not ready after ${max_wait}s:"
    kubectl get pods -n $NAMESPACE
    return 1
}

get_ue_pod() {
    # $1 = "ue1" hoặc "ue2"
    kubectl get pods -n $NAMESPACE -o name 2>/dev/null \
        | grep "oai-nr-$1" | head -1 | cut -d'/' -f2
}

get_ue_ip() {
    local pod=$1
    kubectl exec -n $NAMESPACE "$pod" -c nr-ue -- \
        ip addr show oaitun_ue1 2>/dev/null | grep -oP "inet \K[0-9.]+" | head -1
}

# ============================================================
# add_ue_subscribers
# Cả 2 UE: SST=1, KHÔNG có SD → cùng đi qua 1 SMF/UPF
# ============================================================
add_ue_subscribers() {
    log_info "Adding UE subscribers (no-slicing mode)..."

    local mysql_pod=""
    local attempt=0
    while [ $attempt -lt 30 ]; do
        mysql_pod=$(kubectl get pods -n $NAMESPACE -o name 2>/dev/null \
            | grep -E 'mysql' | head -1 | cut -d'/' -f2)
        if [ -n "$mysql_pod" ] && \
           kubectl exec -n $NAMESPACE "$mysql_pod" -- mysql -u test -ptest -e "SELECT 1" 2>/dev/null; then
            break
        fi
        sleep 2; attempt=$((attempt+1))
    done

    [ -z "$mysql_pod" ] && { log_error "MySQL pod not found"; return 1; }
    log_info "MySQL pod: $mysql_pod"

    # ----------------------------------------------------------
    # UE1 - IMSI: 001010000000101
    # SST=1, KHÔNG có SD, DNN=oai → cùng path với UE2
    # ----------------------------------------------------------
    log_info "Inserting UE1 (IMSI: $UE1_IMSI) ..."

    kubectl exec -n $NAMESPACE "$mysql_pod" -- mysql -u test -ptest oai_db -e "
    REPLACE INTO AuthenticationSubscription
      (ueid, authenticationMethod, encPermanentKey, protectionParameterId,
       sequenceNumber, authenticationManagementField, algorithmId, encOpcKey, supi)
    VALUES (
      '$UE1_IMSI', '5G_AKA',
      'fec86ba6eb707ed08905757b1bb44b8f',
      'fec86ba6eb707ed08905757b1bb44b8f',
      '{\"sqn\":\"000000000020\",\"sqnScheme\":\"NON_TIME_BASED\",\"lastIndexes\":{\"ausf\":0}}',
      '8000', 'milenage', 'C42449363BBAD02B66D16BC975D77CC1', '$UE1_IMSI'
    );" 2>/dev/null || log_warning "UE1 auth insert failed"

    # QUAN TRỌNG: singleNssai chỉ có sst:1, KHÔNG có sd
    # → AMF sẽ chọn SMF/UPF chuẩn, không dùng slice riêng
    kubectl exec -n $NAMESPACE "$mysql_pod" -- mysql -u test -ptest oai_db -e "
    REPLACE INTO SessionManagementSubscriptionData
      (ueid, servingPlmnid, singleNssai, dnnConfigurations)
    VALUES (
      '$UE1_IMSI', '00101',
      '{\"sst\":1}',
      '{\"$SHARED_DNN\":{
          \"pduSessionTypes\":{\"defaultSessionType\":\"IPV4\"},
          \"sscModes\":{\"defaultSscMode\":\"SSC_MODE_1\"},
          \"5gQosProfile\":{
            \"5qi\":9,
            \"arp\":{\"priorityLevel\":8,\"preemptCap\":\"NOT_PREEMPT\",\"preemptVuln\":\"NOT_PREEMPTABLE\"},
            \"priorityLevel\":1
          },
          \"sessionAmbr\":{\"uplink\":\"1000Mbps\",\"downlink\":\"1000Mbps\"},
          \"staticIpAddress\":[{\"ipv4Addr\":\"$UE1_IP\"}]
       }}'
    );" 2>/dev/null || log_warning "UE1 session insert failed"

    kubectl exec -n $NAMESPACE "$mysql_pod" -- mysql -u test -ptest oai_db -e "
    REPLACE INTO AccessAndMobilitySubscriptionData
      (ueid, servingPlmnid, subscribedUeAmbr, nssai)
    VALUES (
      '$UE1_IMSI', '00101',
      '{\"uplink\":\"1000Mbps\",\"downlink\":\"1000Mbps\"}',
      '{\"defaultSingleNssais\":[{\"sst\":1}],\"singleNssais\":[]}'
    );" 2>/dev/null || log_warning "UE1 access insert failed"

    # ----------------------------------------------------------
    # UE2 - IMSI: 001010000000102
    # SST=1, KHÔNG có SD, DNN=oai → CÙNG path với UE1 (no isolation!)
    # ----------------------------------------------------------
    log_info "Inserting UE2 (IMSI: $UE2_IMSI) ..."

    kubectl exec -n $NAMESPACE "$mysql_pod" -- mysql -u test -ptest oai_db -e "
    REPLACE INTO AuthenticationSubscription
      (ueid, authenticationMethod, encPermanentKey, protectionParameterId,
       sequenceNumber, authenticationManagementField, algorithmId, encOpcKey, supi)
    VALUES (
      '$UE2_IMSI', '5G_AKA',
      'fec86ba6eb707ed08905757b1bb44b8f',
      'fec86ba6eb707ed08905757b1bb44b8f',
      '{\"sqn\":\"000000000020\",\"sqnScheme\":\"NON_TIME_BASED\",\"lastIndexes\":{\"ausf\":0}}',
      '8000', 'milenage', 'C42449363BBAD02B66D16BC975D77CC1', '$UE2_IMSI'
    );" 2>/dev/null || log_warning "UE2 auth insert failed"

    kubectl exec -n $NAMESPACE "$mysql_pod" -- mysql -u test -ptest oai_db -e "
    REPLACE INTO SessionManagementSubscriptionData
      (ueid, servingPlmnid, singleNssai, dnnConfigurations)
    VALUES (
      '$UE2_IMSI', '00101',
      '{\"sst\":1}',
      '{\"$SHARED_DNN\":{
          \"pduSessionTypes\":{\"defaultSessionType\":\"IPV4\"},
          \"sscModes\":{\"defaultSscMode\":\"SSC_MODE_1\"},
          \"5gQosProfile\":{
            \"5qi\":9,
            \"arp\":{\"priorityLevel\":8,\"preemptCap\":\"NOT_PREEMPT\",\"preemptVuln\":\"NOT_PREEMPTABLE\"},
            \"priorityLevel\":1
          },
          \"sessionAmbr\":{\"uplink\":\"1000Mbps\",\"downlink\":\"1000Mbps\"},
          \"staticIpAddress\":[{\"ipv4Addr\":\"$UE2_IP\"}]
       }}'
    );" 2>/dev/null || log_warning "UE2 session insert failed"

    kubectl exec -n $NAMESPACE "$mysql_pod" -- mysql -u test -ptest oai_db -e "
    REPLACE INTO AccessAndMobilitySubscriptionData
      (ueid, servingPlmnid, subscribedUeAmbr, nssai)
    VALUES (
      '$UE2_IMSI', '00101',
      '{\"uplink\":\"1000Mbps\",\"downlink\":\"1000Mbps\"}',
      '{\"defaultSingleNssais\":[{\"sst\":1}],\"singleNssais\":[]}'
    );" 2>/dev/null || log_warning "UE2 access insert failed"

    log_success "Both UE subscribers added (shared SST=1, DNN=$SHARED_DNN)"
}

# ============================================================
# deploy_core - deploy 1 SMF + 1 UPF duy nhất (no slicing)
# ============================================================
deploy_core() {
    log_info "============================================"
    log_info "Deploying 5G Core (NO SLICING)"
    log_info "  SMF: oai-smf  (single instance)"
    log_info "  UPF: oai-upf  (single instance)"
    log_info "============================================"

    log_info "Deploying MySQL..."
    helm upgrade --install oai-core-mysql "$CHART_MYSQL" \
        -n $NAMESPACE --create-namespace --wait --timeout $HELM_TIMEOUT
    wait_for_pod "mysql" 120
    sleep 5

    log_info "Deploying NRF..."
    helm upgrade --install oai-core-nrf "$CHART_NRF" \
        -n $NAMESPACE --wait --timeout $HELM_TIMEOUT

    log_info "Deploying UDR..."
    helm upgrade --install oai-core-udr "$CHART_UDR" \
        -n $NAMESPACE --wait --timeout $HELM_TIMEOUT

    log_info "Deploying UDM..."
    helm upgrade --install oai-core-udm "$CHART_UDM" \
        -n $NAMESPACE --wait --timeout $HELM_TIMEOUT

    log_info "Deploying AUSF..."
    helm upgrade --install oai-core-ausf "$CHART_AUSF" \
        -n $NAMESPACE --wait --timeout $HELM_TIMEOUT

    log_info "Deploying AMF..."
    helm upgrade --install oai-core-amf "$CHART_AMF" \
        -n $NAMESPACE --wait --timeout $HELM_TIMEOUT

    # Chỉ 1 SMF và 1 UPF - KHÔNG tách theo slice
    log_info "Deploying SMF (single, shared)..."
    helm upgrade --install oai-core-smf "$CHART_SMF" \
        -n $NAMESPACE --wait --timeout $HELM_TIMEOUT

    log_info "Deploying UPF (single, shared)..."
    helm upgrade --install oai-core-upf "$CHART_UPF" \
        -n $NAMESPACE --wait --timeout $HELM_TIMEOUT

    log_success "5G Core deployed - 1 SMF + 1 UPF (no slicing)"
}

deploy_flexric() {
    log_info "============================================"
    log_info "Deploying FlexRIC"
    log_info "============================================"

    if ! kubectl get pods -n $NAMESPACE 2>/dev/null | grep -q "flexric.*Running"; then
        helm upgrade --install oai-flexric-build "$CHART_FLEXRIC_BUILD" \
            -n $NAMESPACE --wait --timeout 600s 2>/dev/null || true
    fi

    helm upgrade --install oai-flexric "$CHART_FLEXRIC" \
        -n $NAMESPACE --wait --timeout $HELM_TIMEOUT
    wait_for_pod "flexric" 120
    log_success "FlexRIC deployed"
}

deploy_ran() {
    log_info "============================================"
    log_info "Deploying gNB"
    log_info "============================================"

    helm upgrade --install oai-ran "$CHART_GNB" \
        -n $NAMESPACE --wait --timeout $HELM_TIMEOUT
    wait_for_pod "oai-ran\|oai-gnb" 120
    log_success "gNB deployed"
}

# ============================================================
# deploy_ues - deploy 2 UE từ cùng 1 chart, khác IMSI
# Cả 2 dùng DNN=oai, SST=1 → đi qua cùng SMF/UPF
# ============================================================
deploy_ues() {
    log_info "============================================"
    log_info "Deploying 2 UEs (same DNN=$SHARED_DNN, no slicing)"
    log_info "============================================"

    log_info "Deploying UE1 (IMSI: $UE1_IMSI)..."
    helm upgrade --install oai-nr-ue1 "$CHART_UE" \
        -n $NAMESPACE \
        --set config.fullImsi="$UE1_IMSI" \
        --set config.dnn="$SHARED_DNN" \
        --set config.sst="$SHARED_SST" \
        --set config.sd="$SHARED_SD" \
        --set serviceAccount.name="oai-nr-ue1-sa" \
        --wait --timeout $HELM_TIMEOUT

    log_info "Deploying UE2 (IMSI: $UE2_IMSI)..."
    helm upgrade --install oai-nr-ue2 "$CHART_UE" \
        -n $NAMESPACE \
        --set config.fullImsi="$UE2_IMSI" \
        --set config.dnn="$SHARED_DNN" \
        --set config.sst="$SHARED_SST" \
        --set config.sd="$SHARED_SD" \
        --set serviceAccount.name="oai-nr-ue2-sa" \
        --wait --timeout $HELM_TIMEOUT

    log_success "UE1 & UE2 deployed - both sharing same SMF/UPF"
}

# ============================================================
# verify_connectivity
# ============================================================
verify_connectivity() {
    log_info "============================================"
    log_info "Verifying Connectivity"
    log_info "============================================"

    local attempt ue1_ip ue2_ip ue1_pod ue2_pod

    ue1_pod=$(get_ue_pod "ue1")
    ue2_pod=$(get_ue_pod "ue2")

    # Đợi UE1 lấy IP
    log_info "Waiting for UE1 PDU session..."
    attempt=0
    while [ $attempt -lt 30 ]; do
        ue1_ip=$(kubectl logs -n $NAMESPACE "$ue1_pod" 2>/dev/null \
            | grep -oP "oaitun_ue1 successfully configured, ip address \K[0-9.]+" | tail -1)
        [ -n "$ue1_ip" ] && { log_success "UE1 IP: $ue1_ip"; break; }
        sleep 2; attempt=$((attempt+1))
    done
    [ -z "$ue1_ip" ] && log_warning "UE1 did not get IP"

    # Đợi UE2 lấy IP
    log_info "Waiting for UE2 PDU session..."
    attempt=0
    while [ $attempt -lt 30 ]; do
        ue2_ip=$(kubectl logs -n $NAMESPACE "$ue2_pod" 2>/dev/null \
            | grep -oP "oaitun_ue1 successfully configured, ip address \K[0-9.]+" | tail -1)
        [ -n "$ue2_ip" ] && { log_success "UE2 IP: $ue2_ip"; break; }
        sleep 2; attempt=$((attempt+1))
    done
    [ -z "$ue2_ip" ] && log_warning "UE2 did not get IP"

    # Ping test
    for label in "UE1:$ue1_pod" "UE2:$ue2_pod"; do
        local lbl="${label%%:*}"
        local pod="${label##*:}"
        [ -z "$pod" ] && continue
        if kubectl exec -n $NAMESPACE "$pod" -c nr-ue -- \
               ping -c 3 -I oaitun_ue1 "$UPF_GW" >/dev/null 2>&1; then
            log_success "$lbl → UPF gateway ($UPF_GW): OK"
        else
            log_warning "$lbl → UPF gateway ($UPF_GW): FAILED"
        fi
    done

    echo ""
    echo -e "${CYAN}┌─────────────────────────────────────────┐${NC}"
    echo -e "${CYAN}│         IP Assignment Summary           │${NC}"
    echo -e "${CYAN}├─────────────────────────────────────────┤${NC}"
    printf "${CYAN}│${NC}  UE1: %-34s${CYAN}│${NC}\n" "${ue1_ip:-NOT ASSIGNED}  (expected: 12.1.1.101)"
    printf "${CYAN}│${NC}  UE2: %-34s${CYAN}│${NC}\n" "${ue2_ip:-NOT ASSIGNED}  (expected: 12.1.1.102)"
    echo -e "${CYAN}│${NC}  Subnet: 12.1.1.0/24 (shared)          ${CYAN}│${NC}"
    echo -e "${CYAN}└─────────────────────────────────────────┘${NC}"
    echo ""
    echo -e "${YELLOW}⚠ Cả 2 UE dùng chung SMF + UPF → không có cô lập tài nguyên${NC}"
}

# ============================================================
# run_benchmark - Thí nghiệm chứng minh ảnh hưởng lẫn nhau
# Khi UE1 đẩy tải nặng → UE2 bị ảnh hưởng (latency tăng,
# throughput giảm) vì dùng chung UPF.
# ============================================================
run_benchmark() {
    echo ""
    echo -e "${CYAN}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║     5G WITHOUT SLICING - INTERFERENCE BENCHMARK             ║${NC}"
    echo -e "${CYAN}║  Chứng minh: UE1 tải nặng → UE2 bị ảnh hưởng               ║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    local ue1_pod ue2_pod upf_pod
    ue1_pod=$(get_ue_pod "ue1")
    ue2_pod=$(get_ue_pod "ue2")
    upf_pod=$(kubectl get pods -n $NAMESPACE -o name 2>/dev/null \
        | grep oai-core-upf | head -1 | cut -d'/' -f2)

    if [ -z "$ue1_pod" ] || [ -z "$ue2_pod" ]; then
        log_error "UE pods not found. Run: $0 deploy"
        return 1
    fi

    local ue1_ip ue2_ip
    ue1_ip=$(get_ue_ip "$ue1_pod")
    ue2_ip=$(get_ue_ip "$ue2_pod")

    echo -e "${GREEN}UE1 IP: ${ue1_ip:-NOT ASSIGNED}${NC}  |  ${YELLOW}UE2 IP: ${ue2_ip:-NOT ASSIGNED}${NC}"
    echo ""

    # ── 1. LATENCY BASELINE (không tải) ────────────────────────────
    echo "════════════════════════════════════════════════════════════════"
    echo "   PHASE 1: BASELINE LATENCY (không có tải)"
    echo "════════════════════════════════════════════════════════════════"

    log_info "UE1 ping baseline (20 packets)..."
    local ue1_base_raw ue1_base_avg
    ue1_base_raw=$(kubectl exec -n $NAMESPACE "$ue1_pod" -c nr-ue -- \
        ping -c 20 -i 0.2 -I oaitun_ue1 8.8.8.8 2>&1)
    echo "$ue1_base_raw" | grep -E "^(PING|rtt|---)"
    ue1_base_avg=$(echo "$ue1_base_raw" | grep "rtt" | awk -F'/' '{print $5}')

    echo ""
    log_info "UE2 ping baseline (20 packets)..."
    local ue2_base_raw ue2_base_avg
    ue2_base_raw=$(kubectl exec -n $NAMESPACE "$ue2_pod" -c nr-ue -- \
        ping -c 20 -i 0.2 -I oaitun_ue1 8.8.8.8 2>&1)
    echo "$ue2_base_raw" | grep -E "^(PING|rtt|---)"
    ue2_base_avg=$(echo "$ue2_base_raw" | grep "rtt" | awk -F'/' '{print $5}')

    # ── 2. THROUGHPUT UE1 (baseline) ───────────────────────────────
    echo ""
    echo "════════════════════════════════════════════════════════════════"
    echo "   PHASE 2: THROUGHPUT BASELINE (UE1 → UPF)"
    echo "════════════════════════════════════════════════════════════════"

    if [ -n "$upf_pod" ]; then
        log_info "Starting iperf3 server on UPF..."
        kubectl exec -n $NAMESPACE "$upf_pod" -- pkill iperf3 2>/dev/null || true
        kubectl exec -n $NAMESPACE "$upf_pod" -- iperf3 -s -D 2>/dev/null
        sleep 2

        log_info "UE1 throughput test (5s, upload to UPF $UPF_GW)..."
        local ue1_ul_raw
        ue1_ul_raw=$(kubectl exec -n $NAMESPACE "$ue1_pod" -c nr-ue -- \
            timeout 12 iperf3 -c "$UPF_GW" -t 5 -B "$ue1_ip" 2>&1)
        echo "$ue1_ul_raw" | grep -E "sender|receiver" | tail -2
        local ue1_ul_bw
        ue1_ul_bw=$(echo "$ue1_ul_raw" | grep "sender" | awk '{print $7" "$8}')

        echo ""
        log_info "UE2 throughput test (5s, upload to UPF $UPF_GW)..."
        local ue2_ul_raw
        ue2_ul_raw=$(kubectl exec -n $NAMESPACE "$ue2_pod" -c nr-ue -- \
            timeout 12 iperf3 -c "$UPF_GW" -t 5 -B "$ue2_ip" 2>&1)
        echo "$ue2_ul_raw" | grep -E "sender|receiver" | tail -2
        local ue2_ul_bw
        ue2_ul_bw=$(echo "$ue2_ul_raw" | grep "sender" | awk '{print $7" "$8}')
    fi

    # ── 3. INTERFERENCE TEST - KCIH CỐT ─────────────────────────────
    echo ""
    echo "════════════════════════════════════════════════════════════════"
    echo "   PHASE 3: INTERFERENCE TEST ← Kết quả quan trọng nhất"
    echo "   Mục tiêu: Chứng minh UE1 ảnh hưởng đến UE2"
    echo "════════════════════════════════════════════════════════════════"
    echo ""

    log_info "Bước 1: Đo latency UE2 khi KHÔNG có tải (baseline)..."
    local ue2_no_load_raw ue2_no_load_avg
    ue2_no_load_raw=$(kubectl exec -n $NAMESPACE "$ue2_pod" -c nr-ue -- \
        ping -c 15 -i 0.2 -I oaitun_ue1 8.8.8.8 2>&1)
    echo "$ue2_no_load_raw" | grep "rtt"
    ue2_no_load_avg=$(echo "$ue2_no_load_raw" | grep "rtt" | awk -F'/' '{print $5}')
    echo -e "  ${GREEN}→ UE2 RTT (no load): ${ue2_no_load_avg} ms${NC}"

    echo ""
    log_info "Bước 2: Bắt đầu flood traffic từ UE1 (4 luồng song song, 20s)..."
    echo "         UE1 → UPF (shared) với 4 parallel streams..."
    if [ -n "$upf_pod" ]; then
        kubectl exec -n $NAMESPACE "$ue1_pod" -c nr-ue -- \
            timeout 25 iperf3 -c "$UPF_GW" -t 20 -P 4 -B "$ue1_ip" \
            >/dev/null 2>&1 &
        local flood_pid=$!
        sleep 4   # đợi traffic ổn định
    else
        # Nếu không có iperf3, dùng ping flood
        kubectl exec -n $NAMESPACE "$ue1_pod" -c nr-ue -- \
            ping -f -I oaitun_ue1 8.8.8.8 >/dev/null 2>&1 &
        local flood_pid=$!
        sleep 3
    fi

    log_info "Bước 3: Đo latency UE2 TRONG KHI UE1 đang flood..."
    local ue2_loaded_raw ue2_loaded_avg
    ue2_loaded_raw=$(kubectl exec -n $NAMESPACE "$ue2_pod" -c nr-ue -- \
        ping -c 15 -i 0.2 -I oaitun_ue1 8.8.8.8 2>&1)
    echo "$ue2_loaded_raw" | grep "rtt"
    ue2_loaded_avg=$(echo "$ue2_loaded_raw" | grep "rtt" | awk -F'/' '{print $5}')
    echo -e "  ${RED}→ UE2 RTT (under UE1 load): ${ue2_loaded_avg} ms${NC}"

    # Đo throughput UE2 khi UE1 đang flood
    log_info "Bước 4: Đo throughput UE2 TRONG KHI UE1 đang flood..."
    local ue2_loaded_bw=""
    if [ -n "$upf_pod" ]; then
        local ue2_loaded_tp_raw
        ue2_loaded_tp_raw=$(kubectl exec -n $NAMESPACE "$ue2_pod" -c nr-ue -- \
            timeout 12 iperf3 -c "$UPF_GW" -t 5 -B "$ue2_ip" 2>&1)
        echo "$ue2_loaded_tp_raw" | grep -E "sender|receiver" | tail -2
        ue2_loaded_bw=$(echo "$ue2_loaded_tp_raw" | grep "sender" | awk '{print $7" "$8}')
        echo -e "  ${RED}→ UE2 Throughput (under UE1 load): ${ue2_loaded_bw:-N/A}${NC}"
    fi

    wait $flood_pid 2>/dev/null || true

    # ── 4. KẾT QUẢ ────────────────────────────────────────────────
    echo ""
    echo "════════════════════════════════════════════════════════════════"
    echo ""
    echo -e "${CYAN}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║                  KẾT QUẢ BENCHMARK                          ║${NC}"
    echo -e "${CYAN}╠══════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${CYAN}║  CẤU HÌNH: Không có Network Slicing                         ║${NC}"
    echo -e "${CYAN}║  UE1 & UE2 chia sẻ: SMF=oai-smf, UPF=oai-upf               ║${NC}"
    echo -e "${CYAN}║  DNN=oai, Subnet=12.1.1.0/24                                ║${NC}"
    echo -e "${CYAN}╠══════════════════════════════════════════════════════════════╣${NC}"
    printf "${CYAN}║${NC}  Baseline RTT UE1:                  %-18s${CYAN}║${NC}\n"  "${ue1_base_avg:-N/A} ms"
    printf "${CYAN}║${NC}  Baseline RTT UE2:                  %-18s${CYAN}║${NC}\n"  "${ue2_base_avg:-N/A} ms"
    echo -e "${CYAN}╠══════════════════════════════════════════════════════════════╣${NC}"
    printf "${CYAN}║${NC}  UE1 Throughput (no contention):    %-18s${CYAN}║${NC}\n"  "${ue1_ul_bw:-N/A}"
    printf "${CYAN}║${NC}  UE2 Throughput (no contention):    %-18s${CYAN}║${NC}\n"  "${ue2_ul_bw:-N/A}"
    echo -e "${CYAN}╠══════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${CYAN}║${NC}  *** INTERFERENCE TEST ***                               ${CYAN}║${NC}"
    printf "${CYAN}║${NC}  UE2 RTT - không tải:               %-18s${CYAN}║${NC}\n"  "${ue2_no_load_avg:-N/A} ms"
    printf "${CYAN}║${NC}  UE2 RTT - khi UE1 đang flood:      %-18s${CYAN}║${NC}\n"  "${ue2_loaded_avg:-N/A} ms"
    printf "${CYAN}║${NC}  UE2 Throughput khi UE1 flood:      %-18s${CYAN}║${NC}\n"  "${ue2_loaded_bw:-N/A}"
    echo -e "${CYAN}╚══════════════════════════════════════════════════════════════╝${NC}"

    echo ""
    # Phân tích tự động
    local degraded=false
    if [ -n "$ue2_no_load_avg" ] && [ -n "$ue2_loaded_avg" ]; then
        local diff
        diff=$(echo "$ue2_loaded_avg $ue2_no_load_avg" | awk '{d=$1-$2; printf "%.1f", d}')
        local pct
        pct=$(echo "$ue2_loaded_avg $ue2_no_load_avg" | awk '{if($2>0) printf "%.0f", ($1-$2)/$2*100; else print "N/A"}')
        if [ "$(echo "$diff > 5" | bc -l 2>/dev/null)" = "1" ]; then
            degraded=true
            echo -e "${RED}✗ KẾT LUẬN: UE2 bị ảnh hưởng rõ rệt khi UE1 flood!${NC}"
            echo -e "  RTT tăng ${diff}ms (+${pct}%) → Chứng minh KHÔNG có cô lập tài nguyên."
        else
            echo -e "${YELLOW}~ KẾT LUẬN: Ảnh hưởng nhỏ (${diff}ms).${NC}"
            echo -e "  RF Simulator có thể che giấu ảnh hưởng. Thử với gNB thật."
        fi
    fi

    echo ""
    echo -e "${BLUE}Giải thích:${NC}"
    echo "• Không có slicing → UE1 và UE2 dùng chung 1 UPF pipeline"
    echo "• Khi UE1 chiếm băng thông, UPF xử lý không kịp → UE2 bị delay"
    echo "• Với Network Slicing: mỗi UE có UPF riêng → UE2 không bị ảnh hưởng"
    echo "• Để thấy rõ hơn: chạy lại với gNB phần cứng thật (không phải RF Sim)"
}

# ============================================================
# show_status
# ============================================================
show_status() {
    echo ""
    log_info "============================================"
    log_info "Deployment Status"
    log_info "============================================"
    kubectl get pods -n $NAMESPACE -o wide
    echo ""
    kubectl get svc -n $NAMESPACE
    echo ""
    echo -e "${CYAN}┌──────────────────────────────────────────────────────────┐${NC}"
    echo -e "${CYAN}│        NO-SLICING CONFIGURATION SUMMARY                  │${NC}"
    echo -e "${CYAN}├──────────────────────────────────────────────────────────┤${NC}"
    echo -e "${CYAN}│${NC}  Mode: NO SLICING (shared SMF + UPF)                   ${CYAN}│${NC}"
    echo -e "${CYAN}│${NC}  DNN: $SHARED_DNN  |  SST: $SHARED_SST  |  Subnet: 12.1.1.0/24            ${CYAN}│${NC}"
    echo -e "${CYAN}├──────────────────────────────────────────────────────────┤${NC}"
    echo -e "${CYAN}│${NC}  UE1: IMSI=$UE1_IMSI  IP=$UE1_IP          ${CYAN}│${NC}"
    echo -e "${CYAN}│${NC}  UE2: IMSI=$UE2_IMSI  IP=$UE2_IP          ${CYAN}│${NC}"
    echo -e "${CYAN}├──────────────────────────────────────────────────────────┤${NC}"
    echo -e "${CYAN}│${NC}  SMF: oai-core-smf  (1 instance, shared)             ${CYAN}│${NC}"
    echo -e "${CYAN}│${NC}  UPF: oai-core-upf  (1 instance, shared)             ${CYAN}│${NC}"
    echo -e "${CYAN}│${NC}  AMF: oai-core-amf  |  gNB: oai-ran                  ${CYAN}│${NC}"
    echo -e "${CYAN}└──────────────────────────────────────────────────────────┘${NC}"
}

# ============================================================
# cleanup
# ============================================================
cleanup() {
    log_info "Cleaning up no-slicing deployment..."

    helm uninstall oai-nr-ue1        -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-nr-ue2        -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-ran           -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-flexric       -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-flexric-build -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-core-upf      -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-core-smf      -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-core-amf      -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-core-ausf     -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-core-udm      -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-core-udr      -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-core-nrf      -n $NAMESPACE 2>/dev/null || true
    helm uninstall oai-core-mysql    -n $NAMESPACE 2>/dev/null || true

    log_info "Waiting for pods to terminate..."
    sleep 10
    log_success "Cleanup complete"
}

# ============================================================
# Main
# ============================================================
main() {
    case "${1:-deploy}" in
        deploy|start)
            echo ""
            log_info "============================================"
            log_info " 5G Network - NO SLICING MODE"
            log_info " 2 UEs share 1 SMF + 1 UPF"
            log_info "============================================"
            echo ""

            deploy_core
            sleep 10

            add_ue_subscribers
            sleep 5

            deploy_flexric
            sleep 10

            deploy_ran
            sleep 15

            deploy_ues
            sleep 10

            wait_for_all_pods 300

            verify_connectivity
            show_status

            log_success "No-slicing deployment complete!"
            echo ""
            echo -e "${YELLOW}Tip: Chạy '$0 benchmark' để thấy UE2 bị ảnh hưởng khi UE1 flood${NC}"
            ;;

        cleanup|destroy|stop)
            cleanup
            ;;

        status)
            show_status
            ;;

        core)
            deploy_core
            add_ue_subscribers
            ;;

        ran)
            deploy_ran
            ;;

        ue|ues)
            deploy_ues
            ;;

        flexric)
            deploy_flexric
            ;;

        subscribers)
            add_ue_subscribers
            ;;

        verify)
            verify_connectivity
            ;;

        benchmark|perf)
            run_benchmark
            ;;

        *)
            echo ""
            echo "Usage: $0 {deploy|cleanup|status|core|ran|ue|flexric|subscribers|verify|benchmark}"
            echo ""
            echo "  deploy      - Deploy full 5G (no slicing, 2 UEs chung SMF/UPF)"
            echo "  cleanup     - Xóa toàn bộ deployment"
            echo "  status      - Xem trạng thái hiện tại"
            echo "  core        - Deploy chỉ phần core"
            echo "  ran         - Deploy chỉ gNB"
            echo "  ue          - Deploy 2 UEs"
            echo "  flexric     - Deploy FlexRIC"
            echo "  subscribers - Thêm subscriber vào DB"
            echo "  verify      - Kiểm tra kết nối UE"
            echo "  benchmark   - Chạy thí nghiệm interference (UE1 flood → UE2 bị ảnh hưởng)"
            echo ""
            exit 1
            ;;
    esac
}

main "$@"
