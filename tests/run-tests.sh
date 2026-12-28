#!/bin/bash
# End-to-end tests for timectl in network namespaces (see testbed.sh).
# usage: PATH=<dir with ucode, ubus, ubusd>:$PATH ./run-tests.sh
#
# IPv6 checks run only when the kernel has IPv6 enabled.

cd "$(dirname "$0")" || exit 1
source ./testbed.sh

use_up_allowance() {
	for i in $(seq 14); do
		http tablet http://other.test/big >/dev/null
		sleep 6
		tc tick >/dev/null
		[ "$(field tablet src)" = "quota" ] && break
	done
}

STUDY_DOMAINS="https://Study.test/some/page|not a domain"
OTHERS_ENABLED=0
EXTRA=""

write_config() {
	{
		cat <<-'END'
		config globals 'globals'
			option enabled '1'
			list interface 'lan'
			option reset_time '00:00'
			option active_kb '50'

		config domainlist 'video'
			option name '视频'
			list domain '*.video.test'
			list domain '198.51.100.40'

		config rule 'tablet'
			option name '学习平板'
			list device '02-00-00-00-00-11'
			option default_mode 'block'

		config slot
			option rule 'tablet'
			list day 'mon'
			list day 'tue'
			list day 'wed'
			list day 'thu'
			list day 'fri'
			option start '19:00'
			option stop '21:00'
			option mode 'white'
			option list 'study'

		config slot
			option rule 'tablet'
			list day 'sat'
			list day 'sun'
			option start '14:00'
			option stop '18:00'
			option mode 'black'
			option list 'video'
			option quota_scope 'all'
			option quota '1'

		config rule 'laptop'
			option name '笔记本'
			list device '192.168.77.22'
			option default_mode 'open'

		config slot
			option rule 'laptop'
			option start '22:00'
			option stop '06:00'
			option mode 'block'

		config domainlist 'study'
			option name '学习'
		END
		echo "$STUDY_DOMAINS" | tr '|' '\n' | sed "s/.*/\tlist domain '&'/"
		echo
		echo "config others 'others'"
		echo "	option enabled '$OTHERS_ENABLED'"
		echo "	option default_mode 'block'"
		echo
		echo "$EXTRA"
	} > "$T/uci/timectl"
}

echo "== set up"
tb_up > "$T.setup.log" 2>&1
head -c 3000000 /dev/urandom > "$T/www/big"
truncate -s 60M "$T/www/huge"                   # too big to sit in a socket buffer
inet ip addr add 198.51.100.40/32 dev lo
write_config
date -d "2026-12-28 12:00" +%s > "$T/now"      # a Monday
tc_start || exit 1

is "table loaded"                         "$(field tablet mode)" "block"

echo "== the daemon's methods called the way LuCI's web endpoint does (it adds the login session)"
# uhttpd-mod-ubus and LuCI's own /admin/ubus both add ubus_rpc_session to the
# arguments of every call they pass on. A page test with a stand-in for rpcd
# cannot show whether the daemon takes such a call, so ask the real one.
SESSION='"ubus_rpc_session":"0123456789abcdef0123456789abcdef"'
answer() { python3 -c "import sys, json; print(json.load(sys.stdin).get('$1'))" 2>/dev/null; }
is "status (status page)"                 "$(tc status "{$SESSION}" | answer table)" "True"
is "reset (button on the status page)"    "$(tc reset "{\"rule\":\"tablet\",$SESSION}" | answer ok)" "True"
is "reset without a rule"                 "$(tc reset "{$SESSION}" | answer ok)" "True"
is "reload"                               "$(tc reload "{$SESSION}" | answer ok)" "True"
is "tick"                                 "$(tc tick "{$SESSION}" | answer ok)" "True"
is "plain calls from the router's shell still work" "$(tc status | answer table) $(tc reset '{"rule":"tablet"}' | answer ok)" "True True"
is "an argument no method declares is refused" "$(tc status '{"bogus":"1"}' 2>&1 | grep -c 'Invalid argument')" "1"

