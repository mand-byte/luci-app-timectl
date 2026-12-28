#!/bin/bash
# Builds a small network out of Linux network namespaces to try timectl
# without a router:
#
#   tablet (MAC-bound) --+
#   laptop (IP-bound)  --+-- br-lan [ router: nft, dnsmasq, timectl ] wan -- internet
#   guest  (unbound)   --+
#
# "internet" hosts three web sites, an upstream DNS and a fake public resolver.
# Needs root, nftables, dnsmasq 2.91 with nftset, conntrack and a ucode build
# with the fs, uci, ubus and uloop modules (PATH must find ucode and ubusd).
#
# usage: testbed.sh up|down      (sourced by run-tests.sh for the helpers)

T=${T:-/tmp/timectl-test}
SRC=${SRC:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
NS_ALL="tc-rt tc-tablet tc-laptop tc-guest tc-inet"

rt()     { ip netns exec tc-rt "$@"; }
tablet() { ip netns exec tc-tablet "$@"; }
laptop() { ip netns exec tc-laptop "$@"; }
guest()  { ip netns exec tc-guest "$@"; }
inet()   { ip netns exec tc-inet "$@"; }

tb_down() {
	[ -f "$T/pids" ] && while read -r pid; do kill "$pid" 2>/dev/null; done < "$T/pids"
	sleep 0.3
	[ -f "$T/pids" ] && while read -r pid; do kill -9 "$pid" 2>/dev/null; done < "$T/pids"
	for ns in $NS_ALL; do
		ip netns pids "$ns" 2>/dev/null | xargs -r kill -9 2>/dev/null
		ip netns del "$ns" 2>/dev/null
	done
	rm -rf "$T"
}

add_client() { # ns ifname mac ip4 ip6
	ip link add "$2" type veth peer name eth0 netns "$1"
	ip link set "$2" netns tc-rt
	rt ip link set "$2" master br-lan up
	ip netns exec "$1" ip link set lo up
	ip netns exec "$1" ip link set eth0 address "$3"
	ip netns exec "$1" ip link set eth0 up
	ip netns exec "$1" ip addr add "$4/24" dev eth0
	ip netns exec "$1" ip -6 addr add "$5/64" dev eth0 nodad
	ip netns exec "$1" ip route add default via 192.168.77.1
	ip netns exec "$1" ip -6 route add default via fd77::1
	mkdir -p "/etc/netns/$1"
	echo "nameserver 192.168.77.1" > "/etc/netns/$1/resolv.conf"
}

dnsmasq_init() { # the stand-in for /etc/init.d/dnsmasq on the router
	cat > "$T/dnsmasq-init" <<-EOF
	#!/bin/sh
	# restart | reload
	pidfile=$T/dnsmasq.pid
	echo "\$(date +%T) \$1" >> $T/dnsmasq-init.log
	case "\$1" in
	restart)
		[ -f \$pidfile ] && kill \$(cat \$pidfile) 2>/dev/null
		sleep 0.3
		# like OpenWrt: one generated config file that names the conf-dir first
		# and holds the nftset lines of "config ipset" sections after it
		ip netns exec tc-rt dnsmasq --conf-file=$T/etc/dnsmasq.conf.main --no-hosts --no-resolv \\
			--server=203.0.113.254 --listen-address=192.168.77.1,fd77::1 --bind-interfaces \\
			--pid-file=\$pidfile --log-facility=$T/dnsmasq.log --log-queries \\
			--cache-size=1000 </dev/null >/dev/null 2>&1
		sleep 0.3
		;;
	reload)
		[ -f \$pidfile ] && kill -HUP \$(cat \$pidfile)
		;;
	esac
	EOF
	chmod +x "$T/dnsmasq-init"
}

