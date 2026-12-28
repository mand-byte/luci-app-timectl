// Runs the timectl LuCI views against the real LuCI client code (luci.js,
// form.js, ui.js, uci.js ...) inside jsdom, with a small in-memory stand-in
// for the router's /ubus endpoint. It checks that the pages render, that
// sections can be added through the dialogs and that saving sends the expected
// UCI changes. It does not judge layout or styling.
//
// usage: LUCI_SRC=<luci checkout> NODE_PATH=<dir with jsdom>/node_modules node luci-harness.js

'use strict';

const http = require('http');
const fs = require('fs');
const path = require('path');
const { JSDOM, VirtualConsole } = require('jsdom');

const LUCI = process.env.LUCI_SRC;
const APP = path.resolve(__dirname, '..');
const ROOTS = [
	path.join(APP, 'htdocs'),
	path.join(LUCI, 'modules/luci-base/htdocs')
];

let pass = 0, fail = 0;

function is(what, got, want) {
	if (JSON.stringify(got) === JSON.stringify(want)) {
		pass++;
		console.log('  ok    ' + what);
	}
	else {
		fail++;
		console.log('  FAIL  ' + what + '   (got: ' + JSON.stringify(got) + ', want: ' + JSON.stringify(want) + ')');
	}
}

/* ---------- stand-in for rpcd ---------- */

let anon = 0;

function sec(type, name, values) {
	return Object.assign({ '.type': type, '.name': name ?? ('cfg%02d'.replace('%02d', String(++anon).padStart(2, '0')) + type.substring(0, 4)), '.anonymous': name == null }, values);
}

const uciStore = {
	timectl: [
		sec('globals', 'globals', { enabled: '0', interface: [ 'lan' ], reset_time: '00:00', active_kb: '200' }),
		sec('others', 'others', { enabled: '0', default_mode: 'open', quota: '0' })
	],
	network: [
		sec('interface', 'loopback', { device: 'lo', proto: 'static', ipaddr: '127.0.0.1' }),
		sec('interface', 'lan', { device: 'br-lan', proto: 'static', ipaddr: '192.168.1.1', netmask: '255.255.255.0' }),
		sec('interface', 'wan', { device: 'wan', proto: 'dhcp' })
	],
	wireless: [],
	firewall: [
		sec('zone', null, { name: 'lan', network: [ 'lan' ], input: 'ACCEPT', output: 'ACCEPT', forward: 'ACCEPT' }),
		sec('zone', null, { name: 'wan', network: [ 'wan' ], input: 'REJECT', output: 'ACCEPT', forward: 'REJECT' })
	],
	luci: [ sec('core', 'main', { lang: 'auto' }) ],
	system: [ sec('system', null, { hostname: 'OpenWrt' }) ]
};

const calls = [];   // every uci write the page made

let statusReply = {};

function uciValues(config) {
	const out = {};

	(uciStore[config] ?? []).forEach((s, i) => { out[s['.name']] = Object.assign({}, s, { '.index': i }); });

	return out;
}

function ubus(object, method, args) {
	const store = uciStore[args.config];

	switch (object + '.' + method) {
	case 'session.access':
		return [ 0, { access: true } ];

	case 'uci.get':
		return store ? [ 0, { values: uciValues(args.config) } ] : [ 4 ];

	case 'uci.add': {
		calls.push([ 'add', args ]);
		const s = sec(args.type, args.name ?? null, args.values ?? {});
		store.push(s);
		return [ 0, { section: s['.name'] } ];
	}

	case 'uci.set': {
		calls.push([ 'set', args ]);
		const s = store.find((x) => x['.name'] == args.section);
		if (!s) return [ 4 ];
		Object.assign(s, args.values);
		return [ 0, {} ];
	}

	case 'uci.delete': {
		calls.push([ 'delete', args ]);
		const i = store.findIndex((x) => x['.name'] == args.section);
		if (i < 0) return [ 4 ];
		if (args.options)
			args.options.forEach((o) => delete store[i][o]);
		else
			store.splice(i, 1);
		return [ 0, {} ];
	}

	case 'uci.order':
		calls.push([ 'order', args ]);
		store.sort((a, b) => args.sections.indexOf(a['.name']) - args.sections.indexOf(b['.name']));
		return [ 0, {} ];

	case 'uci.changes':
		return [ 0, { changes: {} } ];

	case 'uci.apply':
	case 'uci.confirm':
		calls.push([ method, args ]);
		return [ 0, {} ];

	case 'luci.getFeatures':
		return [ 0, { firewall4: true, ipv6: true } ];

	case 'luci-rpc.getHostHints':
		return [ 0, {
			'02:00:00:00:00:11': { name: 'tablet', ipaddrs: [ '192.168.1.11' ], ip6addrs: [] },
			'02:00:00:00:00:22': { ipaddrs: [ '192.168.1.22' ], ip6addrs: [] }
		} ];

	case 'luci-rpc.getNetworkDevices':
		return [ 0, { 'br-lan': { name: 'br-lan', type: 1, up: true, bridge: true, ports: [], flags: {}, stats: {}, link: {} } } ];

	case 'luci-rpc.getWirelessDevices':
	case 'luci-rpc.getBoardJSON':
	case 'network.get_proto_handlers':
		return [ 0, {} ];

	case 'network.interface.dump':
		return [ 0, { interface: [
			{ interface: 'lan', up: true, proto: 'static', device: 'br-lan', l3_device: 'br-lan' },
			{ interface: 'wan', up: true, proto: 'dhcp', device: 'wan', l3_device: 'wan' }
		] } ];

	case 'timectl.status':
		return statusReply ? [ 0, statusReply ] : [ 4 ];

	case 'timectl.reset':
		calls.push([ 'reset', args ]);
		return [ 0, { ok: true } ];

	case 'file.list':
		return [ 0, { entries: [] } ];
	}

	console.log('  note  unhandled ubus call ' + object + '.' + method);

	return [ 3 ];
}

