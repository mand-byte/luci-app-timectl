// timectl - renders the nftables table "inet timectl".
//
// Layout
//   pre (filter, prerouting, before mangle/dstnat): every packet that comes in
//   from a managed LAN interface is matched to a device rule by source MAC or
//   source IP and sent to that rule's chain r_<rule>.
//   r_<rule> records the addresses in use, then jumps to s_<rule>, the one
//   chain the daemon rewrites when the rule's state changes:
//       empty               -> everything allowed
//       goto mode_block     -> offline
//       otherwise a list of checks that each either refuse the packet or
//       return: b_<list> refuses what is on a blacklist, w_<list> refuses
//       what is not on a whitelist. A packet that survives them all passes.
//       A list with a daily allowance left is not checked here (its sites are
//       reachable); the daemon counts the time spent on them from conntrack.
//   nat_pre (nat, prerouting): DNS of managed devices is redirected to the
//   router so the domain lists (filled by dnsmasq) hold whatever DNS server
//   the device is set to.
'use strict';

import { is_trivial } from 'timectl.config';

export const TABLE = 'timectl';

function elements(list) {
	if (!length(list))
		return '';

	let out = '\t\telements = {\n';

	for (let i = 0; i < length(list); i += 8)
		out += '\t\t\t' + join(', ', slice(list, i, i + 8)) + ',\n';

	return out + '\t\t}\n';
}

function set_decl(name, type_name, flags, extra, elems) {
	let out = `\tset ${name} {\n\t\ttype ${type_name}\n`;

	if (flags)
		out += `\t\tflags ${flags}\n`;

	for (let line in (extra ?? []))
		out += `\t\t${line}\n`;

	return out + elements(elems) + '\t}\n\n';
}

function map_decl(name, type_name, flags, elems) {
	let out = `\tmap ${name} {\n\t\ttype ${type_name} : verdict\n`;

	if (flags)
		out += `\t\tflags ${flags}\n`;

	return out + elements(elems) + '\t}\n\n';
}

// Does the state depend on the device looking names up through the router?
// True for blacklists, and for lists that are reachable but counted: what the
// device resolves elsewhere is neither blocked nor counted.
function needs_dns_guard(st) {
	return length(st.blacks) > 0 || length(st.watch) > 0;
}

// Does the state restrict or watch the device at all?
export function restricting(st) {
	return st != null && (st.mode != 'open' || needs_dns_guard(st));
};

// Rules of the per-rule state chain for a given state (see schedule.combine).
export function state_rules(st) {
	if (!restricting(st))
		return [];

	if (st.mode == 'block')
		return [ 'goto mode_block' ];

	let rules = [];

	// under a whitelist the router itself only offers the bare essentials
	if (length(st.whites))
		push(rules, 'jump local_ok');

	// DNS may go anywhere: nat_pre sends it to the router's dnsmasq
	push(rules, 'meta l4proto { tcp, udp } th dport 53 accept');

	if (needs_dns_guard(st))
		push(rules, 'jump no_bypass');

	for (let list in st.blacks)
		push(rules, `jump b_${list}`);

	for (let list in st.whites)
		push(rules, `jump w_${list}`);

	return rules;
};

// nft commands that switch one rule to a new state (applied as one transaction).
export function state_cmds(sid, st) {
	let out = `flush chain inet ${TABLE} s_${sid}\n`;

	for (let rule in state_rules(st))
		out += `add rule inet ${TABLE} s_${sid} ${rule}\n`;

	return out;
};

// Names of the sets dnsmasq fills for a list.
export function list_sets(sid) {
	return [ `l4_${sid}`, `l6_${sid}` ];
};

// Names of the sets holding the addresses a rule's devices were seen with.
export function addr_sets(sid) {
	return [ `a4_${sid}`, `a6_${sid}` ];
};

