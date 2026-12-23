#!/usr/bin/env bash
# singbox/core.sh — sing-box install, upgrade, service management
#
# sing-box 与 Xray 是两个独立内核：单二进制、单配置文件（/etc/sing-box/config.json），
# 结构为 inbounds / outbounds / route。本模块与 lib/xray/ 平行，互不干扰，可共存。
# 所有终端输出走 i18n（t sb.*），支持中/英切换。

source "$(dirname "${BASH_SOURCE[0]}")/../common.sh"

SB_BIN="$SINGBOX_BIN"
SB_CFG_DIR="$SINGBOX_CFG_DIR"
SB_CFG="$SB_CFG_DIR/config.json"
SB_SERVICE="/etc/systemd/system/sing-box.service"
SB_STORE_DIR="$CFG_DIR/singbox"        # 各协议节点存储（唯一事实源）
SB_RELEASES="https://github.com/SagerNet/sing-box/releases"

# ── Release channel ───────────────────────────────────────────────────────────
# 稳定版 = /releases/latest；预览版 = /releases 里最新的 prerelease。
# 预览通道存在的理由：部分入站只在尚未转正的分支里（如 Snell 需 1.14+，而 1.14
# 目前仍是 beta），没有这个通道那些协议在稳定版上永远不可达。默认仍走稳定版。
SB_STABLE_FALLBACK="v1.14.11"  # API 不可达时的兜底，必须是真实存在的稳定 tag

_sb_choose_channel() {
    # 非交互场景（管道 / 自动化）不提问，直接走稳定版
    [[ -t 0 ]] || { printf 'stable'; return; }
    echo "" >&2
    echo "  $(t sb.channel.title)" >&2
    echo "    1. $(t sb.channel.stable)" >&2
    echo "    2. $(t sb.channel.preview)" >&2
    local c; read -rp "$(echo -e "${CYAN}$(t sb.channel.ask)${NC}")" c
    case "${c:-1}" in 2) printf 'preview' ;; *) printf 'stable' ;; esac
}

# 解析通道 → tag。稳定版失败时回落到 SB_STABLE_FALLBACK；
# 预览版失败时回落到稳定版（宁可装个能用的旧版，也不要下载一个不存在的 tag）。
_sb_resolve_tag() {
    local channel="$1" tag=""
    # psm migrate installs the version the old server ran
    [[ -n "${PSM_SB_TAG:-}" ]] && { printf '%s' "$PSM_SB_TAG"; return 0; }
    if [[ "$channel" == "preview" ]]; then
        log_step "$(t sb.fetching_preview)"
        tag=$(curl "${PSM_DL[@]}" -fsSL "https://api.github.com/repos/SagerNet/sing-box/releases?per_page=20" 2>/dev/null \
              | jq -r 'map(select(.prerelease == true and (.draft | not))) | .[0].tag_name // empty' || true)
        if [[ "$tag" =~ ^v[0-9] ]]; then
            log_warn "$(t sb.channel.preview_warn "$tag")"
            printf '%s' "$tag"; return 0
        fi
        log_warn "$(t sb.preview_unavailable)"
    fi

    log_step "$(t sb.fetching_latest)"
    tag=$(gh_latest_tag SagerNet/sing-box)
    [[ "$tag" =~ ^v[0-9] ]] || { log_warn "$(t sb.latest_fallback "$SB_STABLE_FALLBACK")"; tag="$SB_STABLE_FALLBACK"; }
    printf '%s' "$tag"
}

# 降级保护：已有节点用到的协议在目标版本里不存在时，装上去会让整份 config 校验
# 失败、sing-box 起不来。目前只有 Snell（1.14+）会踩到——预览版装完再切回稳定版
# 就是典型路径。返回 1 表示用户选择中止安装。
_sb_warn_feature_downgrade() {
    local tag="$1"
    local target="${tag#v}"; target="${target%%-*}"
    [[ -s "$SB_STORE_DIR/snell.json" ]] || return 0
    local n; n=$(jq 'length' "$SB_STORE_DIR/snell.json" 2>/dev/null || echo 0)
    (( n > 0 )) || return 0
    _sb_version_ge "$target" "1.14.0" && return 0
    log_warn "$(t sb.downgrade.snell "$n" "$tag")"
    ask_yn "$(t sb.downgrade.ask)" N
}

