// timectl - read /etc/config/timectl and turn it into a checked, normalised structure.
// Everything that later ends up in an nft script or a dnsmasq config line is
// validated here, so no other module has to distrust the values.
'use strict';

import { cursor } from 'uci';
import { parse_hhmm, parse_days, MODES } from 'timectl.schedule';

const SID_MAX = 16;

function to_array(v) {
	if (v == null)
		return [];

	return (type(v) == 'array') ? v : [ v ];
}

function valid_sid(sid) {
	return type(sid) == 'string' && length(sid) <= SID_MAX && match(sid, /^[A-Za-z0-9_]+$/) != null;
}

// "AA-BB-CC-DD-EE-FF" or "aa:bb:cc:dd:ee:ff" -> "aa:bb:cc:dd:ee:ff", else null
export function norm_mac(s) {
	s = lc(trim(s ?? ''));
	s = replace(s, /-/g, ':');

	if (!match(s, /^[0-9a-f][0-9a-f](:[0-9a-f][0-9a-f]){5}$/))
		return null;

	return s;
};

// "addr" or "addr/bits" -> { family: 4|6, bytes: [...], bits, text } with host bits
// cleared, else null
export function parse_net(s) {
	s = trim(s ?? '');

	let m = match(s, /^([0-9A-Fa-f:.]+)(\/([0-9]+))?$/);

	if (!m)
		return null;

	let bytes = iptoarr(m[1]);

	if (!bytes)
		return null;

	let family = (length(bytes) == 4) ? 4 : 6;
	let maxbits = (family == 4) ? 32 : 128;
	let bits = (m[3] != null) ? +m[3] : maxbits;

	if (bits > maxbits)
		return null;

	// IPv4-mapped and similar notations make iptoarr() return 16 bytes for
	// something that had dots in it; keep things simple and refuse those.
	if (family == 6 && index(m[1], '.') >= 0)
		return null;

	for (let i = 0; i < length(bytes); i++) {
		let keep = bits - i * 8;

		if (keep <= 0)
			bytes[i] = 0;
		else if (keep < 8)
			bytes[i] &= (0xff << (8 - keep)) & 0xff;
	}

	let text = arrtoip(bytes);

	if (bits < maxbits)
		text += '/' + bits;

	return { family, bytes, bits, text };
};

function net_last(net) {
	let last = [];

	for (let i = 0; i < length(net.bytes); i++) {
		let keep = net.bits - i * 8;

		if (keep <= 0)
			push(last, 0xff);
		else if (keep < 8)
			push(last, net.bytes[i] | (0xff >> keep));
		else
			push(last, net.bytes[i]);
	}

	return last;
}

function bytes_cmp(a, b) {
	for (let i = 0; i < length(a); i++)
		if (a[i] != b[i])
			return a[i] - b[i];

	return 0;
}

export function nets_overlap(a, b) {
	if (a.family != b.family)
		return false;

	return !(bytes_cmp(net_last(a), b.bytes) < 0 || bytes_cmp(net_last(b), a.bytes) < 0);
};

// Is the address (as iptoarr() gives it) inside the network?
export function net_contains(net, bytes) {
	if (length(bytes) != length(net.bytes))
		return false;

	return bytes_cmp(net.bytes, bytes) <= 0 && bytes_cmp(bytes, net_last(net)) <= 0;
};

