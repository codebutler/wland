// End-to-end data-control (ext-data-control-v1 and wlr-data-control-unstable-v1)
// through the real wlandr relay and wland/headless with no focused surface.
// Needs `zig build` (wlandr and wland-fixture).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFile, spawn, type ChildProcess } from 'node:child_process';
import { promisify } from 'node:util';
import { createHeadless } from '../lib/headless.ts';
import { startRelay } from '../lib/index.ts';
import { app, available } from './support/apps.ts';

const exec = promisify(execFile);

async function until(cond: () => unknown, ms: number, what: string) {
  for (const end = Date.now() + ms; !cond();) {
    if (Date.now() > end) assert.fail(`timed out waiting for ${what}`);
    await new Promise((r) => setTimeout(r, 20));
  }
}

function runFixture(role: 'copy' | 'paste', args: string[], env: NodeJS.ProcessEnv): ChildProcess {
  const spec = app(role, args);
  return spawn(spec.cmd, spec.args, { env: { ...env, ...spec.env }, stdio: ['ignore', 'pipe', 'pipe'] });
}

async function execFixture(role: 'copy' | 'paste', args: string[], env: NodeJS.ProcessEnv, encoding: 'utf8' | 'buffer' = 'utf8') {
  const spec = app(role, args);
  return exec(spec.cmd, spec.args, { env: { ...env, ...spec.env }, timeout: 5000, encoding });
}

async function stopProc(p: ChildProcess) {
  if (p.exitCode !== null || p.signalCode !== null) return;
  p.kill('SIGTERM');
  await new Promise<void>((r) => p.once('exit', () => r()));
}