# ── Install ───────────────────────────────────────────────────────────────────
sb_install() {
    ensure_pkg_deps curl tar jq
    require_cmd curl tar jq

    if [[ -f "$SB_BIN" ]]; then
        log_info "$(t sb.installed "$($SB_BIN version 2>/dev/null | head -1)")"
        ask_yn "$(t sb.ask_reinstall)" N || return 0
    fi

    local arch; arch=$(get_arch)
    local sb_arch
    case "$arch" in
        amd64) sb_arch="amd64" ;;
        arm64) sb_arch="arm64" ;;
        arm32) sb_arch="armv7" ;;
        *)     die "$(t sb.unsupported_arch "$arch")" ;;
    esac

    local channel; channel=$(_sb_choose_channel)
    local tag; tag=$(_sb_resolve_tag "$channel") || return 1
    _sb_warn_feature_downgrade "$tag" || return 0

    local ver="${tag#v}"
    # Alpine 是 musl：普通 linux 包是 glibc 动态链接的，在那里根本 exec 不了，
    # 必须下 -musl 包。个别没有 -musl 资产的 release 再退回普通包。
    local libc_suffix=""
    is_musl && libc_suffix="-musl"
    local tarball="sing-box-${ver}-linux-${sb_arch}${libc_suffix}.tar.gz"
    local url="${SB_RELEASES}/download/${tag}/${tarball}"
    local tmp_dir; tmp_dir=$(mktemp -d)

    log_step "$(t sb.downloading "$tag" "$sb_arch")"
    curl "${PSM_DL[@]}" -fsSL -o "$tmp_dir/$tarball" "$url" || {
        [[ -n "$libc_suffix" ]] || { rm -rf "$tmp_dir"; die "$(t sb.download_fail "$url")"; }
        tarball="sing-box-${ver}-linux-${sb_arch}.tar.gz"
        url="${SB_RELEASES}/download/${tag}/${tarball}"
        curl "${PSM_DL[@]}" -fsSL -o "$tmp_dir/$tarball" "$url" \
            || { rm -rf "$tmp_dir"; die "$(t sb.download_fail "$url")"; }
    }

    tar -xzf "$tmp_dir/$tarball" -C "$tmp_dir" \
        || { rm -rf "$tmp_dir"; die "$(t sb.extract_fail)"; }

    local bin_src; bin_src=$(find "$tmp_dir" -type f -name sing-box | head -1)
    [[ -n "$bin_src" ]] || { rm -rf "$tmp_dir"; die "$(t sb.extract_fail)"; }
    install -m 755 "$bin_src" "$SB_BIN"
    rm -rf "$tmp_dir"

    mkdir -p "$SB_CFG_DIR"
    # config.json 内含各节点密钥（UUID/密码/Reality 私钥）。目录设为仅 root 可读，
    # sing-box.service 以 root 运行，不受影响。
    chmod 700 "$SB_CFG_DIR" 2>/dev/null || true
    mkdir -p "$SB_STORE_DIR"

    if [[ -f "$SB_CFG" ]]; then
        if ! "$SB_BIN" check -c "$SB_CFG" &>/dev/null; then
            local backup_cfg
            backup_cfg="${SB_CFG}.bad.$(date +%Y%m%d%H%M%S)"
            cp -a "$SB_CFG" "$backup_cfg"
            log_warn "$(t sb.bad_config_backup "$backup_cfg")"
            _sb_write_skeleton_config
        fi
    else
        _sb_write_skeleton_config
    fi

    _sb_write_service
    svc_daemon_reload
    svc_enable sing-box
    svc_restart sing-box || svc_start sing-box
    log_ok "$(t sb.install_done "$tag")"
    _sb_post_install_wizard
}

# 现代 sing-box（1.11+）路由使用 action 语义：sniff 嗅探、reject 拦截私网。
_sb_write_skeleton_config() {
    cat > "$SB_CFG" <<'EOF'
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "inbounds": [],
  "outbounds": [
    { "type": "direct", "tag": "direct" }
  ],
  "route": {
    "rules": [
      { "action": "sniff" },
      { "ip_is_private": true, "action": "reject" }
    ],
    "final": "direct"
  }
}
EOF
}

_sb_write_service() {
    source "$LIB_DIR/coreperm.sh"; psm_core_user_ensure   # User= is resolved before ExecStartPre
    if ! _uses_systemd; then
        psm_write_openrc_service sing-box "sing-box service" "$SB_BIN" "run -c $SB_CFG" "" \
            "$PSM_CORE_USER" "/bin/bash $LIB_DIR/coreperm.sh sing-box"
        return
    fi
    cat > "$SB_SERVICE" <<EOF
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target network-online.target

[Service]
$(psm_core_unit_lines sing-box)
ExecStart=${SB_BIN} run -c ${SB_CFG}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
}

