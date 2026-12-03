'use strict';
import * as fs from 'fs';
import { connect } from 'ubus';
import { cursor } from 'uci';
import * as discovery from './discovery.uc';

const HISTORY_PATH = '/tmp/maofan-history.json';
const HISTORY_TMP = '/tmp/maofan-history.json.new';
const DAILY_RAM_PATH = '/tmp/maofan-daily.json';
const DAILY_RAM_TMP = '/tmp/maofan-daily.json.new';
const DAILY_FLASH_DIR = '/etc/maofan';
const DAILY_FLASH_PATH = '/etc/maofan/daily-stats.json';
const DAILY_FLASH_TMP = '/etc/maofan/daily-stats.json.new';
const DAILY_KEEP_DAYS = 7;
const CLIENT_KEEP_DAYS = 30;
const CLIENT_MAX_KNOWN = 128;
const DAILY_FLUSH_INTERVAL = 21600; // 6 hours to minimize flash writes
const NAT_PATH = '/tmp/maofan-nat.json';
const NAT_LOCK = '/tmp/maofan-nat.lock';
const DEVICE_INTERVAL = 30;
const DEVICE_HISTORY_POINTS = 16;
const DEVICE_TTL = 1800;
const PING_INTERVAL = 15;
const NAT_REFRESH_INTERVAL = 43200; // 12 hours (twice daily)
const NAT_RETRY_COOLDOWN = 300;
const WALLPAPER_PATH = '/tmp/maofan-wallpapers.json';
const WALLPAPER_LOCK = '/tmp/maofan-wallpapers.lock';
const WALLPAPER_REFRESH_INTERVAL = 21600; // 6 hours
const WALLPAPER_RETRY_COOLDOWN = 900; // 15 minutes

let running = true;
signal('SIGTERM', () => { running = false; });
signal('SIGINT', () => { running = false; });

const cfg = cursor();
let cfg_iface = cfg.get('maofan', 'main', 'wan') ?? 'wan';
if (!match(cfg_iface, /^[A-Za-z0-9_]{1,32}$/))
	cfg_iface = 'wan';
let iface = cfg_iface;

let stun_host = cfg.get('maofan', 'main', 'stun_host') ?? 'stun6.gou.fan';
let auto_nat = (cfg.get('maofan', 'main', 'auto_nat') ?? '1') != '0';
let discovery_enabled = (cfg.get('maofan', 'main', 'discovery') ?? '1') != '0';
let wallpaper_mode = lc(trim(cfg.get('maofan', 'main', 'wallpaper_mode') ?? 'bing'));

let interval = +(cfg.get('maofan', 'main', 'interval') ?? 3);
if (interval != interval || interval < 1)
	interval = 3;
if (interval > 30)
	interval = 30;

let history_minutes = +(cfg.get('maofan', 'main', 'history_minutes') ?? 15);
if (history_minutes != history_minutes || history_minutes < 1)
	history_minutes = 15;
if (history_minutes > 60)
	history_minutes = 60;

const history_seconds = history_minutes * 60;
const max_samples = int(history_seconds / interval) + 2;

let bus = connect();

function ubus_call(obj, method, args) {
	if (!bus)
		bus = connect();
	if (!bus)
		return {};
	try {
		return bus.call(obj, method, args ?? {}) ?? {};
	} catch (e) {
		try {
			bus.disconnect();
		} catch (err) {}
		bus = connect();
		if (!bus)
			return {};
		try {
			return bus.call(obj, method, args ?? {}) ?? {};
		} catch (err) {
			return {};
		}
	}
}

function read_num(path) {
	let v = fs.readfile(path);
	return v == null ? null : +trim(v);
}

function read_uptime() {
	let raw = fs.readfile('/proc/uptime');
	if (!raw)
		return null;
	let parts = split(trim(raw), /\s+/);
	return length(parts) ? +parts[0] : null;
}

function read_cpu_ticks() {
	let raw = fs.readfile('/proc/stat');
	if (!raw)
		return null;
	let line = split(trim(raw), '\n')[0];
	if (!line)
		return null;
	let ticks = map(split(trim(line), /\s+/), v => +v);
	shift(ticks);
	return length(ticks) >= 4 ? ticks : null;
}

function calc_cpu(now_ticks, prev_ticks) {
	if (!now_ticks || !prev_ticks || length(now_ticks) != length(prev_ticks))
		return null;
	let total = 0;
	let limit = length(now_ticks) < 8 ? length(now_ticks) : 8;
	let diffs = [];
	for (let i = 0; i < limit; i++) {
		let d = now_ticks[i] - prev_ticks[i];
		if (d < 0)
			return null;
		push(diffs, d);
		total += d;
	}
	if (total <= 0)
		return null;
	let idle = diffs[3] + (diffs[4] ?? 0);
	let pct = 100.0 * (1.0 - (idle * 1.0) / total);
	if (pct < 0)
		pct = 0;
	if (pct > 100)
		pct = 100;
	return int(pct * 10.0 + 0.5) / 10.0;
}

