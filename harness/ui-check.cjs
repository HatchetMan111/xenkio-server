#!/usr/bin/env node
// =============================================================================
//  🧪 ui-check – Headless-Browser-Check für den lokal ausgelieferten Xenkio-Export
//  Lädt Seiten im Chromium (Playwright) und prüft, was ein Nutzer sieht:
//  Status 200, Xenkio im Titel, sichtbare h1, keine fehlgeschlagenen Requests
//  an den eigenen Server, crossOriginIsolated nur beim Video-Kompressor.
//  Aufruf:  node harness/ui-check.cjs <basis-url> <screenshot-ordner>
//           (NODE_PATH auf das Verzeichnis mit dem Modul "playwright" setzen)
//  Ausgabe: UI_OK/UI_FAIL je Seite, UI_DETAIL bei Problemen; Exit 1 bei Fehler
// =============================================================================
const path = require('path');
const { chromium } = require('playwright');
const fs = require('fs');

// Playwright erwartet seine eigene Browser-Revision; vorhandene Builds weichen
// davon ab. Deshalb den passenden Chromium-Ordner selbst suchen.
function chromePath() {
    if (process.env.CHROME_PATH) return process.env.CHROME_PATH;
    const root = process.env.PLAYWRIGHT_BROWSERS_PATH || path.join(process.env.HOME || '', '.cache/ms-playwright');
    let dirs = [];
    try { dirs = fs.readdirSync(root); } catch { return null; }
    const cands = [];
    for (const d of dirs) {
        if (/^chromium-\d+$/.test(d)) cands.push(path.join(root, d, 'chrome-linux64', 'chrome'));
        if (/^chromium_headless_shell-\d+$/.test(d)) cands.push(path.join(root, d, 'chrome-headless-shell-linux64', 'chrome-headless-shell'));
    }
    const hit = cands.find((c) => fs.existsSync(c));
    return hit || null;
}

const base = (process.argv[2] || '').replace(/\/$/, '');
const outDir = process.argv[3] || '/tmp';
const pages = ['/', '/tools/merge-pdf', '/tools/json-formatter', '/tools/video-compressor'];
const own = new URL(base).host;

(async () => {
    let failed = 0;
    const exe = chromePath();
    const browser = await chromium.launch({ headless: true, executablePath: exe || undefined });
    const ctx = await browser.newContext({ ignoreHTTPSErrors: true, viewport: { width: 1366, height: 860 } });
    const page = await ctx.newPage();
    for (const p of pages) {
        const problems = [];
        const onConsole = (m) => { if (m.type() === 'error') problems.push('console: ' + m.text().slice(0, 200)); };
        const onPageError = (e) => problems.push('pageerror: ' + String(e.message).slice(0, 200));
        const onFailed = (r) => {
            const u = r.url();
            // nur Probleme des EIGENEN Servers zählen; CDN-/Tracking-Hosts sind bekannt
            if (u.includes(own)) problems.push('requestfailed: ' + u + ' (' + (r.failure() || {}).errorText + ')');
        };
        const onResponse = (r) => {
            const u = r.url();
            if (u.includes(own) && r.status() >= 400) problems.push('http ' + r.status() + ': ' + u);
        };
        page.on('console', onConsole);
        page.on('pageerror', onPageError);
        page.on('requestfailed', onFailed);
        page.on('response', onResponse);
        let status = 0;
        try {
            const resp = await page.goto(base + p, { waitUntil: 'load', timeout: 30000 });
            status = resp ? resp.status() : 0;
            await page.waitForTimeout(2500);
        } catch (e) {
            problems.push('goto: ' + String(e.message).slice(0, 200));
        }
        const title = await page.title().catch(() => '');
        const h1 = await page.locator('h1').first().innerText({ timeout: 4000 }).catch(() => '');
        const facts = await page.evaluate(() => ({
            isolated: window.crossOriginIsolated === true,
            clipboard: !!(navigator.clipboard && navigator.clipboard.writeText),
            secure: window.isSecureContext,
        })).catch(() => ({ isolated: false, clipboard: false, secure: false }));
        const shot = path.join(outDir, 'ui' + p.replace(/\//g, '_').replace(/[^A-Za-z0-9_.-]/g, '') + '.png');
        await page.screenshot({ path: shot }).catch(() => {});
        page.off('console', onConsole);
        page.off('pageerror', onPageError);
        page.off('requestfailed', onFailed);
        page.off('response', onResponse);

        const expectIsolated = p === '/tools/video-compressor';
        const good = status === 200 && /xenkio/i.test(title) && h1.trim().length > 0 && problems.length === 0 && facts.isolated === expectIsolated;
        if (!good) failed++;
        console.log(
            (good ? 'UI_OK ' : 'UI_FAIL ') + p +
            ' status=' + status + ' title="' + title + '" h1="' + h1.trim().slice(0, 40) + '"' +
            ' crossOriginIsolated=' + facts.isolated + ' clipboardAPI=' + facts.clipboard + ' secureContext=' + facts.secure +
            ' screenshot=' + shot
        );
        problems.forEach((x) => console.log('UI_DETAIL ' + p + ' ' + x));
    }
    await browser.close();
    process.exit(failed ? 1 : 0);
})().catch((e) => {
    console.log('UI_FAIL launcher: ' + String(e.message).slice(0, 300));
    process.exit(2);
});
