// timectl - schedule and daily allowance evaluation (pure functions, no I/O)
'use strict';

export const MODES = [ 'block', 'white', 'black', 'open' ];

const DAY_INDEX = { mon: 1, tue: 2, wed: 3, thu: 4, fri: 5, sat: 6, sun: 7 };

// "HH:MM" -> minutes since midnight, null if invalid. "24:00" only with allow24.
export function parse_hhmm(str, allow24) {
	let m = match(trim(str ?? ''), /^([0-9][0-9]?):([0-9][0-9])$/);

	if (!m)
		return null;

	let h = +m[1], mi = +m[2];

	if (mi > 59)
		return null;

	if (h == 24 && mi == 0 && allow24)
		return 1440;

	if (h > 23)
		return null;

	return h * 60 + mi;
};

export function format_hhmm(minutes) {
	return sprintf('%02d:%02d', minutes / 60, minutes % 60);
};

// list of day names (mon..sun) or numbers (1..7, 1 = Monday) -> { 1: true, ... }
// An empty list means every day.
export function parse_days(list) {
	let days = {};
	let n = 0;

	for (let d in (type(list) == 'array' ? list : split(trim(list ?? ''), /[ ,]+/))) {
		d = lc(trim(d));

		let i = DAY_INDEX[d] ?? ((match(d, /^[1-7]$/)) ? +d : null);

		if (i) {
			days[i] = true;
			n++;
		}
	}

	if (!n)
		for (let i = 1; i <= 7; i++)
			days[i] = true;

	return days;
};

// Is the slot active at weekday `wday` (1 = Monday .. 7 = Sunday) and minute of day?
// A slot whose stop is not after its start runs past midnight and belongs to the
// day it starts on. Equal start and stop means the whole day.
export function slot_active(slot, wday, minute) {
	let s = slot.start, e = slot.stop;

	if (s == e)
		return !!slot.days[wday];

	if (s < e)
		return !!slot.days[wday] && minute >= s && minute < e;

	if (minute >= s)
		return !!slot.days[wday];

	if (minute < e)
		return !!slot.days[wday == 1 ? 7 : wday - 1];

	return false;
};

// A period is one time slot, or a rule's "rest of the time":
//   { mode, list, quota_sec, scope }
// quota_sec is its daily allowance (0: none) and scope says what is rationed:
//   'all'   all use of the internet in this period. Once the allowance is used
//           up the device is offline.
//   'list'  (blacklist periods) the sites on the list. They stay reachable, and
//           the time spent on them is counted, until the allowance is used up;
//           after that they are blocked like any blacklist entry.
//
// What the period demands right now, given how much has been used today
// (used: { class: seconds }): { mode, list } plus
//   limit  its allowance in seconds
//   meter  the class of traffic to count against it ("all" or "list:<sid>")
//   spent  that class, once the allowance has run out
// mode 'watch' stands for "reachable, but counted".
// exempt: a whitelist applies at the moment. Such time is neither counted
// against an allowance for all use nor cut off by it: study time is free.
export function demand(period, used, exempt) {
	let d = { mode: period.mode, list: period.list };

	if (!(period.quota_sec > 0))
		return d;

	let by_list = (period.scope == 'list');

	if (!by_list && exempt)
		return d;

	let cls = by_list ? `list:${period.list}` : 'all';

	d.limit = period.quota_sec;

	if ((used?.[cls] ?? 0) >= period.quota_sec) {
		d.spent = cls;

		if (!by_list)
			d.mode = 'block';
	}
	else {
		d.meter = cls;

		if (by_list)
			d.mode = 'watch';
	}

	return d;
};