const server = http.createServer((req, res) => {
	const url = req.url.split('?')[0];

	if (req.method == 'POST' && url.startsWith('/ubus')) {
		let body = '';

		req.on('data', (d) => body += d);
		req.on('end', () => {
			const msg = JSON.parse(body);
			const one = (m) => {
				if (m.method == 'list')
					return { jsonrpc: '2.0', id: m.id, result: {} };

				const [ , object, method, args ] = m.params;

				return { jsonrpc: '2.0', id: m.id, result: ubus(object, method, args ?? {}) };
			};

			res.setHeader('Content-Type', 'application/json');
			res.end(JSON.stringify(Array.isArray(msg) ? msg.map(one) : one(msg)));
		});

		return;
	}

	if (url.startsWith('/page/')) {
		const view = url.substring(6);

		// same order as LuCI's own header and view templates
		res.setHeader('Content-Type', 'text/html; charset=utf-8');
		res.end(`<!DOCTYPE html><html><head><meta charset="utf-8">
			<script src="/luci-static/resources/cbi.js"></script>
			<script src="/luci-static/resources/luci.js"></script>
			<script>
				L = new LuCI({
					media: '/luci-static/bootstrap', resource: '/luci-static/resources',
					scriptname: '/cgi-bin/luci', pathinfo: '/admin/services/timectl', documentroot: '/www',
					requestpath: [ 'admin', 'services', 'timectl' ], dispatchpath: [ 'admin', 'services', 'timectl' ],
					pollinterval: 5, ubuspath: '/ubus/', sessionid: 'test', token: 'test', nodespec: { action: { type: 'view' } },
					apply_rollback: 90, apply_holdoff: 4, apply_timeout: 5, apply_display: 1.5
				});
			</script></head><body>
			<div id="maincontent"><div id="view">
				<script>
					window.viewReady = L.require('ui').then(function(ui) { return ui.instantiateView('${view}'); })
						.then(function(v) { window.theView = v; });
				</script>
			</div></div>
		</body></html>`);

		return;
	}

	for (const root of ROOTS) {
		const file = path.join(root, url);

		if (file.startsWith(root) && fs.existsSync(file) && fs.statSync(file).isFile()) {
			res.setHeader('Content-Type', file.endsWith('.js') ? 'application/javascript' : 'application/octet-stream');
			res.end(fs.readFileSync(file));

			return;
		}
	}

	res.statusCode = 404;
	res.end('not found');
});

/* ---------- jsdom page ---------- */

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const errors = [];

async function openView(port, view) {
	const vc = new VirtualConsole();

	vc.on('jsdomError', (e) => errors.push(view + ': ' + (e.detail?.stack ?? e.stack ?? e.message)));
	vc.on('error', (...a) => errors.push(view + ': console.error ' + a.map(String).join(' ')));

	const dom = await JSDOM.fromURL(`http://127.0.0.1:${port}/page/${view}`, {
		runScripts: 'dangerously',
		resources: 'usable',
		pretendToBeVisual: true,
		virtualConsole: vc
	});
	const w = dom.window;

	await new Promise((r) => w.addEventListener('load', r));
	await w.viewReady;
	await sleep(600);

	return w;
}

function text(node) {
	return (node?.textContent ?? '').replace(/\s+/g, ' ').trim();
}

function click(w, el) {
	el.dispatchEvent(new w.MouseEvent('click', { bubbles: true, cancelable: true }));
}