function run_command(cmd) {
	let p = fs.popen(cmd, 'r');
	if (p == null)
		return '';
	let out = '';
	while (true) {
		let chunk = p.read(65536);
		if (chunk == null) {
			if (fs.error() == 'Interrupted system call')
				continue;
			break;
		}
		if (!length(chunk))
			break;
		out += chunk;
		if (length(out) > 2097152)
			break;
	}
	p.close();
	return out;
}

function read_nlbw_totals() {
	let raw = run_command('/usr/libexec/maofan-run accounting 2>/dev/null');
	if (!raw || !length(raw))
		return null;
	let usage = null;
	try {
		usage = json(raw);
	} catch (e) {
		return null;
	}
	if (type(usage?.columns) != 'array')
		return null;
	let cols = {};
	for (let i, k in usage.columns)
		cols[k] = +i;
	let totals = {};
	for (let row in usage.data ?? []) {
		let mac = lc(row[cols.mac] ?? '');
		if (!mac || mac == '00:00:00:00:00:00')
			continue;
		if (!totals[mac])
			totals[mac] = { rx: 0, tx: 0 };
		totals[mac].rx += +row[cols.rx_bytes] || 0;
		totals[mac].tx += +row[cols.tx_bytes] || 0;
	}
	return totals;
}

function load_existing(now) {
	let raw = fs.readfile(HISTORY_PATH);
	if (!raw)
		return null;
	try {
		let data = json(raw);
		if (type(data) != 'object' || data.wan != iface)
			return null;
		if (now - (data.updated ?? 0) > history_seconds)
			return null;
		return data;
	} catch (e) {
		return null;
	}
}

let wan_device = null;
let wan_samples = [];
let wan_latest = null;
let prev_wan = null;
let prev_cpu = null;
let cpu_percent = null;

let devices = {};
let device_updated = null;
let prev_totals = null;
let prev_totals_mono = null;
let last_device_poll_mono = -DEVICE_INTERVAL;
let last_nat_attempt_mono = -NAT_RETRY_COOLDOWN;
let last_wp_attempt_mono = -WALLPAPER_RETRY_COOLDOWN;
let last_wan_up = null;
let last_wan_uptime = null;
let last_ping_mono = -PING_INTERVAL;
let gateway_latency_ms = null;
let gateway_latency_ip = null;
let gateway_ping_miss = 0;

// Built-in conntrack per-device traffic fallback (zero extra dependencies when nlbwmon is absent)
const CT_POLL_INTERVAL = 6;
const CT_DEVICE_INTERVAL = 12;
let accounting_source = 'none';
let nlbw_probe_done = false;
let nlbw_available = false;
let last_nlbw_check_mono = -300;
let ct_enabled_tried = false;
let ct_initialized = false;
let ct_prev_flows = {};
let ct_totals = {};
let ct_last_poll_mono = -CT_POLL_INTERVAL;
let lan_ip_to_mac = {};
let lan_self_ip = null;

// Default IPv4 gateway announced by netifd for the given interface status.
function iface_gateway(status) {
	for (let r in (status?.route ?? [])) {
		if (r?.target == '0.0.0.0' && r?.mask == 0 && r?.nexthop)
			return r.nexthop;
	}
	return null;
}

// A bypass router (旁路由) has no WAN link; the LAN interface carries the
// uplink instead. Only accept LAN when it really announces a default gateway,
// so a regular router with a flapping WAN never looks like a bypass.
function resolve_uplink() {
	let status = ubus_call('network.interface.' + cfg_iface, 'status');
	let role = (cfg_iface == 'lan') ? 'lan' : 'wan';
	if (role == 'wan' && !status?.up) {
		let lan_status = ubus_call('network.interface.lan', 'status');
		if (lan_status?.up && length(lan_status['ipv4-address'] ?? []) > 0 && iface_gateway(lan_status) != null) {
			status = lan_status;
			role = 'lan';
		}
	}
	let name = role == 'lan' ? 'lan' : cfg_iface;
	if (name != iface) {
		iface = name;
		wan_samples = [];
		wan_latest = null;
		prev_wan = null;
		wan_device = null;
	}
	return status;
}

