// Checks how a rule's periods and their daily allowances combine into the
// state of one minute (schedule.effective) and into nft rules.
// Prints one "ok <name>" or "FAIL <name> ..." line per check.
// usage: ucode -L '<source tree>/root/usr/share/ucode/*.uc' schedule-test.uc

import * as sched from 'timectl.schedule';
import * as ruleset from 'timectl.ruleset';

let failed = 0;

function is(name, got, want) {
	if (sprintf('%J', got) == sprintf('%J', want)) {
		printf("ok %s\n", name);
	}
	else {
		failed++;
		printf("FAIL %s: got %J, want %J\n", name, got, want);
	}
}

function period(mode, list, minutes, scope) {
	return { mode, list, quota_sec: (minutes ?? 0) * 60, scope: minutes ? scope : null };
}

function slot(days, start, stop, p) {
	return { days: sched.parse_days(days), start, stop, ...p };
}

function chain(st) {
	return join('; ', ruleset.state_rules(st));
}

const GUARD = 'meta l4proto { tcp, udp } th dport 53 accept; jump no_bypass';

// video blocked on weekdays, two hours of it a day at the weekend
let pad = {
	rest: period('black', 'video'),
	slots: [ slot('sat sun', 0, 0, period('black', 'video', 120, 'list')) ]
};
let st;

st = sched.effective(pad, 1, 600, {});
is('weekday: blacklist', st.key, 'black b:video');
is('weekday: nothing rationed', [ st.meters, st.spent ], [ {}, {} ]);
is('weekday: source', st.src, 'default');

st = sched.effective(pad, 6, 600, {});
is('weekend: list reachable, on the clock', st.key, 'open m:video');
is('weekend: the list is metered', st.meters, { 'list:video': 7200 });
is('weekend: devices held to the router\'s DNS, nothing blocked', chain(st), GUARD);
is('weekend: counts as restricting (connections of new addresses are reset)', ruleset.restricting(st), true);

st = sched.effective(pad, 6, 600, { 'list:video': 7199 });
is('one second left: still reachable', st.key, 'open m:video');

st = sched.effective(pad, 6, 600, { 'list:video': 7200 });
is('used up: the list is blocked', st.key, 'black b:video');
is('used up: source', st.src, 'quota');
is('used up: reported as spent, no longer metered', [ st.meters, st.spent ], [ {}, { 'list:video': 7200 } ]);
is('used up: blacklist rules', chain(st), GUARD + '; jump b_video');

st = sched.effective(pad, 6, 600, { all: 99999, 'list:other': 99999 });
is('time used on something else does not count', st.key, 'open m:video');

is('next change on a Monday: Saturday 00:00', sched.next_change(pad, 1, 600), { dayoff: 5, minute: 0 });

// the allowance on all use, as it was up to 1.0.0: offline once used up
let old = {
	rest: period('open', null, 60, 'all'),
	slots: [
		slot('', 1140, 1260, period('white', 'study')),
		slot('sat sun', 840, 1080, period('black', 'video', 60, 'all'))
	]
};

st = sched.effective(old, 1, 600, { all: 1800 });
is('total: open and metered', [ st.key, st.meters ], [ 'open', { all: 3600 } ]);
is('total: an open, unguarded state has no rules', chain(st), '');
is('total: not restricting', ruleset.restricting(st), false);

st = sched.effective(old, 1, 600, { all: 3600 });
is('total used up: offline', [ st.key, st.src, st.spent ], [ 'block', 'quota', { all: 3600 } ]);

st = sched.effective(old, 1, 1200, { all: 3600 });
is('whitelist slot: not affected by a used-up total', [ st.key, st.src ], [ 'white w:study', 'slot' ]);
is('whitelist slot: not metered', st.meters, {});

st = sched.effective(old, 6, 900, { all: 600 });
is('periods rationing the same thing share the counter', [ st.key, st.meters ], [ 'black b:video', { all: 3600 } ]);

st = sched.effective(old, 6, 900, { all: 3600 });
is('and run out together', st.key, 'block');

// a whitelist slot overlapping a slot with a total: study time is exempt,
// it is neither counted nor cut off when the total has run out
let study = {
	rest: period('block'),
	slots: [
		slot('', 0, 0, period('black', 'video', 60, 'all')),
		slot('', 1140, 1260, period('white', 'study'))
	]
};

st = sched.effective(study, 1, 1200, { all: 600 });
is('whitelist over a slot with a total: not metered', [ st.key, st.meters ], [ 'mixed w:study b:video', {} ]);

st = sched.effective(study, 1, 1200, { all: 3600 });
is('whitelist over a used-up total: study goes on', [ st.key, st.src, st.spent ], [ 'mixed w:study b:video', 'slot', {} ]);

st = sched.effective(study, 1, 600, { all: 3600 });
is('outside the whitelist slot the used-up total cuts off', [ st.key, st.src ], [ 'block', 'quota' ]);

// both kinds at once: four hours online, of which two on the listed sites
let both = {
	rest: period('block'),
	slots: [
		slot('', 0, 0, period('open', null, 240, 'all')),
		slot('', 0, 0, period('black', 'video', 120, 'list'))
	]
};

st = sched.effective(both, 3, 600, {});
is('both: metered side by side', [ st.key, st.meters ], [ 'open m:video', { all: 14400, 'list:video': 7200 } ]);

st = sched.effective(both, 3, 600, { all: 9000, 'list:video': 7200 });
is('both: list used up, total goes on', [ st.key, st.meters, st.spent ],
	[ 'black b:video', { all: 14400 }, { 'list:video': 7200 } ]);

st = sched.effective(both, 3, 600, { all: 14400, 'list:video': 600 });
is('both: total used up: offline, list no longer metered', [ st.key, st.meters ], [ 'block', {} ]);

// two slots rationing the same list with different limits: the smaller one decides
let two = {
	rest: period('black', 'video'),
	slots: [
		slot('', 0, 0, period('black', 'video', 120, 'list')),
		slot('', 600, 720, period('black', 'video', 30, 'list'))
	]
};

st = sched.effective(two, 2, 660, { 'list:video': 1800 });
is('two limits on one list: the smaller is reached first', [ st.key, st.spent ], [ 'black b:video', { 'list:video': 1800 } ]);

st = sched.effective(two, 2, 800, { 'list:video': 1800 });
is('outside the stricter slot the larger limit applies', [ st.key, st.meters ], [ 'open m:video', { 'list:video': 7200 } ]);

// a list that one active slot blocks outright is blocked, whatever another slot allows
let strict = {
	rest: period('open'),
	slots: [
		slot('', 0, 0, period('black', 'video', 120, 'list')),
		slot('', 600, 720, period('black', 'video'))
	]
};

st = sched.effective(strict, 2, 660, {});
is('a plain blacklist slot on top wins', [ st.key, st.meters ], [ 'black b:video', {} ]);

// a whitelist slot on top of a metered list: the whitelist decides, the list is not metered
let mixed = {
	rest: period('open'),
	slots: [
		slot('', 0, 0, period('black', 'video', 120, 'list')),
		slot('', 600, 720, period('white', 'study'))
	]
};

st = sched.effective(mixed, 2, 660, {});
is('whitelist on top of a metered list', [ st.mode, length(st.whites) ], [ 'white', 1 ]);

exit(failed ? 1 : 0);