# ── Key / id generation ───────────────────────────────────────────────────────
# 解析 `sing-box generate reality-keypair` 输出，回填 SB_REALITY_PRIVATE_KEY /
# SB_REALITY_PUBLIC_KEY。输出形如：PrivateKey: xxxx / PublicKey: yyyy。
sb_gen_reality_keys() {
    local output private_key public_key
    output=$("$SB_BIN" generate reality-keypair 2>&1) || {
        log_error "$(t sb.keypair_gen_fail)"
        echo "$output" >&2
        return 1
    }
    private_key=$(echo "$output" | awk -F': *' 'tolower($1) ~ /private/ {print $2; exit}')
    public_key=$(echo "$output"  | awk -F': *' 'tolower($1) ~ /public/  {print $2; exit}')
    if [[ -z "$private_key" || -z "$public_key" ]]; then
        log_error "$(t sb.keypair_parse_fail)"
        echo "$output" >&2
        return 1
    fi
    printf '%s\t%s\n' "$private_key" "$public_key"
}

# ── TLS helpers (shared by hysteria2 / anytls) ───────────────────────────────
# 生成 P-256 自签名证书（无真实域名时的 TLS 兜底）。输出：<crt>\t<key>。
_sb_ensure_self_signed() {
    local cn="$1" name="$2"
    local dir="$SB_CFG_DIR/certs"; mkdir -p "$dir"
    local crt="$dir/${name}.crt" key="$dir/${name}.key"
    if [[ ! -s "$crt" || ! -s "$key" ]]; then
        openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
            -keyout "$key" -out "$crt" -days 3650 -subj "/CN=${cn}" 2>/dev/null
        chmod 600 "$key" 2>/dev/null || true
    fi
    printf '%s\t%s\n' "$crt" "$key"
}

# 解析 TLS 证书来源：有真实域名走 cert.sh 签发的证书，否则自签名。
# 用法：_sb_resolve_tls <domain-or-empty> <self-signed-name> <fake-sni>
# 输出（\t 分隔）：cert_path  key_path  sni  insecure(0/1)
_sb_resolve_tls() {
    local domain="$1" name="$2" fake_sni="$3"
    if [[ -n "$domain" ]]; then
        source "$LIB_DIR/cert.sh"
        # Callers capture stdout to parse the tab-separated result below.
        # Keep certificate prompts/status output visible on stderr so it cannot
        # become part of cert_path/key_path/sni/insecure and break jq --argjson.
        if cert_ensure_domain "$domain" >&2; then
            local d="$NGINX_SSL_DIR/$domain"
            if [[ -s "$d/fullchain.pem" && -s "$d/privkey.pem" ]]; then
                printf '%s\t%s\t%s\t0\n' "$d/fullchain.pem" "$d/privkey.pem" "$domain"
                return 0
            fi
        fi
        log_warn "$(t sb.tls.cert_unavailable)" >&2
    fi
    local pair; pair=$(_sb_ensure_self_signed "$fake_sni" "$name")
    printf '%s\t%s\t%s\t1\n' "${pair%%$'\t'*}" "${pair#*$'\t'}" "$fake_sni"
}

# 校验 _sb_resolve_tls 的四元组：cert/key 存在、sni 非空、insecure 为 0/1。
# 任何子调用向 stdout 泄漏文本都会污染捕获结果，让下游 jq --argjson 报出
# 难懂的错误（见 issue #1）；在这里拦下并给出明确提示。
# 用法：_sb_tls_tuple_valid <cert_path> <key_path> <sni> <insecure>
_sb_tls_tuple_valid() {
    [[ -s "$1" && -s "$2" && -n "$3" ]] && [[ "$4" == "0" || "$4" == "1" ]]
}

# ── Upgrade ───────────────────────────────────────────────────────────────────
sb_upgrade() {
    log_step "$(t sb.upgrading)"
    sb_install
}

