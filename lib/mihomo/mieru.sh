#!/usr/bin/env bash
# mieru.sh — Mieru listener via mihomo (#15)
#
# Mieru (github.com/enfein/mieru) 是不走 TLS 的全加密协议：XChaCha20-Poly1305，
# 密钥由用户名、密码和时间派生，带随机填充，不需要域名和证书。mihomo 的
# mieru 入站从 v1.19.16 起有，UDP 传输从 v1.19.17 起才完整，故门槛取 v1.19.17。
# 客户端与服务器的时钟差要在 4 分钟以内。
# 每个节点只跑一种传输（TCP 或 UDP），与 mihomo 的 listener 一致。
# Mieru 没有通行的分享 URI，导出 Clash Meta 配置。终端输出走 i18n（t mh.mieru.*）。

source "$(dirname "${BASH_SOURCE[0]}")/../common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/core.sh"

MH_MIERU_CFG="$MH_STORE_DIR/mieru.json"
MH_MIERU_DEFAULT_PORT=2999
MH_MIERU_MIN_VERSION="1.19.17"

# ── State helpers ─────────────────────────────────────────────────────────────
_mh_mieru_load() { [[ -f "$MH_MIERU_CFG" ]] && jq '.' "$MH_MIERU_CFG" 2>/dev/null || echo '[]'; }
_mh_mieru_save() { mkdir -p "$(dirname "$MH_MIERU_CFG")"; printf '%s' "$1" | jq '.' > "$MH_MIERU_CFG"; }

_mh_mieru_list()      { _mh_mieru_load | jq -r '.[] | "\(.tag)\t\(.port)\t\(.transport // "tcp")\t\(.username)"' 2>/dev/null; }
_mh_mieru_count()     { _mh_mieru_load | jq 'length' 2>/dev/null; }
_mh_mieru_get_by_tag(){ _mh_mieru_load | jq --arg t "$1" '.[] | select(.tag == $t)' 2>/dev/null; }

_mh_mieru_upsert() {
    local n="$1" tag; tag=$(echo "$n" | jq -r '.tag')
    local nodes; nodes=$(_mh_mieru_load)
    nodes=$(echo "$nodes" | jq --arg t "$tag" --argjson n "$n" 'del(.[] | select(.tag == $t)) | . += [$n]')
    _mh_mieru_save "$nodes"
}
_mh_mieru_delete() {
    local nodes; nodes=$(_mh_mieru_load)
    _mh_mieru_save "$(echo "$nodes" | jq --arg t "$1" 'del(.[] | select(.tag == $t))')"
}

_mh_mieru_select_node() {
    MH_MIERU_SEL_TAG=""
    local count; count=$(_mh_mieru_count)
    (( count == 0 )) && { log_warn "$(t mh.mieru.none)"; return 1; }
    local tags_arr=() i=0 tag port tr _
    while IFS=$'\t' read -r tag port tr _; do
        i=$((i+1)); tags_arr+=("$tag")
        printf "  ${CYAN}%2d.${NC} %-20s $(t mh.mieru.col_port) %-6s %s\n" "$i" "$tag" "$port" "${tr^^}"
    done < <(_mh_mieru_list)
    local sel; read -rp "$(echo -e "${CYAN}$(t mh.mieru.ask_select)${NC}")" sel
    [[ -z "$sel" || "$sel" == "0" ]] && return 1
    if ! [[ "$sel" =~ ^[0-9]+$ ]] || (( sel < 1 || sel > i )); then
        log_warn "$(t mh.invalid_option)"; return 1; fi
    MH_MIERU_SEL_TAG="${tags_arr[$((sel-1))]}"
}

