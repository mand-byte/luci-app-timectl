// timectl - schedule and quota evaluation (pure functions, no I/O)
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

// Several demands at once (overlapping slots) are combined so that every one
// of them has to be satisfied: offline beats everything, a destination must be
// on every active whitelist and on no active blacklist. So a site that is on a
// whitelist and on a blacklist at the same time is blocked.
//
// Result: { mode, whites, blacks, key }
//   mode   block | white | black | mixed (white and black together) | open
//   key    canonical text of the state, to tell whether anything changed
export function combine(demands) {
	let block = false, whites = {}, blacks = {};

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
		}
	}

	let st = { mode: 'open', whites: sort(keys(whites)), blacks: sort(keys(blacks)) };

	if (block) {
		st.mode = 'block';
		st.whites = [];
		st.blacks = [];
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

	return st;
};

// What the time slots alone say: all slots active right now combined, or the
// rule's default when none is.
export function scheduled(rule, wday, minute) {
	let active = filter(rule.slots, (sl) => slot_active(sl, wday, minute));
	let st;

	if (length(active)) {
		st = combine(active);
		st.src = 'slot';
	}
	else {
		st = combine([ { mode: rule.default_mode, list: rule.default_list } ]);
		st.src = 'default';
	}

	return st;
};

// The daily allowance is only used up while no whitelist applies: study time
// does not eat into it.
export function counted_mode(mode) {
	return mode == 'black' || mode == 'open';
};

// Schedule and daily allowance combined: both must pass.
export function effective(rule, wday, minute, used_sec) {
	let st = scheduled(rule, wday, minute);

	st.counted = (rule.quota_sec > 0 && counted_mode(st.mode));

	if (st.counted && (used_sec ?? 0) >= rule.quota_sec) {
		st = combine([ { mode: 'block' } ]);
		st.src = 'quota';
		st.counted = false;
	}

	return st;
};

// Next time the schedule alone changes, looking a week ahead.
// Returns { dayoff, minute } or null when the schedule never changes.
export function next_change(rule, wday, minute) {
	let cur = scheduled(rule, wday, minute);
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

			if (scheduled(rule, wd, t).key != cur.key)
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