// Accepts what people paste: "https://www.Example.com/path", "*.example.com",
// ".example.com", "example.com:443". Returns the bare lower-case name or null.
export function norm_domain(s) {
	s = lc(trim(s ?? ''));
	s = replace(s, /^[a-z][a-z0-9+.-]*:\/\//, '');
	s = replace(s, /[\/?#].*$/, '');
	s = replace(s, /:[0-9]+$/, '');
	s = replace(s, /^\*\./, '');
	s = replace(s, /^\.+/, '');
	s = replace(s, /\.+$/, '');

	if (length(s) < 1 || length(s) > 253)
		return null;

	if (!match(s, /^[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?)*$/))
		return null;

	return s;
};

function parse_mode(sec, mode_opt, list_opt, lists, what, warnings) {
	let mode = sec[mode_opt];
	let list = sec[list_opt];

	if (index(MODES, mode) < 0) {
		push(warnings, `${what}: 模式 "${mode ?? ''}" 无效，按断网处理`);

		return { mode: 'block', list: null };
	}

	if (mode == 'white' || mode == 'black') {
		if (!list || !lists[list]) {
			if (mode == 'white') {
				push(warnings, `${what}: 白名单模式没有选域名列表，按断网处理`);

				return { mode: 'block', list: null };
			}

			push(warnings, `${what}: 黑名单模式没有选域名列表，按全放行处理`);

			return { mode: 'open', list: null };
		}

		return { mode, list };
	}

	return { mode, list: null };
}

// The daily allowance of a period (see schedule.demand): { quota_sec, scope }.
// m is the period's mode as parse_mode() returned it. A period has an
// allowance only when it names what is rationed (the scope option).
function parse_quota(sec, quota_opt, scope_opt, m, what, warnings) {
	let none = { quota_sec: 0, scope: null };
	let scope = sec[scope_opt];

	if (scope == null || scope == '') {
		// the settings page removes the minutes together with the type
		if (int(sec[quota_opt] ?? 0) > 0)
			push(warnings, `${what}: 填了每日限时的分钟数 (${sec[quota_opt]})，但没有选限时对象，现在按不限时处理。到设置页把这里的每日限时重新选一次`);

		return none;
	}

	if (scope == 'list') {
		if (m.mode != 'black') {
			push(warnings, `${what}: 只有“拦黑名单”才能给名单里的网站限时，这里的限时已忽略`);

			return none;
		}
	}
	else if (scope == 'all') {
		if (m.mode != 'black' && m.mode != 'open') {
			push(warnings, `${what}: “只通白名单”和“断网”不计时，这里的限时已忽略`);

			return none;
		}
	}
	else {
		push(warnings, `${what}: 限时对象 "${scope}" 无效，这里的限时已忽略`);

		return none;
	}

	let quota = int(sec[quota_opt] ?? 0);

	if (quota != quota || quota <= 0 || quota > 1440) {
		push(warnings, `${what}: 每日限时的分钟数 "${sec[quota_opt] ?? ''}" 无效（应为 1 到 1440），这里的限时已忽略`);

		return none;
	}

	return { quota_sec: quota * 60, scope };
}

function parse_rule(sec, others, lists, warnings) {
	let sid = sec['.name'];
	let label = sec.name ?? (others ? '未绑定的设备' : sid);
	let what = `规则 "${label}"`;
	let dm = parse_mode({ m: sec.default_mode ?? (others ? 'open' : 'block'), l: sec.default_list },
	                    'm', 'l', lists, `${what} 的其余时间`, warnings);
	let dq = parse_quota(sec, 'default_quota', 'default_quota_scope', dm, `${what} 的其余时间`, warnings);

	// up to 1.0.0 a rule had one allowance for all its periods; the service
	// converts it when it starts (migrate.sh), which a mere reload does not
	if (int(sec.quota ?? 0) > 0)
		push(warnings, `${what}: 旧版的“每日时长”(${sec.quota} 分钟) 还没有转换成新的每日限时，现在没有生效。重启 timectl 服务后会自动转换`);

	let rule = {
		sid,
		name: label,
		others,
		macs: [],
		nets: [],
		rest: { mode: dm.mode, list: dm.list, quota_sec: dq.quota_sec, scope: dq.scope },
		slots: []
	};

	if (others)
		return rule;

	for (let dev in to_array(sec.device)) {
		let mac = norm_mac(dev);

		if (mac) {
			push(rule.macs, mac);
			continue;
		}

		let net = parse_net(dev);

		if (net) {
			push(rule.nets, net);
			continue;
		}

		push(warnings, `${what}: 设备 "${dev}" 不是有效的 MAC 或 IP 地址，已忽略`);
	}

	return rule;
}

// A rule that never restricts anything: its devices are simply left alone.
export function is_trivial(rule) {
	return length(rule.slots) == 0 && rule.rest.mode == 'open' && rule.rest.quota_sec == 0;
};

export function load(confdir) {
	let c = confdir ? cursor(confdir) : cursor();
	let warnings = [];

	c.load('timectl');

	let g = c.get_all('timectl', 'globals') ?? {};
	let active_kb = int(g.active_kb ?? 200);

	if (active_kb != active_kb || active_kb < 0)
		active_kb = 200;

	let cfg = {
		enabled: (g.enabled == '1'),
		interfaces: filter(to_array(g.interface ?? 'lan'), (n) => match(n, /^[A-Za-z0-9_.-]+$/) != null),
		reset_min: parse_hhmm(g.reset_time ?? '00:00') ?? 0,
		active_bytes: active_kb * 1024,
		lists: {},
		rules: [],
		warnings
	};

	if (!length(cfg.interfaces))
		cfg.interfaces = [ 'lan' ];

	// domain lists
	c.foreach('timectl', 'domainlist', (sec) => {
		let sid = sec['.name'];
		let label = sec.name ?? sid;

		if (!valid_sid(sid)) {
			push(warnings, `域名列表 "${label}": 配置节名 "${sid}" 不可用（只能是 ${SID_MAX} 个以内的字母、数字或下划线），已忽略`);

			return;
		}

		let list = { sid, name: label, domains: [], nets4: [], nets6: [] };
		let seen = {};

		for (let entry in to_array(sec.domain)) {
			let net = parse_net(entry);

			if (net) {
				if (!seen[net.text])
					push(net.family == 4 ? list.nets4 : list.nets6, net.text);

				seen[net.text] = true;
				continue;
			}

			let d = norm_domain(entry);

			if (!d) {
				push(warnings, `域名列表 "${label}": "${entry}" 不是有效的域名或 IP，已忽略`);
				continue;
			}

			if (!seen[d])
				push(list.domains, d);

			seen[d] = true;
		}

		cfg.lists[sid] = list;
	});

	// device rules
	let by_sid = {};
	let used_mac = {};
	let used_nets = [];

	c.foreach('timectl', 'rule', (sec) => {
		let sid = sec['.name'];

		if (sec.enabled == '0')
			return;

		if (!valid_sid(sid) || sid == 'others') {
			push(warnings, `规则 "${sec.name ?? sid}": 配置节名 "${sid}" 不可用（只能是 ${SID_MAX} 个以内的字母、数字或下划线），已忽略`);

			return;
		}

		let rule = parse_rule(sec, false, cfg.lists, warnings);

		rule.macs = filter(rule.macs, (mac) => {
			if (used_mac[mac]) {
				push(warnings, `规则 "${rule.name}": 设备 ${mac} 已绑定在规则 "${used_mac[mac]}"，这里的已忽略`);

				return false;
			}

			used_mac[mac] = rule.name;

			return true;
		});

		rule.nets = filter(rule.nets, (net) => {
			for (let u in used_nets) {
				if (nets_overlap(u.net, net)) {
					push(warnings, `规则 "${rule.name}": 地址 ${net.text} 和规则 "${u.name}" 的 ${u.net.text} 重叠，这里的已忽略`);

					return false;
				}
			}

			push(used_nets, { net, name: rule.name });

			return true;
		});

		if (!length(rule.macs) && !length(rule.nets)) {
			push(warnings, `规则 "${rule.name}": 没有绑定任何设备，已忽略`);

			return;
		}

		by_sid[sid] = rule;
		push(cfg.rules, rule);
	});

	// rule for every device that no other rule is bound to
	let others = c.get_all('timectl', 'others');

	if (others && others['.type'] == 'others' && others.enabled == '1') {
		let rule = parse_rule(others, true, cfg.lists, warnings);

		by_sid.others = rule;
		push(cfg.rules, rule);
	}

	// time slots, in config order
	c.foreach('timectl', 'slot', (sec) => {
		let rule = by_sid[sec.rule ?? ''];

		if (sec.enabled == '0' || !rule)
			return;

		let what = `规则 "${rule.name}" 的时间段 ${sec.start ?? '?'}-${sec.stop ?? '?'}`;
		let start = parse_hhmm(sec.start);
		let stop = parse_hhmm(sec.stop, true);

		if (start == null || stop == null) {
			push(warnings, `${what}: 时间格式不对（应为 HH:MM），已忽略`);

			return;
		}

		let m = parse_mode(sec, 'mode', 'list', cfg.lists, what, warnings);
		let q = parse_quota(sec, 'quota', 'quota_scope', m, what, warnings);

		push(rule.slots, {
			days: parse_days(sec.day),
			start,
			stop,
			mode: m.mode,
			list: m.list,
			quota_sec: q.quota_sec,
			scope: q.scope
		});
	});

	c.unload('timectl');

	return cfg;
};