function probe_gateway_latency(wan_status) {
	let gw = null;
	for (let r in (wan_status?.route ?? [])) {
		if (r?.target == '0.0.0.0' && r?.mask == 0 && r?.nexthop) {
			gw = r.nexthop;
			break;
		}
	}
	if (!gw || !match(gw, /^\d+\.\d+\.\d+\.\d+$/)) {
		// Static LAN bypass setups may install the default route outside netifd's view.
		let route_out = run_command('ip -4 route show default 2>/dev/null');
		let route_match = match(route_out, /default via (\d+\.\d+\.\d+\.\d+)/);
		gw = route_match ? route_match[1] : null;
	}
	if (!gw || !match(gw, /^\d+\.\d+\.\d+\.\d+$/)) {
		gateway_latency_ms = null;
		gateway_latency_ip = null;
		return;
	}
	let out = run_command('/bin/ping -c 1 -W 1 ' + gw + ' 2>/dev/null');
	let m = match(out, /time[=<]([0-9.]+)\s*ms/);
	if (m) {
		gateway_latency_ms = int((+m[1]) * 10.0 + 0.5) / 10.0;
		gateway_latency_ip = gw;
		gateway_ping_miss = 0;
	} else {
		gateway_ping_miss++;
		if (gateway_ping_miss >= 3) {
			gateway_latency_ms = null;
			gateway_latency_ip = gw;
		}
	}
}

// Passive device discovery: DHCP hostnames, mDNS models and SSDP descriptions.
// Every listener is best effort, so a missing socket module never stops the collector.
let disco = discovery_enabled ? discovery.create({
	ip_to_mac: function(ip) { return lan_ip_to_mac[ip] ?? null; },
	now: function() { return time(); },
	run: run_command
}) : null;

// 7-day per-device daily traffic ledger (RAM-first, low-frequency flash persistence)
function date_key(ts) {
	let lt = localtime(ts);
	return sprintf('%04d-%02d-%02d', lt.year, lt.mon, lt.mday);
}

function recent_date_keys(now_ts) {
	let out = [];
	for (let i = DAILY_KEEP_DAYS - 1; i >= 0; i--)
		push(out, date_key(now_ts - i * 86400));
	return out;
}

function empty_hourly() {
	let arr = [];
	for (let h = 0; h < 24; h++)
		push(arr, [0, 0]);
	return arr;
}

function load_daily_state(now_ts) {
	let today_k = date_key(now_ts);
	let state = {
		days: {},
		wan_days: {},
		wan_hourly_day: today_k,
		wan_hourly: empty_hourly(),
		known_clients: {}
	};
	for (let p in [DAILY_RAM_PATH, DAILY_FLASH_PATH]) {
		let raw = fs.readfile(p);
		if (!raw)
			continue;
		try {
			let parsed = json(raw);
			if (type(parsed) != 'object')
				continue;
			if (type(parsed.days) == 'object')
				state.days = parsed.days;
			if (type(parsed.wan_days) == 'object')
				state.wan_days = parsed.wan_days;
			if (parsed.wan_hourly_day == today_k && type(parsed.wan_hourly) == 'array' && length(parsed.wan_hourly) == 24)
				state.wan_hourly = parsed.wan_hourly;
			if (type(parsed.known_clients) == 'object')
				state.known_clients = parsed.known_clients;
			return state;
		} catch (e) {}
	}
	return state;
}

let daily_init = load_daily_state(time());
let daily_days = daily_init.days;
let wan_days = daily_init.wan_days;
let wan_hourly_day = daily_init.wan_hourly_day;
let wan_hourly = daily_init.wan_hourly;
let known_clients = daily_init.known_clients;
let daily_dirty = false;
let last_daily_day = date_key(time());
let last_daily_flush = time();

function prune_daily_days(now_ts) {
	let allowed = {};
	for (let k in recent_date_keys(now_ts))
		allowed[k] = true;
	for (let d in keys(daily_days)) {
		if (!allowed[d]) {
			delete daily_days[d];
			daily_dirty = true;
		}
	}
	for (let d in keys(wan_days)) {
		if (!allowed[d]) {
			delete wan_days[d];
			daily_dirty = true;
		}
	}
	let cutoff_client = now_ts - CLIENT_KEEP_DAYS * 86400;
	let macs = keys(known_clients);
	for (let mac in macs) {
		let item = known_clients[mac];
		if (type(item) != 'object' || (item.last_seen ?? 0) < cutoff_client) {
			delete known_clients[mac];
			daily_dirty = true;
		}
	}
	macs = keys(known_clients);
	if (length(macs) > CLIENT_MAX_KNOWN) {
		sort(macs, (a, b) => (known_clients[b]?.last_seen ?? 0) - (known_clients[a]?.last_seen ?? 0));
		for (let i = CLIENT_MAX_KNOWN; i < length(macs); i++)
			delete known_clients[macs[i]];
		daily_dirty = true;
	}
}

function build_daily_payload(now_ts) {
	prune_daily_days(now_ts);
	return {
		version: 2,
		updated: now_ts,
		today: date_key(now_ts),
		days: daily_days,
		wan_days: wan_days,
		wan_hourly_day: wan_hourly_day,
		wan_hourly: wan_hourly,
		known_clients: known_clients
	};
}