# ── Uninstall ─────────────────────────────────────────────────────────────────
sb_uninstall() {
    echo -e "\n${YELLOW}$(t sb.uninstall_warn)${NC}"
    ask_yn "$(t sb.ask_uninstall)" N || return 0

    svc_stop sing-box 2>/dev/null || true
    svc_disable sing-box || true

    # 清理各协议节点的流量记录（节点存储随目录一并删除）
    source "$LIB_DIR/traffic.sh" 2>/dev/null || true
    [[ -f "${CFG_DIR}/traffic/state.json" ]] && _trf_init 2>/dev/null || true
    if [[ -f "$SB_STORE_DIR/reality.json" ]]; then
        while IFS=$'\t' read -r _tag _rest; do
            _trf_cleanup_node "$_tag" 2>/dev/null || true
        done < <(jq -r '.[]?.tag' "$SB_STORE_DIR/reality.json" 2>/dev/null)
    fi
    local _store
    for _store in ss2022 hysteria2 anytls snell; do
        [[ -f "$SB_STORE_DIR/$_store.json" ]] || continue
        while IFS=$'\t' read -r _tag _rest; do
            _trf_cleanup_node "$_tag" 2>/dev/null || true
        done < <(jq -r '.[]?.tag' "$SB_STORE_DIR/$_store.json" 2>/dev/null)
    done

    # 摘除挂在 Nginx 443 SNI 分流上的节点路由（reality 按 server_name，anytls 按 sni）
    if source "$LIB_DIR/nginx.sh" 2>/dev/null && declare -f _sni_remove_entry &>/dev/null; then
        local _sn
        while IFS= read -r _sn; do
            [[ -n "$_sn" ]] && _sni_remove_entry "$_sn" 2>/dev/null || true
        done < <(jq -r '.[]? | select(.listen_addr == "127.0.0.1") | .server_name // empty' \
                    "$SB_STORE_DIR/reality.json" 2>/dev/null
                 jq -r '.[]? | select(.listen_addr == "127.0.0.1") | .sni // empty' \
                    "$SB_STORE_DIR/anytls.json" 2>/dev/null)
    fi

    psm_remove_openrc_service sing-box
    rm -f  "$SB_BIN" "$SB_SERVICE"
    rm -rf "$SB_CFG_DIR" "$SB_STORE_DIR"
    svc_daemon_reload

    log_ok "$(t sb.uninstalled)"
}

# ── Config helpers ────────────────────────────────────────────────────────────
sb_get_inbounds() {
    jq -r '.inbounds[]? | "\(.tag // "unnamed")\t\(.type)\t\(.listen_port // "-")"' "$SB_CFG" 2>/dev/null
}

sb_add_inbound() {
    local fragment="$1"
    local tmp; tmp=$(mktemp)
    jq --argjson f "$fragment" '.inbounds += [$f]' "$SB_CFG" > "$tmp" && psm_file_replace "$SB_CFG" "$tmp"
    local rc=$?; rm -f "$tmp"; return "$rc"
}

sb_remove_inbound_by_tag() {
    local tag="$1"
    local tmp; tmp=$(mktemp)
    jq --arg t "$tag" 'del(.inbounds[] | select(.tag == $t))' "$SB_CFG" > "$tmp" && psm_file_replace "$SB_CFG" "$tmp"
    local rc=$?; rm -f "$tmp"; return "$rc"
}

# 原子替换 SB_CFG：仅当候选文件为非空合法 JSON 时才落盘，避免 jq 半路失败
# 写入空/残缺内容抹掉运行中的配置。语义校验由调用方的 sb_test_restart 负责。
_sb_write_cfg_checked() {
    local candidate="$1"
    if [[ ! -s "$candidate" ]] || ! jq -e . "$candidate" >/dev/null 2>&1; then
        log_error "$(t sb.write_invalid)"
        rm -f "$candidate"
        return 1
    fi
    mv -f "$candidate" "$SB_CFG"
}

# 事务化备份：协议模块 apply 前调用，把当前配置存为 ${SB_CFG}.prev。
# 协议模块是「先改配置再校验」，坏配置会先落盘；此备份供 sb_test_restart 回滚。
_sb_cfg_backup() {
    [[ -f "$SB_CFG" ]] || return 0
    cp -a "$SB_CFG" "${SB_CFG}.prev" 2>/dev/null || true
}

# 校验并重启：先 sing-box check。
#  - 通过：删除 .prev 备份，再 restart（restart 失败维持原状返回 1）。
#  - 失败：坏配置已落盘，若存在 .prev 则 mv 回去真正恢复变更前配置，再回显错误。
# Did sing-box really come up and stay up? `systemctl restart` returns success
# even when the unit dies immediately afterwards and enters its restart loop
# (svc_is_active sees that, and OpenRC's supervisor with a dying child too), so
# wait for it to be active three checks in a row.
_sb_service_holds() {
    local i held=0
    for i in $(seq 1 12); do
        if svc_is_active sing-box; then
            held=$((held + 1))
            (( held >= 3 )) && return 0
        else
            held=0
        fi
        sleep 1
    done
    return 1
}

_sb_service_log_tail() { svc_log_tail sing-box 15 >&2; }

