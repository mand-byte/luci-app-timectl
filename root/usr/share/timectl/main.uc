#!/usr/bin/ucode -S
// timectl daemon.
//
// Once a minute it works out, for every device rule, which mode applies right
// now (time slots and daily allowance), switches the rule's nft chain when the
// mode changed, cuts the connections that were open under the old mode, and
// counts the time used against the daily allowance.
'use strict';

import * as fs from 'fs';
import * as uloop from 'uloop';
import * as ubus from 'ubus';
import { cursor } from 'uci';
import * as config from 'timectl.config';
import * as sched from 'timectl.schedule';
import * as ruleset from 'timectl.ruleset';
import * as dns from 'timectl.dns';

// The environment overrides exist for the test suite only.
const UCI_DIR      = getenv('TIMECTL_UCI_DIR');
const RUN_DIR      = getenv('TIMECTL_RUN_DIR') ?? '/var/run/timectl';
const STATE_DIR    = getenv('TIMECTL_STATE_DIR') ?? '/etc/timectl';
const SHARE_DIR    = getenv('TIMECTL_SHARE_DIR') ?? '/usr/share/timectl';
const UBUS_SOCK    = getenv('TIMECTL_UBUS_SOCKET');
const DNSMASQ_INIT = getenv('TIMECTL_DNSMASQ_INIT') ?? '/etc/init.d/dnsmasq';
const DNSMASQ_ETC  = getenv('TIMECTL_DNSMASQ_ETC') ?? '/var/etc';
const FAKE_NOW     = getenv('TIMECTL_FAKE_NOW_FILE');

const STATE_FILE   = `${STATE_DIR}/state.json`;
const SIGS_FILE    = `${RUN_DIR}/lists.json`;
const SAVE_EVERY   = 300;    // seconds between writes of the usage file to flash
const MAINT_MINUTE = 270;    // 04:30, forget the addresses learned for the domain lists
const TICK_CAP     = 90;     // longest stretch one tick may add to the allowance

let bus = null;
let cfg = null;
let resolvers = { domains: [], ip4: [], ip6: [] };
let applied = {};            // rule -> { key, mode, meters } as loaded into nft
let info = {};               // rule -> what the status page shows
let usage = { day: null, used: {} };   // used: rule -> { class of traffic: seconds today }
let usage_dirty = false;
let usage_saved = 0;
let acct = {};               // rule -> its connections as of the last tick
let seen = {};               // rule -> addresses whose connections were already cut
let maint_day = null;
let tick_timer = null;
let health = {
	table: false,
	nftset: false,
	conntrack: false,
	offload: false,
	lan: [],
	errors: [],
	clashes: []
};

function log(msg) {
	warn(`timectl: ${msg}\n`);
}

function now_epoch() {
	if (FAKE_NOW) {
		let v = int(trim(fs.readfile(FAKE_NOW) ?? ''));

		if (v == v && v > 0)
			return v;
	}

	return time();
}

function run(cmd) {
	let p = fs.popen(`${cmd} 2>&1`, 'r');

	if (!p)
		return { code: -1, out: '' };

	let out = p.read('all') ?? '';
	let code = p.close();

	return { code, out };
}

function have_cmd(name) {
	for (let dir in split(getenv('PATH') ?? '/usr/sbin:/usr/bin:/sbin:/bin', ':'))
		if (fs.access(`${dir}/${name}`, 'x'))
			return true;

	return false;
}

function write_atomic(path, text) {
	let tmp = `${path}.tmp`;

	return fs.writefile(tmp, text) != null && fs.rename(tmp, path);
}

function read_json(path) {
	let text = fs.readfile(path);

	if (text == null)
		return null;

	try {
		return json(text);
	}
	catch (e) {
		return null;
	}
}

// --- nft helpers ---

function nft_apply(script) {
	let path = `${RUN_DIR}/apply.nft`;

	if (fs.writefile(path, script) == null)
		return { ok: false, out: `cannot write ${path}` };

	let res = run(`nft -f ${path}`);

	return { ok: res.code == 0, out: trim(res.out) };
}

