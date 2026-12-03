'use strict';

import * as fs from 'fs';

/*
 * Passive device discovery for the Maofan collector.
 *
 *  - DHCP:  listen on UDP port 68 and remember option 12 (hostname) per MAC,
 *            so a bypass router that is not the DHCP server still learns names
 *  - mDNS:  listen on 224.0.0.251:5353 and extract service instance names and
 *            TXT model= records (Apple, Chromecast, ...)
 *  - SSDP:  send M-SEARCH to 239.255.255.250:1900, fetch the device description
 *            XML and read friendlyName / manufacturer / modelName
 *
 * Every step is best effort: when a socket cannot be opened the collector keeps
 * running and simply reports fewer names.
 */

const MDNS_GROUP = '224.0.0.251';
const SSDP_GROUP = '239.255.255.250';
const SSDP_PORT = 1900;
const SSDP_INTERVAL = 45;
const STATE_TTL = 7 * 86400;

let sock = null;
let sock_error = null;

try {
	sock = require('socket');
} catch (e) {
	sock_error = '' + e;
}

function mac_from_bytes(data, off, len) {
	let parts = [];
	for (let i = 0; i < len; i++) {
		let b = ord(data, off + i);
		if (b < 0)
			return null;
		push(parts, sprintf('%02x', b));
	}
	return join(':', parts);
}

// Parse a BOOTP/DHCP message and return { mac, hostname }.
export function parse_dhcp(data) {
	if (type(data) != 'string' || length(data) < 240)
		return null;
	if (ord(data, 0) != 1 && ord(data, 0) != 2)
		return null;
	if (ord(data, 236) != 0x63 || ord(data, 237) != 0x82 || ord(data, 238) != 0x53 || ord(data, 239) != 0x63)
		return null;

	let mac = null;
	if (ord(data, 1) == 1 && ord(data, 2) == 6)
		mac = mac_from_bytes(data, 28, 6);

	let hostname = null;
	let i = 240;
	let guard = 0;
	while (i < length(data) && guard++ < 256) {
		let code = ord(data, i++);
		if (code == 0)
			continue;
		if (code == 255)
			break;
		if (i >= length(data))
			break;
		let olen = ord(data, i++);
		if (i + olen > length(data))
			break;
		if (code == 12) {
			let chunk = split(substr(data, i, olen), '\x00')[0];
			hostname = trim(chunk);
		}
		i += olen;
	}
	if (hostname != null && length(hostname) == 0)
		hostname = null;
	if (!mac && !hostname)
		return null;
	return { mac: mac, hostname: hostname };
}

function mdns_read_name(data, off) {
	let labels = [];
	let end = off;
	let jumped = false;
	let guard = 0;
	while (off < length(data) && guard++ < 256) {
		let l = ord(data, off++);
		if (l == 0) {
			if (!jumped)
				end = off;
			break;
		}
		if ((l & 0xc0) == 0xc0) {
			if (off >= length(data))
				return null;
			let ptr = ((l & 0x3f) << 8) | ord(data, off++);
			if (!jumped) {
				end = off;
				jumped = true;
			}
			off = ptr;
			continue;
		}
		if (l > 63 || off + l > length(data))
			return null;
		push(labels, substr(data, off, l));
		off += l;
	}
	return { name: join('.', labels), next: end };
}

function parse_txt(rdata) {
	let out = {};
	let i = 0;
	let guard = 0;
	while (i < length(rdata) && guard++ < 128) {
		let l = ord(rdata, i++);
		if (l == 0)
			continue;
		if (i + l > length(rdata))
			break;
		let entry = substr(rdata, i, l);
		i += l;
		let eq = index(entry, '=');
		if (eq > 0)
			out[lc(substr(entry, 0, eq))] = substr(entry, eq + 1);
		else
			out[lc(entry)] = '';
	}
	return out;
}

const SERVICE_SCORE = {
	'_airplay._tcp': 60,
	'_apple-mobdev2._tcp': 55,
	'_companion-link._tcp': 50,
	'_googlecast._tcp': 50,
	'_spotify-connect._tcp': 45,
	'_device-info._tcp': 40,
	'_workstation._tcp': 20,
	'_http._tcp': 10,
	'_https._tcp': 10
};

