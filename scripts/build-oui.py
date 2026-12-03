#!/usr/bin/env python3
"""Generate the compact MAC OUI vendor table bundled with maofan-data.

The full IEEE registry lists ~60k OUIs and is far too large for a router
image. This script keeps only the brands that regularly show up in home
networks (phones, laptops, TVs, appliances, cameras, NAS, network gear and
the chip vendors whose OUIs end up in smart devices) and maps each
organisation to a short display name.

Usage:
    python3 scripts/build-oui.py [path-to-oui.txt]

When no path is given, the registry is downloaded from
https://standards-oui.ieee.org/oui/oui.txt. The result is written to
packages/maofan-data/root/usr/share/maofan/oui.json.
"""

from pathlib import Path
import json
import re
import sys
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'packages/maofan-data/root/usr/share/maofan/oui.json'
IEEE_URL = 'https://standards-oui.ieee.org/oui/oui.txt'

# Ordered (keyword, display name) pairs. The first keyword matching an
# organisation name wins, so put specific brands before their parent company.
BRANDS = [
	# phones / tablets / wearables
	('apple', 'Apple'),
	('samsung', 'Samsung'),
	('redmi', 'Xiaomi'),
	('poco', 'Xiaomi'),
	('xiaomi', 'Xiaomi'),
	('honor', 'Honor'),
	('huawei', 'Huawei'),
	('oneplus', 'OnePlus'),
	('realme', 'realme'),
	('oppo', 'OPPO'),
	('iqoo', 'iQOO'),
	('vivo', 'vivo'),
	('google', 'Google'),
	('motorola', 'Motorola'),
	('sony interactive', 'PlayStation'),
	('sony', 'Sony'),
	('hmd', 'Nokia'),
	('nokia', 'Nokia'),
	('meizu', 'Meizu'),
	('nubia', 'nubia'),
	('zte', 'ZTE'),
	('tecno', 'TECNO'),
	('infinix', 'Infinix'),
	('itel', 'itel'),
	('transsion', 'Transsion'),
	('nothing', 'Nothing'),
	('htc', 'HTC'),
	('blackberry', 'BlackBerry'),

	# laptops / desktops / boards
	('lenovo', 'Lenovo'),
	('asustek', 'ASUS'),
	('asus', 'ASUS'),
	('dell', 'Dell'),
	('hewlett', 'HP'),
	('hp', 'HP'),
	('acer', 'Acer'),
	('microsoft', 'Microsoft'),
	('gigabyte', 'Gigabyte'),
	('micro-star', 'MSI'),
	('msi', 'MSI'),
	('intel', 'Intel'),
	('amd', 'AMD'),
	('nvidia', 'NVIDIA'),
	('arm', 'ARM'),
	('raspberry', 'Raspberry Pi'),

	# TVs / appliances
	('lg electronics', 'LG'),
	('lg', 'LG'),
	('panasonic', 'Panasonic'),
	('sharp', 'Sharp'),
	('philips', 'Philips'),
	('toshiba', 'Toshiba'),
	('hisense', 'Hisense'),
	('tcl', 'TCL'),
	('skyworth', 'Skyworth'),
	('changhong', 'Changhong'),
	('midea', 'Midea'),
	('gree', 'Gree'),
	('haier', 'Haier'),
	('casarte', 'Casarte'),
	('siemens', 'Siemens'),
	('bosch', 'Bosch'),
	('miele', 'Miele'),
	('electrolux', 'Electrolux'),
	('whirlpool', 'Whirlpool'),
	('aux', 'AUX'),

	# smart home / IoT
	('tuya', 'Tuya'),
	('espressif', 'Espressif'),
	('aqara', 'Aqara'),
	('lumi', 'Aqara'),
	('yeelight', 'Yeelight'),
	('ikea', 'IKEA'),
	('signify', 'Philips Hue'),
	('honeywell', 'Honeywell'),
	('resideo', 'Resideo'),
	('daikin', 'Daikin'),
	('mitsubishi electric', 'Mitsubishi'),
	('roborock', 'Roborock'),
	('ecovacs', 'ECOVACS'),
	('dreame', 'Dreame'),
	('anker', 'Anker'),
	('edifier', 'Edifier'),
	('sennheiser', 'Sennheiser'),
	('harman', 'Harman'),
	('jbl', 'JBL'),
	('bose', 'Bose'),
	('sonos', 'Sonos'),
	('yamaha', 'Yamaha'),
	('denon', 'Denon'),
	('marantz', 'Marantz'),
	('onkyo', 'Onkyo'),
	('pioneer', 'Pioneer'),
	('devialet', 'Devialet'),
	('dji', 'DJI'),
	('nintendo', 'Nintendo'),
	('valve', 'Valve'),
	('logitech', 'Logitech'),
	('razer', 'Razer'),
	('oculus', 'Meta'),
	('meta', 'Meta'),
	('pico', 'Pico'),
	('amazon', 'Amazon'),
	('bytedance', 'ByteDance'),
	('alibaba', 'Alibaba'),
	('tencent', 'Tencent'),
	('baidu', 'Baidu'),

	# cameras / NAS / printers
	('hikvision', 'Hikvision'),
	('dahua', 'Dahua'),
	('ezviz', 'EZVIZ'),
	('imou', 'Imou'),
	('reolink', 'Reolink'),
	('uniview', 'Uniview'),
	('tiandy', 'Tiandy'),
	('synology', 'Synology'),
	('qnap', 'QNAP'),
	('asustor', 'ASUSTOR'),
	('terramaster', 'TerraMaster'),
	('truenas', 'TrueNAS'),
	('unraid', 'Unraid'),
	('canon', 'Canon'),
	('epson', 'Epson'),
	('brother', 'Brother'),
	('ricoh', 'Ricoh'),
	('lexmark', 'Lexmark'),
	('pantum', 'Pantum'),
	('fujifilm', 'Fujifilm'),
	('xerox', 'Xerox'),

	# network gear
	('tp-link', 'TP-Link'),
	('tp link', 'TP-Link'),
	('cudy', 'Cudy'),
	('tenda', 'Tenda'),
	('mercury', 'Mercury'),
	('netgear', 'NETGEAR'),
	('d-link', 'D-Link'),
	('h3c', 'H3C'),
	('ruijie', 'Ruijie'),
	('reyee', 'Ruijie'),
	('glinet', 'GL.iNet'),
	('gl.inet', 'GL.iNet'),
	('ubiquiti', 'Ubiquiti'),
	('mikrotik', 'MikroTik'),
	('sophos', 'Sophos'),
	('fortinet', 'Fortinet'),

	# silicon vendors (their OUIs appear inside smart devices)
	('realtek', 'Realtek'),
	('mediatek', 'MediaTek'),
	('qualcomm', 'Qualcomm'),
	('atheros', 'Atheros'),
	('broadcom', 'Broadcom'),
	('marvell', 'Marvell'),
	('cypress', 'Cypress'),
	('beken', 'Beken'),
	('airoha', 'Airoha'),
	('silicon labs', 'Silicon Labs'),
	('silicon laboratories', 'Silicon Labs'),
	('texas instruments', 'TI'),
	('stmicroelectronics', 'ST'),
	('nxp', 'NXP'),
	('nordic semiconductor', 'Nordic'),
	('azurewave', 'AzureWave'),
	('hon hai', 'Foxconn'),
	('foxconn', 'Foxconn'),
	('quanta', 'Quanta'),
	('compal', 'Compal'),
	('wistron', 'Wistron'),
	('pegatron', 'Pegatron'),
	('inventec', 'Inventec'),
	('lite-on', 'Lite-On'),
	('liteon', 'Lite-On'),
	('chicony', 'Chicony'),
	('sunplus', 'Sunplus'),
	('alps', 'Alps'),
]


def load_registry(path=None):
	if path:
		return Path(path).read_text(errors='replace')
	with urllib.request.urlopen(IEEE_URL, timeout=60) as resp:
		return resp.read().decode('utf-8', 'replace')


def main():
	text = load_registry(sys.argv[1] if len(sys.argv) > 1 else None)
	rules = [(re.compile(r'\b' + re.escape(keyword) + r'\b', re.I), name) for keyword, name in BRANDS]
	vendors = {}
	for line in text.splitlines():
		m = re.match(r'^\s*([0-9A-Fa-f]{6})\s+\(base 16\)\s+(.+?)\s*$', line)
		if not m:
			continue
		prefix, org = m.group(1).lower(), m.group(2)
		for pattern, name in rules:
			if pattern.search(org):
				vendors[prefix] = name
				break

	OUT.parent.mkdir(parents=True, exist_ok=True)
	OUT.write_text(json.dumps(vendors, sort_keys=True, separators=(',', ':')) + '\n')
	print(f'{OUT.relative_to(ROOT)}: {len(vendors)} OUIs, {OUT.stat().st_size} bytes')


if __name__ == '__main__':
	main()
