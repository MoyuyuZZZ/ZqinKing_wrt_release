'use strict';

import { readfile } from 'fs';

function read_text(path) {
	let s = readfile(path);
	return (type(s) == 'string') ? s : null;
}

function parse_nss_cores() {
	let raw = read_text('/sys/kernel/debug/qca-nss-drv/stats/cpu_load_ubi');
	if (!raw)
		return [];

	let cores = [];
	let lines = split(raw, '\n');
	let cur = null;

	for (let i = 0; i < length(lines); i++) {
		let line = trim(lines[i]);
		let m_core = match(line, /^Core[[:space:]]+([0-9]+)[[:space:]]*:/);
		if (m_core) {
			cur = +m_core[1];
			continue;
		}
		if (cur != null) {
			let m_val = match(line, /^([0-9]+)%[[:space:]]+([0-9]+)%[[:space:]]+([0-9]+)%/);
			if (m_val) {
				push(cores, {
					id: cur,
					min: +m_val[1],
					avg: +m_val[2],
					max: +m_val[3]
				});
				cur = null;
			}
		}
	}

	return cores;
}

function read_nss_freq_mhz() {
	let paths = [
		'/sys/kernel/debug/clk/nss_ubi0_clk_src/clk_rate',
		'/sys/kernel/debug/clk/nss_core0_clk/clk_rate'
	];

	for (let i = 0; i < length(paths); i++) {
		let raw = read_text(paths[i]);
		if (!raw)
			continue;
		let m = match(trim(raw), /^([0-9]+)/);
		if (!m)
			continue;
		let hz = +m[1];
		if (hz <= 0)
			continue;
		return (hz > 100000) ? int((hz + 500000) / 1000000) : hz;
	}

	return null;
}

function parse_ecm_conns() {
	let raw = read_text('/sys/kernel/debug/ecm/ecm_db/connection_count_simple');
	if (!raw)
		return null;

	let m = match(trim(raw), /tcp[[:space:]]+([0-9]+)[[:space:]]+udp[[:space:]]+([0-9]+)[[:space:]]+other[[:space:]]+([0-9]+)[[:space:]]+total[[:space:]]+([0-9]+)/);
	if (!m)
		return null;

	return {
		tcp: +m[1],
		udp: +m[2],
		other: +m[3],
		total: +m[4]
	};
}

function parse_ppe_flows() {
	let raw = read_text('/sys/kernel/debug/qca-nss-drv/stats/ppe/connection');
	if (!raw)
		return null;

	let total = 0;
	let found = false;
	let lines = split(raw, '\n');

	for (let i = 0; i < length(lines); i++) {
		let m = match(lines[i], /ppe_v[46][[:space:]]+(routed|bridge)[[:space:]]+flows[[:space:]]*=[[:space:]]*([0-9]+)/);
		if (m) {
			total += +m[2];
			found = true;
		}
	}

	return found ? total : null;
}

function parse_ppe_only_flows() {
	let raw = read_text('/sys/kernel/debug/3a000000.ppe/active_flows');
	if (!raw)
		return null;

	let m = match(trim(raw), /^([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)/);
	if (!m)
		return null;

	return {
		v4: +m[1],
		v6: +m[2],
		total: +m[3]
	};
}

function read_conntrack_count() {
	let raw = read_text('/proc/sys/net/netfilter/nf_conntrack_count');
	if (!raw)
		return null;
	let m = match(trim(raw), /^([0-9]+)/);
	return m ? +m[1] : null;
}

function load_level(pct) {
	if (pct >= 85)
		return 'err';
	if (pct >= 65)
		return 'warn';
	return 'ok';
}

const methods = {
	status: {
		call: function() {
			let cores = parse_nss_cores();
			let freq = read_nss_freq_mhz();
			let ecm = parse_ecm_conns();
			let ppe = parse_ppe_flows();
			let ppe_only = (length(cores) == 0) ? parse_ppe_only_flows() : null;
			let ct = read_conntrack_count();

			let items = [];
			let peak_avg = 0;
			let state = 'ok';

			if (length(cores) == 1) {
				let c = cores[0];
				peak_avg = c.avg;
				push(items, {
					label: 'NPU 利用率',
					value: c.avg,
					unit: '%',
					max: 100,
					level: load_level(c.avg),
					trend: true
				});
			} else if (length(cores) > 1) {
				for (let i = 0; i < length(cores); i++) {
					let c = cores[i];
					if (c.avg > peak_avg)
						peak_avg = c.avg;
					push(items, {
						label: `NPU Core ${c.id}`,
						value: c.avg,
						unit: '%',
						max: 100,
						level: load_level(c.avg),
						trend: true
					});
				}
			} else if (ppe_only) {
				push(items, {
					label: 'PPE 加速流',
					value: ppe_only.total,
					unit: '',
					trend: true
				});
			} else {
				state = 'off';
				push(items, {
					label: 'NPU 利用率',
					text: '不可用',
					level: 'off'
				});
			}

			if (ecm) {
				push(items, {
					label: 'ECM 加速连接',
					value: ecm.total,
					unit: '',
					trend: true
				});
			} else if (ct != null) {
				push(items, {
					label: '活跃连接',
					value: ct,
					unit: '',
					trend: true
				});
			}

			if (state != 'off' && length(cores) > 0)
				state = load_level(peak_avg);

			let notes = [];
			if (freq != null)
				push(notes, `${freq} MHz`);
			if (ppe != null && ppe > 0)
				push(notes, `PPE ${ppe}`);
			if (ppe_only)
				push(notes, `IPv4 ${ppe_only.v4}/IPv6 ${ppe_only.v6}`);
			if (ecm)
				push(notes, `TCP ${ecm.tcp}/UDP ${ecm.udp}`);
			if (ct != null)
				push(notes, `总 ${ct}`);

			return {
				v: 1,
				title: (length(cores) == 0 && ppe_only) ? 'QCA PPE' : 'QCA NSS',
				icon: 'cpu',
				state: state,
				note: join(' · ', notes),
				every: 5,
				items: items
			};
		}
	}
};

return { 'vantage.tile.nss': methods };