function table_exists() {
	return run(`nft list chain inet ${ruleset.TABLE} pre`).code == 0;
}

function elem_value(e) {
	if (type(e) == 'string')
		return e;

	if (type(e) == 'object' && e.elem != null)
		return elem_value(e.elem.val);

	return null;
}

// Current elements of the named sets: { name: [ values ] }. Missing sets are skipped.
function read_sets(names) {
	let result = {};

	for (let name in names) {
		let res = run(`nft -j list set inet ${ruleset.TABLE} ${name}`);

		if (res.code != 0)
			continue;

		let doc = null;

		try {
			doc = json(res.out);
		}
		catch (e) {
			continue;
		}

		for (let obj in doc?.nftables) {
			if (obj?.set?.name != name)
				continue;

			let vals = [];

			for (let e in obj.set.elem) {
				let v = elem_value(e);

				if (v != null && match(v, /^[0-9A-Fa-f:.]+$/))
					push(vals, v);
			}

			result[name] = vals;
		}
	}

	return result;
}

// --- connections ---

function cut_connections(ip) {
	if (!health.conntrack || !match(ip, /^[0-9A-Fa-f:.]+$/))
		return;

	let fam = (index(ip, ':') >= 0) ? 'ipv6' : 'ipv4';

	run(`conntrack -D -f ${fam} -s ${ip}`);
	run(`conntrack -D -f ${fam} --reply-src ${ip}`);
}

function canon_ip(ip) {
	let bytes = iptoarr(ip);

	return bytes ? arrtoip(bytes) : ip;
}

// The connections a device has open: { conns: { key: { bytes, dst } }, counted }.
// dst is the address the device contacted, counted says whether the kernel
// keeps byte counts at all.
function read_connections(ips) {
	let conns = {};
	let counted = true;

	for (let ip in ips) {
		if (!match(ip, /^[0-9A-Fa-f:.]+$/))
			continue;

		let fam = (index(ip, ':') >= 0) ? 'ipv6' : 'ipv4';
		let p = fs.popen(`conntrack -L -f ${fam} -s ${ip} 2>/dev/null`, 'r');

		if (!p)
			continue;

		for (let line = p.read('line'); length(line); line = p.read('line')) {
			let tokens = split(trim(line), /[ \t]+/);
			let key = [ tokens[0] ];
			let bytes = 0, has_bytes = false, in_key = false, key_done = false;
			let dst = null;

			for (let tok in tokens) {
				if (substr(tok, 0, 6) == 'bytes=') {
					bytes += +substr(tok, 6);
					has_bytes = true;
				}

				if (key_done)
					continue;

				if (in_key && dst == null && substr(tok, 0, 4) == 'dst=')
					dst = canon_ip(substr(tok, 4));

				if (substr(tok, 0, 4) == 'src=') {
					if (in_key)
						key_done = true;
					else
						in_key = true;
				}
				else if (in_key && (substr(tok, 0, 8) == 'packets=' || substr(tok, 0, 1) == '[')) {
					key_done = true;
				}

				if (in_key && !key_done)
					push(key, tok);
			}

			if (!in_key)
				continue;

			if (!has_bytes)
				counted = false;

			conns[join(' ', key)] = { bytes, dst };
		}

		p.close();
	}

	return { conns, counted };
}

// --- usage (daily allowance) ---

function load_usage() {
	let st = read_json(STATE_FILE);

	if (type(st) == 'object' && type(st.day) == 'string' && type(st.used) == 'object') {
		usage = { day: st.day, used: {} };

		// up to 1.0.0 a rule had a single counter, for all use
		for (let sid, v in st.used)
			usage.used[sid] = (type(v) == 'object') ? v : { all: +v };
	}

	usage_saved = clock(true)[0];
}

function save_usage(force) {
	let mono = clock(true)[0];

	if (!usage_dirty || (!force && mono - usage_saved < SAVE_EVERY))
		return;

	fs.mkdir(STATE_DIR);

	if (write_atomic(STATE_FILE, sprintf('%J\n', { day: usage.day, used: usage.used }))) {
		usage_dirty = false;
		usage_saved = mono;
	}
}

