#!/bin/sh
# Regression tests for the VPN server host route handling in Helper/vpnc-wrapper.sh.
# route/netstat/ifconfig are faked from plain files in $FIXTURE:
#   host-route  "gateway interface" of the UGHS route to $VPNGATEWAY (absent = none)
#   defaults    netstat-ordered "gateway interface flags" default routes
#   onlink      "gateway interface": gateways directly reachable on an interface
#   addrs       interfaces that currently hold an IPv4 address
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
mkdir -p "$fixture/bin" "$fixture/state"
sed "s#/var/run/vpnc#$fixture/state#g" "$root/Helper/vpnc-wrapper.sh" > "$fixture/wrapper.sh"

cat > "$fixture/bin/route" <<'EOF'
#!/bin/sh
[ "$1" = -n ] && shift
onlink_if() { awk -v gw="$1" '$1 == gw { print $2; exit }' "$FIXTURE/onlink"; }
add_route() {
  [ ! -f "$FIXTURE/host-route" ] || exit 1
  iface=$(onlink_if "$2"); [ -n "$iface" ] || exit 1
  printf '%s %s\n' "$2" "$iface" > "$FIXTURE/host-route"
}
case "$1 $2" in
  'get '*)
    iface=$(onlink_if "$2")
    if [ -n "$iface" ]; then
      printf '   route to: %s\n  interface: %s\n      flags: <UP,HOST,DONE,LLINFO>\n' "$2" "$iface"
    else
      printf '   route to: %s\n  interface: %s\n      flags: <UP,GATEWAY,DONE,STATIC>\n' "$2" \
        "$(awk 'NR == 1 { print $2 }' "$FIXTURE/defaults")"
    fi
    ;;
  'add -host') add_route "$3" "$4" ;;
  'delete -host')
    [ -f "$FIXTURE/host-route" ] || exit 1
    # The upstream script passes the gateway it expects; it must match.
    [ $# -lt 4 ] || [ "$(cut -d' ' -f1 "$FIXTURE/host-route")" = "$4" ] || exit 1
    rm "$FIXTURE/host-route"
    ;;
  *) echo "unexpected route call: $*" >&2; exit 2 ;;
esac
EOF

cat > "$fixture/bin/netstat" <<'EOF'
#!/bin/sh
printf 'Routing tables\n\nInternet:\nDestination        Gateway            Flags   Netif Expire\n'
while read -r gw iface flags; do printf 'default            %s     %s    %s\n' "$gw" "$flags" "$iface"; done < "$FIXTURE/defaults"
if [ -f "$FIXTURE/host-route" ]; then
  read -r gw iface < "$FIXTURE/host-route"
  printf '%s     %s     UGHS    %s\n' "$VPNGATEWAY" "$gw" "$iface"
fi
EOF

cat > "$fixture/bin/ifconfig" <<'EOF'
#!/bin/sh
printf '%s: flags=8863<UP,BROADCAST,RUNNING> mtu 1500\n' "$1"
if grep -qx "$1" "$FIXTURE/addrs"; then printf '\tinet 192.0.2.10 netmask 0xffffff00\n'; fi
EOF

# Mimics vpnc-script on macOS: the route follows the first default gateway.
cat > "$fixture/upstream.sh" <<'EOF'
#!/bin/sh
echo "$reason" >> "$FIXTURE/upstream-calls"
gateway=$(awk 'NR == 1 { print $1 }' "$FIXTURE/defaults")
case "$reason" in
  connect) route add -host "$VPNGATEWAY" "$gateway" ;;
  disconnect) route delete -host "$VPNGATEWAY" "$gateway" || : ;;
esac
EOF
chmod +x "$fixture/bin/"* "$fixture/upstream.sh" "$fixture/wrapper.sh"