sb_test_restart() {
    local test_out
    psm_users_merge sing-box
    if test_out=$("$SB_BIN" check -c "$SB_CFG" 2>&1); then
        source "$LIB_DIR/coreperm.sh" && psm_core_nonroot_ensure sing-box
        if svc_restart sing-box && _sb_service_holds; then
            rm -f "${SB_CFG}.prev"
            log_ok "$(t sb.restarted)"
            return 0
        fi
        # `sing-box check` only reads the config; what it cannot run (a rule
        # set it refuses to fetch, say) fails at startup, and systemd's restart
        # still returns success while the unit dies and retries. Without this
        # the bad config stayed and every node on the server was down.
        log_error "$(t sb.restart_fail)"
        _sb_service_log_tail
        if [[ -f "${SB_CFG}.prev" ]]; then
            mv -f "${SB_CFG}.prev" "$SB_CFG"
            log_warn "$(t sb.rolled_back)"
            svc_restart sing-box >/dev/null 2>&1 || true
        fi
        return 1
    fi
    log_error "$(t sb.test_fail)"
    if [[ -f "${SB_CFG}.prev" ]]; then
        mv -f "${SB_CFG}.prev" "$SB_CFG"
        log_warn "$(t sb.rolled_back)"
    fi
    echo "$test_out" >&2
    return 1
}

# ── Version gate ──────────────────────────────────────────────────────────────
# 已安装 sing-box 的版本号（形如 1.13.14）；二进制缺失或无法解析时输出空串。
# `sing-box version` 首行形如：sing-box version 1.13.14 (...)。
_sb_installed_version() {
    [[ -x "$SB_BIN" ]] || return 1
    "$SB_BIN" version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

# 点分版本比较：$1 >= $2 返回 0，否则返回 1。纯 bash 实现，不依赖 GNU sort -V
# （开发机 macOS 的 BSD sort 无 -V）。非数字后缀（如 1.14.0-beta）按 0 处理。
_sb_version_ge() {
    local a="$1" b="$2" i len x y
    local -a av bv
    IFS='.' read -ra av <<<"$a"
    IFS='.' read -ra bv <<<"$b"
    len=${#av[@]}; (( ${#bv[@]} > len )) && len=${#bv[@]}
    for (( i=0; i<len; i++ )); do
        x=${av[i]:-0}; y=${bv[i]:-0}
        x=${x%%[!0-9]*}; y=${y%%[!0-9]*}
        (( 10#${x:-0} > 10#${y:-0} )) && return 0
        (( 10#${x:-0} < 10#${y:-0} )) && return 1
    done
    return 0
}

# 运行时功能门禁：已装版本 < min 时 log_error 并 return 1。
# feature_key 是功能名的 i18n 键（如 sb.snell.feature），文案含当前版本与最低版本。
# 安装装的是 GitHub 最新稳定版，新协议入站可能要等更高稳定版发布，故提示升级路径。
_sb_require_version() {
    local min="$1" feature_key="$2"
    local feature; feature=$(t "$feature_key")
    local cur; cur=$(_sb_installed_version)
    if [[ -z "$cur" ]]; then
        log_error "$(t sb.ver.unknown "$feature" "$min")"
        return 1
    fi
    if ! _sb_version_ge "$cur" "$min"; then
        log_error "$(t sb.ver.too_low "$feature" "$cur" "$min")"
        return 1
    fi
    return 0
}

# ── Status & logs ─────────────────────────────────────────────────────────────
sb_version() {
    "$SB_BIN" version 2>/dev/null | head -3
}

sb_logs() {
    svc_logs sing-box
}

# ── Post-install protocol wizard ─────────────────────────────────────────────
_sb_post_install_wizard() {
    [[ -z "${PSM_NO_WIZARD:-}" ]] || return 0   # psm migrate installs without questions
    echo ""
    ask_yn "$(t sb.ask_protocol_now)" Y || return 0
    echo -e "\n  $(t sb.protocol_choose)"
    echo -e "  1. $(t sb.protocol.reality)"
    echo -e "  2. $(t sb.protocol.ss2022)"
    echo -e "  3. $(t sb.protocol.hysteria2)"
    echo -e "  4. $(t sb.protocol.anytls)"
    echo -e "  5. $(t sb.protocol.snell)"
    echo -e "  6. $(t sb.protocol.trojan)"
    echo -e "  7. $(t sb.protocol.vmess)"
    echo -e "  8. $(t sb.protocol.socks)"
    echo -e "  9. $(t sb.protocol.vless)"
    read -rp "$(echo -e "${CYAN}$(t sb.ask_select_default)${NC}")" pc
    echo ""
    case "${pc:-1}" in
        1) source "$(dirname "${BASH_SOURCE[0]}")/reality.sh";   sb_reality_add_node ;;
        2) source "$(dirname "${BASH_SOURCE[0]}")/ss2022.sh";    sb_ss_add_node ;;
        3) source "$(dirname "${BASH_SOURCE[0]}")/hysteria2.sh"; sb_hy2_add_node ;;
        4) source "$(dirname "${BASH_SOURCE[0]}")/anytls.sh";    sb_anytls_add_node ;;
        5) source "$(dirname "${BASH_SOURCE[0]}")/snell.sh";     sb_snell_add_node ;;
        6) source "$(dirname "${BASH_SOURCE[0]}")/trojan.sh"; sb_trojan_add_node ;;
        7) source "$(dirname "${BASH_SOURCE[0]}")/vmess.sh"; sb_vmess_add_node ;;
        8) source "$(dirname "${BASH_SOURCE[0]}")/socks.sh"; sb_socks_add_node ;;
        9) source "$(dirname "${BASH_SOURCE[0]}")/vless.sh"; sb_vless_add_node ;;
        *) log_info "$(t sb.protocol_skipped)" ;;
    esac
}