function write_daily_ram(now_ts) {
	let payload = build_daily_payload(now_ts);
	fs.writefile(DAILY_RAM_TMP, sprintf('%J', payload));
	fs.rename(DAILY_RAM_TMP, DAILY_RAM_PATH);
}

function flush_daily_flash(now_ts) {
	if (!daily_dirty && fs.access(DAILY_FLASH_PATH))
		return;
	if (!fs.access(DAILY_FLASH_DIR))
		fs.mkdir(DAILY_FLASH_DIR, 0o755);
	let payload = build_daily_payload(now_ts);
	if (fs.writefile(DAILY_FLASH_TMP, sprintf('%J', payload))) {
		fs.rename(DAILY_FLASH_TMP, DAILY_FLASH_PATH);
		daily_dirty = false;
		last_daily_flush = now_ts;
	}
}

function poll_known_clients(now_ts) {
	let lan = ubus_call('network.interface.lan', 'status');
	let lan_dev = lan.l3_device;
	lan_self_ip = lan['ipv4-address']?.[0]?.address ?? null;
	if (!lan_dev)
		return false;

	let hints = ubus_call('luci-rpc', 'getHostHints');
	let names = {};
	for (let mac, v in hints)
		names[lc(mac)] = v;

	let wifi_band = {};
	for (let radio in (ubus_call('iwinfo', 'devices').devices ?? [])) {
		let rinfo = ubus_call('iwinfo', 'info', { device: radio });
		let band = (rinfo.frequency ?? 0) >= 5000 ? '5 GHz' : '2.4 GHz';
		for (let st in (ubus_call('iwinfo', 'assoclist', { device: radio }).results ?? [])) {
			if (st.mac)
				wifi_band[lc(st.mac)] = band;
		}
	}

	let neigh_map = {};
	for (let line in split(run_command('ip neigh show 2>/dev/null'), '\n')) {
		let m = match(line, /^([0-9a-fA-F:.]+) dev ([A-Za-z0-9_.:-]+).*lladdr ([0-9a-fA-F:]{17}).* (REACHABLE|STALE|DELAY|PROBE|PERMANENT)/);
		if (!m || m[2] != lan_dev)
			continue;
		let addr = m[1];
		let mac = lc(m[3]);
		let state = m[4];
		let is_v4 = match(addr, /^\d+\.\d+\.\d+\.\d+$/) != null;
		let is_active = (state == 'REACHABLE' || state == 'DELAY' || state == 'PROBE' || state == 'PERMANENT');
		let is_router = index(line, ' router ') >= 0;
		let cur = neigh_map[mac] ?? { ip: null, ipv6: null, v4_active: false, v4_stale: false, v6_active: false };
		if (is_v4) {
			if (!cur.ip || is_active)
				cur.ip = addr;
			if (is_active)
				cur.v4_active = true;
			else if (state == 'STALE')
				cur.v4_stale = true;
		} else {
			if (!cur.ipv6 || is_active)
				cur.ipv6 = addr;
			if (is_active && !is_router)
				cur.v6_active = true;
		}
		neigh_map[mac] = cur;
	}

	let seen_now = {};
	for (let mac in keys(wifi_band)) {
		let n = neigh_map[mac] ?? {};
		seen_now[mac] = { ip: n.ip ?? null, ipv6: n.ipv6 ?? null };
	}
	for (let mac, n in neigh_map) {
		if (seen_now[mac])
			continue;
		let prev_acc = known_clients[mac]?.access ?? '';
		let was_wifi = index(prev_acc, 'Wi-Fi') >= 0;
		// Online non-Wi-Fi criteria:
		// - Active IPv4 (REACHABLE/DELAY/PROBE/PERMANENT)
		// - Active non-router IPv6 (REACHABLE/DELAY/PROBE)
		// - Idle wired IPv4 STALE (only if not a previously-known Wi-Fi client)
		// Pure IPv6 STALE (e.g. lingering fe80:: entries) is never considered online.
		if (n.v4_active || n.v6_active || (n.v4_stale && !was_wifi)) {
			seen_now[mac] = { ip: n.ip, ipv6: n.ipv6 };
		}
	}

	let changed = false;
	for (let mac, info in seen_now) {
		let prev = known_clients[mac] ?? {};
		let ip = info.ip ?? (type(names[mac]?.ipaddrs) == 'array' ? names[mac].ipaddrs[0] : null) ?? prev.ip ?? null;
		let ipv6 = info.ipv6 ?? prev.ipv6 ?? null;
		let hname = names[mac]?.name ?? prev.name ?? null;
		// Skip anonymous IPv6-only ghost entries without Wi-Fi association, IPv4, or hostname
		if (!wifi_band[mac] && !ip && !hname)
			continue;
		let access = wifi_band[mac]
			? ('Wi-Fi · ' + wifi_band[mac])
			: ((prev.access && index(prev.access, 'Wi-Fi') < 0) ? prev.access : '有线');
		known_clients[mac] = {
			name: hname,
			ip: ip,
			ipv6: ipv6,
			access: access,
			last_seen: now_ts
		};
		changed = true;
	}

	// Refresh IP -> MAC lookup table for built-in conntrack accounting fallback
	let next_ip_map = {};
	for (let mac, item in known_clients) {
		if (item?.ip && item.ip != lan_self_ip)
			next_ip_map[item.ip] = mac;
		if (item?.ipv6 && item.ipv6 != lan_self_ip && substr(lc(item.ipv6), 0, 5) != 'fe80:')
			next_ip_map[lc(item.ipv6)] = mac;
	}
	for (let lease in (ubus_call('luci-rpc', 'getDHCPLeases').dhcp_leases ?? [])) {
		if (lease?.ipaddr && lease?.macaddr && lease.ipaddr != lan_self_ip)
			next_ip_map[lease.ipaddr] = lc(lease.macaddr);
	}
	for (let mac, n in neigh_map) {
		if (n?.ip && n.ip != lan_self_ip)
			next_ip_map[n.ip] = mac;
		if (n?.ipv6 && substr(lc(n.ipv6), 0, 5) != 'fe80:')
			next_ip_map[lc(n.ipv6)] = mac;
	}
	lan_ip_to_mac = next_ip_map;

	return changed;
}