function setInput(w, el, value) {
	el.value = value;
	el.dispatchEvent(new w.Event('input', { bubbles: true }));
	el.dispatchEvent(new w.Event('keyup', { bubbles: true }));
	el.dispatchEvent(new w.Event('change', { bubbles: true }));
	el.dispatchEvent(new w.Event('blur', { bubbles: true }));
}

function field(w, scope, name) {
	return scope.querySelector(`[data-name="${name}"]`);
}

async function modalSave(w) {
	const btn = [ ...w.document.querySelectorAll('#modal_overlay button, .modal button') ].filter((b) => /Save|保存/.test(text(b))).pop();

	click(w, btn);
	await sleep(500);
}

async function main() {
	await new Promise((r) => server.listen(0, '127.0.0.1', r));
	const port = server.address().port;

	console.log('== settings page');
	let w = await openView(port, 'timectl/config');
	let doc = w.document;

	is('page title', text(doc.querySelector('h2')), '上网管控');
	is('five tabs', [ ...doc.querySelectorAll('.cbi-tabmenu li, ul.cbi-tabmenu > li') ].map(text),
		[ '基本设置', '设备规则', '时间段', '域名列表', '未绑定的设备' ]);
	is('enabled flag present', !!field(w, doc, 'enabled'), true);
	is('reset time shows the saved value', field(w, doc, 'reset_time').querySelector('input').value, '00:00');

	// --- add a domain list through its dialog
	const section = (type) => doc.querySelector(`.cbi-section[data-tab="${type}"]`);
	const addBtn = (type) => section(type).querySelector('.cbi-section-create button');

	click(w, addBtn('domainlist'));
	await sleep(500);

	let modal = doc.querySelector('#modal_overlay .modal, .modal');

	is('list dialog opens', /域名列表/.test(text(modal.querySelector('h4'))), true);
	setInput(w, field(w, modal, 'name').querySelector('input'), '学习网站');

	const dl = field(w, modal, 'domain').querySelector('.cbi-dynlist');
	const dlInput = dl.querySelector('input[type="text"], input.cbi-input-text');

	setInput(w, dlInput, 'example.com');
	click(w, dl.querySelector('.cbi-button-add, .btn.cbi-button-add'));
	await sleep(100);
	await modalSave(w);

	const listId = uciStore.timectl.length && w.L.uci.sections('timectl', 'domainlist')[0]?.['.name'];

	is('list got a generated name', /^l[0-9a-f]{8}$/.test(listId), true);
	is('list row shows its content', /学习网站/.test(text(section('domainlist'))) && /example\.com/.test(text(section('domainlist'))), true);

	// --- add a device rule
	click(w, addBtn('rule'));
	await sleep(500);
	modal = doc.querySelector('#modal_overlay .modal, .modal');
	is('rule dialog opens', /设备规则/.test(text(modal.querySelector('h4'))), true);
	setInput(w, field(w, modal, 'name').querySelector('input'), '学习平板');

	const dev = field(w, modal, 'device').querySelector('.cbi-dynlist');
	const devInput = dev.querySelector('input[type="text"], input.cbi-input-text, input');

	is('known devices offered', /02:00:00:00:00:11 \(tablet\)/.test(text(dev)), true);
	setInput(w, devInput, 'not-a-device');
	await sleep(100);
	is('bad device entry flagged', devInput.classList.contains('cbi-input-invalid'), true);
	setInput(w, devInput, '02:00:00:00:00:11');
	await sleep(100);
	is('MAC accepted', devInput.classList.contains('cbi-input-invalid'), false);
	// a list with suggestions takes a typed value on Enter
	devInput.dispatchEvent(new w.KeyboardEvent('keydown', { keyCode: 13, key: 'Enter', bubbles: true, cancelable: true }));
	await sleep(200);
	is('device added to the list', [ ...dev.querySelectorAll('.item') ].map((i) => i.querySelector('input[type="hidden"]')?.value ?? text(i)), [ '02:00:00:00:00:11' ]);

	is('default mode preselected: offline', field(w, modal, 'default_mode').querySelector('select').value, 'block');
	setInput(w, field(w, modal, 'quota').querySelector('input'), '60');
	await modalSave(w);

	const ruleId = w.L.uci.sections('timectl', 'rule')[0]?.['.name'];

	is('rule got a generated name', /^r[0-9a-f]{8}$/.test(ruleId), true);
	is('rule row', /学习平板/.test(text(section('rule'))) && /断网/.test(text(section('rule'))) && /60 分钟/.test(text(section('rule'))), true);

	// --- add a time slot for that rule
	click(w, addBtn('slot'));
	await sleep(500);
	modal = doc.querySelector('#modal_overlay .modal, .modal');

	const ruleSel = field(w, modal, 'rule').querySelector('select');

	is('slot: new rule is selectable before saving', [ ...ruleSel.options ].map((o) => o.textContent), [ '学习平板', '未绑定的设备' ]);
	ruleSel.value = ruleId;
	ruleSel.dispatchEvent(new w.Event('change', { bubbles: true }));
	setInput(w, field(w, modal, 'start').querySelector('input'), '19:00');
	setInput(w, field(w, modal, 'stop').querySelector('input'), '9pm');
	await sleep(100);
	is('bad time flagged', field(w, modal, 'stop').querySelector('input').classList.contains('cbi-input-invalid'), true);
	setInput(w, field(w, modal, 'stop').querySelector('input'), '21:00');

	const modeSel = field(w, modal, 'mode').querySelector('select');

	is('slot mode preselected: whitelist', modeSel.value, 'white');
	await sleep(200);

	const listSel = field(w, modal, 'list').querySelector('select');

	is('slot: new list is selectable', [ ...listSel.options ].map((o) => o.textContent), [ '学习网站' ]);
	await modalSave(w);
	is('slot row', /学习平板/.test(text(section('slot'))) && /19:00/.test(text(section('slot'))) && /只通白名单/.test(text(section('slot'))) && /学习网站/.test(text(section('slot'))) && /每天/.test(text(section('slot'))), true);

	// --- save the page
	await w.theView.handleSave();
	await sleep(500);

	const added = calls.filter((c) => c[0] == 'add').map((c) => c[1]);
	const byType = (t) => added.find((a) => a.type == t) ?? {};

	is('saved: domain list', [ byType('domainlist').name, byType('domainlist').values ], [ listId, { name: '学习网站', domain: [ 'example.com' ] } ]);
	is('saved: rule', [ byType('rule').name, byType('rule').values ],
		[ ruleId, { enabled: '1', name: '学习平板', device: [ '02:00:00:00:00:11' ], default_mode: 'block', quota: '60' } ]);
	is('saved: slot', byType('slot').values, { rule: ruleId, start: '19:00', stop: '21:00', mode: 'white', list: listId });
	is('page reports no script errors', errors, []);

	// --- deleting the rule takes its slot along
	w.close();
	calls.length = 0;
	w = await openView(port, 'timectl/config');
	doc = w.document;

	const ruleSection = doc.querySelector('.cbi-section[data-tab="rule"]');
	const delBtn = [ ...ruleSection.querySelectorAll('button') ].find((b) => /Delete|删除/.test(text(b)));

	click(w, delBtn);
	await sleep(500);
	await w.theView.handleSave();
	await sleep(500);
	is('deleting a rule deletes its slots', calls.filter((c) => c[0] == 'delete').length, 2);
	is('no slot left', uciStore.timectl.filter((s) => s['.type'] == 'slot').length, 0);
	is('page reports no script errors', errors, []);
	w.close();

	console.log('== status page');
	statusReply = JSON.parse(fs.readFileSync(path.join(__dirname, 'status-sample.json'), 'utf8'));
	uciStore.timectl[0].enabled = '1';
	calls.length = 0;
	w = await openView(port, 'timectl/status');
	doc = w.document;

	const body = text(doc.querySelector('#timectl-status'));

	is('router time shown', /2027-01-02 15:00 周六/.test(body), true);
	is('rule row with mode and list', /学习平板/.test(body) && /拦黑名单（视频）/.test(body), true);
	is('allowance shown', /12 \/ 60 分钟，正在计时/.test(body), true);
	is('next change shown', /今天 18:00/.test(body), true);
	is('exempt rule shown', /家长手机/.test(body) && /不管控/.test(body), true);
	is('config warning shown', /不是有效的域名/.test(body), true);
	is('missing dnsmasq-full is called out', /dnsmasq-full/.test(body), true);

	const resetBtn = [ ...doc.querySelectorAll('#timectl-status button') ].find((b) => /时长清零/.test(text(b)));

	click(w, resetBtn);
	await sleep(500);
	is('reset button calls the daemon', calls.filter((c) => c[0] == 'reset').map((c) => c[1]), [ { rule: 'tablet' } ]);

	w.close();
	statusReply = null;
	w = await openView(port, 'timectl/status');
	is('daemon not running is explained', /后台服务没有在运行/.test(text(w.document.querySelector('#timectl-status'))), true);
	is('page reports no script errors', errors, []);
	w.close();

	console.log('\npassed: ' + pass + '   failed: ' + fail);
	server.close();
	process.exit(fail ? 1 : 0);
}

main().catch((e) => {
	console.log('harness error: ' + (e.stack ?? e));
	console.log(errors.join('\n'));
	process.exit(2);
});
