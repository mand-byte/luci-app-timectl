'use strict';
'require view';
'require rpc';
'require uci';
'require poll';
'require ui';
'require dom';

const callStatus = rpc.declare({
	object: 'timectl',
	method: 'status',
	expect: { '': {} },
	reject: true
});

const callReset = rpc.declare({
	object: 'timectl',
	method: 'reset',
	params: [ 'rule' ],
	reject: true
});

// The daemon's status. When the call fails, tell "there is no such object on
// ubus" (the daemon is not running: ubus code 4, or error -32000 from the web
// server's ubus endpoint) from any other failure. That one is kept as
// { failure: text }, so the page says what went wrong instead of guessing.
function readStatus() {
	return callStatus().catch(function(e) {
		const msg = String(e?.message ?? e);

		return /ubus code 4\b|error -32000\b/.test(msg) ? {} : { failure: msg };
	});
}

const WDAYS = [ '', '周一', '周二', '周三', '周四', '周五', '周六', '周日' ];

function hhmm(minutes) {
	return '%02d:%02d'.format(Math.floor(minutes / 60), minutes % 60);
}

function modeText(rule) {
	const white = '只通白名单（%s）'.format((rule.whites ?? []).join('、'));
	const black = '拦黑名单（%s）'.format((rule.blacks ?? []).join('、'));
	let text;

	switch (rule.mode) {
	case 'block': text = '断网'; break;
	case 'open':  text = '全放行'; break;
	case 'white': text = white; break;
	case 'black': text = black; break;
	case 'mixed': text = white + '，并' + black; break;
	default:      return rule.mode ?? '-';
	}

	// lists that are reachable for now, with the time on them being counted
	if ((rule.watch ?? []).length)
		text += '，%s 限时可用'.format(rule.watch.join('、'));

	return text;
}

function reasonText(rule) {
	switch (rule.src) {
	case 'slot':    return '在时间段内';
	case 'default': return '不在任何时间段';
	case 'quota':   return '今日限时已用完';
	case 'exempt':  return '不管控';
	}

	return '-';
}

// One line per allowance that is running or has run out.
function usageText(rule) {
	const quotas = rule.quotas ?? [];

	if (!quotas.length)
		return '-';

	return quotas.map(function(q) {
		let text = '%s：%d / %d 分钟'.format(
			q.what == 'list' ? (q.list ?? '名单') : '上网',
			Math.floor((q.used_sec ?? 0) / 60), q.limit_min);

		if (q.spent)
			text += '，已用完';
		else
			text += q.active ? '，正在计时' : '，空闲不计时';

		return text;
	}).join('\n');
}

function nextText(rule, st) {
	if (rule.src == 'exempt' || !rule.next)
		return '-';

	let day;

	if (rule.next.dayoff == 0)
		day = '今天';
	else if (rule.next.dayoff == 1)
		day = '明天';
	else
		day = WDAYS[((st.wday - 1 + rule.next.dayoff) % 7) + 1];

	return day + ' ' + hhmm(rule.next.minute);
}

function alertBox(cls, text) {
	return E('div', { 'class': 'alert-message ' + cls }, [ text ]);
}