export FIXTURE="$fixture" PATH="$fixture/bin:$PATH" VPNPID=987654 VPNGATEWAY=101.71.194.176
run() { reason=$1 "$fixture/wrapper.sh" "$fixture/upstream.sh" remote >/dev/null; }
setup() { # host-route defaults onlink addrs (multi-line values use \n)
  if [ -n "$1" ]; then printf '%s\n' "$1" > "$fixture/host-route"; else rm -f "$fixture/host-route"; fi
  printf "$2\n" > "$fixture/defaults"
  printf "$3\n" > "$fixture/onlink"
  printf "$4\n" > "$fixture/addrs"
  rm -f "$fixture/upstream-calls"
}
route_is() { [ "$(cat "$fixture/host-route" 2>/dev/null)" = "$1" ] || { echo "FAIL: $2 (route: $(cat "$fixture/host-route" 2>/dev/null || echo none), want: ${1:-none})" >&2; exit 1; }; }

# 1. iPhone hotspot moved from Wi-Fi (en1) to USB (en8): same gateway IP, new interface.
#    The pre-dial prune must catch it although the gateway IPs are equal.
setup '172.20.10.1 en1' '172.20.10.1 en8 UGScg' '172.20.10.1 en8' en8
run openconnectgui-prune
route_is '' 'prune removes a route pinned to an interface without an address'
run connect
route_is '172.20.10.1 en8' 'connect builds the route on the current interface'

# 2. Same gateway IP on another interface that still has an address but cannot reach it.
setup '172.20.10.1 en1' '172.20.10.1 en8 UGScg' '172.20.10.1 en8' 'en1\nen8'
run openconnectgui-prune
route_is '' 'prune removes a route whose gateway is not on-link for its interface'

# 2b. Same interface, new network: the old gateway is no longer on-link. Prune must
#     not touch the session state either.
setup '10.130.0.1 en0' '192.168.1.254 en0 UGScg' '192.168.1.254 en0' en0
rm -f "$fixture/state/openconnectgui-${VPNPID}.env"
run openconnectgui-prune
route_is '' 'prune removes a route via a gateway from a vanished network'
[ ! -e "$fixture/state/openconnectgui-${VPNPID}.env" ]

# 3. A healthy route that does not follow the default is left alone before dialing
#    (it may not be ours), but rebuilt on our own connect.
setup '192.168.5.1 en0' '10.0.0.1 en8 UGScg' '192.168.5.1 en0\n10.0.0.1 en8' 'en0\nen8'
run openconnectgui-prune
route_is '192.168.5.1 en0' 'prune keeps a working route'
run connect
route_is '10.0.0.1 en8' 'connect moves the route to the physical default'

# 4. Network changed while connected: the unscoped default is the tunnel, the new
#    physical network only has a scoped default. The wrapper repairs the route itself
#    and does not let upstream route the server through the tunnel.
setup '10.196.0.1 en0' '10.8.0.2 utun5 UGSc\n10.197.0.1 en8 UGScIg' '10.197.0.1 en8' en8
run attempt-reconnect
route_is '10.197.0.1 en8' 'attempt-reconnect rebuilds the route via the physical network'
[ ! -e "$fixture/upstream-calls" ] || { echo 'FAIL: upstream attempt-reconnect ran' >&2; exit 1; }
run reconnect
route_is '10.197.0.1 en8' 'reconnect keeps a correct route'
[ -e "$fixture/state/openconnectgui-${VPNPID}.env" ]

# 5. Proxy-style loopback gateway: nothing to repair.
rm -f "$fixture/upstream-calls"
(VPNGATEWAY=127.0.0.1; run attempt-reconnect)
(VPNGATEWAY=::1; run attempt-reconnect)
[ ! -e "$fixture/upstream-calls" ]

# 6. Disconnect after another network change: upstream misses the route, the wrapper removes it.
printf '10.198.0.1 en0 UGScg\n' > "$fixture/defaults"
run disconnect
route_is '' 'disconnect removes the session route'
[ ! -e "$fixture/state/openconnectgui-${VPNPID}.env" ]

# 7. Without a saved session, disconnect leaves foreign routes alone.
setup '192.168.5.1 en0' '192.168.9.1 en0 UGScg' '192.168.5.1 en0' en0
run disconnect
route_is '192.168.5.1 en0' 'disconnect without a session keeps the route'

printf 'route regression test passed\n'
