#!/bin/sh
umask 077
script=$1
dns_mode=$2
state="/var/run/vpnc/openconnectgui-${VPNPID}.env"

# The VPN server is reached through an explicit host route (flags UGHS) that
# vpnc-script adds via the default gateway at connect time. macOS pins that route
# to the interface the gateway resolved to, so it silently breaks when the network
# changes: a different gateway, or the *same* gateway IP on another interface
# (iPhone hotspot over Wi-Fi vs. USB both use 172.20.10.1). A broken route makes
# connect() to the server fail with EADDRNOTAVAIL, and nothing upstream repairs it.
#
# Every path below therefore compares the route against the live routing table by
# (gateway, interface) and never trusts a gateway IP alone.

is_tunnel_if() {
  case "$1" in utun*|ipsec*|ppp*|lo*|gif*|stf*) return 0 ;; esac
  return 1
}

# The host route to $VPNGATEWAY, as "gateway interface".
gateway_route() {
  netstat -rn -f inet | awk -v endpoint="$VPNGATEWAY" \
    '$1 == endpoint && $3 ~ /G/ && $3 ~ /H/ && $3 ~ /S/ { print $2, $4; exit }'
}

# True when $1 is directly reachable (on-link) through interface $2.
gateway_alive() {
  ifconfig "$2" 2>/dev/null | grep -q '^[[:space:]]*inet ' || return 1
  route -n get "$1" 2>/dev/null | awk -v want="$2" '
    $1 == "interface:" { iface = $2 }
    $1 == "flags:" && $2 ~ /[<,]GATEWAY[,>]/ { via_gateway = 1 }
    END { exit !(iface == want && !via_gateway) }'
}

# The physical default route as "gateway interface". vpnc-script replaces the
# unscoped default with the tunnel while connected, so fall back to the
# per-interface scoped defaults (flag I) that macOS keeps for each service.
physical_default() {
  netstat -rn -f inet | awk '
    $1 != "default" || $2 ~ /^link#/ || $2 ~ /:/ || $3 !~ /G/ { next }
    $3 ~ /I/ { scoped = scoped $2 " " $4 "\n"; next }
    { print $2, $4 }
    END { printf "%s", scoped }' | while read -r gw iface; do
    is_tunnel_if "$iface" && continue
    gateway_alive "$gw" "$iface" && { echo "$gw $iface"; break; }
  done
}

# Delete the host route when it can no longer work. With "strict", also delete a
# working route that no longer follows the physical default, so it gets rebuilt
# on the current network; only routes this session owns are judged that way.
prune_gateway_route() {
  [ -n "$VPNGATEWAY" ] || return 0
  case "$VPNGATEWAY" in *:*|127.*) return 0 ;; esac
  set -- $(gateway_route) "$1"
  [ $# -eq 3 ] || return 0
  route_gw=$1 route_if=$2 mode=$3
  if gateway_alive "$route_gw" "$route_if"; then
    [ "$mode" = strict ] || return 0
    current=$(physical_default)
    [ -n "$current" ] && [ "$current" != "$route_gw $route_if" ] || return 0
  fi
  route -n delete -host "$VPNGATEWAY" >/dev/null || return $?
  echo "Removed stale route $VPNGATEWAY via $route_gw on $route_if"
}

# Make sure the server is routed through the current physical network.
ensure_gateway_route() {
  case "$VPNGATEWAY" in ''|*:*|127.*) return 0 ;; esac
  prune_gateway_route strict || return $?
  [ -z "$(gateway_route)" ] || return 0
  set -- $(physical_default)
  [ $# -eq 2 ] || { echo "No usable physical default route for $VPNGATEWAY" >&2; return 1; }
  route -n add -host "$VPNGATEWAY" "$1" >/dev/null
}

case "$reason" in
  # Run by the helper before it dials: OpenConnect only calls this script once
  # the server is reachable, so a broken route left by an earlier session would
  # otherwise block the very connection that could repair it.
  openconnectgui-prune)
    prune_gateway_route loose
    exit $?
    ;;
  # Upstream re-adds the route via the first default it finds, which can be the
  # tunnel itself; handle the route here instead.
  attempt-reconnect)
    ensure_gateway_route
    exit $?
    ;;
  connect)
    /bin/mkdir -p /var/run/vpnc
    prune_gateway_route strict || exit $?
    /usr/bin/env -0 > "$state"
    ;;
  reconnect)
    ensure_gateway_route || exit $?
    /usr/bin/env -0 > "$state"
    ;;
esac
if [ "$dns_mode" = local ]; then
  /usr/bin/env -u INTERNAL_IP4_DNS -u INTERNAL_IP6_DNS -u CISCO_DEF_DOMAIN "$script"
else
  "$script"
fi
result=$?
if [ "$result" -eq 0 ] && [ "$reason" = connect ]; then echo OPENCONNECTGUI_NETWORK_READY; fi
if [ "$reason" = disconnect ]; then
  # Upstream deletes the route via the *current* default gateway, which misses it
  # after a network change. Whatever is left belongs to this session.
  if [ -f "$state" ] && [ -n "$(gateway_route)" ]; then
    case "$VPNGATEWAY" in *:*|127.*) ;; *) route -n delete -host "$VPNGATEWAY" >/dev/null || result=$? ;; esac
  fi
  /bin/rm -f "$state"
fi
exit "$result"