echo "== how periods and their allowances combine (schedule-test.uc)"
while read -r verdict name; do
	if [ "$verdict" = ok ]; then ok "$name"; else bad "$name" "$verdict" "ok"; fi
done < <(ucode -L "$SRC/root/usr/share/ucode/*.uc" ./schedule-test.uc 2>&1)

echo "== settings saved by 1.0.0 (one allowance per rule) are converted when the service starts"
M="$T/migrate"
mkdir -p "$M/cfg" "$M/save" "$M/bin"
cat > "$M/cfg/timectl" <<-'END'
	config domainlist 'video'
		list domain 'video.test'

	config domainlist 'study'
		list domain 'study.test'

	config rule 'tablet'
		list device '02:00:00:00:00:11'
		option default_mode 'black'
		option default_list 'video'
		option quota '120'

	config slot 'weekend'
		option rule 'tablet'
		option start '08:00'
		option stop '20:00'
		option mode 'black'
		option list 'video'

	config slot 'lesson'
		option rule 'tablet'
		option start '08:00'
		option stop '20:00'
		option mode 'white'
		option list 'study'

	config rule 'laptop'
		list device '192.168.77.22'
		option default_mode 'block'
		option quota '30'

	config slot 'free'
		option rule 'laptop'
		option start '08:00'
		option stop '20:00'
		option mode 'open'

	config rule 'phone'
		list device '02:00:00:00:00:33'
		option default_mode 'open'
		option quota '0'

	config others 'others'
		option enabled '0'
		option quota '45'