// Several demands at once (overlapping slots) are combined so that every one
// of them has to be satisfied: offline beats everything, a destination must be
// on every active whitelist and on no active blacklist. So a site that is on a
// whitelist and on a blacklist at the same time is blocked.
//
// Result: { mode, whites, blacks, watch, key }
//   mode   block | white | black | mixed (white and black together) | open
//   watch  lists that are reachable for now and counted (never also in blacks)
//   key    canonical text of the state, to tell whether anything changed
export function combine(demands) {
	let block = false, whites = {}, blacks = {}, watch = {};

	for (let d in demands) {
		switch (d.mode) {
		case 'block':
			block = true;
			break;

		case 'white':
			whites[d.list] = true;
			break;

		case 'black':
			blacks[d.list] = true;
			break;

		case 'watch':
			watch[d.list] = true;
			break;
		}
	}

	let st = {
		mode: 'open',
		whites: sort(keys(whites)),
		blacks: sort(keys(blacks)),
		watch: sort(filter(keys(watch), (l) => !blacks[l]))
	};

	if (block) {
		st.mode = 'block';
		st.whites = [];
		st.blacks = [];
		st.watch = [];
	}
	else if (length(st.whites) && length(st.blacks)) {
		st.mode = 'mixed';
	}
	else if (length(st.whites)) {
		st.mode = 'white';
	}
	else if (length(st.blacks)) {
		st.mode = 'black';
	}

	st.key = st.mode;

	if (length(st.whites))
		st.key += ' w:' + join(',', st.whites);

	if (length(st.blacks))
		st.key += ' b:' + join(',', st.blacks);

	if (length(st.watch))
		st.key += ' m:' + join(',', st.watch);

	return st;
};

// The modes in which an allowance for all use is counted (and, once used up,
// takes the device offline).
export function counted_mode(mode) {
	return mode == 'black' || mode == 'open';
};

// The state of a rule at weekday `wday`, minute of day, with `used` seconds
// spent today per class: all slots active right now combined, or the rule's
// "rest of the time" when none is. On top of combine()'s result:
//   src     slot | default | quota (an allowance that ran out shapes the state)
//   meters  { class: seconds } what is being counted now and against which
//           allowance (the smallest when several periods ration the same thing)
//   spent   { class: seconds } allowances that have run out
export function effective(rule, wday, minute, used) {
	let active = filter(rule.slots, (sl) => slot_active(sl, wday, minute));
	let periods = length(active) ? active : [ rule.rest ];
	let exempt = !counted_mode(combine(periods).mode);
	let demands = map(periods, (p) => demand(p, used, exempt));
	let st = combine(demands);

	st.src = length(active) ? 'slot' : 'default';
	st.meters = {};
	st.spent = {};

	for (let d in demands) {
		if (d.spent) {
			st.spent[d.spent] = min(st.spent[d.spent] ?? d.limit, d.limit);
			st.src = 'quota';
		}

		if (!d.meter)
			continue;

		// nothing to count where the traffic cannot flow
		if (d.meter == 'all' ? !counted_mode(st.mode) : index(st.watch, d.list) < 0)
			continue;

		st.meters[d.meter] = min(st.meters[d.meter] ?? d.limit, d.limit);
	}

	return st;
};

// Next time the schedule alone changes (allowances left aside), looking a week
// ahead. Returns { dayoff, minute } or null when the schedule never changes.
export function next_change(rule, wday, minute) {
	let cur = effective(rule, wday, minute, null);
	let points = {};

	for (let sl in rule.slots) {
		points[sl.start % 1440] = true;
		points[sl.stop % 1440] = true;
	}

	let mins = sort(map(keys(points), (k) => +k));

	for (let dayoff = 0; dayoff <= 7; dayoff++) {
		let wd = ((wday - 1 + dayoff) % 7) + 1;

		for (let t in mins) {
			if (dayoff == 0 && t <= minute)
				continue;

			if (effective(rule, wd, t, null).key != cur.key)
				return { dayoff, minute: t };
		}
	}

	return null;
};

// The "allowance day" an instant belongs to, as YYYY-MM-DD in router local time.
// The day starts at reset_min minutes after midnight.
export function day_key(epoch, reset_min) {
	let lt = localtime(epoch - (reset_min ?? 0) * 60);

	return sprintf('%04d-%02d-%02d', lt.year, lt.mon, lt.mday);
};