function poll_conntrack_accounting() {
	if (!fs.access('/proc/net/nf_conntrack'))
		return false;
	if (!ct_enabled_tried) {
		ct_enabled_tried = true;
		let acct = trim(fs.readfile('/proc/sys/net/netfilter/nf_conntrack_acct') ?? '');
		if (acct == '0')
			fs.writefile('/proc/sys/net/netfilter/nf_conntrack_acct', '1\n');
	}
	let raw = fs.readfile('/proc/net/nf_conntrack');
	if (!raw)
		return false;

	let cur_flows = {};
	let has_any_bytes = false;
	for (let line in split(raw, '\n')) {
		if (!length(line))
			continue;
		let parts = split(trim(line), /\s+/);
		let plen = length(parts);
		if (plen < 12)
			continue;
		let proto = parts[2];
		let s1 = null, d1 = null, sp1 = '', dp1 = '', b1 = null;
		let s2 = null, d2 = null, b2 = null;
		for (let i = 4; i < plen; i++) {
			let tok = parts[i];
			let p4 = substr(tok, 0, 4);
			if (p4 == 'src=') {
				if (s1 == null) s1 = substr(tok, 4);
				else if (s2 == null) s2 = substr(tok, 4);
			} else if (p4 == 'dst=') {
				if (d1 == null) d1 = substr(tok, 4);
				else if (d2 == null) d2 = substr(tok, 4);
			} else {
				let p6 = substr(tok, 0, 6);
				if (p6 == 'sport=') {
					if (!length(sp1)) sp1 = substr(tok, 6);
				} else if (p6 == 'dport=') {
					if (!length(dp1)) dp1 = substr(tok, 6);
				} else if (p6 == 'bytes=') {
					if (b1 == null) b1 = +substr(tok, 6);
					else if (b2 == null) { b2 = +substr(tok, 6); break; }
				}
			}
		}
		if (b1 == null || b2 == null || !s1 || !d1)
			continue;
		has_any_bytes = true;

		let s1k = index(s1, ':') >= 0 ? lc(s1) : s1;
		let d1k = index(d1, ':') >= 0 ? lc(d1) : d1;
		let s2k = s2 ? (index(s2, ':') >= 0 ? lc(s2) : s2) : null;
		let m1 = lan_ip_to_mac[s1k];
		let m2 = lan_ip_to_mac[d1k];
		let m2r = s2k ? lan_ip_to_mac[s2k] : null;

		let mac = null, rx = 0, tx = 0;
		if (m1 && !m2 && d1k != lan_self_ip) {
			mac = m1;
			tx = b1;
			rx = b2;
		} else if (!m1 && s1k != lan_self_ip && (m2 || m2r)) {
			mac = m2 ?? m2r;
			rx = b1;
			tx = b2;
		} else {
			continue;
		}

		let fkey = proto + '|' + s1k + '|' + sp1 + '|' + d1k + '|' + dp1;
		cur_flows[fkey] = [rx, tx];

		let drx = 0, dtx = 0;
		let prev = ct_prev_flows[fkey];
		if (prev) {
			drx = rx >= prev[0] ? (rx - prev[0]) : rx;
			dtx = tx >= prev[1] ? (tx - prev[1]) : tx;
		} else if (ct_initialized) {
			drx = rx;
			dtx = tx;
		}

		if (!ct_totals[mac])
			ct_totals[mac] = { rx: 0, tx: 0 };
		if (drx > 0)
			ct_totals[mac].rx += drx;
		if (dtx > 0)
			ct_totals[mac].tx += dtx;
	}
	ct_prev_flows = cur_flows;
	ct_initialized = true;
	let acct_now = trim(fs.readfile('/proc/sys/net/netfilter/nf_conntrack_acct') ?? '');
	return has_any_bytes || acct_now == '1';
}