# ── Dependency & install check ────────────────────────────────────────────────
_sb_check_deps() {
    ensure_pkg_deps curl tar jq
}

_sb_require_installed() {
    if [[ ! -f "$SB_BIN" ]]; then
        log_warn "$(t sb.need_install)"
        press_enter
        return 1
    fi
}

# 端口冲突提示（复用蜜罐模块的保留端口检测，与 xray 逻辑一致）。
# 返回 0=继续，1=中止。
_sb_check_port_conflict() {
    local port="$1"
    source "$LIB_DIR/security/honeypot.sh" 2>/dev/null || return 0
    declare -f _hp_is_reserved_port &>/dev/null || return 0
    _hp_is_reserved_port "$port" || return 0
    log_warn "$(t sb.port_conflict "$port")"
    ask_yn "$(t sb.ask_use_port)" N
}

# ── Nginx 443 SNI 分流（端口复用）helpers ─────────────────────────────────────
# 挂载模式：节点监听 127.0.0.1:回环端口，Nginx stream ssl_preread 按 SNI 把
# 443 的 TCP 流透传过来。公网端口统一为 443（public_port），map 由 nginx.sh 管理。

_sb_front_ensure_nginx() {
    source "$LIB_DIR/nginx.sh"
    if ! is_installed nginx; then
        log_warn "$(t sb.front.nginx_missing)"
        ask_yn "$(t sb.front.ask_install_nginx)" Y || return 1
        nginx_install || return 1
    fi
    nginx_ensure_stream_sni
}

# SNI 已被其它后端占用时返回 0（冲突）。$2 为本节点回环端口：条目已指向自己
# 视为无冲突（重试/更新场景）。map 是全局的，同时覆盖 Xray 挂载的节点。
_sb_front_sni_conflict() {
    local sn="$1" own_port="${2:-}" cur
    cur=$(_sni_lookup_entry "$sn" 2>/dev/null) || return 1
    [[ -n "$own_port" && "$cur" == "127.0.0.1:${own_port}" ]] && return 1
    log_error "$(t sb.front.sni_taken "$sn" "$cur")"
    return 0
}

_sb_local_port_in_use() {
    local port="$1"; [[ "$port" =~ ^[0-9]+$ ]] || return 1
    if command -v ss &>/dev/null; then
        ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"; return
    fi
    if command -v netstat &>/dev/null; then
        netstat -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"; return
    fi
    return 1
}

# 从 $1 起挑一个空闲回环端口（sb reality 用 2443 起、anytls 用 3443 起，
# 避开 Xray 挂载节点的 1443 段）。
_sb_front_suggest_local_port() {
    local p="$1"
    while _sb_local_port_in_use "$p"; do p=$(( p + 1 )); done
    printf '%s' "$p"
}

