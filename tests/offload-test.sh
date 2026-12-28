#!/bin/bash
# Flow offloading (Network > Firewall > "Software flow offloading" on OpenWrt)
# moves established connections to a fast path that no longer passes the
# nftables rules. This test shows that timectl still cuts such a connection
# when a rule switches, and still counts its traffic for the daily allowance.
#
# Needs a kernel with nf_flow_table; skips itself otherwise.
# usage: PATH=<dir with ucode, ubus, ubusd>:$PATH bash offload-test.sh

cd "$(dirname "$0")" || exit 1
OFFLOAD=1
source ./testbed.sh

probe='table inet t {
	flowtable f {
		hook ingress priority 0
		devices = { lo }
	}
}'

if ! (modprobe nf_flow_table_inet 2>/dev/null; modprobe nft_flow_offload 2>/dev/null; \
      unshare -n nft -f - <<< "$probe") 2>/dev/null; then
	echo "skip: this kernel has no flow offloading (nf_flow_table)"
	exit 0
fi

# bytes the laptop's download connection has received so far, per conntrack
received() {
	rt conntrack -L -s 192.168.77.22 2>/dev/null | grep 'dport=80 ' | grep -v TIME_WAIT | \
		sed -n 's/.*bytes=\([0-9]*\) .*bytes=\([0-9]*\).*/\2/p' | sort -n | tail -1
}

echo "== set up (with a flowtable like fw4's)"
tb_up > "$T.setup.log" 2>&1
truncate -s 400M "$T/www/huge"
head -c 3000000 /dev/urandom > "$T/www/big"
cat > "$T/uci/timectl" <<-'END'
	config globals 'globals'
		option enabled '1'
		list interface 'lan'
		option active_kb '50'

	config domainlist 'video'
		option name '视频'
		list domain 'video.test'

	config rule 'laptop'
		option name '笔记本'
		list device '192.168.77.22'
		option default_mode 'open'

	config slot
		option rule 'laptop'
		option start '22:00'
		option stop '06:00'
		option mode 'block'

	config rule 'tablet'
		option name '学习平板'
		list device '02:00:00:00:00:11'
		option default_mode 'black'
		option default_list 'video'
		option default_quota_scope 'all'
		option default_quota '30'

	config rule 'pad'
		option name '平板'
		list device '02:00:00:00:00:33'
		option default_mode 'black'
		option default_list 'video'
		option default_quota_scope 'list'
		option default_quota '30'
END
date -d "2026-12-28 21:59" +%s > "$T/now"
tc_start || exit 1
is "status knows offloading is on"        "$(tc status | python3 -c 'import sys, json; print(json.load(sys.stdin)["offload"])')" "True"

echo "== an offloaded connection"
laptop curl -s -o /dev/null --limit-rate 300k -m 60 -w '%{exitcode}' http://other.test/huge > "$T/long.out" 2>/dev/null &
LONG=$!
sleep 4
is "the download is offloaded"            "$(rt conntrack -L -s 192.168.77.22 2>/dev/null | grep 'dport=80 ' | grep -c OFFLOAD)" "1"

echo "   control: the nft rule alone does not stop it"
rt nft add rule inet timectl s_laptop goto mode_block
A=$(received); sleep 4; B=$(received)
is "still flowing past the rule"          "$([ "${B:-0}" -gt "${A:-0}" ] && echo flowing)" "flowing"
is "while new connections are refused"    "$(http laptop http://other.test/)" "000"
rt nft flush chain inet timectl s_laptop

echo "== the rule switches to offline at 22:00"
at "2026-12-28 22:00"
is "state"                                "$(state_of laptop)" "goto mode_block"
sleep 1
is "its connection entry is gone"         "$(rt conntrack -L -s 192.168.77.22 2>/dev/null | grep 'dport=80 ' | grep -c OFFLOAD)" "0"
A=$(received); sleep 4; B=$(received)
is "nothing flows any more"               "$([ "${B:-0}" -gt "${A:-0}" ] && echo flowing || echo stopped)" "stopped"
wait $LONG
is "the download was aborted"             "$([ "$(cat "$T/long.out")" != 0 ] && echo aborted)" "aborted"

echo "== offloaded traffic counts towards the daily allowance"
# first contact, so the daemon knows the tablet's address: connections of an
# address it sees for the first time under a restricting mode are cut once
http tablet http://other.test/ >/dev/null
at "2026-12-29 15:00"
tc tick >/dev/null
tablet curl -s -o /dev/null --limit-rate 2000k -m 20 http://other.test/huge &
DL=$!
sleep 5
is "the tablet's download is offloaded"   "$(rt conntrack -L -s 192.168.77.11 2>/dev/null | grep 'dport=80 ' | grep -c OFFLOAD)" "1"
tc tick >/dev/null
sleep 5
tc tick >/dev/null
bytes=$(quota tablet all bytes)
[ -n "$DEBUG" ] && { tc status; rt conntrack -L -s 192.168.77.11; }
is "its bytes are seen"                   "$([ "${bytes:-0}" -gt 1000000 ] 2>/dev/null && echo seen || echo "only ${bytes:-nothing}")" "seen"
is "the time is counted"                  "$([ "$(quota tablet all used_sec)" -ge 4 ] && echo counted)" "counted"
kill $DL 2>/dev/null

echo "== and towards the allowance of a blacklist, by where the connection goes"
http guest http://other.test/ >/dev/null
tc tick >/dev/null
guest curl -s -o /dev/null --limit-rate 2000k -m 30 http://other.test/huge &
D1=$!
guest curl -s -o /dev/null --limit-rate 2000k -m 30 http://video.test/huge &
D2=$!
sleep 5
is "both downloads are offloaded"         "$(rt conntrack -L -s 192.168.77.33 2>/dev/null | grep 'dport=80 ' | grep -c OFFLOAD)" "2"
tc tick >/dev/null
sleep 5
tc tick >/dev/null
[ -n "$DEBUG" ] && { tc status; rt conntrack -L -s 192.168.77.33; }
listed=$(rt conntrack -L -s 192.168.77.33 -d 198.51.100.20 2>/dev/null | sed -n 's/.*bytes=\([0-9]*\) .*bytes=\([0-9]*\).*/\2/p' | sort -n | tail -1)
bytes=$(quota pad list bytes)
is "the listed site's bytes are seen"     "$([ "${bytes:-0}" -gt 1000000 ] 2>/dev/null && echo seen || echo "only ${bytes:-nothing}")" "seen"
is "and only those (not the other download's)" "$([ "${bytes:-0}" -le "${listed:-0}" ] 2>/dev/null && echo yes || echo "$bytes > $listed")" "yes"
is "the time is counted"                  "$([ "$(quota pad list used_sec)" -ge 4 ] && echo counted)" "counted"
kill $D1 $D2 2>/dev/null

echo
echo "daemon log:"; sed 's/^/  /' "$T/daemon.log"
echo
echo "passed: $PASS   failed: $FAIL"
tb_down
[ "$FAIL" = 0 ]