return view.extend({
	load: function() {
		return Promise.all([
			readStatus(),
			uci.load('timectl')
		]);
	},

	handleClearUsage: function(sid, name, ev) {
		return callReset(sid).then(L.bind(function() {
			ui.addNotification(null, E('p', {}, [ '已把“%s”今天的已用时长清零。'.format(name) ]), 'info');

			return this.refresh();
		}, this)).catch(function(e) {
			ui.addNotification(null, E('p', {}, [ '清零没有成功：%s'.format(String(e?.message ?? e)) ]), 'danger');
		});
	},

	refresh: function() {
		return readStatus().then(L.bind(function(st) {
			let node = document.getElementById('timectl-status');

			if (node)
				dom.content(node, this.renderStatus(st));
		}, this));
	},

	renderStatus: function(st) {
		let enabled = (uci.get('timectl', 'globals', 'enabled') == '1');
		let out = [];

		if (st.failure != null) {
			out.push(alertBox('danger', '读不到后台服务的状态，所以这里显示不了。管控是否在生效要另外确认（在路由器上执行 ubus call timectl status）。错误信息：%s'.format(st.failure)));

			return out;
		}

		if (st.time == null) {
			out.push(alertBox(enabled ? 'warning' : 'notice', enabled
				? '管控已启用，但后台服务没有在运行。可以在“系统 → 启动项”里重启 timectl，并查看系统日志。'
				: '管控还没有启用。到“设置”页打开“启用”并保存后才会生效。'));

			return out;
		}

		for (let e of (st.errors ?? []))
			out.push(alertBox('danger', e));

		if (!st.nftset)
			out.push(alertBox('danger', '当前的 dnsmasq 不支持 nftset，白名单和黑名单不会生效（白名单时段会全部断网，黑名单时段拦不住）。请把 dnsmasq 换成 dnsmasq-full。'));

		if (!st.conntrack)
			out.push(alertBox('warning', '没有找到 conntrack 工具：到点不能切断已经打开的连接，每日限时也量不了流量，会把限时生效的时间全部计入。请安装 conntrack。'));

		for (let w of (st.warnings ?? []))
			out.push(alertBox('warning', w));

		out.push(E('table', { 'class': 'table' }, [
			E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td left', 'width': '33%' }, [ '路由器时间' ]),
				E('td', { 'class': 'td left' }, [ '%s %s'.format(st.time, WDAYS[st.wday] ?? '') ])
			]),
			E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td left' }, [ '受管网口' ]),
				E('td', { 'class': 'td left' }, [ (st.lan ?? []).join(', ') || '-' ])
			]),
			E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td left' }, [ '每日限时清零时间' ]),
				E('td', { 'class': 'td left' }, [ hhmm(st.reset_min ?? 0) ])
			])
		]));

		let rows = [
			E('tr', { 'class': 'tr table-titles' }, [
				E('th', { 'class': 'th' }, [ '规则' ]),
				E('th', { 'class': 'th' }, [ '设备' ]),
				E('th', { 'class': 'th' }, [ '当前' ]),
				E('th', { 'class': 'th' }, [ '原因' ]),
				E('th', { 'class': 'th' }, [ '今日限时' ]),
				E('th', { 'class': 'th' }, [ '下次变化' ]),
				E('th', { 'class': 'th' }, [ '在用地址' ]),
				E('th', { 'class': 'th cbi-section-actions' }, [ '' ])
			])
		];

		for (let rule of (st.rules ?? [])) {
			let devices = rule.others ? [ '（其余所有设备）' ] : (rule.devices ?? []);
			let addrs = rule.addrs ?? [];

			rows.push(E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td', 'data-title': '规则' }, [ rule.name ?? rule.sid ]),
				E('td', { 'class': 'td', 'data-title': '设备' }, [ devices.join('\n') || '-' ]),
				E('td', { 'class': 'td', 'data-title': '当前' }, [ E('strong', {}, [ modeText(rule) ]) ]),
				E('td', { 'class': 'td', 'data-title': '原因' }, [ reasonText(rule) ]),
				E('td', { 'class': 'td', 'data-title': '今日限时' }, [ rule.src == 'exempt' ? '-' : usageText(rule) ]),
				E('td', { 'class': 'td', 'data-title': '下次变化' }, [ nextText(rule, st) ]),
				E('td', { 'class': 'td', 'data-title': '在用地址' }, [ addrs.length ? addrs.join('\n') : '-' ]),
				E('td', { 'class': 'td cbi-section-actions' }, [
					(rule.quotas ?? []).length ? E('button', {
						'class': 'cbi-button cbi-button-action',
						'click': ui.createHandlerFn(this, 'handleClearUsage', rule.sid, rule.name ?? rule.sid)
					}, [ '时长清零' ]) : ''
				])
			]));
		}

		if ((st.rules ?? []).length == 0)
			rows.push(E('tr', { 'class': 'tr placeholder' }, [
				E('td', { 'class': 'td' }, [ E('em', {}, [ '还没有生效的规则。' ]) ])
			]));

		out.push(E('table', { 'class': 'table cbi-section-table', 'style': 'white-space: pre-line' }, rows));

		return out;
	},

	render: function(data) {
		let st = data[0] ?? {};

		poll.add(L.bind(this.refresh, this), 5);

		return E([], [
			E('h2', {}, [ '上网管控' ]),
			E('div', { 'class': 'cbi-map-descr' }, [
				'每条规则现在处于哪种模式、今天的限时用了多少。每分钟整点切换一次。'
			]),
			E('div', { 'id': 'timectl-status' }, this.renderStatus(st))
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
