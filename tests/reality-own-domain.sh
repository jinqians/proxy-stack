#!/usr/bin/env bash
# REALITY on the server's own domain: when psm node add/update make a node's
# target a site of its own (127.0.0.1:8443) instead of <its SNI>:443, and what
# building that site asks of Nginx, the firewall and acme.sh. Offline: DNS, the
# public address, the TLS check, Nginx, acme.sh and the firewall are stand-ins.

set -euo pipefail

PSM_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

source "$PSM_ROOT/lib/common.sh"
CFG_DIR="$tmp_dir/config"
PSM_STATE="$CFG_DIR/psm.state"
source "$PSM_ROOT/lib/node_cli.sh"
source "$PSM_ROOT/lib/cert.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

calls="$tmp_dir/calls"
reset_calls() { : > "$calls"; }
NGINX_HTTP_DIR="$tmp_dir/conf.d"; NGINX_SSL_DIR="$tmp_dir/ssl"; SSL_DIR="$NGINX_SSL_DIR"
mkdir -p "$NGINX_HTTP_DIR" "$NGINX_SSL_DIR"

# ── which domains resolve to this server ─────────────────────────────────────
# (getent's ahosts lines; the public address as ipify sees it; the interfaces
# of a cloud VM behind NAT, which carry only the private address)
getent() {
    case "$2" in
        own.example.com) printf '203.0.113.5     STREAM own.example.com\n203.0.113.5     DGRAM\n' ;;
        v6.example.com)  printf '2001:db8::5     STREAM v6.example.com\n' ;;
        lan.example.com) printf '172.26.8.168    STREAM lan.example.com\n' ;;
        lo.example.com)  printf '127.0.1.1       STREAM lo.example.com\n' ;;
        cdn.example.com) printf '198.51.100.7    STREAM cdn.example.com\n' ;;
    esac
}
get_ipv4() { echo 203.0.113.5; }
get_ipv6() { echo 2001:db8::5; }
ip() {
    printf '1: lo    inet 127.0.0.1/8 scope host lo\n'
    printf '2: eth0    inet 172.26.8.168/20 brd 172.26.15.255 scope global eth0\n'
}
for d in own.example.com v6.example.com lan.example.com; do
    psm_domain_points_here "$d" || fail "$d is said not to resolve here"
done
for d in lo.example.com cdn.example.com none.example.com 203.0.113.5; do
    ! psm_domain_points_here "$d" || fail "$d is said to resolve here"
done

# ── the target ───────────────────────────────────────────────────────────────
tls_answers=no
_node_cli_tls13_site() { [[ "$tls_answers" == yes ]]; }
target() {   # <proto> <node> [old] → the dest the node is given
    _node_cli_own_domain "$@" 2>/dev/null | jq -r '.dest'
}
own='"server_name":"own.example.com","dest":"own.example.com:443"'