function clone_ct_totals() {
	let out = {};
	for (let mac, v in ct_totals)
		out[mac] = { rx: v.rx, tx: v.tx };
	return out;
}

write_daily_ram(time());

function maybe_trigger_nat(now, mono, wan_status, dev) {
	let is_up = !!wan_status?.up;
	let wan_uptime = type(wan_status?.uptime) == 'int' ? wan_status.uptime : null;
	let reconnected = false;
	if (is_up) {
		if (last_wan_up === false)
			reconnected = true;
		else if (last_wan_uptime != null && wan_uptime != null && wan_uptime + 10 < last_wan_uptime)
			reconnected = true;
	}
	last_wan_up = is_up;
	if (wan_uptime != null)
		last_wan_uptime = wan_uptime;

	if (!auto_nat || !is_up)
		return;
	let wan_ip = wan_status['ipv4-address']?.[0]?.address;
	if (!wan_ip || !dev)
		return;
	if (fs.access(NAT_LOCK))
		return;
	if (!reconnected && mono != null && (mono - last_nat_attempt_mono) < NAT_RETRY_COOLDOWN)
		return;

	let nat = null;
	let raw = fs.readfile(NAT_PATH);
	if (raw) {
		try { nat = json(raw); } catch (e) {}
	}

	let need = false;
	if (reconnected)
		need = true;
	else if (!nat || type(nat) != 'object')
		need = true;
	else if (nat.wan_ip != wan_ip || nat.device != dev || nat.server != stun_host)
		need = true;
	else if (nat.error || !nat.public_ip)
		need = (now - (nat.time ?? 0)) >= NAT_RETRY_COOLDOWN;
	else if ((now - (nat.time ?? 0)) >= NAT_REFRESH_INTERVAL)
		need = true;

	if (!need)
		return;

	last_nat_attempt_mono = mono ?? 0;
	system('/bin/sh -c \'if mkdir /tmp/maofan-nat.lock 2>/dev/null; then ( trap "rmdir /tmp/maofan-nat.lock 2>/dev/null" EXIT; /usr/libexec/maofan-run nat > /tmp/maofan-nat.log 2>&1 ) </dev/null >/dev/null 2>&1 & fi\'');
}

// Warm restore recent RAM history on service reload/restart.
resolve_uplink();
let existing = load_existing(time());
if (existing) {
	wan_device = existing.device;
	if (disco)
		disco.import_state(existing.discovery);
	if (type(existing.wan_samples) == 'array') {
		let cutoff = time() - history_seconds;
		for (let pt in existing.wan_samples) {
			if (type(pt) == 'array' && length(pt) >= 3 && pt[0] >= cutoff)
				push(wan_samples, [pt[0], pt[1], pt[2]]);
		}
	}
	if (type(existing.devices) == 'object') {
		let now_ts = time();
		for (let mac, item in existing.devices) {
			if (type(item) == 'object') {
				devices[mac] = {
					rx: item.rx ?? null,
					tx: item.tx ?? null,
					history: type(item.history) == 'array' ? item.history : [],
					seen: item.seen ?? now_ts
				};
			}
		}
	}
	device_updated = existing.device_updated ?? null;
	cpu_percent = existing.cpu_percent ?? null;
}

function write_history(now, mono) {
	let exported_devices = {};
	for (let mac, item in devices) {
		exported_devices[mac] = {
			rx: item.rx,
			tx: item.tx,
			history: item.history,
			seen: item.seen
		};
	}
	let payload = {
		version: 1,
		updated: now,
		uptime: mono,
		interval: interval,
		wan: iface,
		device: wan_device,
		cpu_percent: cpu_percent,
		gateway_latency_ms: gateway_latency_ms,
		gateway_latency_ip: gateway_latency_ip,
		wan_latest: wan_latest,
		wan_samples: wan_samples,
		accounting_source: accounting_source,
		device_interval: accounting_source == 'conntrack' ? CT_DEVICE_INTERVAL : DEVICE_INTERVAL,
		device_updated: device_updated,
		devices: exported_devices,
		discovery: disco ? disco.export_state() : {}
	};
	fs.writefile(HISTORY_TMP, sprintf('%J', payload));
	fs.rename(HISTORY_TMP, HISTORY_PATH);
}