# ── Build mihomo mieru listener ──────────────────────────────────────────────
# users 是 map[username]password；transport 只能是 TCP 或 UDP（大写）。
_mh_mieru_build_listener() {
    printf '%s' "$1" | jq -c '{
        name: .tag,
        type: "mieru",
        port: .port,
        listen: (.listen // "::"),
        transport: ((.transport // "tcp") | ascii_upcase),
        users: { (.username): .password }
    }'
}

# ── Apply all Mieru nodes into mihomo config ────────────────────────────────
_mh_mieru_apply() {
    _mh_cfg_backup   # 事务化：先备份，mh_test_restart 校验失败时回滚
    local nodes; nodes=$(_mh_mieru_load)
    local count; count=$(echo "$nodes" | jq 'length')

    local tmp; tmp=$(mktemp)
    jq 'del(.listeners[] | select(((.name // "") | startswith("mh-mieru-")) or (.type == "mieru")))' \
        "$MH_CFG" > "$tmp" && mv "$tmp" "$MH_CFG"

    local i
    for (( i=0; i<count; i++ )); do
        mh_add_listener "$(_mh_mieru_build_listener "$(echo "$nodes" | jq -c ".[$i]")")"
    done
    mh_test_restart
}

# 事务化：apply 失败时把节点存储还原为快照 $1，并提示本次变更已撤销。
_mh_mieru_apply_or_revert() {
    _mh_mieru_apply && return 0
    _mh_mieru_save "$1"
    log_error "$(t mh.change_reverted)"
    return 1
}

# ── Clash Meta proxy (Mieru 没有通行的分享 URI) ──────────────────────────────
# 与 lib/subscribe.sh 的 _sub_mh_proxy 同一份字段，供菜单展示。
_mh_mieru_clash_yaml() {   # <node json> <server>
    local n="$1" server="$2"
    printf '%s' "$n" | jq -r --arg s "$server" --arg name "$(psm_node_label "$(printf '%s' "$n" | jq -r '.tag')" "$n")" '
        "proxies:",
        "  - name: \($name | @json)",
        "    type: mieru",
        "    server: \($s)",
        "    port: \(.public_port // .port)",
        "    transport: \((.transport // "tcp") | ascii_upcase)",
        "    username: \(.username | @json)",
        "    password: \(.password | @json)",
        "    udp: true"'
}

_mh_mieru_share() {
    local tag="$1"
    local node; node=$(_mh_mieru_get_by_tag "$tag")
    [[ -z "$node" ]] && { log_error "$(t mh.mieru.not_found "$tag")"; return 1; }

    local port tr user pass
    port=$(echo "$node" | jq -r '.port')
    tr=$(echo "$node"   | jq -r '(.transport // "tcp") | ascii_upcase')
    user=$(echo "$node" | jq -r '.username')
    pass=$(echo "$node" | jq -r '.password')
    local ip; ip=$(get_ipv4)

    echo -e "\n${BOLD}${GREEN}── mihomo Mieru: ${tag} ──${NC}"
    printf "  %-12s %s\n" "$(t mh.mieru.label_server):" "$ip"
    printf "  %-12s %s\n" "$(t mh.mieru.label_port):"   "$port"
    printf "  %-12s %s\n" "$(t mh.mieru.label_transport):" "$tr"
    printf "  %-12s %s\n" "$(t mh.mieru.label_user):"   "$user"
    printf "  %-12s %s\n" "$(t mh.mieru.label_pass):"   "$pass"
    echo -e "  ${YELLOW}$(t mh.mieru.clock_hint)${NC}"
    echo ""
    echo -e "${BOLD}$(t mh.mieru.clash_label):${NC}"
    _mh_mieru_clash_yaml "$node" "$ip"
}

# ── Add node ──────────────────────────────────────────────────────────────────
mh_mieru_add_node() {
    _mh_require_installed || return
    # mieru 入站（listener type=mieru）由 mihomo v1.19.16 引入，UDP 传输从 v1.19.17 起才完整（v1.19.16
    # 的客户端只认 TCP）；更早的版本整份配置都会被拒
    _mh_require_version "$MH_MIERU_MIN_VERSION" "mh.mieru.feature" || return 1
    echo -e "\n${BOLD}$(t mh.mieru.add_title)${NC}"
    log_info "$(t mh.mieru.version_hint)"

    local tag port transport username password
    ask tag  "$(t mh.mieru.ask_tag)"  "mh-mieru-$(tr -dc a-z0-9 </dev/urandom 2>/dev/null | head -c4)"
    [[ "$tag" =~ ^mh-mieru- ]] || tag="mh-mieru-${tag}"

    ask port "$(t mh.mieru.ask_port)" "$MH_MIERU_DEFAULT_PORT"
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        log_error "$(t mh.mieru.invalid_port)"; return 1
    fi
    _mh_check_port_conflict "$port" || { log_info "$(t mh.mieru.cancelled)"; return 1; }

    echo "  $(t mh.mieru.transport_title)"
    echo "    1. TCP  $(t mh.mieru.tcp_hint)"
    echo "    2. UDP  $(t mh.mieru.udp_hint)"
    local ts; read -rp "$(echo -e "${CYAN}$(t mh.mieru.ask_transport)${NC}")" ts
    case "${ts:-1}" in 2) transport="udp" ;; *) transport="tcp" ;; esac

    username="psm$(tr -dc a-z0-9 </dev/urandom 2>/dev/null | head -c6)"
    ask username "$(t mh.mieru.ask_user)" "$username"
    password=$(rand_str 24)
    ask password "$(t mh.mieru.ask_pass)" "$password"
    [[ -n "$username" && -n "$password" ]] || { log_error "$(t mh.mieru.cred_empty)"; return 1; }

    local node_json
    node_json=$(jq -n \
        --arg tag "$tag" --argjson port "$port" --arg tr "$transport" \
        --arg user "$username" --arg pass "$password" \
        '{tag:$tag, port:$port, transport:$tr, username:$user, password:$pass, listen:"::"}')

    local _prev_store; _prev_store=$(_mh_mieru_load)
    _mh_mieru_upsert "$node_json"
    _mh_mieru_apply_or_revert "$_prev_store" || return 1
    log_ok "$(t mh.mieru.added "$tag" "$port" "${transport^^}")"

    ask_yn "$(t mh.mieru.ask_firewall "$port" "$transport")" Y && {
        source "$LIB_DIR/system.sh"
        firewall_open_port "$port" "$transport"
    }
    _mh_mieru_share "$tag"
}