function roll_day(now) {
	let key = sched.day_key(now, cfg.reset_min);

	if (usage.day == null) {
		usage.day = key;
		usage_dirty = true;
	}
	else if (key > usage.day) {
		// a new day: everybody gets the full allowance again
		usage = { day: key, used: {} };
		acct = {};
		usage_dirty = true;
		save_usage(true);
	}

	// key < usage.day: the clock is behind (router just booted, no time sync
	// yet). Keep what was counted instead of handing out a fresh allowance.
}

// --- configuration ---

function managed_rules() {
	return filter(cfg?.rules ?? [], (r) => !config.is_trivial(r));
}

function lan_devices() {
	let devs = [];

	for (let ifname in cfg.interfaces) {
		let st = bus?.call(`network.interface.${ifname}`, 'status');
		let dev = st?.l3_device ?? st?.device;

		if (!dev) {
			let c = UCI_DIR ? cursor(UCI_DIR) : cursor();

			c.load('network');
			dev = c.get('network', ifname, 'device') ?? c.get('network', ifname, 'ifname');
			c.unload('network');
		}

		if (type(dev) == 'string' && length(dev) <= 15 && match(dev, /^[A-Za-z0-9_.@-]+$/) && index(devs, dev) < 0)
			push(devs, dev);
	}

	return devs;
}

function list_signature(list) {
	return join(' ', sort(slice(list.domains)));
}

function rule_addresses(rule, sets) {
	let ips = [];

	for (let name in ruleset.addr_sets(rule.sid))
		for (let ip in (sets[name] ?? []))
			push(ips, ip);

	return ips;
}

function static_hosts(rule) {
	return map(filter(rule.nets, (n) => n.bits == (n.family == 4 ? 32 : 128)), (n) => n.text);
}

function remove_everything() {
	run(`nft delete table inet ${ruleset.TABLE}`);

	if (dns.remove(dns.instances(UCI_DIR, DNSMASQ_ETC)))
		run(`${DNSMASQ_INIT} restart`);

	health.table = false;
	applied = {};
	info = {};
}

// Writes the dnsmasq snippet; true when it changed and dnsmasq needs a restart.
// The snippet also depends on what other plugins put into the conf-dir, so
// this runs on every tick, not only when our own settings change.
function write_dnsmasq_conf() {
	let insts = dns.instances(UCI_DIR, DNSMASQ_ETC);

	if (!health.nftset) {
		health.clashes = [];

		return dns.remove(insts);
	}

	let res = dns.sync(insts, cfg, resolvers.domains);

	health.clashes = res.clashes;

	return res.changed;
}

function sync_dnsmasq(fresh_sets) {
	health.nftset = dns.has_nftset();

	if (write_dnsmasq_conf()) {
		// new nftset lines only take effect after a restart, which also empties
		// the DNS cache so every listed name is looked up (and recorded) again
		run(`${DNSMASQ_INIT} restart`);
	}
	else if (fresh_sets && health.nftset) {
		// sets were emptied: make dnsmasq forget its cache, it only records
		// addresses when it asks upstream
		run(`${DNSMASQ_INIT} reload`);
	}
}

function evaluate(rule, lt) {
	return sched.effective(rule, lt.wday, lt.hour * 60 + lt.min, usage.used[rule.sid]);
}

function describe(rule, st, lt) {
	let nx = sched.next_change(rule, lt.wday, lt.hour * 60 + lt.min);
	let prev = info[rule.sid] ?? {};

	let names = (sids) => map(sids, (sid) => cfg.lists[sid]?.name ?? sid);

	info[rule.sid] = {
		sid: rule.sid,
		name: rule.name,
		others: rule.others,
		mode: st.mode,
		whites: names(st.whites),
		blacks: names(st.blacks),
		watch: names(st.watch),
		src: st.src,
		meters: st.meters,
		spent: st.spent,
		next: nx,
		addrs: prev.addrs ?? [],
		live: prev.live ?? {}
	};
}