# ── Centralized node viewer ───────────────────────────────────────────────────
_sb_view_all_nodes() {
    source "$(dirname "${BASH_SOURCE[0]}")/reality.sh"
    source "$(dirname "${BASH_SOURCE[0]}")/ss2022.sh"
    source "$(dirname "${BASH_SOURCE[0]}")/hysteria2.sh"
    source "$(dirname "${BASH_SOURCE[0]}")/anytls.sh"
    source "$(dirname "${BASH_SOURCE[0]}")/snell.sh"
    source "$(dirname "${BASH_SOURCE[0]}")/trojan.sh"
    source "$(dirname "${BASH_SOURCE[0]}")/vmess.sh"
    source "$(dirname "${BASH_SOURCE[0]}")/socks.sh"
    source "$(dirname "${BASH_SOURCE[0]}")/vless.sh"

    _sb_reality_sync_from_live || true
    _sb_ss_sync_from_live      || true

    local -a _protos _tags
    local i=0

    echo -e "\n${BOLD}${BLUE}══ $(t sb.nodes.title) ════════════════${NC}"

    while IFS=$'\t' read -r tag port listen sn; do
        i=$((i+1)); _protos+=("reality"); _tags+=("$tag")
        printf "  ${CYAN}%2d.${NC} ${GREEN}[Reality]${NC}  %-18s  port=%-6s  listen=%-15s  sni=%s\n" \
               "$i" "$tag" "$port" "$listen" "$sn"
    done < <(_sb_reality_list 2>/dev/null)

    while IFS=$'\t' read -r tag port method _; do
        i=$((i+1)); _protos+=("ss2022"); _tags+=("$tag")
        printf "  ${CYAN}%2d.${NC} ${CYAN}[SS2022]${NC}   %-18s  port=%-6s  %s\n" \
               "$i" "$tag" "$port" "$method"
    done < <(_sb_ss_list 2>/dev/null)

    while IFS=$'\t' read -r tag port sn _; do
        i=$((i+1)); _protos+=("hysteria2"); _tags+=("$tag")
        printf "  ${CYAN}%2d.${NC} ${YELLOW}[Hysteria2]${NC} %-16s  port=%-6s  sni=%s\n" \
               "$i" "$tag" "$port" "$sn"
    done < <(_sb_hy2_list 2>/dev/null)

    while IFS=$'\t' read -r tag port sn _; do
        i=$((i+1)); _protos+=("anytls"); _tags+=("$tag")
        printf "  ${CYAN}%2d.${NC} ${BLUE}[AnyTLS]${NC}   %-18s  port=%-6s  sni=%s\n" \
               "$i" "$tag" "$port" "$sn"
    done < <(_sb_anytls_list 2>/dev/null)

    while IFS=$'\t' read -r tag port ver _; do
        i=$((i+1)); _protos+=("snell"); _tags+=("$tag")
        printf "  ${CYAN}%2d.${NC} ${GREEN}[Snell]${NC}    %-18s  port=%-6s  v%s\n" \
               "$i" "$tag" "$port" "$ver"
    done < <(_sb_snell_list 2>/dev/null)

    while IFS=$'\t' read -r tag port sni insec; do
        i=$((i+1)); _protos+=("trojan"); _tags+=("$tag")
        printf "  ${CYAN}%2d.${NC} ${GREEN}[Trojan]${NC}   %-18s  port=%-6s  sni=%s\n" \
               "$i" "$tag" "$port" "$sni"
    done < <(_sb_trojan_list 2>/dev/null)

    while IFS=$'\t' read -r tag port sni insec; do
        i=$((i+1)); _protos+=("vmess"); _tags+=("$tag")
        printf "  ${CYAN}%2d.${NC} ${BLUE}[VMess]${NC}    %-18s  port=%-6s  sni=%s\n" \
               "$i" "$tag" "$port" "$sni"
    done < <(_sb_vmess_list 2>/dev/null)

    while IFS=$'\t' read -r tag port laddr auth; do
        i=$((i+1)); _protos+=("socks"); _tags+=("$tag")
        printf "  ${CYAN}%2d.${NC} ${YELLOW}[SOCKS5]${NC}   %-18s  port=%-6s  listen=%-15s  auth=%s\n" \
               "$i" "$tag" "$port" "$laddr" "$auth"
    done < <(_sb_socks_list 2>/dev/null)

    while IFS=$'\t' read -r tag port sni tr; do
        i=$((i+1)); _protos+=("vless"); _tags+=("$tag")
        printf "  ${CYAN}%2d.${NC} ${BLUE}[VLESS/%-11s]${NC} %-18s  port=%-6s  sni=%s\n" \
               "$i" "$tr" "$tag" "$port" "$sni"
    done < <(_sb_vless_list 2>/dev/null)

    if (( i == 0 )); then
        log_warn "$(t sb.no_nodes)"
        return
    fi

    echo -e "${BOLD}${BLUE}════════════════════════════════════════${NC}"
    read -rp "$(echo -e "${CYAN}$(t sb.ask_node_share): ${NC}")" sel

    [[ -z "$sel" || "$sel" == "0" ]] && return
    if ! [[ "$sel" =~ ^[0-9]+$ ]] || (( sel < 1 || sel > i )); then
        log_warn "$(t sb.invalid_option)"; return
    fi

    local proto="${_protos[$((sel-1))]}"
    local tag="${_tags[$((sel-1))]}"
    echo ""
    case "$proto" in
        reality)   sb_reality_show_uri "$tag" ;;
        ss2022)    _sb_ss_uri          "$tag" ;;
        hysteria2) _sb_hy2_uri         "$tag" ;;
        anytls)    _sb_anytls_uri      "$tag" ;;
        trojan)    _sb_trojan_uri      "$tag" ;;
        vmess)     _sb_vmess_uri       "$tag" ;;
        socks)     _sb_socks_uri       "$tag" ;;
        vless)     _sb_vless_uri       "$tag" ;;
        snell)     _sb_snell_share     "$tag" ;;
    esac
}