// Parse a mDNS response and return { name, model } (either may be null).
export function parse_mdns(data) {
	if (type(data) != 'string' || length(data) < 12)
		return null;
	let qd = (ord(data, 4) << 8) | ord(data, 5);
	let an = (ord(data, 6) << 8) | ord(data, 7);
	let ns = (ord(data, 8) << 8) | ord(data, 9);
	let ar = (ord(data, 10) << 8) | ord(data, 11);
	let off = 12;
	for (let q = 0; q < qd; q++) {
		let n = mdns_read_name(data, off);
		if (!n)
			return null;
		off = n.next + 4;
	}

	let name = null;
	let model = null;
	let best = 0;
	let total = an + ns + ar;
	let guard = 0;
	for (let r = 0; r < total && off < length(data) && guard++ < 256; r++) {
		let n = mdns_read_name(data, off);
		if (!n)
			break;
		off = n.next;
		if (off + 10 > length(data))
			break;
		let rtype = (ord(data, off) << 8) | ord(data, off + 1);
		let rdlen = (ord(data, off + 8) << 8) | ord(data, off + 9);
		off += 10;
		if (off + rdlen > length(data))
			break;
		let rdata = substr(data, off, rdlen);
		off += rdlen;

		let txt = rtype == 16 ? parse_txt(rdata) : null;
		if (txt) {
			let m = txt.model ?? txt.am ?? txt.md;
			if (m && !model)
				model = m;
			if (txt.fn && !name)
				name = txt.fn;
		}

		let labels = split(n.name, '.');
		if (length(labels) < 3)
			continue;
		let instance = labels[0];
		let service = labels[1] + '.' + labels[2];
		if (!instance || match(instance, /^_/))
			continue;
		let score = SERVICE_SCORE[service] ?? 0;
		if (score > best) {
			best = score;
			name = instance;
		}
	}
	if (!name && !model)
		return null;
	return { name: name, model: model };
}

// Parse an SSDP M-SEARCH response and return { location, st, server }.
export function parse_ssdp(text) {
	if (type(text) != 'string' || !length(text))
		return null;
	if (index(text, 'HTTP/1.1 200') != 0)
		return null;
	let out = {};
	for (let line in split(text, /\r?\n/)) {
		let c = index(line, ':');
		if (c < 0)
			continue;
		out[lc(trim(substr(line, 0, c)))] = trim(substr(line, c + 1));
	}
	if (!out.location)
		return null;
	return { location: out.location, st: out.st ?? null, server: out.server ?? null };
}

function xml_tag(xml, tag) {
	let open = '<' + tag + '>';
	let close = '</' + tag + '>';
	let s = index(xml, open);
	if (s < 0)
		return null;
	s += length(open);
	let e = index(xml, close, s);
	if (e < 0)
		return null;
	return trim(substr(xml, s, e - s));
}

// Parse a UPnP device description and return { name, manufacturer, model }.
export function parse_upnp_xml(xml) {
	if (type(xml) != 'string' || length(xml) < 20)
		return null;
	let out = {
		name: xml_tag(xml, 'friendlyName'),
		manufacturer: xml_tag(xml, 'manufacturer'),
		model: xml_tag(xml, 'modelName'),
		model_number: xml_tag(xml, 'modelNumber')
	};
	if (!out.name && !out.manufacturer && !out.model)
		return null;
	return out;
}

