'use strict';
import * as fs from 'fs';
import { cursor } from 'uci';

const MODES = { hw: true, sw: true, off: true };

let req = null;
try {
	if (fs.stdin && !fs.stdin.isatty()) {
		let raw = fs.stdin.read(4096);
		if (raw && length(trim(raw)))
			req = json(raw);
	}
} catch (e) {}

if (type(req) != 'object') {
	print({ ok: false, error: '缺少参数' }, '\n');
	exit(0);
}

let cfg = cursor();
let accel_mode = (type(req.accel_mode) == 'string') ? lc(trim(req.accel_mode)) : null;
let discovery = null;
if (req.discovery === '1' || req.discovery === '0')
	discovery = req.discovery;

if (accel_mode == null && discovery == null) {
	print({ ok: false, error: '未指定需要修改的设置' }, '\n');
	exit(0);
}

// TurboACC 插件会接管并还原 firewall defaults，存在时不允许直接写入
let turboacc = fs.access('/etc/init.d/turboacc');
if (accel_mode != null && turboacc) {
	print({ ok: false, error: 'managed_by_turboacc' }, '\n');
	exit(0);
}

let accel_applied = null;
if (accel_mode != null) {
	if (!MODES[accel_mode]) {
		print({ ok: false, error: '无效的加速模式' }, '\n');
		exit(0);
	}
	let applied = false;
	cfg.foreach('firewall', 'defaults', (s) => {
		cfg.set('firewall', s['.name'], 'flow_offloading', accel_mode == 'off' ? '0' : '1');
		cfg.set('firewall', s['.name'], 'flow_offloading_hw', accel_mode == 'hw' ? '1' : '0');
		applied = true;
	});
	if (!applied) {
		print({ ok: false, error: '未找到 firewall defaults 配置' }, '\n');
		exit(0);
	}
	if (!cfg.commit('firewall')) {
		print({ ok: false, error: '保存防火墙配置失败' }, '\n');
		exit(0);
	}
	system('/etc/init.d/firewall reload >/dev/null 2>&1');
	accel_applied = accel_mode;
}

if (discovery != null) {
	cfg.set('maofan', 'main', 'discovery', discovery);
	if (!cfg.commit('maofan')) {
		print({ ok: false, error: '保存 maofan 配置失败' }, '\n');
		exit(0);
	}
	system('/etc/init.d/maofan-collector restart >/dev/null 2>&1');
}

print({
	ok: true,
	accel_mode: accel_applied,
	discovery: discovery,
	managed_by_turboacc: turboacc
}, '\n');