# on 443 itself (directly, or through the shared 443): own:443 is the node
[[ "$(target reality "{\"port\":443,$own}")" == 127.0.0.1:8443 ]] || fail "a node on 443 kept itself as the target"
[[ "$(target reality "{\"port\":20443,\"public_port\":443,$own}")" == 127.0.0.1:8443 ]] \
    || fail "a node on the shared 443 kept itself as the target"
tls_answers=yes
[[ "$(target reality "{\"port\":443,$own}")" == 127.0.0.1:8443 ]] || fail "a node on 443 took its own fallback for a site"

# on another port: a real site of the domain's on 443 stays the target
[[ "$(target reality "{\"port\":2443,$own}")" == own.example.com:443 ]] || fail "a real site on 443 was replaced"
tls_answers=no
[[ "$(target reality "{\"port\":2443,$own}")" == 127.0.0.1:8443 ]] || fail "no site on 443, and the target stayed"
# ... unless PSM made the site already (the node on 443 that answers is a REALITY node's fallback)
tls_answers=yes
touch "$NGINX_HTTP_DIR/camouflage-own.example.com.conf"
[[ "$(target reality "{\"port\":2443,$own}")" == 127.0.0.1:8443 ]] || fail "PSM's own site was not reused"
rm -f "$NGINX_HTTP_DIR/camouflage-own.example.com.conf"
tls_answers=no

# a domain elsewhere, a target on another host, another protocol: untouched
[[ "$(target reality '{"port":443,"server_name":"cdn.example.com","dest":"cdn.example.com:443"}')" == cdn.example.com:443 ]] \
    || fail "a domain behind a CDN got a site of its own"
[[ "$(target reality '{"port":443,"server_name":"own.example.com","dest":"www.example.org:443"}')" == www.example.org:443 ]] \
    || fail "an explicit third-party target was replaced"
[[ "$(target reality '{"port":443,"server_name":"own.example.com","dest":"own.example.com:8443"}')" == own.example.com:8443 ]] \
    || fail "a target on another port was replaced"
[[ "$(target vision "{\"port\":443,$own}")" == own.example.com:443 ]] || fail "a protocol other than REALITY was changed"

# the same node again (a retry, the panel's update): it keeps its site, DNS or not
old='{"port":443,"server_name":"cdn.example.com","dest":"127.0.0.1:8443"}'
[[ "$(target reality '{"port":443,"server_name":"cdn.example.com","dest":"cdn.example.com:443"}' "$old")" == 127.0.0.1:8443 ]] \
    || fail "a retry lost the node's site"
[[ "$(target reality '{"port":443,"server_name":"cdn.example.com","dest":"cdn.example.com:443"}' \
    '{"server_name":"other.example.com","dest":"127.0.0.1:8443"}')" == cdn.example.com:443 ]] \
    || fail "another domain's site was taken over"

# ── the certificate, with nobody to ask ──────────────────────────────────────
ACME_HOME="$tmp_dir/acme"; mkdir -p "$ACME_HOME"
printf '#!/bin/sh\n' > "$ACME_HOME/acme.sh"; chmod +x "$ACME_HOME/acme.sh"
_acme() { echo "acme $*" >> "$calls"; }
acme_install() { echo "acme_install" >> "$calls"; }
_cert_http01_issue() { echo "http01 $1" >> "$calls"; }
cert_install_domain() { echo "install $1" >> "$calls"; }

reset_calls
cert_ensure_domain_auto own.example.com
[[ "$(cat "$calls")" == $'acme --set-default-ca --server letsencrypt\nhttp01 own.example.com' ]] \
    || fail "a first certificate: $(cat "$calls")"
reset_calls
echo "DEFAULT_ACME_SERVER='https://acme.example/directory'" > "$ACME_HOME/account.conf"
cert_ensure_domain_auto own.example.com
[[ "$(cat "$calls")" == 'http01 own.example.com' ]] || fail "the CA picked in the menu was changed: $(cat "$calls")"
reset_calls
mkdir -p "$ACME_HOME/own.example.com_ecc"; touch "$ACME_HOME/own.example.com_ecc/fullchain.cer"
cert_ensure_domain_auto own.example.com
[[ "$(cat "$calls")" == 'install own.example.com' ]] || fail "acme.sh's copy was not installed: $(cat "$calls")"
reset_calls
mkdir -p "$SSL_DIR/own.example.com"
echo cert > "$SSL_DIR/own.example.com/fullchain.pem"; echo key > "$SSL_DIR/own.example.com/privkey.pem"
cert_ensure_domain_auto own.example.com
[[ ! -s "$calls" ]] || fail "a certificate PSM has was issued again: $(cat "$calls")"
! cert_ensure_domain_auto '../conf.d' 2>/dev/null || fail "a path was taken for a domain"
rm -rf "$SSL_DIR/own.example.com" "$ACME_HOME/own.example.com_ecc"

# ── building the site ────────────────────────────────────────────────────────
cert_ok=yes ss_out=""
nginx_ensure_local_http() { echo "nginx $*" >> "$calls"; }
firewall_open_port() { echo "fw $*" >> "$calls"; }
cert_ensure_domain_auto() {
    echo "cert $1" >> "$calls"
    [[ "$cert_ok" == yes ]] || return 1
    mkdir -p "$NGINX_SSL_DIR/$1"; echo cert > "$NGINX_SSL_DIR/$1/fullchain.pem"
}
nginx_setup_camouflage_site() { echo "site $1" >> "$calls"; touch "$NGINX_HTTP_DIR/camouflage-$1.conf"; }
ss() { [[ -z "$ss_out" ]] || printf '%s\n' "$ss_out"; }
site_node='{"port":443,"server_name":"own.example.com","dest":"127.0.0.1:8443"}'

reset_calls
cert_ok=no
! _node_cli_own_site reality "$site_node" 2>/dev/null || fail "a node was made without its certificate"
[[ "$(cat "$calls")" == $'nginx --no-sni\nfw 80 tcp\ncert own.example.com' ]] || fail "without a certificate: $(cat "$calls")"
reset_calls
cert_ok=yes
_node_cli_own_site reality "$site_node" || fail "the site was not built"
# Nginx without the shared 443's listener: the node on 443 keeps its port
[[ "$(cat "$calls")" == $'nginx --no-sni\nfw 80 tcp\ncert own.example.com\nsite own.example.com' ]] \
    || fail "building the site: $(cat "$calls")"
reset_calls
_node_cli_own_site reality "$site_node" || fail "a site already there failed"
[[ ! -s "$calls" ]] || fail "a site already there was built again: $(cat "$calls")"
rm -rf "${NGINX_HTTP_DIR:?}"/* "${NGINX_SSL_DIR:?}"/*

reset_calls
! _node_cli_own_site reality '{"port":8443,"server_name":"own.example.com","dest":"127.0.0.1:8443"}' 2>/dev/null \
    || fail "a node on 8443 was let in beside the site"
ss_out='LISTEN 0 4096 0.0.0.0:8443 0.0.0.0:* users:(("mihomo",pid=9,fd=7))'
! _node_cli_own_site reality "$site_node" 2>/dev/null || fail "8443 held by another program went unnoticed"
ss_out='LISTEN 0 511 127.0.0.1:8443 0.0.0.0:* users:(("nginx",pid=7,fd=9),("nginx",pid=6,fd=9))'
_node_cli_own_site reality "$site_node" || fail "Nginx's own 8443 was taken for another program"
ss_out=""
reset_calls
_node_cli_own_site reality '{"port":443,"server_name":"own.example.com","dest":"www.example.org:443"}' || fail "a third-party target failed"
_node_cli_own_site vision "$site_node" || fail "another protocol failed"
[[ ! -s "$calls" ]] || fail "a site was built for a node that borrows none: $(cat "$calls")"

# ── Nginx for the site alone ─────────────────────────────────────────────────
(
    source "$PSM_ROOT/lib/nginx.sh"
    is_installed() { return 0; }
    nginx() { echo 'nginx version: nginx/1.26.0' >&2; }
    nginx_ensure_stream_sni() { echo "sni" >> "$calls"; }
    reset_calls
    nginx_install --no-sni 2>/dev/null
    [[ ! -s "$calls" ]] || fail "--no-sni set up the shared 443"
    nginx_install 2>/dev/null
    [[ "$(cat "$calls")" == sni ]] || fail "nginx_install without --no-sni left out the shared 443"
)

echo "reality-own-domain: ok"
