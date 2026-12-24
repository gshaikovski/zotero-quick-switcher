/**
 * Quick Switcher smoke test — a TEST-ONLY companion plugin.
 *
 * Installed next to the real plugin in a throwaway Zotero profile by
 * test/smoke/run.sh. It drives the switcher the way a person would (Accel+O,
 * type, Enter), from the outside: it only touches the DOM the switcher builds
 * and Zotero's own APIs, never the switcher's internals. It writes a JSON
 * report to $ZQS_SMOKE_OUT and quits Zotero.
 */

const PLUGIN_ID = 'quick-switcher@zotero-search.app';
const ROOT_ID = 'zqs-overlay';
const steps = [];
let finished = false;

function log(msg) {
	Zotero.debug('[zqs-smoke] ' + msg);
}

function step(name, ok, detail) {
	const entry = { name, ok: !!ok, detail: detail == null ? '' : String(detail) };
	steps.push(entry);
	log(`${entry.ok ? 'PASS' : 'FAIL'}  ${name}  ${entry.detail}`);
	return entry.ok;
}

const sleep = ms => new Promise(r => setTimeout(r, ms));

async function waitFor(fn, ms = 20000) {
	const end = Date.now() + ms;
	while (Date.now() < end) {
		try {
			const v = await fn();
			if (v) return v;
		}
		catch (e) {}
		await sleep(100);
	}
	return null;
}

async function finish(fatal) {
	if (finished) return;
	finished = true;
	if (fatal) step('smoke test ran to completion', false, fatal);

	// Anything the switcher logged as an error is a failure even if every
	// interaction above happened to work.
	try {
		const errors = (Zotero.getErrors(true) || [])
			.map(String)
			.filter(e => /quick-switcher|zqs|ZQS_/i.test(e) && !/zqs-smoke/.test(e));
		step('no Quick Switcher errors in the error console', errors.length === 0,
			errors.slice(0, 10).join('\n'));
	}
	catch (e) {
		log('could not read error console: ' + e);
	}

	const report = {
		zotero: Zotero.version,
		platform: Zotero.platform,
		passed: steps.length > 0 && steps.every(s => s.ok),
		steps,
	};
	const out = Services.env.get('ZQS_SMOKE_OUT');
	try {
		if (out) await IOUtils.writeUTF8(out, JSON.stringify(report, null, 2));
	}
	catch (e) {
		log('could not write report: ' + e);
	}
	log('done, passed=' + report.passed);
	if (Services.env.get('ZQS_SMOKE_KEEP_OPEN') !== '1') {
		Zotero.Utilities.Internal.quit();
	}
}

async function run() {
	await Zotero.initializationPromise;
	await Zotero.uiReadyPromise;

	const win = await waitFor(() => {
		const w = Zotero.getMainWindow();
		return w && w.ZoteroPane && w.Zotero_Tabs && w;
	}, 60000);
	if (!step('Zotero main window is ready', win)) return finish();

	const { AddonManager } = ChromeUtils.importESModule('resource://gre/modules/AddonManager.sys.mjs');
	const addon = await AddonManager.getAddonByID(PLUGIN_ID);
	step('plugin is installed', addon, addon && addon.version);
	const active = step('plugin is enabled (not disabled as incompatible with this Zotero)',
		addon && addon.isActive,
		addon && `isActive=${addon.isActive} appDisabled=${addon.appDisabled} isCompatible=${addon.isCompatible}`);
	if (!active) return finish();

	const root = await waitFor(() => win.document.getElementById(ROOT_ID), 30000);
	if (!step('plugin attached to the main window (overlay DOM built)', root)) return finish();

	// A paper to search for. It has no attachment, so Enter should reveal it in
	// the library rather than open a reader tab.
	const item = new Zotero.Item('journalArticle');
	item.libraryID = Zotero.Libraries.userLibraryID;
	item.setField('title', 'Attention Is All You Need');
	item.setField('date', '2017');
	item.setCreators([{ firstName: 'Ashish', lastName: 'Vaswani', creatorType: 'author' }]);
	await item.saveTx();

	win.focus();
	const hotkey = new win.KeyboardEvent('keydown', {
		key: 'o', code: 'KeyO', keyCode: 79,
		ctrlKey: !Zotero.isMac, metaKey: Zotero.isMac,
		bubbles: true, cancelable: true,
	});
	win.document.documentElement.dispatchEvent(hotkey);
	const opened = await waitFor(() => !root.hasAttribute('hidden'), 5000);
	step('Accel+O opens the overlay', opened);
	if (!opened) return finish();

	const input = root.querySelector('.zqs-input');
	if (!step('overlay has a search input', input)) return finish();
	input.value = 'vaswani attention';
	input.dispatchEvent(new win.Event('input', { bubbles: true }));

	const row = await waitFor(() => [...root.querySelectorAll('.zqs-row')]
		.find(r => /attention is all you need/i.test(r.textContent)), 20000);
	const status = root.querySelector('.zqs-status');
	step('search finds the paper', row, status && status.textContent);
	if (!row) return finish();

	input.dispatchEvent(new win.KeyboardEvent('keydown', {
		key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true, cancelable: true,
	}));
	const revealed = await waitFor(() => {
		const sel = win.ZoteroPane.getSelectedItems();
		return sel.length === 1 && sel[0].id === item.id;
	}, 10000);
	step('Enter reveals the paper in the library', revealed);
	step('overlay closes after Enter', root.hasAttribute('hidden'));

	return finish();
}

function install() {}
function uninstall() {}
function shutdown() {}

function startup() {
	// Whatever happens, write a report and quit rather than hang the runner.
	setTimeout(() => finish('timed out after 150 s'), 150000);
	run().catch(e => finish((e && e.stack) || String(e)));
}