tb_up() {
	tb_down
	mkdir -p "$T"/{uci,run,state,dnsmasq.d,www,etc}
	echo "conf-dir=$T/dnsmasq.d" > "$T/etc/dnsmasq.conf.main"
	: > "$T/pids"

	for ns in $NS_ALL; do ip netns add "$ns"; done

	# router
	rt ip link set lo up
	rt ip link add br-lan address 02:00:00:00:00:01 type bridge
	rt ip link set br-lan up
	rt ip addr add 192.168.77.1/24 dev br-lan
	rt ip -6 addr add fd77::1/64 dev br-lan nodad
	rt sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 net.netfilter.nf_conntrack_acct=1

	add_client tc-tablet vtab 02:00:00:00:00:11 192.168.77.11 fd77::11
	add_client tc-laptop vlap 02:00:00:00:00:22 192.168.77.22 fd77::22
	add_client tc-guest  vgst 02:00:00:00:00:33 192.168.77.33 fd77::33

	# internet
	ip link add wan netns tc-rt type veth peer name eth0 netns tc-inet
	rt ip link set wan up
	rt ip addr add 203.0.113.1/24 dev wan
	rt ip -6 addr add 2001:db8:ffff::1/64 dev wan nodad
	rt ip route add default via 203.0.113.254
	rt ip -6 route add default via 2001:db8:ffff::254
	inet ip link set lo up
	inet ip link set eth0 up
	inet ip addr add 203.0.113.254/24 dev eth0
	inet ip -6 addr add 2001:db8:ffff::254/64 dev eth0 nodad
	inet ip -6 route add fd77::/64 via 2001:db8:ffff::1
	for a in 198.51.100.10 198.51.100.11 198.51.100.20 198.51.100.30 8.8.8.8; do
		inet ip addr add $a/32 dev lo
	done
	for a in 2001:db8:100::10 2001:db8:100::20 2001:db8:100::30; do
		inet ip -6 addr add $a/128 dev lo nodad
	done

	# stand-in for fw4: masquerade IPv4 towards wan, forward everything.
	# With OFFLOAD=1 also what fw4 adds for software flow offloading.
	if [ "${OFFLOAD:-0}" = 1 ]; then
		rt nft -f - <<-EOF
		table inet fw4 {
			flowtable ft { hook ingress priority 0; devices = { br-lan, wan }; counter; }
			chain forward { type filter hook forward priority filter; policy accept; meta l4proto { tcp, udp } flow offload @ft; }
			chain srcnat { type nat hook postrouting priority srcnat; oifname "wan" meta nfproto ipv4 masquerade; }
		}
		EOF
	else
		rt nft -f - <<-EOF
		table inet fw4 {
			chain forward { type filter hook forward priority filter; policy accept; }
			chain srcnat { type nat hook postrouting priority srcnat; oifname "wan" meta nfproto ipv4 masquerade; }
		}
		EOF
	fi

	# web sites: every address answers on 80, 443, 853 and 8080 with its own address
	local bind=""
	[ -d /proc/sys/net/ipv6 ] && bind="--bind ::"      # IPv4 and IPv6 where the kernel has it
	echo ok > "$T/www/index.html"
	inet python3 -m http.server -d "$T/www" $bind 80 >/dev/null 2>&1 & echo $! >> "$T/pids"
	inet python3 -m http.server -d "$T/www" $bind 443 >/dev/null 2>&1 & echo $! >> "$T/pids"
	inet python3 -m http.server -d "$T/www" $bind 853 >/dev/null 2>&1 & echo $! >> "$T/pids"
	# a service on the router itself (think admin page or a proxy)
	rt python3 -m http.server -d "$T/www" $bind 8080 >/dev/null 2>&1 & echo $! >> "$T/pids"

	# upstream DNS (also answering as "8.8.8.8")
	inet dnsmasq --conf-file=/dev/null --no-hosts --no-resolv --keep-in-foreground \
		--listen-address=203.0.113.254,8.8.8.8 --bind-interfaces --log-facility="$T/upstream.log" --log-queries \
		--address=/study.test/198.51.100.10 --address=/study.test/2001:db8:100::10 \
		--address=/cdn.study.test/198.51.100.11 \
		--address=/video.test/198.51.100.20 --address=/video.test/2001:db8:100::20 \
		--address=/other.test/198.51.100.30 --address=/other.test/2001:db8:100::30 \
		--address=/dns.google/8.8.8.8 --local-ttl=300 >/dev/null 2>&1 </dev/null & echo $! >> "$T/pids"

	# router DNS
	dnsmasq_init
	"$T/dnsmasq-init" restart

	# ubus
	rt ubusd -s "$T/ubus.sock" >/dev/null 2>&1 </dev/null & echo $! >> "$T/pids"

	# uci
	cat > "$T/uci/network" <<-EOF
	config interface 'lan'
		option device 'br-lan'
	EOF
	cat > "$T/uci/dhcp" <<-EOF
	config dnsmasq 'main'
		option confdir '$T/dnsmasq.d'
	EOF
	cat > "$T/uci/firewall" <<-EOF
	config defaults
		option flow_offloading '${OFFLOAD:-0}'
	EOF
	: > "$T/uci/timectl"
	sleep 0.5
}