// Build the whole table from the configuration and load it in one transaction.
function full_apply() {
	let now = now_epoch();
	let lt = localtime(now);

	health.errors = [];
	health.conntrack = have_cmd('conntrack');
	health.lan = lan_devices();

	let c = UCI_DIR ? cursor(UCI_DIR) : cursor();

	c.load('firewall');
	health.offload = false;
	c.foreach('firewall', 'defaults', (sec) => {
		if (sec.flow_offloading == '1')
			health.offload = true;
	});
	c.unload('firewall');

	if (!length(health.lan)) {
		push(health.errors, `找不到受管网络 (${join(', ', cfg.interfaces)}) 对应的网络设备，管控没有生效`);
		remove_everything();

		return false;
	}

	if (fs.readfile('/proc/sys/net/netfilter/nf_conntrack_acct') == '0\n')
		fs.writefile('/proc/sys/net/netfilter/nf_conntrack_acct', '1\n');

	roll_day(now);

	let rules = managed_rules();
	let states = {};

	for (let rule in rules)
		states[rule.sid] = evaluate(rule, lt);

	// Keep what the running table has learned where it is still valid.
	let sigs = { '.resolvers': join(' ', resolvers.ip4) + ' ' + join(' ', resolvers.ip6) + ' ' + join(' ', resolvers.domains) };
	let old_sigs = read_json(SIGS_FILE) ?? {};
	let carry = {};
	let fresh = false;
	let want = [];

	for (let sid, list in cfg.lists) {
		sigs[sid] = list_signature(list);

		if (old_sigs[sid] == sigs[sid])
			push(want, ...ruleset.list_sets(sid));
		else if (length(list.domains))
			fresh = true;
	}

	if (old_sigs['.resolvers'] == sigs['.resolvers'])
		push(want, 'dns4', 'dns6');
	else
		fresh = true;

	for (let rule in rules) {
		push(want, ...ruleset.addr_sets(rule.sid));

		if (length(rule.nets))
			push(want, `m_${rule.sid}`);
	}

	if (table_exists())
		carry = read_sets(want);
	else
		fresh = true;

	for (let name in want)
		if (match(name, /^(l[46]_|dns[46]$)/) && carry[name] == null)
			fresh = true;

	let res = nft_apply(ruleset.render(cfg, {
		lan_devs: health.lan,
		states,
		carry,
		dns4: resolvers.ip4,
		dns6: resolvers.ip6
	}));

	if (!res.ok) {
		push(health.errors, `防火墙规则加载失败: ${res.out}`);
		log(`nft failed: ${res.out}`);
		health.table = table_exists();

		return false;
	}

	health.table = true;
	write_atomic(SIGS_FILE, sprintf('%J\n', sigs));
	sync_dnsmasq(fresh);

	// Cut connections of rules that are now in a different, restricting mode.
	let old_applied = applied;
	let old_info = info;

	applied = {};
	info = {};

	for (let rule in rules) {
		let st = states[rule.sid];
		let prev = old_applied[rule.sid];
		let ips = rule_addresses(rule, carry);

		applied[rule.sid] = { key: st.key, mode: st.mode, meters: st.meters };
		info[rule.sid] = old_info[rule.sid];
		describe(rule, st, lt);
		info[rule.sid].addrs = ips;

		if (prev && prev.key == st.key)
			continue;

		seen[rule.sid] = {};
		delete acct[rule.sid];

		if (!ruleset.restricting(st))
			continue;

		for (let ip in uniq([ ...ips, ...static_hosts(rule) ])) {
			cut_connections(ip);
			seen[rule.sid][ip] = true;
		}
	}

	for (let sid in keys(seen))
		if (!applied[sid])
			delete seen[sid];

	for (let sid in keys(acct))
		if (!applied[sid])
			delete acct[sid];

	return true;
}

function reload() {
	cfg = config.load(UCI_DIR);
	resolvers = dns.load_resolvers(`${SHARE_DIR}/resolvers.list`);

	if (!cfg.enabled) {
		remove_everything();

		return true;
	}

	return full_apply();
}