export function create(opts) {
	opts = opts ?? {};
	let now = opts.now ?? (() => time());
	let ip_to_mac = opts.ip_to_mac ?? (() => null);
	let run = opts.run ?? ((cmd) => '');
	let debug = opts.debug ?? false;
	let dhcp_port = opts.dhcp_port ?? 68;
	let mdns_port = opts.mdns_port ?? 5353;
	let ssdp_port = opts.ssdp_port ?? 0;
	let join_multicast = opts.join_multicast !== false;

	let state = {};
	let dhcp_sock = null;
	let mdns_sock = null;
	let ssdp_sock = null;
	let ssdp_last = 0;
	let ssdp_queue = [];
	let ssdp_seen = {};
	let prune_at = 0;

	// Never steal DHCP replies from a running DHCP client (e.g. udhcpc on WAN):
	// when something already listens on UDP port 68, keep the discovery passive.
	function udp_port_in_use(port) {
		let raw = fs.readfile('/proc/net/udp');
		if (!raw)
			return false;
		let tag = ':' + sprintf('%04X', port);
		for (let line in split(raw, '\n')) {
			let parts = split(trim(line), /\s+/);
			if (length(parts) < 2)
				continue;
			let addr = parts[1];
			if (length(addr) >= length(tag) && substr(addr, length(addr) - length(tag)) == tag)
				return true;
		}
		return false;
	}

	function open_socket(setup) {
		if (!sock)
			return null;
		let s = null;
		try {
			s = sock.create(sock.AF_INET, sock.SOCK_DGRAM | (sock.SOCK_NONBLOCK ?? 0), 0);
			setup(s);
			return s;
		} catch (e) {
			if (s) {
				try { s.close(); } catch (e2) {}
			}
			if (debug)
				warn('maofan-discovery: ' + e);
			return null;
		}
	}

	dhcp_sock = open_socket((s) => {
		if (udp_port_in_use(dhcp_port))
			throw 'UDP port ' + dhcp_port + ' is already in use';
		s.setopt(sock.SOL_SOCKET, sock.SO_REUSEADDR, true);
		s.bind({ family: sock.AF_INET, address: '0.0.0.0', port: dhcp_port });
	});

	mdns_sock = open_socket((s) => {
		s.setopt(sock.SOL_SOCKET, sock.SO_REUSEADDR, true);
		s.bind({ family: sock.AF_INET, address: '0.0.0.0', port: mdns_port });
		if (join_multicast)
			s.setopt(sock.IPPROTO_IP, sock.IP_ADD_MEMBERSHIP, {
				multiaddr: MDNS_GROUP,
				address: '0.0.0.0',
				ifindex: 0
			});
	});

	ssdp_sock = open_socket((s) => {
		s.setopt(sock.SOL_SOCKET, sock.SO_REUSEADDR, true);
		s.bind({ family: sock.AF_INET, address: '0.0.0.0', port: ssdp_port });
	});

	function update(mac, patch) {
		let cur = state[mac];
		if (!cur)
			cur = { name: null, model: null, manufacturer: null, source: null, seen: 0 };
		let prio = { ssdp: 30, mdns: 20, dhcp: 10 }[patch.source] ?? 0;
		let cur_prio = { ssdp: 30, mdns: 20, dhcp: 10 }[cur.source] ?? 0;
		if (patch.name && (!cur.name || prio >= cur_prio))
			cur.name = patch.name;
		if (patch.model)
			cur.model = patch.model;
		if (patch.manufacturer)
			cur.manufacturer = patch.manufacturer;
		if (patch.source)
			cur.source = patch.source;
		cur.seen = now();
		state[mac] = cur;
	}

	function drain(s, handler) {
		if (!s)
			return;
		let n = 0;
		while (n++ < 32) {
			let r = null;
			try {
				r = s.recvmsg(4096, 0, 0);
			} catch (e) {
				break;
			}
			if (!r || !r.data)
				break;
			handler(r);
		}
	}

	function on_dhcp(r) {
		let p = parse_dhcp(r.data);
		if (!p || !p.mac || !p.hostname)
			return;
		update(p.mac, { name: p.hostname, source: 'dhcp' });
	}

	function on_mdns(r) {
		let ip = r.address?.address;
		let p = ip ? parse_mdns(r.data) : null;
		if (!ip || !p)
			return;
		let mac = ip_to_mac(ip);
		if (!mac)
			return;
		let patch = { source: 'mdns' };
		if (p.name)
			patch.name = p.name;
		if (p.model)
			patch.model = p.model;
		update(mac, patch);
	}

	function on_ssdp(r) {
		let ip = r.address?.address;
		let p = ip ? parse_ssdp(r.data) : null;
		if (!ip || !p)
			return;
		if (!match(ip, /^\d+\.\d+\.\d+\.\d+$/))
			return;
		let url = p.location;
		if (index(url, 'http://' + ip) != 0)
			return;
		if (!match(url, /^http:\/\/[0-9.]+(:[0-9]+)?\/[A-Za-z0-9._~:\/?#@!$&'()*+,;=%-]*$/))
			return;
		if (ssdp_seen[url])
			return;
		ssdp_seen[url] = true;
		push(ssdp_queue, { ip: ip, url: url });
	}

	function send_ssdp(now_ts) {
		if (!ssdp_sock || now_ts - ssdp_last < SSDP_INTERVAL)
			return;
		ssdp_last = now_ts;
		try {
			ssdp_sock.sendmsg(
				'M-SEARCH * HTTP/1.1\r\n' +
				'HOST: ' + SSDP_GROUP + ':' + SSDP_PORT + '\r\n' +
				'MAN: "ssdp:discover"\r\n' +
				'MX: 2\r\n' +
				'ST: ssdp:all\r\n\r\n',
				[],
				{ address: SSDP_GROUP, port: SSDP_PORT },
				0
			);
		} catch (e) {}
	}

	function fetch_one() {
		if (!length(ssdp_queue))
			return;
		let item = shift(ssdp_queue);
		if (index(item.url, "'") >= 0)
			return;
		let xml = run("uclient-fetch -q -T 2 -O - '" + item.url + "' 2>/dev/null");
		if (!xml)
			xml = run("curl -fsSL --max-time 2 '" + item.url + "' 2>/dev/null");
		if (!xml)
			return;
		let info = parse_upnp_xml(xml);
		if (!info)
			return;
		let mac = ip_to_mac(item.ip);
		if (!mac)
			return;
		let patch = { source: 'ssdp' };
		if (info.name)
			patch.name = info.name;
		if (info.model)
			patch.model = info.model;
		if (info.manufacturer)
			patch.manufacturer = info.manufacturer;
		update(mac, patch);
	}

	function prune(now_ts) {
		if (now_ts < prune_at)
			return;
		prune_at = now_ts + 3600;
		for (let mac in keys(state)) {
			if (now_ts - (state[mac]?.seen ?? 0) > STATE_TTL)
				delete state[mac];
		}
	}

	return {
		import_state: function(prev) {
			if (type(prev) != 'object')
				return;
			for (let mac, item in prev) {
				if (type(item) != 'object')
					continue;
				state[mac] = {
					name: item.name ?? null,
					model: item.model ?? null,
					manufacturer: item.manufacturer ?? null,
					source: item.source ?? null,
					seen: item.seen ?? 0
				};
			}
		},
		poll: function() {
			let now_ts = now();
			drain(dhcp_sock, on_dhcp);
			drain(mdns_sock, on_mdns);
			drain(ssdp_sock, on_ssdp);
			send_ssdp(now_ts);
			fetch_one();
			prune(now_ts);
		},
		export_state: function() {
			return state;
		},
		available: function() {
			return !!(dhcp_sock || mdns_sock || ssdp_sock);
		},
		socket_error: function() {
			return sock_error;
		}
	};
}