test('data-control E2E: ext and zwlr copy/paste work with no focused surface (text, image/png, primary, seat interop, cancel, disconnect)', async (t) => {
  if (process.platform !== 'linux') return t.skip('wlandr is Linux-only');
  const copyCheck = app('copy'), pasteCheck = app('paste');
  if (!available(copyCheck) || !available(pasteCheck)) return t.skip('wland-fixture not built');

  const relay = await startRelay({ onLog() {} });
  let hl: Awaited<ReturnType<typeof createHeadless>> | undefined;
  const procs: ChildProcess[] = [];
  try {
    let opened = false;
    const selEvents: { conn: number; mimes: string[]; dataControl?: boolean }[] = [];
    const h = await createHeadless({
      link: relay.link,
      onEvent(ev) {
        if (ev.type === 'open') opened = true;
        if (ev.type === 'selection') selEvents.push({ conn: ev.conn, mimes: ev.mimes, ...(ev.dataControl ? { dataControl: true } : {}) });
      },
    });
    hl = h;
    await until(() => opened, 5000, 'the link to open');
    const env: NodeJS.ProcessEnv = { ...process.env, ...relay.env };
    delete env.DISPLAY;

    // 1. Empty clipboard: paste over both ext and wlr exits 1 promptly with 0 windows mapped
    for (const proto of ['ext', 'wlr'] as const) {
      let failed = false;
      try {
        await execFixture('paste', ['--protocol', proto, '--no-newline'], env);
      } catch (e: any) {
        failed = e.code === 1;
      }
      assert.ok(failed, `${proto} paste on empty clipboard exited 1`);
      assert.equal(hl.windows().length, 0, `${proto} paste mapped no helper window`);
    }

    // 2. Host sets clipboard (text + binary image/png) with NO focused surface → both ext and wlr read both
    const pngBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 42, 99]);
    assert.equal(hl.engine.setSelection({
      'text/plain;charset=utf-8': 'from-host-no-focus',
      'text/plain': 'from-host-no-focus',
      'image/png': pngBytes,
    }), true);
    for (const proto of ['ext', 'wlr'] as const) {
      const txt = await execFixture('paste', ['--protocol', proto, '--no-newline'], env, 'utf8');
      assert.equal(txt.stdout, 'from-host-no-focus', `${proto} read host text without focus`);
      const bin = await execFixture('paste', ['--protocol', proto, '--no-newline', '--type', 'image/png'], env, 'buffer');
      assert.deepEqual(new Uint8Array(bin.stdout as Buffer), pngBytes, `${proto} read host image/png without focus`);
      assert.equal(hl.windows().length, 0, 'still 0 windows');
    }

    // 3. wlr copy with NO focused surface → ext paste, seat (wl_data_device) paste, AND host readClipboard all read it
    selEvents.length = 0;
    const wlrCopy = runFixture('copy', ['--protocol', 'wlr', '--foreground', 'copied-by-wlr'], env);
    procs.push(wlrCopy);
    await until(() => h.engine.selection().conn !== 0 && h.engine.selection().mimes.length > 0, 5000, 'wlr copy selection');
    assert.equal(h.windows().length, 0, 'wlr copy mapped no helper window');
    assert.equal(h.engine.selection().dataControl, true, 'selection marked dataControl');
    assert.equal(selEvents.at(-1)?.dataControl, true, 'selection event marked dataControl');
    assert.equal(await h.readClipboard(), 'copied-by-wlr');
    assert.equal((await execFixture('paste', ['--protocol', 'ext', '--no-newline'], env)).stdout, 'copied-by-wlr');
    assert.equal((await execFixture('paste', ['--protocol', 'seat', '--no-newline'], env)).stdout, 'copied-by-wlr');

    // 4. ext copy replaces wlr copy → wlr copy gets cancelled and exits 0; wlr paste reads ext copy
    const wlrExited = new Promise<number | null>((r) => wlrCopy.once('exit', (code) => r(code)));
    const extCopy = runFixture('copy', ['--protocol', 'ext', '--foreground', '--type', 'image/png', 'PNGDATA123'], env);
    procs.push(extCopy);
    assert.equal(await wlrExited, 0, 'replaced wlr copy exited cleanly on cancelled');
    assert.equal(h.windows().length, 0, 'ext copy mapped no helper window');
    assert.equal(h.engine.selection().dataControl, true);
    const pngBack = await execFixture('paste', ['--protocol', 'wlr', '--no-newline', '--type', 'image/png'], env);
    assert.equal(pngBack.stdout, 'PNGDATA123');
    const hostPng = await h.engine.readSelection('image/png');
    assert.equal(new TextDecoder().decode(hostPng!), 'PNGDATA123');

    // 5. Primary selection over wlr/ext with NO focus
    const primCopy = runFixture('copy', ['--protocol', 'wlr', '--primary', '--foreground', 'primary-no-focus'], env);
    procs.push(primCopy);
    await new Promise((r) => setTimeout(r, 150));
    assert.equal((await execFixture('paste', ['--protocol', 'ext', '--primary', '--no-newline'], env)).stdout, 'primary-no-focus');
    assert.equal(h.windows().length, 0, 'primary copy/paste mapped no window');

    // 6. Regular seat (wl_data_device) copy replaces ext copy → ext copy exits 0; unfocused wlr paste reads it; dataControl is absent!
    const extExited = new Promise<number | null>((r) => extCopy.once('exit', (code) => r(code)));
    selEvents.length = 0;
    const seatCopy = runFixture('copy', ['--protocol', 'seat', '--foreground', 'from-gui-seat'], env);
    procs.push(seatCopy);
    assert.equal(await extExited, 0, 'ext copy cancelled when seat client set selection');
    await until(() => h.engine.selection().conn !== 0 && !h.engine.selection().dataControl, 5000, 'seat selection');
    assert.equal(h.engine.selection().dataControl, undefined, 'regular wl_data_device selection has no dataControl flag');
    assert.equal((await execFixture('paste', ['--protocol', 'wlr', '--no-newline'], env)).stdout, 'from-gui-seat');

    // 7. Data-control disconnect clears selection cleanly
    await stopProc(seatCopy);
    await until(() => h.engine.selection().mimes.length === 0, 5000, 'selection cleared on seat disconnect');
    const dcTemp = runFixture('copy', ['--protocol', 'ext', '--foreground', 'ephemeral'], env);
    procs.push(dcTemp);
    await until(() => h.engine.selection().dataControl === true, 5000, 'ephemeral ext copy');
    await stopProc(dcTemp);
    await until(() => h.engine.selection().mimes.length === 0 && h.engine.selection().conn === 0, 5000, 'selection cleared on data-control disconnect');
    assert.equal(h.engine.selection().dataControl, undefined);
    await stopProc(primCopy);
  } finally {
    for (const p of procs) await stopProc(p);
    hl?.dispose();
    await relay.close();
  }
});