// --- the minute tick ---

// Tells which connections belong to a class of traffic (see schedule.demand):
// "all" is every connection, "list:<sid>" those to an address on that list.
function class_matcher(cls, sets) {
	if (cls == 'all')
		return (dst) => true;

	let list = cfg.lists[substr(cls, 5)];

	if (!list)
		return (dst) => false;

	let exact = {};

	for (let name in ruleset.list_sets(list.sid))
		for (let ip in (sets[name] ?? []))
			exact[canon_ip(ip)] = true;

	let nets = map([ ...list.nets4, ...list.nets6 ], (n) => config.parse_net(n));

	return (dst) => {
		if (dst == null)
			return false;

		if (exact[dst])
			return true;

		let bytes = length(nets) ? iptoarr(dst) : null;

		if (!bytes)
			return false;

		for (let net in nets)
			if (config.net_contains(net, bytes))
				return true;

		return false;
	};
}

// Counts the time since the last tick against the allowances that were being
// metered (applied[...].meters). A stretch counts for a class when the
// device's connections of that class moved enough data in it; the byte counts
// come from conntrack, so they include traffic on the flow-offload fast path.
function account(rule, ips, mono, sets) {
	let meters = applied[rule.sid]?.meters ?? {};
	let prev = acct[rule.sid];

	if (!length(meters)) {
		delete acct[rule.sid];

		return;
	}

	let cur = health.conntrack ? read_connections(ips) : { conns: {}, counted: false };

	acct[rule.sid] = { conns: cur.conns, mono };

	if (!prev)
		return;   // first look after counting started: nothing to compare with yet

	let elapsed = min(mono - prev.mono, TICK_CAP);

	if (elapsed <= 0)
		return;

	usage.used[rule.sid] ??= {};

	let used = usage.used[rule.sid];
	let live = {};

	for (let cls in keys(meters)) {
		let in_class = class_matcher(cls, sets);
		let delta = 0, open_conns = 0;

		for (let key, conn in cur.conns) {
			if (!in_class(conn.dst))
				continue;

			let before = prev.conns[key]?.bytes;

			open_conns++;
			delta += (before != null && conn.bytes >= before) ? conn.bytes - before : conn.bytes;
		}

		let active;

		if (!health.conntrack)
			// nothing to measure with: count all the time the allowance is in force
			active = true;
		else if (!cur.counted)
			// no byte counts to go by: count the time the device may be using it
			active = (cls == 'all') || open_conns > 0;
		else if (cfg.active_bytes <= 0)
			active = delta > 0;
		else
			active = delta >= cfg.active_bytes * elapsed / 60;

		if (active) {
			used[cls] = (used[cls] ?? 0) + elapsed;
			usage_dirty = true;
		}

		live[cls] = { active, bytes: delta };
	}

	if (info[rule.sid])
		info[rule.sid].live = live;
}

function maintenance(lt) {
	let today = sprintf('%04d-%02d-%02d', lt.year, lt.mon, lt.mday);

	if (maint_day == null)
		maint_day = (lt.hour * 60 + lt.min >= MAINT_MINUTE) ? today : '';

	if (maint_day == today || lt.hour * 60 + lt.min < MAINT_MINUTE)
		return;

	maint_day = today;

	// Addresses behind a name change over time. Start the lists afresh once a
	// day so stale addresses do not pile up, and make dnsmasq look everything
	// up again.
	let script = '';

	for (let sid in keys(cfg.lists))
		for (let name in ruleset.list_sets(sid))
			script += `flush set inet ${ruleset.TABLE} ${name}\n`;

	script += `flush set inet ${ruleset.TABLE} dns4\nflush set inet ${ruleset.TABLE} dns6\n`;

	if (length(resolvers.ip4))
		script += `add element inet ${ruleset.TABLE} dns4 { ${join(', ', resolvers.ip4)} }\n`;

	if (length(resolvers.ip6))
		script += `add element inet ${ruleset.TABLE} dns6 { ${join(', ', resolvers.ip6)} }\n`;

	if (nft_apply(script).ok && health.nftset)
		run(`${DNSMASQ_INIT} reload`);
}