# ── Protocol nodes sub-menu ───────────────────────────────────────────────────
_sb_protocol_menu() {
    while true; do
        show_menu "$(t sb.protocol_menu.title)" \
            "$(t sb.protocol_menu.reality)" \
            "$(t sb.protocol_menu.ss2022)" \
            "$(t sb.protocol_menu.hysteria2)" \
            "$(t sb.protocol_menu.anytls)" \
            "$(t sb.protocol_menu.snell)" \
            "$(t sb.protocol_menu.trojan)" \
            "$(t sb.protocol_menu.vmess)" \
            "$(t sb.protocol_menu.socks)" \
            "$(t sb.protocol_menu.vless)" \
            "$(t sb.protocol_menu.tuic)" \
            "$(t sb.protocol_menu.wireguard)"

        case "$MENU_CHOICE" in
            1) source "$(dirname "${BASH_SOURCE[0]}")/reality.sh";   sb_reality_menu ;;
            2) source "$(dirname "${BASH_SOURCE[0]}")/ss2022.sh";    sb_ss_menu ;;
            3) source "$(dirname "${BASH_SOURCE[0]}")/hysteria2.sh"; sb_hy2_menu ;;
            4) source "$(dirname "${BASH_SOURCE[0]}")/anytls.sh";    sb_anytls_menu ;;
            5) source "$(dirname "${BASH_SOURCE[0]}")/snell.sh";     sb_snell_menu ;;
            6) source "$LIB_DIR/nginx.sh"; source "$(dirname "${BASH_SOURCE[0]}")/trojan.sh"; sb_trojan_menu ;;
            7) source "$LIB_DIR/nginx.sh"; source "$(dirname "${BASH_SOURCE[0]}")/vmess.sh"; sb_vmess_menu ;;
            8) source "$(dirname "${BASH_SOURCE[0]}")/socks.sh"; sb_socks_menu ;;
            9) source "$LIB_DIR/nginx.sh"; source "$(dirname "${BASH_SOURCE[0]}")/vless.sh"; sb_vless_menu ;;
            10) source "$(dirname "${BASH_SOURCE[0]}")/tuic.sh"; sb_tuic_menu ;;
            11) source "$(dirname "${BASH_SOURCE[0]}")/wireguard.sh"; sb_wg_menu ;;
            0) return ;;
        esac
    done
}

# ── Menu ──────────────────────────────────────────────────────────────────────
sb_menu() {
    _sb_check_deps
    while true; do
        show_menu "$(t sb.menu.title)" \
            "$(t sb.menu.install)" \
            "$(t sb.menu.upgrade)" \
            "$(t sb.menu.uninstall)" \
            "$(t sb.menu.nodes)" \
            "$(t sb.menu.routing)" \
            "$(t sb.menu.version)" \
            "$(t sb.menu.inbounds)" \
            "$(t sb.menu.test)" \
            "$(t sb.menu.restart)" \
            "$(t sb.menu.status)" \
            "$(t sb.menu.logs)" \
            "$(t sb.menu.share)" \
            "$(t common.ech.title)" \
            "$(t exm.menu_item)" \
            "$(t nme.menu_item)"

        case "$MENU_CHOICE" in
            1)  sb_install;    press_enter ;;
            2)  sb_upgrade;    press_enter ;;
            3)  sb_uninstall;  press_enter ;;
            4)  _sb_require_installed && _sb_protocol_menu ;;
            5)  _sb_require_installed && {
                    source "$(dirname "${BASH_SOURCE[0]}")/routing.sh"
                    sb_route_menu
                } ;;
            6)  sb_version;    press_enter ;;
            7)  echo -e "\n${BOLD}$(t sb.inbounds_title)${NC}"; sb_get_inbounds; press_enter ;;
            8)  "$SB_BIN" check -c "$SB_CFG" && log_ok "$(t sb.config_ok)" || log_error "$(t sb.config_bad)"; press_enter ;;
            9)  sb_test_restart; press_enter ;;
            10) svc_status sing-box;   press_enter ;;
            13) _sb_require_installed && { source "$LIB_DIR/ech.sh"; ech_menu sing-box; press_enter; } ;;
            14) _sb_require_installed && { source "$LIB_DIR/exit_cli.sh"; exit_menu_node sing-box; press_enter; } ;;
            15) _sb_require_installed && { source "$LIB_DIR/exit_cli.sh"; node_menu_edit sing-box; press_enter; } ;;
            11) sb_logs ;;
            12) _sb_require_installed && { _sb_view_all_nodes; press_enter; } ;;
            0)  return ;;
        esac
    done
}
