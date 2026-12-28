'use strict';
'require view';
'require form';
'require uci';
'require rpc';
'require tools.widgets as widgets';

const callHostHints = rpc.declare({
	object: 'luci-rpc',
	method: 'getHostHints',
	expect: { '': {} }
});

const MODES = [
	[ 'block', '断网' ],
	[ 'white', '只通白名单' ],
	[ 'black', '拦黑名单' ],
	[ 'open',  '全放行' ]
];

const DAYS = [
	[ 'mon', '周一' ], [ 'tue', '周二' ], [ 'wed', '周三' ], [ 'thu', '周四' ],
	[ 'fri', '周五' ], [ 'sat', '周六' ], [ 'sun', '周日' ]
];

const RE_MAC  = /^[0-9a-fA-F]{2}([:-][0-9a-fA-F]{2}){5}$/;
const RE_IP4  = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(\/(\d{1,2}))?$/;
const RE_IP6  = /^[0-9a-fA-F:]*:[0-9a-fA-F:]*(\/(\d{1,3}))?$/;
const RE_TIME = /^([01]?\d|2[0-3]):[0-5]\d$/;
// kept out of the validator: LuCI's build-time minifier misreads a pattern
// with quotes in it when it follows "return"
const RE_LIST_ENTRY = /^[^\s'"\\]+$/;

function isIP4(v) {
	const m = v.match(RE_IP4);

	return m != null && m.slice(1, 5).every((n) => +n <= 255) && (m[6] == null || +m[6] <= 32);
}

function isIP6(v) {
	const m = v.match(RE_IP6);

	return m != null && v.indexOf(':::') < 0 && (m[2] == null || +m[2] <= 128);
}

function labelOf(table, key) {
	for (const row of table)
		if (row[0] == key)
			return row[1];

	return key;
}

// Sections get a generated name instead of an anonymous one: time slots refer
// to their rule by this name, and anonymous names change when a section is edited.
function newId(prefix) {
	let id = '';

	while (id.length < 8)
		id += Math.floor(Math.random() * 16).toString(16);

	return prefix + id;
}

const NamedGrid = form.GridSection.extend({
	handleAdd: function(ev) {
		return this.super('handleAdd', [ ev, newId(this.idprefix) ]);
	}
});

// A drop-down whose choices are other sections of this config; filled anew each
// time it is drawn so sections added a moment ago show up without saving first.
const SectionSelect = form.ListValue.extend({
	__name__: 'CBI.TimectlSectionSelect',

	refill: function() {
		this.keylist = [];
		this.vallist = [];
		this.fill(this);
	},

	renderWidget: function(section_id, option_index, cfgvalue) {
		this.refill();

		return this.super('renderWidget', [ section_id, option_index, cfgvalue ]);
	},

	textvalue: function(section_id) {
		const v = this.cfgvalue(section_id);

		if (v == null || v == '')
			return null;

		this.refill();

		const i = this.keylist.indexOf(v);

		return (i >= 0) ? '%h'.format(this.vallist[i]) : '%h（已删除）'.format(v);
	}
});

function fillLists(o) {
	uci.sections('timectl', 'domainlist').forEach(function(s) {
		o.value(s['.name'], s.name || s['.name']);
	});
}

function fillRules(o) {
	uci.sections('timectl', 'rule').forEach(function(s) {
		o.value(s['.name'], s.name || s['.name']);
	});

	o.value('others', '未绑定的设备');
}

function addModeOptions(s, modeOpt, listOpt, modeTitle, modeDescr, defMode) {
	let o;

	o = s.option(form.ListValue, modeOpt, modeTitle, modeDescr);
	MODES.forEach((m) => o.value(m[0], m[1]));
	o.default = defMode;
	o.rmempty = false;
	o.textvalue = function(section_id) {
		return labelOf(MODES, this.cfgvalue(section_id) ?? this.default);
	};

	o = s.option(SectionSelect, listOpt, '域名列表',
		'白名单模式只能访问这个列表里的网站，黑名单模式访问不了这个列表里的网站。');
	o.fill = fillLists;
	o.depends(modeOpt, 'white');
	o.depends(modeOpt, 'black');
	o.rmempty = false;
	o.validate = function(section_id, value) {
		return (value != null && value != '') ? true : '请先在“域名列表”页建一个列表';
	};

	return o;
}

// The daily allowance of a period: what is rationed, and how many minutes.
const LIMITS = [
	[ 'all',  '上网总时长' ],
	[ 'list', '黑名单里的网站' ]
];

function addLimitOptions(s, modeOpt, scopeOpt, quotaOpt) {
	let o;

	o = s.option(form.ListValue, scopeOpt, '每日限时',
		'“上网总时长”：这段时间里每天累计上网满限定的分钟数后断网。“黑名单里的网站”：只算访问黑名单里的网站的时间，这些网站每天可以用限定的分钟数，用完后只拦它们，其他网站不受影响。“只通白名单”和“断网”不限时。');
	o.value('', '不限时');
	LIMITS.forEach((l) => o.value(l[0], l[1]));
	o.default = '';
	o.depends(modeOpt, 'black');
	o.depends(modeOpt, 'open');
	o.validate = function(section_id, value) {
		if (value == 'list' && this.section.formvalue(section_id, modeOpt) != 'black')
			return '只有“拦黑名单”才能给黑名单里的网站限时';

		return true;
	};
	o.textvalue = function(section_id) {
		const scope = this.cfgvalue(section_id);
		const minutes = +(uci.get('timectl', section_id, quotaOpt) ?? 0);

		if (!scope || !(minutes > 0))
			return '不限时';

		return '%s %d 分钟'.format(scope == 'list' ? '黑名单' : '上网', minutes);
	};

	o = s.option(form.Value, quotaOpt, '每日限时（分钟）',
		'有流量才计时，待机不算。每天到“每日限时清零时间”重新计。');
	o.datatype = 'range(1,1440)';
	o.placeholder = '120';
	o.rmempty = false;
	o.modalonly = true;
	o.depends(scopeOpt, 'all');
	o.depends(scopeOpt, 'list');

	return o;
}

return view.extend({
	load: function() {
		return Promise.all([
			L.resolveDefault(callHostHints(), {}),
			uci.load('timectl')
		]);
	},

	render: function(data) {
		const hosts = data[0] ?? {};
		let m, s, o;

		m = new form.Map('timectl', '上网管控',
			'按设备管控上网：每条规则绑定一台或几台设备，再给它划时间段，每个时间段选一种模式。时间段以外按规则里的“其余时间”处理。');
		m.tabbed = true;

		/* ---------- 基本设置 ---------- */

		s = m.section(form.NamedSection, 'globals', 'globals', '基本设置');
		s.addremove = false;

		o = s.option(form.Flag, 'enabled', '启用',
			'关闭后所有规则都不生效，路由器上不留任何管控。');
		o.rmempty = false;

		o = s.option(widgets.NetworkSelect, 'interface', '受管网络',
			'只管从这些网络进来的设备，一般就是 lan。');
		o.multiple = true;
		o.nocreate = true;
		o.default = 'lan';
		o.rmempty = false;

		o = s.option(form.Value, 'reset_time', '每日限时清零时间',
			'每天到这个时间，已用的限时重新从 0 开始。');
		o.default = '00:00';
		o.placeholder = '00:00';
		o.rmempty = false;
		o.validate = function(section_id, value) {
			return RE_TIME.test(value) ? true : '格式是 HH:MM，比如 00:00';
		};

		o = s.option(form.Value, 'active_kb', '活跃判定（KB/分钟）',
			'一分钟内流量达到这个数才算“在用”，才计入每日限时；待机时的零星后台流量不计。填 0 表示只要有流量就计。');
		o.datatype = 'uinteger';
		o.default = '200';
		o.placeholder = '200';

		/* ---------- 设备规则 ---------- */

		s = m.section(NamedGrid, 'rule', '设备规则',
			'一条规则管一台或几台设备。先建规则，再到“时间段”页给它划时间。一条没有时间段、其余时间为“全放行”、不限时的规则等于白名单设备：完全不管它。');
		s.idprefix = 'r';
		s.addremove = true;
		s.anonymous = true;
		s.nodescriptions = true;
		s.addbtntitle = '添加规则';
		s.modaltitle = function(section_id) {
			return '设备规则：' + (uci.get('timectl', section_id, 'name') || '新规则');
		};
		s.handleRemove = function(section_id, ev) {
			// its time slots go with it
			uci.sections('timectl', 'slot').forEach(function(slot) {
				if (slot.rule == section_id)
					uci.remove('timectl', slot['.name']);
			});

			return form.GridSection.prototype.handleRemove.call(this, section_id, ev);
		};

		o = s.option(form.Flag, 'enabled', '启用');
		o.default = '1';
		o.rmempty = false;
		o.editable = true;

		o = s.option(form.Value, 'name', '名称');
		o.rmempty = false;
		o.placeholder = '比如：学习平板';

		o = s.option(form.DynamicList, 'device', '设备',
			'MAC 地址或 IP 地址，可以填多个。优先用 MAC：这样 IPv4 和 IPv6 都管得住，设备换了 IP 也不受影响。按 IPv4 绑定时，插件会记住这个 IP 对应的 MAC，让它的 IPv6 流量也受同一条规则管。');
		o.rmempty = false;
		o.placeholder = 'MAC 或 IP';
		o.validate = function(section_id, value) {
			if (value == null || value == '')
				return true;

			return (RE_MAC.test(value) || isIP4(value) || isIP6(value))
				? true : '请填 MAC 地址（aa:bb:cc:dd:ee:ff）或 IP 地址';
		};
		Object.keys(hosts).sort().forEach(function(mac) {
			const h = hosts[mac] ?? {};
			const hint = h.name || L.toArray(h.ipaddrs || h.ipv4)[0] || L.toArray(h.ip6addrs || h.ipv6)[0];

			o.value(mac.toLowerCase(), hint ? '%s (%s)'.format(mac.toLowerCase(), hint) : mac.toLowerCase());
		});

		addModeOptions(s, 'default_mode', 'default_list', '其余时间',
			'不在任何时间段里时用哪种模式。', 'block');
		addLimitOptions(s, 'default_mode', 'default_quota_scope', 'default_quota');

		/* ---------- 时间段 ---------- */

		s = m.section(form.GridSection, 'slot', '时间段',
			'每个时间段属于一条规则，并指定一种模式，还可以给它设每日限时。结束时间早于开始时间表示跨到第二天，开始和结束相同表示全天。同一条规则的时间段重叠时取最严的：有“断网”就断网；白名单和黑名单同时生效时，只有在白名单里、又不在黑名单里的网站能上。');
		s.addremove = true;
		s.anonymous = true;
		s.nodescriptions = true;
		s.addbtntitle = '添加时间段';
		s.modaltitle = '时间段';

		o = s.option(SectionSelect, 'rule', '规则');
		o.fill = fillRules;
		o.rmempty = false;

		o = s.option(form.MultiValue, 'day', '星期', '不选表示每天。');
		DAYS.forEach((d) => o.value(d[0], d[1]));
		o.placeholder = '每天';
		o.textvalue = function(section_id) {
			const v = L.toArray(this.cfgvalue(section_id));

			if (v.length == 0 || v.length == 7)
				return '每天';

			return DAYS.filter((d) => v.indexOf(d[0]) >= 0).map((d) => d[1]).join(' ');
		};

		o = s.option(form.Value, 'start', '开始');
		o.rmempty = false;
		o.placeholder = '19:00';
		o.validate = function(section_id, value) {
			return RE_TIME.test(value) ? true : '格式是 HH:MM，比如 19:00';
		};

		o = s.option(form.Value, 'stop', '结束');
		o.rmempty = false;
		o.placeholder = '21:00';
		o.validate = function(section_id, value) {
			return (RE_TIME.test(value) || value == '24:00') ? true : '格式是 HH:MM，比如 21:00';
		};

		addModeOptions(s, 'mode', 'list', '模式', null, 'white');
		addLimitOptions(s, 'mode', 'quota_scope', 'quota');

		/* ---------- 域名列表 ---------- */

		s = m.section(NamedGrid, 'domainlist', '域名列表',
			'同一个列表既可以当白名单用，也可以当黑名单用，看时间段选的模式。填域名时会连同它的所有子域名：填 example.com 就包含 www.example.com。也可以直接填 IP 或网段。');
		s.idprefix = 'l';
		s.addremove = true;
		s.anonymous = true;
		s.nodescriptions = true;
		s.addbtntitle = '添加列表';
		s.modaltitle = function(section_id) {
			return '域名列表：' + (uci.get('timectl', section_id, 'name') || '新列表');
		};

		o = s.option(form.Value, 'name', '名称');
		o.rmempty = false;
		o.placeholder = '比如：学习网站';

		o = s.option(form.DynamicList, 'domain', '域名或 IP',
			'每行一个，比如 example.com。贴整个网址也行，会自动只取域名。');
		o.placeholder = 'example.com';
		o.validate = function(section_id, value) {
			if (value == null || value == '')
				return true;

			return RE_LIST_ENTRY.test(value) ? true : '不能有空格或引号';
		};
		o.textvalue = function(section_id) {
			const v = L.toArray(this.cfgvalue(section_id));

			if (v.length == 0)
				return '（空）';

			return '%d 条：%h'.format(v.length, v.slice(0, 3).join('、') + (v.length > 3 ? ' …' : ''));
		};

		/* ---------- 未绑定的设备 ---------- */

		s = m.section(form.NamedSection, 'others', 'others', '未绑定的设备',
			'没有绑定到任何规则的设备（包括用随机 MAC 重新连进来的设备）怎么处理。默认不启用，也就是不管。启用后它和普通规则一样，可以在“时间段”页给“未绑定的设备”划时间段。启用前请先把家里其他设备各自绑到一条“全放行”的规则上，否则它们也会被这里管住。');
		s.addremove = false;

		o = s.option(form.Flag, 'enabled', '启用');
		o.rmempty = false;

		addModeOptions(s, 'default_mode', 'default_list', '其余时间',
			'不在任何时间段里时用哪种模式。', 'open');
		addLimitOptions(s, 'default_mode', 'default_quota_scope', 'default_quota');

		return m.render();
	}
});