# start the daemon inside the router namespace
tc_start() {
	TIMECTL_UCI_DIR="$T/uci" TIMECTL_RUN_DIR="$T/run" TIMECTL_STATE_DIR="$T/state" \
	TIMECTL_SHARE_DIR="$SRC/root/usr/share/timectl" TIMECTL_UBUS_SOCKET="$T/ubus.sock" \
	TIMECTL_DNSMASQ_INIT="$T/dnsmasq-init" TIMECTL_DNSMASQ_ETC="$T/etc" TIMECTL_FAKE_NOW_FILE="$T/now" \
	ip netns exec tc-rt ucode -S -L "$SRC/root/usr/share/ucode/*.uc" "$SRC/root/usr/share/timectl/main.uc" \
		>> "$T/daemon.log" 2>&1 &
	echo $! > "$T/daemon.pid"
	echo $! >> "$T/pids"
	for i in $(seq 50); do
		rt ubus -s "$T/ubus.sock" list timectl >/dev/null 2>&1 && return 0
		sleep 0.1
	done
	echo "daemon did not come up"; cat "$T/daemon.log"; return 1
}

tc_stop() {
	[ -f "$T/daemon.pid" ] && kill "$(cat "$T/daemon.pid")" 2>/dev/null
	sleep 0.3
}

tc() { rt ubus -s "$T/ubus.sock" call timectl "$@"; }

# set the daemon's idea of "now" (local time string understood by date -d) and re-evaluate
at() {
	date -d "$1" +%s > "$T/now"
	tc tick >/dev/null
}

# --- helpers for the test scripts ---

PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); echo "  ok    $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "  FAIL  $1   (got: $2, want: $3)"; }
is()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }

# http status a client gets for a URL ("000" when the connection fails)
http() {
	local who=$1; shift
	ip netns exec "tc-$who" curl -s -o /dev/null -m 4 -w '%{http_code}' "$@" 2>/dev/null
}

lookup() { # who name server
	ip netns exec "tc-$1" dig +short +time=2 +tries=1 "$2" "@$3" 2>/dev/null | head -1
}

field() { # rule field -> value from the status call
	tc status | python3 -c "
import sys, json
d = json.load(sys.stdin)
for r in d['rules']:
    if r['sid'] == '$1':
        print(r.get('$2'))"
}

# a field of one of a rule's allowances in the status call: quota <rule> <all|list> <field>
# (prints nothing when the rule has no such allowance running or used up)
quota() {
	tc status | python3 -c "
import sys, json
d = json.load(sys.stdin)
for r in d['rules']:
    if r['sid'] == '$1':
        for q in r.get('quotas', []):
            if q['what'] == '$2':
                print(q.get('$3'))"
}

# seconds of a kind of use a rule has on record on disk: saved <rule> <all|list:name>
saved() {
	python3 -c "
import json
print(json.load(open('$T/state/state.json'))['used'].get('$1', {}).get('$2', 0))"
}

# whether a rule's devices are held to the router's DNS right now
guarded() { rt nft list chain inet timectl "s_$1" 2>/dev/null | grep -c 'jump no_bypass'; }

# the checks in a rule's state chain: "goto mode_block", "jump w_study",
# "jump b_video jump w_study", "" when everything is allowed
state_of() { rt nft list chain inet timectl "s_$1" 2>/dev/null | grep -oE 'goto mode_block|jump [wb]_[a-z0-9_]+' | xargs; }

HAVE_V6=0
[ -d /proc/sys/net/ipv6 ] && HAVE_V6=1

case "${1:-}" in
	up) tb_up ;;
	down) tb_down ;;
esac
