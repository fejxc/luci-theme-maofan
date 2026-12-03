'use strict';
'require view';
'require rpc';
'require ui';
'require maofan.dashboard as dashboard';

var snapshot = rpc.declare({
	object: 'maofan',
	method: 'snapshot',
	params: ['history'],
	expect: {}
});

var connections = rpc.declare({
	object: 'maofan',
	method: 'connections',
	params: ['ip', 'proto', 'state', 'q', 'limit'],
	expect: {}
});

var deviceSave = rpc.declare({
	object: 'maofan',
	method: 'device_save',
	params: ['mac', 'name', 'icon'],
	expect: {}
});

var staticIpGet = rpc.declare({
	object: 'maofan',
	method: 'static_ip_get',
	params: ['mac'],
	expect: {}
});

var staticIpSave = rpc.declare({
	object: 'maofan',
	method: 'static_ip_save',
	params: ['mac', 'action', 'ip', 'name', 'gateway_mode', 'dns_mode', 'dns'],
	expect: {}
});

var nat = rpc.declare({
	object: 'maofan',
	method: 'nat_start',
	expect: {}
});

var netconf = rpc.declare({
	object: 'maofan',
	method: 'set_netconf',
	params: ['accel_mode', 'discovery'],
	expect: {}
});

var reboot = rpc.declare({
	object: 'system',
	method: 'reboot',
	expect: {}
});

return view.extend({
	render: function() {
		var root = E('div', { 'id': 'maofan-root' });
		dashboard.mount(root, {
			snapshot: function(includeHistory) {
				return snapshot(!!includeHistory);
			},
			connections: function(opts) {
				opts = opts || {};
				return connections(
					opts.ip || '',
					opts.proto || '',
					opts.state || '',
					opts.q || '',
					opts.limit || 200
				);
			},
			deviceSave: function(mac, name, icon) {
				return deviceSave(mac || '', name || '', icon || 'auto');
			},
			staticIpGet: function(mac) {
				return staticIpGet(mac || '');
			},
			staticIpSave: function(opts) {
				opts = opts || {};
				return staticIpSave(
					opts.mac || '',
					opts.action || 'save',
					opts.ip || '',
					opts.name || '',
					opts.gateway_mode || 'inherit',
					opts.dns_mode || 'inherit',
					opts.dns || ''
				);
			},
			dhcpUrl: (typeof L !== 'undefined' && L.url) ? L.url('admin/network/dhcp') : '/cgi-bin/luci/admin/network/dhcp',
			deviceGatewayUrl: (typeof L !== 'undefined' && L.url) ? L.url('admin/network/device-gateway') : '/cgi-bin/luci/admin/network/device-gateway',
			urls: {
				wireless: (typeof L !== 'undefined' && L.url) ? L.url('admin/network/wireless') : '/cgi-bin/luci/admin/network/wireless',
				network: (typeof L !== 'undefined' && L.url) ? L.url('admin/network/network') : '/cgi-bin/luci/admin/network/network',
				firewall: (typeof L !== 'undefined' && L.url) ? L.url('admin/network/firewall') : '/cgi-bin/luci/admin/network/firewall',
				turboacc: (typeof L !== 'undefined' && L.url) ? L.url('admin/services/turboacc') : '/cgi-bin/luci/admin/services/turboacc',
				syslog: (typeof L !== 'undefined' && L.url) ? L.url('admin/status/syslog') : '/cgi-bin/luci/admin/status/syslog',
				software: (typeof L !== 'undefined' && L.url) ? L.url('admin/system/package-manager') : '/cgi-bin/luci/admin/system/package-manager'
			},
			nat: nat,
			netconf: function(opts) {
				opts = opts || {};
				return netconf(opts.accel_mode || '', opts.discovery || '');
			},
			reboot: function() {
				return new Promise(function(resolve, reject) {
					ui.showModal('重启路由器', [
						E('p', {}, '重启期间网络会暂时断开，确定继续吗？'),
						E('div', { 'class': 'right' }, [
							E('button', {
								'class': 'btn',
								'click': function() {
									ui.hideModal();
									resolve(false);
								}
							}, '取消'),
							E('button', {
								'class': 'btn cbi-button-negative',
								'click': function() {
									ui.hideModal();
									reboot().then(function() {
										ui.awaitReconnect();
										resolve(true);
									}, reject);
								}
							}, '确定重启')
						])
					]);
				});
			}
		});
		return root;
	},
	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
