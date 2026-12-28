#!/bin/sh
# Converts settings saved by an older version. The service runs this each time
# it starts, so it also catches an old backup restored onto a newer package.
#
# Up to 1.0.0 a rule had one daily allowance for all its use ("option quota",
# in minutes). Since 1.1.0 an allowance belongs to a period: a time slot, or
# the rule's "rest of the time". Hand the old allowance to every period of the
# rule in which it used to count (modes "black" and "open"). Periods that
# ration the same thing share one counter per day, so the rule keeps doing
# what it did.

CFG=timectl

sections() {
	uci -q -X show "$CFG" | sed -n "s/^$CFG\.\([^.=]*\)=$1\$/\1/p"
}

counted() {
	[ "$1" = black ] || [ "$1" = open ]
}

changed=0

for rule in $(sections rule) $(sections others); do
	quota=$(uci -q get "$CFG.$rule.quota") || continue

	uci -q delete "$CFG.$rule.quota"
	changed=1

	[ "$quota" -gt 0 ] 2>/dev/null || continue

	mode=$(uci -q get "$CFG.$rule.default_mode")
	[ -n "$mode" ] || [ "$(uci -q get "$CFG.$rule")" != others ] || mode=open

	if counted "$mode" && ! uci -q get "$CFG.$rule.default_quota" >/dev/null; then
		uci -q set "$CFG.$rule.default_quota=$quota"
		uci -q set "$CFG.$rule.default_quota_scope=all"
	fi

	for slot in $(sections slot); do
		[ "$(uci -q get "$CFG.$slot.rule")" = "$rule" ] || continue
		counted "$(uci -q get "$CFG.$slot.mode")" || continue
		uci -q get "$CFG.$slot.quota" >/dev/null && continue

		uci -q set "$CFG.$slot.quota=$quota"
		uci -q set "$CFG.$slot.quota_scope=all"
	done
done

[ "$changed" = 0 ] || uci -q commit "$CFG"

exit 0