# ── Modify password ───────────────────────────────────────────────────────────
mh_mieru_modify_password() {
    echo -e "\n${BOLD}$(t mh.mieru.modify_pass_title)${NC}"
    _mh_mieru_select_node || return
    local tag="$MH_MIERU_SEL_TAG"
    local node; node=$(_mh_mieru_get_by_tag "$tag")
    local pass; ask pass "$(t mh.mieru.ask_new_pass)" ""
    [[ -z "$pass" ]] && pass=$(rand_str 24)
    node=$(echo "$node" | jq --arg v "$pass" '.password = $v')
    local _prev_store; _prev_store=$(_mh_mieru_load)
    _mh_mieru_upsert "$node"
    _mh_mieru_apply_or_revert "$_prev_store" || return 1
    log_ok "$(t mh.mieru.pass_updated "$tag")"
    _mh_mieru_share "$tag"
}

# ── Delete node ───────────────────────────────────────────────────────────────
mh_mieru_delete_node() {
    echo -e "\n${BOLD}$(t mh.mieru.del_title)${NC}"
    _mh_mieru_select_node || return
    local tag="$MH_MIERU_SEL_TAG"
    ask_yn "$(t mh.mieru.ask_confirm_del "$tag")" N || return
    # 删除动作 apply 成功时 store 的删除必须保留；仅在 apply 失败时才还原
    local _prev_store; _prev_store=$(_mh_mieru_load)
    _mh_mieru_delete "$tag"
    _mh_mieru_apply_or_revert "$_prev_store" || return 1
    declare -f _trf_cleanup_node &>/dev/null && \
        source "$LIB_DIR/traffic.sh" 2>/dev/null && _trf_cleanup_node "$tag" 2>/dev/null || true
    log_ok "$(t mh.mieru.deleted "$tag")"
}

# manager.sh 的“查看所有节点”调用
_mh_mieru_show_node_list() {
    local count; count=$(_mh_mieru_count)
    echo -e "\n${BOLD}mihomo Mieru:${NC}"
    if (( count == 0 )); then echo "  $(t mh.mieru.none)"; return; fi
    local ip; ip=$(get_ipv4 2>/dev/null || echo "?")
    while IFS=$'\t' read -r tag port tr _; do
        printf "  %s %s | $(t mh.mieru.col_port): %-6s | tag: %s\n" "${tr^^}" "$ip" "$port" "$tag"
    done < <(_mh_mieru_list)
}

# ── Menu ──────────────────────────────────────────────────────────────────────
mh_mieru_menu() {
    _mh_require_installed || return
    while true; do
        show_menu "$(t mh.mieru.menu_title)" \
            "$(t mh.mieru.menu.add)" \
            "$(t mh.mieru.menu.view)" \
            "$(t mh.mieru.menu.pass)" \
            "$(t mh.mieru.menu.del)" \
            "$(t mh.mieru.menu.restart)"

        case "$MENU_CHOICE" in
            1) mh_mieru_add_node;  press_enter ;;
            2) _mh_mieru_select_node && _mh_mieru_share "$MH_MIERU_SEL_TAG"; press_enter ;;
            3) mh_mieru_modify_password; press_enter ;;
            4) mh_mieru_delete_node; press_enter ;;
            5) mh_test_restart; press_enter ;;
            0) return ;;
        esac
    done
}