function tick() {
	if (!cfg?.enabled)
		return;

	let now = now_epoch();
	let mono = clock(true)[0];
	let lt = localtime(now);

	if (!health.table || !table_exists()) {
		// somebody removed our table (or it never loaded): put it back
		if (!full_apply())
			return;
	}

	roll_day(now);

	let rules = managed_rules();
	let want = [];

	for (let rule in rules) {
		push(want, ...ruleset.addr_sets(rule.sid));

		// the addresses of lists whose use is being counted
		for (let cls in keys(applied[rule.sid]?.meters ?? {}))
			if (substr(cls, 0, 5) == 'list:')
				for (let name in ruleset.list_sets(substr(cls, 5)))
					if (index(want, name) < 0)
						push(want, name);
	}

	let sets = read_sets(want);

	// 1. count the minute that just passed, under the state that was in force
	for (let rule in rules)
		account(rule, rule_addresses(rule, sets), mono, sets);

	// 2. switch rules whose mode changes now
	let script = '';
	let changed = [];
	let states = {};

	for (let rule in rules) {
		let st = evaluate(rule, lt);
		let cur = applied[rule.sid];

		states[rule.sid] = st;

		if (!cur || cur.key != st.key) {
			script += ruleset.state_cmds(rule.sid, st);
			push(changed, rule.sid);

			if (st.src == 'quota')
				usage_saved = -SAVE_EVERY;   // allowance used up: write it down now
		}
	}

	if (length(script)) {
		let res = nft_apply(script);

		if (!res.ok) {
			log(`nft failed: ${res.out}`);
			health.table = false;   // rebuilt from scratch on the next tick

			return;
		}
	}

	// 3. cut connections: all of them where the mode changed, and those of
	//    addresses that show up for the first time under a restricting mode
	for (let rule in rules) {
		let st = states[rule.sid];
		let ips = rule_addresses(rule, sets);

		applied[rule.sid] = { key: st.key, mode: st.mode, meters: st.meters };
		describe(rule, st, lt);
		info[rule.sid].addrs = ips;

		if (index(changed, rule.sid) >= 0) {
			seen[rule.sid] = {};
			delete acct[rule.sid];
			info[rule.sid].live = {};

			if (ruleset.restricting(st))
				ips = uniq([ ...ips, ...static_hosts(rule) ]);
		}

		if (!ruleset.restricting(st))
			continue;

		seen[rule.sid] ??= {};

		for (let ip in ips) {
			if (seen[rule.sid][ip])
				continue;

			cut_connections(ip);
			seen[rule.sid][ip] = true;
		}
	}

	// 4. housekeeping
	if (!health.nftset)
		sync_dnsmasq(false);
	else if (write_dnsmasq_conf())
		run(`${DNSMASQ_INIT} restart`);

	maintenance(lt);
	save_usage(false);
}

function safe(what, fn) {
	try {
		return fn();
	}
	catch (e) {
		log(`${what} failed: ${e.message}\n${e.stacktrace?.[0]?.context ?? ''}`);
		push(health.errors, `${what}: ${e.message}`);

		return null;
	}
}

function schedule_tick() {
	// shortly after the next full minute, so slots switch on time
	let delay = (60 - (time() % 60)) * 1000 + 300;

	if (tick_timer)
		tick_timer.set(delay);
	else
		tick_timer = uloop.timer(delay, () => {
			safe('tick', tick);
			schedule_tick();
		});
}

// --- ubus ---