function sleep_interruptible(seconds) {
	let remaining = int(seconds * 1000);
	while (running && remaining > 0) {
		let step = remaining > 500 ? 500 : remaining;
		sleep(step);
		remaining -= step;
	}
}

while (running) {
	let now = time();
	let mono = read_uptime();

	// 1. WAN counters & rate history
	let wan = resolve_uplink();
	let dev = wan.l3_device;
	if (type(dev) == 'string' && match(dev, /^[A-Za-z0-9_.:-]{1,32}$/)) {
		if (wan_device != null && wan_device != dev) {
			wan_samples = [];
			wan_latest = null;
			prev_wan = null;
		}
		wan_device = dev;
		let rx = read_num('/sys/class/net/' + dev + '/statistics/rx_bytes');
		let tx = read_num('/sys/class/net/' + dev + '/statistics/tx_bytes');
		if (rx != null && tx != null && mono != null) {
			if (prev_wan && prev_wan.dev == dev) {
				let dt = mono - prev_wan.mono;
				let max_dt = interval * 5 > 30 ? interval * 5 : 30;
				if (dt > 0 && dt <= max_dt && rx >= prev_wan.rx && tx >= prev_wan.tx) {
					let drx_w = rx - prev_wan.rx;
					let dtx_w = tx - prev_wan.tx;
					let rx_rate = int(drx_w / dt + 0.5);
					let tx_rate = int(dtx_w / dt + 0.5);
					wan_latest = { time: now, rx: rx_rate, tx: tx_rate };
					push(wan_samples, [now, rx_rate, tx_rate]);

					// Accumulate whole-home WAN hourly & daily totals
					let lt_now = localtime(now);
					let cur_day = sprintf('%04d-%02d-%02d', lt_now.year, lt_now.mon, lt_now.mday);
					if (wan_hourly_day != cur_day) {
						wan_hourly_day = cur_day;
						wan_hourly = empty_hourly();
					}
					let hr = lt_now.hour ?? 0;
					if (hr >= 0 && hr < 24 && (drx_w > 0 || dtx_w > 0)) {
						wan_hourly[hr][0] += drx_w;
						wan_hourly[hr][1] += dtx_w;
						let wd = wan_days[cur_day] ?? [0, 0];
						wd[0] += drx_w;
						wd[1] += dtx_w;
						wan_days[cur_day] = wd;
						daily_dirty = true;
					}
				}
			}
			prev_wan = { dev, rx, tx, mono };
		}
	} else {
		prev_wan = null;
		wan_latest = null;
	}

	let cutoff = now - history_seconds;
	while (length(wan_samples) > max_samples || (length(wan_samples) > 0 && wan_samples[0][0] < cutoff))
		shift(wan_samples);

	// 2. CPU utilization
	let ticks = read_cpu_ticks();
	if (ticks) {
		let pct = calc_cpu(ticks, prev_cpu);
		if (pct != null)
			cpu_percent = pct;
		prev_cpu = ticks;
	}

	// 3. Per-device accounting rate, known-client roster & daily stats
	// Probe nlbwmon availability once on start (and re-check every 5 min if absent).
	if (mono != null && (!nlbw_probe_done || (!nlbw_available && (mono - last_nlbw_check_mono) >= 300))) {
		last_nlbw_check_mono = mono;
		nlbw_probe_done = true;
		let probe = read_nlbw_totals();
		if (probe != null) {
			if (accounting_source != 'nlbwmon') {
				prev_totals = probe;
				prev_totals_mono = mono;
			}
			nlbw_available = true;
			accounting_source = 'nlbwmon';
		} else {
			nlbw_available = false;
			if (!length(keys(lan_ip_to_mac)))
				poll_known_clients(now);
			if (poll_conntrack_accounting()) {
				accounting_source = 'conntrack';
				ct_last_poll_mono = mono;
			}
		}
	}

	// In built-in conntrack fallback mode, sample /proc/net/nf_conntrack every 6s (or 15s under heavy load)
	if (!nlbw_available && mono != null) {
		let ct_cnt = read_num('/proc/sys/net/netfilter/nf_conntrack_count') ?? 0;
		let ct_gap = ct_cnt > 5000 ? 15 : CT_POLL_INTERVAL;
		if ((mono - ct_last_poll_mono) >= ct_gap) {
			ct_last_poll_mono = mono;
			if (poll_conntrack_accounting())
				accounting_source = 'conntrack';
		}
	}

	let eff_dev_interval = (accounting_source == 'conntrack') ? CT_DEVICE_INTERVAL : DEVICE_INTERVAL;
	if (mono != null && (mono - last_device_poll_mono) >= eff_dev_interval) {
		last_device_poll_mono = mono;
		let roster_changed = poll_known_clients(now);
		let totals = null;
		if (nlbw_available) {
			totals = read_nlbw_totals();
			if (totals == null) {
				nlbw_available = false;
				prev_totals = null;
				prev_totals_mono = null;
				if (poll_conntrack_accounting()) {
					accounting_source = 'conntrack';
					totals = clone_ct_totals();
				}
			}
		} else if (accounting_source == 'conntrack') {
			totals = clone_ct_totals();
		}
		let today_k = date_key(now);
		let need_daily_write = roster_changed || daily_dirty;
		if (totals != null) {
			if (prev_totals != null && prev_totals_mono != null) {
				let dt_dev = mono - prev_totals_mono;
				let min_dt = (accounting_source == 'conntrack') ? 8 : 20;
				if (!daily_days[today_k])
					daily_days[today_k] = {};
				if (dt_dev >= min_dt && dt_dev <= 120) {
					let day_bucket = daily_days[today_k];
					let day_changed = false;
					for (let mac, cur in totals) {
						let before = prev_totals[mac];
						if (!before) {
							if (!devices[mac])
								devices[mac] = { rx: null, tx: null, history: [], seen: now };
							else
								devices[mac].seen = now;
							continue;
						}
						let drx = cur.rx - before.rx;
						let dtx = cur.tx - before.tx;
						if (drx < 0 || dtx < 0)
							continue;
						let rx_rate = int(drx / dt_dev + 0.5);
						let tx_rate = int(dtx / dt_dev + 0.5);
						let entry = devices[mac] ?? { rx: null, tx: null, history: [], seen: now };
						entry.rx = rx_rate;
						entry.tx = tx_rate;
						entry.seen = now;
						push(entry.history, [rx_rate, tx_rate]);
						while (length(entry.history) > DEVICE_HISTORY_POINTS)
							shift(entry.history);
						devices[mac] = entry;

						if (drx > 0 || dtx > 0) {
							let acc = day_bucket[mac] ?? [0, 0];
							acc[0] += drx;
							acc[1] += dtx;
							day_bucket[mac] = acc;
							day_changed = true;
						}
					}
					device_updated = now;
					if (day_changed) {
						daily_dirty = true;
						need_daily_write = true;
					}
				}
			}
			prev_totals = totals;
			prev_totals_mono = mono;

			// Prune stale device entries
			for (let mac, entry in devices) {
				if (now - (entry.seen ?? 0) > DEVICE_TTL)
					delete devices[mac];
			}
		}
		if (need_daily_write)
			write_daily_ram(now);
		if (today_k != last_daily_day) {
			last_daily_day = today_k;
			write_daily_ram(now);
			flush_daily_flash(now);
		} else if ((now - last_daily_flush) >= DAILY_FLUSH_INTERVAL) {
			flush_daily_flash(now);
		}
	}

	// 4. Low-frequency WAN gateway ICMP latency probe (every 15s, backs off if unreachable)
	let ping_gap = gateway_ping_miss >= 3 ? (PING_INTERVAL * 4) : PING_INTERVAL;
	if (mono != null && (mono - last_ping_mono) >= ping_gap) {
		last_ping_mono = mono;
		probe_gateway_latency(wan);
	}

	// 5. Auto NAT & public IPv4 refresh (on boot, WAN IP change, or before 12h expiry)
	maybe_trigger_nat(now, mono, wan, dev);

	// 6. Refresh Bing daily wallpaper URL cache in RAM (every 6h, non-blocking)
	if (wallpaper_mode == 'bing' && wan?.up && mono != null && (mono - last_wp_attempt_mono) >= WALLPAPER_RETRY_COOLDOWN && !fs.access(WALLPAPER_LOCK)) {
		let wp_need = true;
		let wp_raw = fs.readfile(WALLPAPER_PATH);
		if (wp_raw) {
			try {
				let wp = json(wp_raw);
				if (type(wp?.items) == 'array' && length(wp.items) > 0 && (now - (wp.updated ?? 0)) < WALLPAPER_REFRESH_INTERVAL)
					wp_need = false;
			} catch (e) {}
		}
		if (wp_need) {
			last_wp_attempt_mono = mono;
			system("if mkdir '" + WALLPAPER_LOCK + "' 2>/dev/null; then ( trap 'rmdir \"" + WALLPAPER_LOCK + "\" 2>/dev/null' EXIT; /usr/libexec/maofan-run wallpapers ) </dev/null >/dev/null 2>&1 & fi");
		}
	}

	if (disco)
		disco.poll();
	write_history(now, mono);
	sleep_interruptible(interval);
}

// Graceful shutdown: persist accumulated daily stats to flash once
let exit_now = time();
write_daily_ram(exit_now);
flush_daily_flash(exit_now);
