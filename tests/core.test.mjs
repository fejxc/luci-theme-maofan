import assert from 'node:assert/strict';
// Run with `node --test tests/core.test.mjs` after running `python3 scripts/check-js.py`.
import core from './core-runtime.mjs';

for (const ip of ['8.8.8.8', '1.15.12.228', '171.113.187.119'])
	assert.equal(core.public4(ip), true, ip);

for (const ip of [
	'0.0.0.0', '10.0.0.1', '100.64.0.1', '100.127.255.254', '127.0.0.1',
	'169.254.1.1', '172.16.0.1', '192.168.1.1', '192.0.2.1', '198.18.0.1',
	'198.51.100.1', '203.0.113.1', '224.0.0.1', '255.255.255.255',
	'300.1.1.1', '::1', 'bad'
])
	assert.equal(core.public4(ip), false, ip);

const wan = { up: true, ip: '8.8.8.8', device: 'pppoe-wan' };
const nat = { time: 100, wan_ip: '8.8.8.8', device: 'pppoe-wan', public_ip: '8.8.8.8' };
assert.equal(core.ipStatus(wan, nat, 110).kind, 'ok');
assert.equal(core.ipStatus(wan, { ...nat, public_ip: '1.1.1.1' }, 110).kind, 'warn');
assert.equal(core.ipStatus(wan, nat, 90000).kind, 'muted');
assert.equal(core.ipStatus(wan, { ...nat, device: 'eth0' }, 110).kind, 'muted');
assert.equal(core.ipStatus(wan, null, 110).kind, 'muted');
assert.equal(
	core.ipStatus({ ...wan, ip: '192.168.1.1' }, { ...nat, wan_ip: '192.168.1.1', public_ip: '192.168.1.1' }, 110).kind,
	'muted'
);
assert.equal(core.ipStatus({ role: 'lan', up: false }, null, 110).text, 'LAN IPv4 未连接');

// Uplink role labels: default WAN, LAN bypass router (旁路由), LAN without gateway
assert.deepEqual(
	((u) => ({ role: u.role, bypass: u.bypass, status: u.status, rxNote: u.rxNote, ipLabel: u.ipLabel }))(core.uplink(wan)),
	{ role: 'wan', bypass: false, status: '网络正常', rxNote: 'WAN 实际接收速率', ipLabel: 'WAN IPv4' }
);
assert.equal(core.uplink({ up: false }).status, 'WAN 未连接');
const bypass = core.uplink({ role: 'lan', bypass: true, up: true, ip: '192.168.1.2' });
assert.equal(bypass.status, '旁路由 · 已联网');
assert.equal(bypass.rxNote, 'LAN 实际接收速率');
assert.equal(bypass.txNote, 'LAN 实际发送速率');
assert.equal(bypass.ipLabel, 'LAN IPv4');
assert.equal(bypass.proto, '旁路由');
assert.equal(bypass.natTitle, '上游 NAT');
assert.equal(bypass.natNote, '上游');
assert.equal(core.uplink({ role: 'lan', up: true }).status, 'LAN 已连接');
assert.equal(core.uplink({ role: 'lan', up: false }).status, 'LAN 未连接');

assert.equal(core.delta(10, 20, 3), null);
assert.equal(core.delta(20, 10, 0), null);
assert.equal(core.delta(40, 10, 3), 10);
assert.equal(core.delta(400, 100, 60), null);
assert.equal(core.delta(400, 100, 60, 120), 5);

assert.equal(core.cpu([200, 0, 0, 100, 0], [100, 0, 0, 100, 0]), 100);
assert.equal(core.cpu([100, 0, 0, 200, 0], [100, 0, 0, 100, 0]), 0);
assert.equal(core.cpu([1, 0, 0, 1, 0], [2, 0, 0, 2, 0]), null);

// History merging: dedupe by timestamp, sort ascending, trim older than maxAge
const merged = core.mergeHistory(
	[{ time: 50, rx: 1, tx: 2 }, { time: 900, rx: 10, tx: 20 }],
	[[900, 15, 25], [903, 30, 40], [897, 5, 6]],
	1000,
	900
);
assert.deepEqual(merged, [
	{ time: 897, rx: 5, tx: 6 },
	{ time: 900, rx: 15, tx: 25 },
	{ time: 903, rx: 30, tx: 40 }
]);

assert.deepEqual(core.rateParts(null), { num: '—', unit: '' });
assert.deepEqual(core.rateParts(12500000), { num: '100.0', unit: 'Mbps' });
assert.deepEqual(core.rateParts(25000), { num: '200', unit: 'Kbps' });

assert.equal(core.compareVersion('v0.8.0', '0.7.4'), 1);
assert.equal(core.compareVersion('0.8.0', '0.8.0'), 0);
assert.equal(core.compareVersion('0.7.9', '0.8.0'), -1);
assert.equal(core.compareVersion('0.8.0-r2', '0.8.0-r1'), 1);
assert.equal(core.compareVersion('invalid', '0.8.0'), 0);

console.log('Passed public-address, freshness, WAN isolation, uplink role labels, counter reset, CPU, rateParts, version and history merge checks');