// The allowances that shape a rule's state right now, for the status page:
// those that have run out and those being counted.
function quota_rows(sid, i) {
	let rows = [];
	let used = usage.used[sid] ?? {};
	let spent = i?.spent ?? {};
	let meters = i?.meters ?? {};

	function row(cls, limit, is_spent) {
		let lsid = (substr(cls, 0, 5) == 'list:') ? substr(cls, 5) : null;
		let live = i?.live?.[cls];

		push(rows, {
			what: lsid ? 'list' : 'all',
			list: lsid ? (cfg.lists[lsid]?.name ?? lsid) : null,
			limit_min: limit / 60,
			used_sec: used[cls] ?? 0,
			spent: is_spent,
			active: !is_spent && (live?.active ?? false),
			bytes: is_spent ? 0 : (live?.bytes ?? 0)
		});
	}

	for (let cls in sort(keys(spent)))
		row(cls, spent[cls], true);

	for (let cls in sort(keys(meters)))
		if (spent[cls] == null)
			row(cls, meters[cls], false);

	return rows;
}

function status() {
	let now = now_epoch();
	let lt = localtime(now);
	let rules = [];

	for (let rule in (cfg?.rules ?? [])) {
		let i = info[rule.sid];

		if (config.is_trivial(rule)) {
			push(rules, {
				sid: rule.sid,
				name: rule.name,
				others: rule.others,
				mode: 'open',
				src: 'exempt',
				devices: [ ...rule.macs, ...map(rule.nets, (n) => n.text) ]
			});

			continue;
		}

		push(rules, {
			sid: rule.sid,
			name: rule.name,
			others: rule.others,
			mode: i?.mode,
			whites: i?.whites ?? [],
			blacks: i?.blacks ?? [],
			watch: i?.watch ?? [],
			src: i?.src,
			next: i?.next,
			addrs: i?.addrs ?? [],
			quotas: quota_rows(rule.sid, i),
			devices: [ ...rule.macs, ...map(rule.nets, (n) => n.text) ]
		});
	}

	return {
		enabled: cfg?.enabled ?? false,
		now,
		time: sprintf('%04d-%02d-%02d %02d:%02d', lt.year, lt.mon, lt.mday, lt.hour, lt.min),
		wday: lt.wday,
		day: usage.day,
		reset_min: cfg?.reset_min ?? 0,
		table: health.table,
		nftset: health.nftset,
		conntrack: health.conntrack,
		offload: health.offload,
		lan: health.lan,
		errors: health.errors,
		warnings: [
			...(cfg?.warnings ?? []),
			...map(health.clashes ?? [], (d) => `域名 ${d} 在 dnsmasq 的另一份配置里也有名单，而且那份先被读取，这里对它的名单不会生效`)
		],
		rules
	};
}

function reset_usage(sid) {
	if (sid) {
		delete usage.used[sid];
		delete acct[sid];
	}
	else {
		usage.used = {};
		acct = {};
	}

	usage_dirty = true;
	save_usage(true);
	safe('tick', tick);
}

function main() {
	fs.mkdir(RUN_DIR);
	uloop.init();

	bus = UBUS_SOCK ? ubus.connect(UBUS_SOCK) : ubus.connect();

	if (!bus)
		log(`ubus not available: ${ubus.error()}`);

	load_usage();
	safe('reload', reload);
	safe('tick', tick);

	// LuCI reaches these methods through the web server's ubus endpoint, which
	// adds the login session to the arguments of every call it passes on. ucode
	// refuses a call that carries an argument the method does not declare, so
	// every method declares that one.
	const session = { ubus_rpc_session: '' };

	bus?.publish('timectl', {
		status: {
			args: { ...session },
			call: function(req) {
				return status();
			}
		},
		reload: {
			args: { ...session },
			call: function(req) {
				let ok = safe('reload', reload);

				safe('tick', tick);

				return { ok: !!ok, errors: health.errors };
			}
		},
		tick: {
			args: { ...session },
			call: function(req) {
				safe('tick', tick);

				return { ok: true };
			}
		},
		reset: {
			args: { rule: '', ...session },
			call: function(req) {
				reset_usage(req.args?.rule);

				return { ok: true };
			}
		}
	});

	schedule_tick();

	let quit = () => {
		save_usage(true);
		uloop.end();
	};

	uloop.signal('SIGTERM', quit);
	uloop.signal('SIGINT', quit);
	uloop.run();
}

main();