END
printf '#!/bin/sh\nexec %s -c %s -t %s "$@"\n' "$(command -v uci)" "$M/cfg" "$M/save" > "$M/bin/uci"
chmod +x "$M/bin/uci"
SH=sh; busybox ash -c true 2>/dev/null && SH="busybox ash"      # the router's shell where there is one
migrate() { (cd "$M" && PATH="$M/bin:$PATH" $SH "$SRC/root/usr/share/timectl/migrate.sh"); }
u() { "$M/bin/uci" -q get "timectl.$1" || echo "-"; }
migrate
is "rule: old option removed"             "$(u tablet.quota)" "-"
is "rule: moved to 'the rest of the time'" "$(u tablet.default_quota) $(u tablet.default_quota_scope)" "120 all"
is "its blacklist slot gets it too"       "$(u weekend.quota) $(u weekend.quota_scope)" "120 all"
is "its whitelist slot does not (never counted there)" "$(u lesson.quota)" "-"
is "offline by default: only the open slot gets it" "$(u laptop.default_quota) $(u free.quota) $(u free.quota_scope)" "- 30 all"
is "a rule without a limit stays without" "$(u phone.quota) $(u phone.default_quota)" "- -"
is "the rule for unbound devices as well" "$(u others.quota) $(u others.default_quota) $(u others.default_quota_scope)" "- 45 all"
before=$(md5sum < "$M/cfg/timectl")
migrate
is "running it again changes nothing"     "$(md5sum < "$M/cfg/timectl")" "$before"
is "the converted settings load without warnings" "$(ucode -L "$SRC/root/usr/share/ucode/*.uc" -e "import * as config from 'timectl.config'; let c = config.load('$M/cfg'); let r = c.rules[0]; print(length(c.warnings), ' ', r.rest.quota_sec, ' ', r.rest.scope, ' ', r.slots[0].quota_sec, ' ', r.slots[0].scope, ' ', r.slots[1].quota_sec);")" "0 7200 all 7200 all 0"
is "bad list entry reported"              "$(tc status | grep -c 'not a domain')" "1"

echo "== offline (Monday 12:00, outside every slot)"
is "tablet: web blocked"                  "$(http tablet http://study.test/)" "000"
is "tablet: raw IP blocked"               "$(http tablet http://198.51.100.30/)" "000"
is "tablet: router service blocked"       "$(http tablet http://192.168.77.1:8080/)" "000"
is "tablet: router answers ping"          "$(tablet ping -c1 -W1 192.168.77.1 | grep -c '1 received')" "1"
is "tablet: router DNS still answers"     "$(lookup tablet study.test 192.168.77.1)" "198.51.100.10"
is "tablet: outside DNS refused"          "$(lookup tablet study.test 8.8.8.8 | grep -c '198.51')" "0"
is "tablet: blocked request fails at once" "$(tablet curl -s -o /dev/null -m 4 -w '%{exitcode}' http://198.51.100.30/)" "7"
is "laptop (other rule) unaffected"       "$(http laptop http://video.test/)" "200"
is "guest (no rule) unaffected"           "$(http guest http://video.test/)" "200"
is "guest: router service reachable"      "$(http guest http://192.168.77.1:8080/)" "200"

echo "== whitelist slot (Monday 19:30)"
at "2026-12-28 19:30"
is "state chain"                          "$(state_of tablet)" "jump w_study"
is "listed site"                          "$(http tablet http://study.test/)" "200"
is "subdomain of listed site"             "$(http tablet http://cdn.study.test/)" "200"
is "unlisted site blocked"                "$(http tablet http://other.test/)" "000"
is "video site blocked"                   "$(http tablet http://video.test/)" "000"
is "unlisted raw IP blocked"              "$(http tablet http://198.51.100.30/)" "000"
is "router service blocked"               "$(http tablet http://192.168.77.1:8080/)" "000"
is "DNS sent to 8.8.8.8 is answered"      "$(lookup tablet redir1.other.test 8.8.8.8)" "198.51.100.30"
is "same over TCP"                        "$(ip netns exec tc-tablet dig +tcp +short +time=2 +tries=1 redir2.other.test @8.8.8.8 | head -1)" "198.51.100.30"
is "by the router's own dnsmasq"          "$(grep -c 'query\[A\] redir[12].other.test from 192.168.77.11' "$T/dnsmasq.log")" "2"
is "nothing is rationed in a whitelist slot" "$(field tablet quotas)" "[]"

echo "== slot ends (Monday 21:00)"
at "2026-12-28 20:59"
is "20:59 still whitelist"                "$(state_of tablet)" "jump w_study"
at "2026-12-28 21:00"
is "21:00 offline"                        "$(state_of tablet)" "goto mode_block"
is "listed site blocked after the slot"   "$(http tablet http://study.test/)" "000"

echo "== blacklist slot with 1 minute of use a day, offline after that (Saturday 15:00)"
at "2027-01-02 15:00"
is "state chain"                          "$(state_of tablet)" "jump b_video"
is "listed video site blocked"            "$(http tablet http://video.test/)" "000"
is "its subdomain blocked"                "$(http tablet http://www.video.test/)" "000"
is "listed IP blocked"                    "$(http tablet http://198.51.100.40/)" "000"
is "other site allowed"                   "$(http tablet http://other.test/)" "200"
is "router service allowed"               "$(http tablet http://192.168.77.1:8080/)" "200"
is "DNS-over-TLS port blocked"            "$(http tablet http://198.51.100.30:853/)" "000"
is "public resolver address blocked"      "$(http tablet http://8.8.8.8:443/)" "000"
is "public resolver name blocked"         "$(http tablet http://dns.google:443/)" "000"
is "DNS sent to 8.8.8.8 is answered by the router" "$(lookup tablet video.test 8.8.8.8)" "198.51.100.20"
is "laptop may use the public resolver"   "$(http laptop http://8.8.8.8:443/)" "200"
is "the slot's allowance is running"      "$(quota tablet all limit_min) $(quota tablet all spent)" "1 False"

echo "   idle for a while: nothing is counted"
tc tick >/dev/null; sleep 6; tc tick >/dev/null
is "idle time not counted"                "$(quota tablet all used_sec)" "0"

echo "   busy until the allowance is gone (takes a bit over a minute)"
use_up_allowance
is "allowance used up"                    "$(field tablet src)" "quota"
is "offline once used up"                 "$(state_of tablet)" "goto mode_block"
is "other site now blocked"               "$(http tablet http://other.test/)" "000"
is "status shows it as used up"           "$(quota tablet all spent)" "True"
is "usage written to disk"                "$([ "$(saved tablet all)" -ge 60 ] && echo yes)" "yes"

echo "== usage survives a daemon restart, and the clock going backwards"
tc_stop
# as 1.0.0 wrote the file: one number per rule, for all its use
python3 -c "
import json
p = '$T/state/state.json'
d = json.load(open(p))
d['used'] = { k: v['all'] for k, v in d['used'].items() }
json.dump(d, open(p, 'w'))"
date -d "2027-01-01 15:00" +%s > "$T/now"       # clock behind, as after a reboot without time sync
tc_start
at "2027-01-01 15:01"
is "clock behind: allowance not handed out again" "$(python3 -c "import json; print(json.load(open('$T/state/state.json'))['day'])")" "2027-01-02"
at "2027-01-02 15:30"
is "still used up after restart (usage file of 1.0.0 read)" "$(field tablet src)" "quota"

echo "== manual reset"
tc reset '{"rule":"tablet"}' >/dev/null
is "after reset: blacklist mode again"    "$(state_of tablet)" "jump b_video"

echo "== stopping the service keeps the time used so far"
for i in 1 2 3; do http tablet http://other.test/big >/dev/null; sleep 6; tc tick >/dev/null; done
part=$(quota tablet all used_sec)
is "some of the allowance is used"        "$([ "${part:-0}" -gt 0 ] && [ "$part" -lt 60 ] && echo yes || echo "no ($part)")" "yes"
tc_stop
is "saved when the service stops"         "$(saved tablet all)" "$part"
tc_start
at "2027-01-02 15:31"
is "and counted on after the start"       "$(quota tablet all used_sec)" "$part"

echo "== new day"
use_up_allowance
is "used up again"                        "$(field tablet src)" "quota"
at "2027-01-03 14:30"                            # Sunday
is "next day: allowance is back"          "$(state_of tablet)" "jump b_video"
is "next day: counter at zero"            "$(quota tablet all used_sec)" "0"

echo "== minutes without a limit type are reported, not silently dropped"
mkdir -p "$T/half"
cat > "$T/half/timectl" <<-'END'
	config domainlist 'video'
		list domain 'video.test'

	config rule 'tablet'
		list device '02:00:00:00:00:11'
		option default_mode 'black'
		option default_list 'video'

	config slot
		option rule 'tablet'
		option start '00:00'
		option stop '00:00'
		option mode 'black'
		option list 'video'
		option quota '120'
END
is "warning shown, period treated as unlimited" "$(ucode -L "$SRC/root/usr/share/ucode/*.uc" -e "import * as config from 'timectl.config'; let c = config.load('$T/half'); print(length(c.warnings), ' ', c.rules[0].slots[0].quota_sec, ' ', index(c.warnings[0], '没有选限时对象') >= 0);")" "1 0 true"

echo "== no video on weekdays, a limited time of it a day at the weekend (allowance on the blacklist)"
EXTRA="config rule 'pad'
	option name '平板'
	list device '02:00:00:00:00:33'
	option default_mode 'black'
	option default_list 'video'

config slot
	option rule 'pad'
	list day 'sat'
	list day 'sun'
	option start '00:00'
	option stop '00:00'
	option mode 'black'
	option list 'video'
	option quota_scope 'list'
	option quota '1'"
write_config
at "2027-01-04 12:00"                            # a Monday
tc reload >/dev/null
http guest http://other.test/ >/dev/null         # first contact, so the daemon knows the address
is "weekday: blacklist"                   "$(state_of pad)" "jump b_video"
is "weekday: video blocked"               "$(http guest http://video.test/)" "000"
is "weekday: other site allowed"          "$(http guest http://other.test/)" "200"
is "weekday: nothing is rationed"         "$(field pad quotas)" "[]"
at "2027-01-09 10:00"                            # Saturday
is "weekend: the list is not blocked for now" "$(state_of pad)" ""
is "weekend: status says open"            "$(field pad mode)" "open"
is "weekend: with the list on the clock"  "$(field pad watch)" "['视频']"
is "weekend: still held to the router's DNS" "$(guarded pad)" "1"
is "weekend: video site reachable"        "$(http guest http://video.test/)" "200"
is "weekend: listed address reachable"    "$(http guest http://198.51.100.40/)" "200"
is "weekend: public resolver still blocked" "$(http guest http://8.8.8.8:443/)" "000"

echo "   only time on the listed sites is counted"
tc tick >/dev/null
http guest http://other.test/big >/dev/null; sleep 6; tc tick >/dev/null
is "busy on another site: nothing counted" "$(quota pad list used_sec)" "0"
is "and shown as idle"                    "$(quota pad list active)" "False"
# the "in use" mark tells of the last tick, and the daemon's own minute tick
# may fall between ours and the look at the status: allow a second go
for try in 1 2; do
	http guest http://video.test/big >/dev/null; sleep 6; tc tick >/dev/null
	used=$(quota pad list used_sec)
	in_use=$(quota pad list active)
	[ "$in_use" = "True" ] && break
done
is "busy on a listed site: counted"       "$([ "${used:-0}" -ge 5 ] && echo counted || echo "no (${used:-nothing})")" "counted"
is "and shown as in use"                  "$in_use" "True"
http guest http://198.51.100.40/big >/dev/null; sleep 6; tc tick >/dev/null
is "a listed address without a name counts too" "$([ "$(quota pad list used_sec)" -gt "${used:-0}" ] && echo counted)" "counted"
is "all other use is not rationed"        "$(quota pad all used_sec)" ""

echo "   watching until the allowance is gone (about a minute)"
guest curl -s -o /dev/null --limit-rate 300k -m 150 -w '%{exitcode}' http://video.test/huge > "$T/video.out" 2>/dev/null &
VIDEO=$!
for i in $(seq 16); do
	sleep 6
	tc tick >/dev/null
	[ "$(field pad src)" = "quota" ] && break
done
is "allowance used up"                    "$(field pad src)" "quota"
is "from then on the list is blocked"     "$(state_of pad)" "jump b_video"
wait $VIDEO
is "the video being watched is cut off"   "$([ "$(cat "$T/video.out")" != 0 ] && echo aborted)" "aborted"
is "video site blocked"                   "$(http guest http://video.test/)" "000"
is "listed address blocked"               "$(http guest http://198.51.100.40/)" "000"
is "other sites still allowed"            "$(http guest http://other.test/)" "200"
is "status shows it as used up"           "$(quota pad list spent)" "True"
is "usage written to disk"                "$([ "$(saved pad list:video)" -ge 60 ] && echo yes)" "yes"
is "the tablet's own allowance is untouched" "$(saved tablet all)" "0"

echo "   reset by hand, and the next day"
tc reset '{"rule":"pad"}' >/dev/null
is "after a reset the list is reachable again" "$(http guest http://video.test/)" "200"
tc tick >/dev/null
http guest http://video.test/big >/dev/null; sleep 6; tc tick >/dev/null
is "some of the new allowance is used"    "$([ "$(quota pad list used_sec)" -gt 0 ] && echo yes)" "yes"
at "2027-01-10 09:00"                            # Sunday
is "Sunday: a fresh allowance"            "$(quota pad list used_sec) $(quota pad list spent)" "0 False"
is "Sunday: video reachable"              "$(http guest http://video.test/)" "200"
at "2027-01-11 00:00"                            # Monday
is "Monday 00:00: video blocked again"    "$(state_of pad)" "jump b_video"
is "and it is"                            "$(http guest http://video.test/)" "000"
EXTRA=""

echo "== overlapping slots: every active slot has to pass, so the blacklist wins over the whitelist"
EXTRA="config slot
	option rule 'tablet'
	list day 'wed'
	option start '20:00'
	option stop '22:00'
	option mode 'black'
	option list 'video'

config slot
	option rule 'tablet'
	list day 'wed'
	option start '20:30'
	option stop '20:40'
	option mode 'block'"
STUDY_DOMAINS="study.test|video.test"
write_config
at "2026-12-30 19:30"                            # a Wednesday
tc reload >/dev/null
is "whitelist only: site on the whitelist allowed" "$(http tablet http://video.test/)" "200"
at "2026-12-30 20:10"
is "whitelist and blacklist slot together" "$(state_of tablet)" "jump b_video jump w_study"
is "status says mixed"                    "$(field tablet mode)" "mixed"
is "site on both lists blocked"           "$(http tablet http://video.test/)" "000"
is "site on the whitelist only allowed"   "$(http tablet http://study.test/)" "200"
is "site on neither blocked"              "$(http tablet http://other.test/)" "000"
is "nothing rationed while a whitelist applies" "$(field tablet quotas)" "[]"
at "2026-12-30 20:35"
is "an offline slot on top beats both"    "$(state_of tablet)" "goto mode_block"
at "2026-12-30 21:10"
is "after the whitelist slot only the blacklist is left" "$(state_of tablet)" "jump b_video"
is "then other sites are allowed"         "$(http tablet http://other.test/)" "200"
is "and the listed one stays blocked"     "$(http tablet http://video.test/)" "000"
EXTRA=""
STUDY_DOMAINS="study.test"
write_config
tc reload >/dev/null

echo "== slot across midnight, open connection is cut (laptop, 22:00-06:00 offline)"
at "2026-12-28 21:59"
is "21:59 open"                           "$(http laptop http://other.test/)" "200"
laptop curl -s -o /dev/null --limit-rate 200k -m 30 -w '%{exitcode}' http://other.test/huge > "$T/long.out" 2>/dev/null &
LONG=$!
sleep 2
is "transfer running"                     "$(rt conntrack -L -s 192.168.77.22 2>/dev/null | grep -c 'ESTABLISHED.*dport=80 ')" "1"
at "2026-12-28 22:00"
is "22:00 offline"                        "$(state_of laptop)" "goto mode_block"
is "its connections are gone"             "$(rt conntrack -L -s 192.168.77.22 2>/dev/null | grep -c 'dport=80 ')" "0"
wait $LONG
is "transfer was aborted, not completed"  "$([ "$(cat "$T/long.out")" != 0 ] && echo aborted)" "aborted"
at "2026-12-29 05:59"
is "05:59 still offline"                  "$(http laptop http://other.test/)" "000"
at "2026-12-29 06:00"
is "06:00 open again"                     "$(http laptop http://other.test/)" "200"

echo "== device bound by IPv4: its MAC is learned so IPv6 follows the rule"
is "MAC learned"                          "$(rt nft list set inet timectl m_laptop | grep -c '02:00:00:00:00:22')" "1"
if [ "$HAVE_V6" = 1 ]; then
	at "2026-12-29 23:00"
	is "IPv6 of the IPv4-bound laptop blocked" "$(http laptop -6 'http://[2001:db8:100::30]/')" "000"
	is "IPv4 of the laptop blocked as well"    "$(http laptop http://198.51.100.30/)" "000"
	is "offline device still reaches the router over IPv6 (neighbour discovery, ping)" "$(laptop ping -6 -c1 -W2 fd77::1 | grep -c '1 received')" "1"
	at "2026-12-29 12:00"
	is "IPv6 of the laptop open again"         "$(http laptop -6 'http://[2001:db8:100::30]/')" "200"
	at "2026-12-28 19:30"
	is "IPv6: listed site allowed"            "$(http tablet -6 http://study.test/)" "200"
	is "IPv6: unlisted site blocked"          "$(http tablet -6 'http://[2001:db8:100::30]/')" "000"
	is "IPv6: listed address recorded"        "$(rt nft list set inet timectl l6_study | grep -c 2001:db8:100::10)" "1"
	is "IPv6: DNS sent to an outside resolver is answered by the router" "$(lookup tablet v6redir.other.test 2001:db8:100::30)" "198.51.100.30"
	at "2027-01-02 15:00"
	tc reset >/dev/null
	is "IPv6: blacklisted site blocked"       "$(http tablet -6 http://video.test/)" "000"
	is "IPv6: other site allowed"             "$(http tablet -6 http://other.test/)" "200"
	is "IPv6: public resolver address blocked" "$(rt nft get element inet timectl dns6 '{ 2001:4860:4860::8888 }' >/dev/null 2>&1 && echo listed)" "listed"
else
	echo "  skip  IPv6 traffic checks (this kernel has IPv6 disabled)"
fi

echo "== rule for devices without a rule of their own"
EXTRA="config rule 'parent'
	option name '家长手机'
	list device '02:00:00:00:00:33'
	option default_mode 'open'"
OTHERS_ENABLED=1
write_config
at "2026-12-28 12:00"
tc reload >/dev/null
is "exempt device (all-open rule) online"  "$(http guest http://video.test/)" "200"
lookup guest viaguest.other.test 8.8.8.8 >/dev/null
is "exempt device: its DNS is not redirected" "$(grep -c 'viaguest.other.test' "$T/dnsmasq.log")" "0"
ip netns add tc-new
add_client tc-new vnw 02:00:00:00:00:44 192.168.77.44 fd77::44 2>/dev/null   # a device nobody configured
is "unknown device offline"                "$(http new http://other.test/)" "000"
is "unknown device still gets DNS"         "$(lookup new study.test 192.168.77.1)" "198.51.100.10"
is "laptop keeps its own rule"             "$(http laptop http://other.test/)" "200"
OTHERS_ENABLED=0
write_config
tc reload >/dev/null
is "others rule off: unknown device online" "$(http new http://other.test/)" "200"
ip netns del tc-new

echo "== reload keeps what was learned; a removed table comes back"
at "2026-12-28 19:30"
http tablet http://study.test/ >/dev/null
BEFORE=$(wc -l < "$T/dnsmasq-init.log")
tc reload >/dev/null
is "whitelist addresses kept across reload" "$(rt nft list set inet timectl l4_study | grep -c 198.51.100.10)" "1"
is "listed site still works (name cached on the device)" "$(http tablet --resolve study.test:80:198.51.100.10 http://study.test/)" "200"
is "dnsmasq left alone on such a reload"   "$(wc -l < "$T/dnsmasq-init.log")" "$BEFORE"
STUDY_DOMAINS="study.test|other.test"
write_config
tc reload >/dev/null
is "changed list: dnsmasq restarted"       "$(tail -1 "$T/dnsmasq-init.log" | awk '{print $2}')" "restart"
is "changed list: new site allowed"        "$(http tablet http://other.test/)" "200"
rt nft delete table inet timectl
tc tick >/dev/null
is "table rebuilt after removal"           "$(state_of tablet)" "jump w_study"
is "and enforcing again"                   "$(http tablet http://video.test/)" "000"
is "listed site works after rebuild"       "$(http tablet http://study.test/)" "200"

echo "== another plugin lists the same domains in dnsmasq (as HomeProxy does)"
# dnsmasq feeds a name's addresses to the sets of ONE nftset line only. The
# other plugin's lines sit in a directory its own file pulls in.
has() { rt nft list set inet "$1" "$2" 2>/dev/null | grep -c "$3"; }
rt nft -f - <<-'EOF'
	table inet other {
		set s4 { type ipv4_addr; }
		set c4 { type ipv4_addr; }
		set t4 { type ipv4_addr; }
		set o4 { type ipv4_addr; }
		set m4 { type ipv4_addr; }
		set e4 { type ipv4_addr; }
	}
EOF
mkdir -p "$T/dnsmasq.d/dnsmasq-other.d"
cat > "$T/dnsmasq.d/dnsmasq-other.d/lists.conf" <<-'EOF'
	server=/study.test/203.0.113.254
	nftset=/study.test/4#inet#other#s4
	nftset=/cdn.study.test/4#inet#other#c4
	nftset=/google/4#inet#other#t4
	nftset=/other.test/4#inet#other#o4
EOF
echo "conf-dir=$T/dnsmasq.d/dnsmasq-other.d" > "$T/dnsmasq.d/dnsmasq-other.conf"
echo "nftset=/video.test/4#inet#other#m4" >> "$T/etc/dnsmasq.conf.main"     # like a "config ipset" section
tc tick >/dev/null
is "dnsmasq restarted for the merged lines" "$(tail -1 "$T/dnsmasq-init.log" | awk '{print $2}')" "restart"
rt nft flush set inet timectl l4_study; rt nft flush set inet timectl l4_video
for n in study.test cdn.study.test video.test other.test dns.google; do lookup tablet $n 192.168.77.1 >/dev/null; done
is "same domain: our set is filled"            "$(has timectl l4_study 198.51.100.10)" "1"
is "same domain: and so is the other plugin's" "$(has other s4 198.51.100.10)" "1"
is "their subdomain: their set"                "$(has other c4 198.51.100.11)" "1"
is "their subdomain: ours too (parent listed)" "$(has timectl l4_study 198.51.100.11)" "1"
is "their parent domain: their set is filled"  "$(has other t4 8.8.8.8)" "1"
is "same domain in the main config: ours"      "$(has timectl l4_video 198.51.100.20)" "1"
is "same domain in the main config: theirs"    "$(has other m4 198.51.100.20)" "1"
is "names we do not list stay theirs alone"    "$(has other o4 198.51.100.30)" "1"
is "no clash reported"                         "$(tc status | grep -c '另一份配置')" "0"

echo "   a file that dnsmasq reads before ours wins: say so"
echo "nftset=/video.test/4#inet#other#e4" > "$T/dnsmasq.d/0-early.conf"
tc tick >/dev/null
is "clash shown on the status page"        "$(tc status | grep -c 'video.test 在 dnsmasq 的另一份配置')" "1"

rm -rf "$T/dnsmasq.d/dnsmasq-other.d" "$T/dnsmasq.d/dnsmasq-other.conf" "$T/dnsmasq.d/0-early.conf"
echo "conf-dir=$T/dnsmasq.d" > "$T/etc/dnsmasq.conf.main"
tc tick >/dev/null
is "their lines gone: ours back to plain"  "$(grep -c 'inet#other' "$T/dnsmasq.d/00-timectl.conf")" "0"
is "clash warning gone"                    "$(tc status | grep -c '另一份配置')" "0"
rt nft delete table inet other

echo "== overlapping lists: a name gets the sets of every list it falls under"
EXTRA="$EXTRA

config domainlist 'extra'
	option name '另一个'
	list domain 'cdn.study.test'"
write_config
tc reload >/dev/null
lookup tablet cdn.study.test 192.168.77.1 >/dev/null
is "cdn.study.test recorded for list 'extra'" "$(rt nft list set inet timectl l4_extra | grep -c 198.51.100.11)" "1"
is "and for list 'study' (parent domain)"  "$(rt nft list set inet timectl l4_study | grep -c 198.51.100.11)" "1"

echo "== daily refresh of learned addresses (04:30)"
at "2026-12-29 04:29"
tc_stop; tc_start
lookup tablet study.test 192.168.77.1 >/dev/null
is "before 04:30: address present"         "$(rt nft list set inet timectl l4_study | grep -c 198.51.100.10)" "1"
at "2026-12-29 04:30"
is "at 04:30: list sets emptied"           "$(rt nft list set inet timectl l4_study | grep -c 198.51.100.10)" "0"
is "public resolver addresses kept"        "$(rt nft list set inet timectl dns4 | grep -c 8.8.8.8)" "1"
is "dnsmasq told to drop its cache"        "$(tail -1 "$T/dnsmasq-init.log" | awk '{print $2}')" "reload"
at "2026-12-29 19:30"
is "listed site resolves and works again"  "$(http tablet http://study.test/)" "200"

echo "== disabling removes everything"
sed -i "0,/option enabled '1'/ s//option enabled '0'/" "$T/uci/timectl"
tc reload >/dev/null
is "table gone"                            "$(rt nft list table inet timectl 2>/dev/null | wc -l)" "0"
is "dnsmasq snippet gone"                  "$(ls "$T/dnsmasq.d" | wc -l)" "0"
is "tablet online"                         "$(http tablet http://video.test/)" "200"

echo
echo "daemon log:"; sed 's/^/  /' "$T/daemon.log"
echo
echo "passed: $PASS   failed: $FAIL"
tb_down
[ "$FAIL" = 0 ]