export function render(cfg, env) {
	let managed = filter(cfg.rules, (r) => !is_trivial(r));
	let others = filter(managed, (r) => r.others)[0];
	let out = '';

	// replace the whole table in one transaction
	out += `table inet ${TABLE}\n`;
	out += `delete table inet ${TABLE}\n`;
	out += `table inet ${TABLE} {\n`;

	// --- public DNS / DoH resolvers (blacklist mode keeps devices off them) ---
	out += set_decl('dns4', 'ipv4_addr', null, null, env.carry?.dns4 ?? env.dns4);
	out += set_decl('dns6', 'ipv6_addr', null, null, env.carry?.dns6 ?? env.dns6);

	// --- domain lists ---
	for (let sid, list in cfg.lists) {
		out += set_decl(`l4_${sid}`, 'ipv4_addr', null, null, env.carry?.[`l4_${sid}`]);
		out += set_decl(`l6_${sid}`, 'ipv6_addr', null, null, env.carry?.[`l6_${sid}`]);

		if (length(list.nets4))
			out += set_decl(`n4_${sid}`, 'ipv4_addr', 'interval', [ 'auto-merge' ], list.nets4);

		if (length(list.nets6))
			out += set_decl(`n6_${sid}`, 'ipv6_addr', 'interval', [ 'auto-merge' ], list.nets6);
	}

	// --- device to rule ---
	let mac_f = [], ip4_f = [], ip6_f = [];   // filter verdicts
	let mac_n = [], ip4_n = [], ip6_n = [];   // nat verdicts

	for (let rule in cfg.rules) {
		if (rule.others)
			continue;

		let trivial = is_trivial(rule);
		let fv = trivial ? 'accept' : `goto r_${rule.sid}`;
		let nv = trivial ? 'accept' : 'goto dns_redir';

		for (let mac in rule.macs) {
			push(mac_f, `${mac} : ${fv}`);
			push(mac_n, `${mac} : ${nv}`);
		}

		for (let net in rule.nets) {
			push(net.family == 4 ? ip4_f : ip6_f, `${net.text} : ${fv}`);
			push(net.family == 4 ? ip4_n : ip6_n, `${net.text} : ${nv}`);
		}
	}

	out += map_decl('dev_mac', 'ether_addr', null, mac_f);
	out += map_decl('dev_ip4', 'ipv4_addr', 'interval', ip4_f);
	out += map_decl('dev_ip6', 'ipv6_addr', 'interval', ip6_f);
	out += map_decl('nat_mac', 'ether_addr', null, mac_n);
	out += map_decl('nat_ip4', 'ipv4_addr', 'interval', ip4_n);
	out += map_decl('nat_ip6', 'ipv6_addr', 'interval', ip6_n);

	for (let rule in managed) {
		// addresses the rule's devices are using (to cut connections, to account)
		out += set_decl(`a4_${rule.sid}`, 'ipv4_addr', 'dynamic,timeout', [ 'size 1024', 'timeout 30m' ]);
		out += set_decl(`a6_${rule.sid}`, 'ipv6_addr', 'dynamic,timeout', [ 'size 1024', 'timeout 30m' ]);

		// MAC addresses of devices bound by IP, so their IPv6 traffic follows the rule too
		if (length(rule.nets))
			out += set_decl(`m_${rule.sid}`, 'ether_addr', 'dynamic,timeout', [ 'size 1024', 'timeout 1d' ]);
	}

	let lan = join(', ', map(env.lan_devs, (d) => `"${d}"`));

	// --- classification ---
	out += '\tchain pre {\n';
	out += '\t\ttype filter hook prerouting priority -160; policy accept;\n';
	out += `\t\tiifname != { ${lan} } return\n`;
	out += '\t\tether saddr vmap @dev_mac\n';
	out += '\t\tip saddr vmap @dev_ip4\n';
	out += '\t\tip6 saddr vmap @dev_ip6\n';

	for (let rule in managed)
		if (length(rule.nets))
			out += `\t\tether saddr @m_${rule.sid} goto r_${rule.sid}\n`;

	if (others)
		out += '\t\tgoto r_others\n';

	out += '\t}\n\n';

	out += '\tchain nat_pre {\n';
	out += '\t\ttype nat hook prerouting priority -105; policy accept;\n';
	out += `\t\tiifname != { ${lan} } return\n`;
	out += '\t\tmeta l4proto != { tcp, udp } return\n';
	out += '\t\tth dport != 53 return\n';
	out += '\t\tfib daddr type local return\n';
	out += '\t\tether saddr vmap @nat_mac\n';
	out += '\t\tip saddr vmap @nat_ip4\n';
	out += '\t\tip6 saddr vmap @nat_ip6\n';

	for (let rule in managed)
		if (length(rule.nets))
			out += `\t\tether saddr @m_${rule.sid} goto dns_redir\n`;

	if (others)
		out += '\t\tgoto dns_redir\n';

	out += '\t}\n\n';

	out += '\tchain dns_redir {\n';
	out += '\t\tmeta l4proto tcp redirect to :53\n';
	out += '\t\tmeta l4proto udp redirect to :53\n';
	out += '\t}\n\n';

	// --- per rule ---
	for (let rule in managed) {
		out += `\tchain s_${rule.sid} {\n`;

		for (let line in state_rules(env.states?.[rule.sid]))
			out += `\t\t${line}\n`;

		out += '\t}\n\n';

		out += `\tchain r_${rule.sid} {\n`;
		out += `\t\tupdate @a4_${rule.sid} { ip saddr }\n`;
		out += `\t\tupdate @a6_${rule.sid} { ip6 saddr }\n`;

		if (length(rule.nets))
			out += `\t\tupdate @m_${rule.sid} { ether saddr }\n`;

		out += `\t\tjump s_${rule.sid}\n`;
		out += '\t\taccept\n';
		out += '\t}\n\n';
	}

	// --- modes ---
	out += '\tchain deny {\n';
	out += '\t\tmeta l4proto tcp reject with tcp reset\n';
	out += '\t\treject\n';
	out += '\t}\n\n';

	// What a restricted device may still reach on the router itself and on its
	// own network segment: address assignment, DNS, time, ping. Nothing else,
	// so neither the admin pages nor a proxy running on the router are reachable.
	out += '\tchain local_ok {\n';
	out += '\t\tfib daddr type != { local, broadcast, multicast } return\n';
	out += '\t\tmeta l4proto { icmp, ipv6-icmp, igmp } accept\n';
	out += '\t\tudp dport { 53, 67, 123, 547 } accept\n';
	out += '\t\ttcp dport 53 accept\n';
	out += '\t\tgoto deny\n';
	out += '\t}\n\n';

	out += '\tchain mode_block {\n';
	out += '\t\tjump local_ok\n';
	out += '\t\tgoto deny\n';
	out += '\t}\n\n';

	// With its own encrypted DNS a device could look up blacklisted names
	// behind the router's back: keep it off DNS-over-TLS and the well-known
	// public resolvers.
	out += '\tchain no_bypass {\n';
	out += '\t\tmeta l4proto { tcp, udp } th dport 853 goto deny\n';
	out += '\t\tip daddr @dns4 goto deny\n';
	out += '\t\tip6 daddr @dns6 goto deny\n';
	out += '\t}\n\n';

	for (let sid, list in cfg.lists) {
		// whitelist check: refuse what is not on the list
		out += `\tchain w_${sid} {\n`;
		out += `\t\tip daddr @l4_${sid} return\n`;
		out += `\t\tip6 daddr @l6_${sid} return\n`;

		if (length(list.nets4))
			out += `\t\tip daddr @n4_${sid} return\n`;

		if (length(list.nets6))
			out += `\t\tip6 daddr @n6_${sid} return\n`;

		out += '\t\tgoto deny\n';
		out += '\t}\n\n';

		// blacklist check: refuse what is on the list
		out += `\tchain b_${sid} {\n`;
		out += `\t\tip daddr @l4_${sid} goto deny\n`;
		out += `\t\tip6 daddr @l6_${sid} goto deny\n`;

		if (length(list.nets4))
			out += `\t\tip daddr @n4_${sid} goto deny\n`;

		if (length(list.nets6))
			out += `\t\tip6 daddr @n6_${sid} goto deny\n`;

		out += '\t}\n\n';
	}

	out += '}\n';

	return out;
};
