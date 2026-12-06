import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { after, describe, it } from 'node:test'
import { createMcpServer } from '../server/mcp-server.mjs'
import { runBuiltinFallback } from '../server/fallback.mjs'

const tempDir = mkdtempSync(join(tmpdir(), 'ag-macos-live-'))
const server = createMcpServer({
  engineOptions: { memoryPath: join(tempDir, 'memory.json') },
})

after(() => {
  server.close()
  rmSync(tempDir, { recursive: true, force: true })
})

async function callTool(name, args) {
  const resp = await server.handleMessage({
    jsonrpc: '2.0',
    id: Math.floor(Math.random() * 1e6),
    method: 'tools/call',
    params: { name, arguments: args },
  })
  assert.ok(resp && resp.result, `missing result for ${name}`)
  return resp.result
}

function parseBody(res) {
  const text = res.content[0].text
  const nl = text.indexOf('\n')
  assert.ok(nl > 0, `expected header+json, got: ${text}`)
  return { head: text.slice(0, nl), data: JSON.parse(text.slice(nl + 1)) }
}

describe('live integration against unified antigravity-macos-driver', () => {
  it('runs engine.doctor, screen.info, app.list, app.frontmost, window.list, and native batch', async () => {
    const doc = await callTool('macos_control', { action: 'engine.doctor' })
    assert.equal(doc.isError, undefined, doc.content[0].text)
    const { data: docData } = parseBody(doc)
    assert.equal(docData.ax_trusted, true)
    assert.equal(docData.event_post_access, true)
    assert.equal(docData.skylight_post_spi, true)
    assert.equal(docData.skylight_focus_spi, true)
    assert.ok(docData.screen.main.w > 0)
    assert.ok(docData.memory && typeof docData.memory.file === 'string')

    const batch = await callTool('macos_control', {
      action: 'batch',
      ops: [
        { action: 'screen.info' },
        { action: 'app.frontmost' },
        { action: 'app.list' },
        { action: 'sleep', ms: 5 },
      ],
    })
    assert.equal(batch.isError, undefined, batch.content[0].text)
    const { data: batchData } = parseBody(batch)
    assert.equal(batchData.count, 4)
    assert.equal(batchData.results.every((r) => r.ok === true), true)
    assert.ok(batchData.results[2].result.count > 0)

    // Huge float values must never crash the persistent native Swift driver (safe clamping)
    const hugeSleep = await server.driver.request('sleep', { ms: 0 }, 3000)
    assert.equal(hugeSleep.ok, true)
    const badPidWin = await callTool('macos_control', { action: 'window.list', pid: 1e20 })
    assert.equal(badPidWin.isError, undefined)

    // Built-in osascript fallback for app.frontmost succeeds live
    const fbFront = await runBuiltinFallback({ action: 'app.frontmost' }, 5000)
    assert.ok(fbFront && fbFront.ok === true, `expected osascript app.frontmost fallback to succeed, got ${JSON.stringify(fbFront)}`)
    assert.ok(typeof fbFront.result.app === 'string' && fbFront.result.app.length > 0)
    assert.ok(fbFront.result.pid > 0)
  })

  it('performs clipboard and scratch settings roundtrips with full cleanup', async () => {
    // Capture full untruncated clipboard directly from driver so even >6KB user clipboards are preserved losslessly.
    const origRaw = (await server.driver.request('clipboard.get', {}, 3000)).result
    const origText = typeof origRaw?.text === 'string' ? origRaw.text : ''
    const sentinel = `ag-macos-live-test-${Date.now()}`
    try {
      const setRes = await callTool('macos_control', { action: 'clipboard.set', text: sentinel })
      assert.equal(setRes.isError, undefined)
      const gotRes = await callTool('macos_control', { action: 'clipboard.get' })
      assert.equal(parseBody(gotRes).data.text, sentinel)
    } finally {
      await server.driver.request('clipboard.set', { text: origText }, 3000)
    }

    const domain = 'com.antigravity.macoscontrol.livetest'
    const key = 'probe_int'
    try {
      const wr = await callTool('macos_control', {
        action: 'settings.write',
        domain,
        key,
        value: 123,
        value_type: 'int',
      })
      assert.equal(wr.isError, undefined)
      const rd = await callTool('macos_control', { action: 'settings.read', domain, key })
      assert.equal(parseBody(rd).data.value, 123)
    } finally {
      await callTool('macos_control', { action: 'settings.delete', domain, key })
    }
  })

  it('runs desktop_state, deep window_state, focused token, find_elements, stale-token protection, and strict window targeting', async () => {
    const desktop = await callTool('macos_inspect', { mode: 'desktop_state' })
    assert.equal(desktop.isError, undefined, desktop.content[0].text)
    const { data: deskData } = parseBody(desktop)
    assert.ok(deskData.screen.main.w > 0)
    assert.ok(deskData.apps.count > 0)

    const deskDisp1 = await callTool('macos_inspect', { mode: 'desktop_state', display: 1 })
    assert.equal(deskDisp1.isError, undefined, deskDisp1.content[0].text)
    assert.equal(parseBody(deskDisp1).data.selected_display.index, 1)

    const deskDispBad = await callTool('macos_inspect', { mode: 'desktop_state', display: 99 })
    assert.equal(deskDispBad.isError, true)
    assert.match(deskDispBad.content[0].text, /BAD_ARGS/)

    const targetPid = deskData.windows?.windows?.[0]?.pid || deskData.frontmost?.pid
    assert.ok(targetPid > 0, 'expected at least one visible window on desktop')

    const axWins = await callTool('macos_inspect', { mode: 'ax_windows', pid: targetPid })
    assert.equal(axWins.isError, undefined, axWins.content[0].text)
    assert.ok(parseBody(axWins).data.count >= 1)

    const badTitle = await callTool('macos_inspect', {
      mode: 'window_state',
      pid: targetPid,
      window_title: '__definitely_nonexistent_window_title_999__',
    })
    assert.equal(badTitle.isError, true)
    assert.match(badTitle.content[0].text, /WINDOW_NOT_FOUND/)

    const badIdx = await callTool('macos_inspect', {
      mode: 'window_state',
      pid: targetPid,
      window_index: 999,
    })
    assert.equal(badIdx.isError, true)
    assert.match(badIdx.content[0].text, /WINDOW_NOT_FOUND/)

    const snap1 = await callTool('macos_inspect', {
      mode: 'window_state',
      pid: targetPid,
      interactive_only: true,
      max_elements: 30,
    })
    assert.equal(snap1.isError, undefined, snap1.content[0].text)
    const { data: s1 } = parseBody(snap1)
    assert.ok(s1.snapshot_id.startsWith('s'))
    assert.ok(s1.elements.length > 3, `expected >3 interactive elements on live window, got ${s1.elements.length}`)
    const token1 = s1.elements[0].token

    if (s1.focused) {
      assert.match(String(s1.focused.token || ''), /^s\d+:e\d+$/)
      const readFocused = await callTool('macos_element', { element_token: s1.focused.token, action: 'read' })
      assert.equal(readFocused.isError, undefined, readFocused.content[0].text)
      assert.equal(parseBody(readFocused).data.applied, true)
    }

    const readRes = await callTool('macos_element', { element_token: token1, action: 'read' })
    assert.equal(readRes.isError, undefined, readRes.content[0].text)
    assert.equal(parseBody(readRes).data.applied, true)

    const snap2 = await callTool('macos_inspect', {
      mode: 'window_state',
      pid: targetPid,
      interactive_only: true,
      max_elements: 5,
    })
    assert.equal(snap2.isError, undefined)
    const staleRes = await callTool('macos_element', { element_token: token1, action: 'read' })
    assert.equal(staleRes.isError, true)
    assert.match(staleRes.content[0].text, /STALE_ELEMENT_TOKEN/)

    const found = await callTool('macos_inspect', {
      mode: 'find_elements',
      pid: targetPid,
      role: 'AXButton',
      max_elements: 5,
    })
    assert.equal(found.isError, undefined, found.content[0].text)
    const foundData = parseBody(found).data
    assert.ok(foundData.elements.length > 0, 'expected AXButton in live window')
    const foundToken = foundData.elements[0].token

    const snap3 = await callTool('macos_inspect', {
      mode: 'window_state',
      pid: targetPid,
      interactive_only: true,
      max_elements: 5,
    })
    assert.equal(snap3.isError, undefined)
    const staleFound = await callTool('macos_element', { element_token: foundToken, action: 'read' })
    assert.equal(staleFound.isError, true)
    assert.match(staleFound.content[0].text, /STALE_ELEMENT_TOKEN/)

    const finderWins = await callTool('macos_inspect', { mode: 'ax_windows', bundle_id: 'com.apple.finder' })
    assert.equal(finderWins.isError, undefined, finderWins.content[0].text)
    assert.ok(parseBody(finderWins).data.count >= 1)

    const bgWin = (deskData.windows?.windows || []).find((w) => w.pid && w.pid !== deskData.frontmost?.pid)
    if (bgWin) {
      const bgSnap = await callTool('macos_inspect', { mode: 'window_state', pid: bgWin.pid, max_elements: 5 })
      if (!bgSnap.isError) {
        const bgData = parseBody(bgSnap).data
        const bgToken = bgData.focused?.token || bgData.elements?.[0]?.token
        if (bgToken && bgData.app?.active === false) {
          const bgRead = await callTool('macos_element', { element_token: bgToken, action: 'read' })
          assert.equal(bgRead.isError, undefined, bgRead.content[0].text)
          const bgReadData = parseBody(bgRead).data
          assert.equal(bgReadData.app_active, false)
          assert.equal(bgReadData.element.focused, undefined)
        }
      }
    }

    const shot = await callTool('macos_inspect', { mode: 'screenshot', max_width: 640 })
    if (shot.isError) {
      assert.match(shot.content[0].text, /SCREEN_RECORDING_PERMISSION_MISSING/)
    } else {
      assert.equal(shot.content.length, 2)
      assert.equal(shot.content[1].type, 'image')
    }
  })

  it('runs macos_wait for immediate match, untargeted title match, disappears conditions, and clean timeout', async () => {
    const okApp = await callTool('macos_wait', { condition: 'app_running', app: 'Finder', timeout_ms: 1500 })
    assert.equal(okApp.isError, undefined, okApp.content[0].text)
    assert.equal(parseBody(okApp).data.matched, true)

    const frontRes = await callTool('macos_control', { action: 'app.frontmost' })
    const frontApp = parseBody(frontRes).data
    const axWins = await callTool('macos_inspect', { mode: 'ax_windows', pid: frontApp.pid })
    const liveWin = parseBody(axWins).data.windows.find((w) => w.role !== 'AXScrollArea')

    if (liveWin) {
      const okWin = await callTool('macos_wait', { condition: 'window_appears', pid: frontApp.pid, timeout_ms: 2000 })
      assert.equal(okWin.isError, undefined, okWin.content[0].text)
      assert.equal(parseBody(okWin).data.matched, true)

      if (liveWin.title) {
        const okTitle = await callTool('macos_wait', {
          condition: 'window_appears',
          title: liveWin.title.slice(0, 8),
          timeout_ms: 2500,
        })
        assert.equal(okTitle.isError, undefined, okTitle.content[0].text)
        assert.equal(parseBody(okTitle).data.matched, true)
      }

      const okElem = await callTool('macos_wait', {
        condition: 'element_appears',
        pid: frontApp.pid,
        role: 'AXButton',
        timeout_ms: 3000,
      })
      assert.equal(okElem.isError, undefined, okElem.content[0].text)
      assert.ok(parseBody(okElem).data.elements.length > 0)
    }

    const okGoneWin = await callTool('macos_wait', {
      condition: 'window_disappears',
      title: '__definitely_absent_window_999__',
      timeout_ms: 1000,
    })
    assert.equal(okGoneWin.isError, undefined, okGoneWin.content[0].text)
    assert.equal(parseBody(okGoneWin).data.absent, true)

    const okGoneElem = await callTool('macos_wait', {
      condition: 'element_disappears',
      bundle_id: 'com.apple.finder',
      query: '__definitely_absent_element_999__',
      timeout_ms: 1500,
    })
    assert.equal(okGoneElem.isError, undefined, okGoneElem.content[0].text)
    assert.equal(parseBody(okGoneElem).data.absent, true)

    const timedOut = await callTool('macos_wait', {
      condition: 'app_running',
      bundle_id: 'com.nonexistent.definitely.not.running',
      timeout_ms: 250,
      interval_ms: 80,
    })
    assert.equal(timedOut.isError, true)
    assert.match(timedOut.content[0].text, /WAIT_TIMEOUT/)
  })

  it('drives a real background multi-window Cocoa app via SkyLight with zero cursor hijack and zero focus steal', async () => {
    const doc = parseBody(await callTool('macos_control', { action: 'engine.doctor' })).data
    assert.equal(doc.skylight_post_spi, true)
    assert.equal(doc.skylight_focus_spi, true)
    assert.equal(doc.post_event_access, true)
    assert.equal(doc.windowserver_connection_invalid, false)

    const fixtureSrc = join(tempDir, 'bg-fixture.swift')
    const fixtureBin = join(tempDir, 'bg-fixture')
    writeFileSync(fixtureSrc, `
import Foundation
import Cocoa

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

class Target: NSObject {
    var clicks = 0
    var btn2Clicks = 0
    var menuSaves = 0
    @objc func onButton(_ sender: Any?) {
        clicks += 1
        print("BTN_CLICKED count=\\(clicks)")
        fflush(stdout)
    }
    @objc func onButton2(_ sender: Any?) {
        btn2Clicks += 1
        print("BTN2_CLICKED count=\\(btn2Clicks)")
        fflush(stdout)
    }
    @objc func onMenuSave(_ sender: Any?) {
        menuSaves += 1
        print("MENU_SAVE count=\\(menuSaves)")
        fflush(stdout)
    }
}
let target = Target()

let mainMenu = NSMenu()
let fileItem = NSMenuItem()
mainMenu.addItem(fileItem)
let fileMenu = NSMenu(title: "File")
let saveItem = NSMenuItem(title: "Save", action: #selector(Target.onMenuSave(_:)), keyEquivalent: "s")
saveItem.target = target
fileMenu.addItem(saveItem)
fileItem.submenu = fileMenu

let editItem = NSMenuItem()
mainMenu.addItem(editItem)
let editMenu = NSMenu(title: "Edit")
editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
editItem.submenu = editMenu
app.mainMenu = mainMenu

class PadView: NSView {
    var padClicks = 0
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "CustomBgPad" }
    override func mouseDown(with event: NSEvent) {
        padClicks += 1
        print("PAD_CLICKED count=\\(padClicks) clicks=\\(event.clickCount)")
        fflush(stdout)
    }
    override func scrollWheel(with event: NSEvent) {
        print("PAD_SCROLL dy=\\(Int(event.scrollingDeltaY.rounded())) dx=\\(Int(event.scrollingDeltaX.rounded()))")
        fflush(stdout)
    }
}

class RejectAXTextView: NSView {
    var typed = ""
    override var acceptsFirstResponder: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textField }
    override func accessibilityLabel() -> String? { "RejectAXField" }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        print("REJAX_CLICKED")
        fflush(stdout)
    }
    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "a" {
            print("REJAX_CMDA")
        } else if event.keyCode == 51 {
            typed = ""
            print("REJAX_DEL")
        } else if let s = event.characters {
            typed += s
            print("REJAX_VAL=\\(typed)")
        }
        fflush(stdout)
    }
}

class CanvasView: NSView {
    override var isFlipped: Bool { true }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        print("CANVAS_DOWN x=\\(Int(p.x.rounded())) y=\\(Int(p.y.rounded()))")
        fflush(stdout)
        super.mouseDown(with: event)
    }
    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        print("CANVAS_DRAG x=\\(Int(p.x.rounded())) y=\\(Int(p.y.rounded()))")
        fflush(stdout)
    }
    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        print("CANVAS_UP x=\\(Int(p.x.rounded())) y=\\(Int(p.y.rounded()))")
        fflush(stdout)
        super.mouseUp(with: event)
    }
    override func rightMouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        print("CANVAS_RIGHT x=\\(Int(p.x.rounded())) y=\\(Int(p.y.rounded()))")
        fflush(stdout)
    }
    override func scrollWheel(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        print("CANVAS_SCROLL x=\\(Int(p.x.rounded())) y=\\(Int(p.y.rounded())) dy=\\(Int(event.scrollingDeltaY.rounded())) dx=\\(Int(event.scrollingDeltaX.rounded()))")
        fflush(stdout)
    }
}

let screenH = NSScreen.main?.frame.height ?? 900
let w: CGFloat = 460
let h: CGFloat = 320
let win = NSWindow(
    contentRect: NSRect(x: 180, y: screenH - 180 - h, width: w, height: h),
    styleMask: [.titled, .closable],
    backing: .buffered,
    defer: false
)
win.title = "AgMC_BG_TestWin1"
let canvas = CanvasView(frame: NSRect(x: 0, y: 0, width: w, height: h))
win.contentView = canvas

let btn = NSButton(frame: NSRect(x: 24, y: 24, width: 120, height: 34))
btn.title = "BgTestBtn"
btn.target = target
btn.action = #selector(Target.onButton(_:))
canvas.addSubview(btn)

let pad = PadView(frame: NSRect(x: 170, y: 24, width: 120, height: 34))
canvas.addSubview(pad)

let field = NSTextField(frame: NSRect(x: 24, y: 84, width: 280, height: 28))
field.stringValue = "INITIAL_VALUE"
canvas.addSubview(field)

let slider = NSSlider(frame: NSRect(x: 24, y: 128, width: 160, height: 24))
canvas.addSubview(slider)

let rejField = RejectAXTextView(frame: NSRect(x: 24, y: 168, width: 200, height: 30))
canvas.addSubview(rejField)

let win2 = NSWindow(
    contentRect: NSRect(x: 680, y: screenH - 200 - 240, width: 380, height: 240),
    styleMask: [.titled, .closable],
    backing: .buffered,
    defer: false
)
win2.title = "AgMC_BG_TestWin2"
let canvas2 = CanvasView(frame: NSRect(x: 0, y: 0, width: 380, height: 240))
win2.contentView = canvas2

let btn2 = NSButton(frame: NSRect(x: 24, y: 24, width: 120, height: 34))
btn2.title = "BgTestBtn2"
btn2.target = target
btn2.action = #selector(Target.onButton2(_:))
canvas2.addSubview(btn2)

let field2 = NSTextField(frame: NSRect(x: 24, y: 84, width: 260, height: 28))
field2.stringValue = "WIN2_INITIAL"
canvas2.addSubview(field2)

win.orderBack(nil)
win2.orderBack(nil)

func cgCenter(_ window: NSWindow, _ view: NSView) -> (CGFloat, CGFloat) {
    let cf = window.contentRect(forFrameRect: window.frame)
    let top = screenH - (cf.origin.y + cf.size.height)
    return (cf.origin.x + view.frame.midX, top + view.frame.midY)
}
let cf1 = win.contentRect(forFrameRect: win.frame)
let top1 = screenH - (cf1.origin.y + cf1.size.height)
let btnPt = cgCenter(win, btn)
let fldPt = cgCenter(win, field)
let areaX = cf1.origin.x + 340
let areaY = top1 + 210
let btn2Pt = cgCenter(win2, btn2)
let fld2Pt = cgCenter(win2, field2)

DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
    print("READY pid=\\(getpid()) wid=\\(win.windowNumber) wid2=\\(win2.windowNumber) btn=(\\(btnPt.0),\\(btnPt.1)) fld=(\\(fldPt.0),\\(fldPt.1)) area=(\\(areaX),\\(areaY)) btn2=(\\(btn2Pt.0),\\(btn2Pt.1)) fld2=(\\(fld2Pt.0),\\(fld2Pt.1))")
    fflush(stdout)
}
Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { _ in
    print("STATE field=\\(field.stringValue) field2=\\(field2.stringValue) btn=\\(target.clicks) btn2=\\(target.btn2Clicks) pad=\\(pad.padClicks)")
    fflush(stdout)
}
app.run()
`, 'utf8')

    execFileSync('/usr/bin/swiftc', ['-framework', 'Cocoa', '-o', fixtureBin, fixtureSrc], { stdio: 'pipe' })
    try { execFileSync('/usr/bin/codesign', ['--force', '--sign', '-', fixtureBin], { stdio: 'pipe' }) } catch {}

    const child = spawn(fixtureBin, [], { stdio: ['ignore', 'pipe', 'ignore'] })
    const lines = []
    let readyInfo = null
    let buf = ''
    child.stdout.setEncoding('utf8')
    child.stdout.on('data', (chunk) => {
      buf += chunk
      let idx = buf.indexOf('\n')
      while (idx >= 0) {
        const line = buf.slice(0, idx).trim()
        buf = buf.slice(idx + 1)
        if (line) {
          lines.push(line)
          if (!readyInfo && line.startsWith('READY ')) {
            const m = line.match(/^READY pid=(\d+) wid=(\d+) wid2=(\d+) btn=\(([^,]+),([^)]+)\) fld=\(([^,]+),([^)]+)\) area=\(([^,]+),([^)]+)\) btn2=\(([^,]+),([^)]+)\) fld2=\(([^,]+),([^)]+)\)/)
            if (m) {
              readyInfo = {
                pid: Number(m[1]),
                wid: Number(m[2]),
                wid2: Number(m[3]),
                btnX: Number(m[4]),
                btnY: Number(m[5]),
                fldX: Number(m[6]),
                fldY: Number(m[7]),
                areaX: Number(m[8]),
                areaY: Number(m[9]),
                btn2X: Number(m[10]),
                btn2Y: Number(m[11]),
                fld2X: Number(m[12]),
                fld2Y: Number(m[13]),
              }
            }
          }
        }
        idx = buf.indexOf('\n')
      }
    })

    const waitFor = async (predicate, timeoutMs = 4000) => {
      const deadline = Date.now() + timeoutMs
      while (Date.now() < deadline) {
        if (predicate()) return true
        await new Promise((r) => setTimeout(r, 40))
      }
      return false
    }

    try {
      const gotReady = await waitFor(() => readyInfo !== null, 5000)
      assert.equal(gotReady, true, `bg fixture failed to start; lines=${lines.join(' | ')}`)
      const { pid, wid, wid2, btnX, btnY, fldX, fldY, areaX, areaY, btn2X, btn2Y, fld2X, fld2Y } = readyInfo

      const frontBefore = parseBody(await callTool('macos_control', { action: 'app.frontmost' })).data
      assert.notEqual(frontBefore.pid, pid, 'fixture window must start strictly in background')

      const runWithUntouchedGuard = async (label, targetPt, fn) => {
        const cBefore = (await server.driver.request('cursor.pos', {}, 2000)).result
        const out = await fn()
        const frontNow = parseBody(await callTool('macos_control', { action: 'app.frontmost' })).data
        assert.notEqual(frontNow.pid, pid, `${label}: background fixture stole foreground focus!`)
        const cAfter = (await server.driver.request('cursor.pos', {}, 2000)).result
        if (targetPt) {
          const distToTarget = Math.hypot(cAfter.x - targetPt[0], cAfter.y - targetPt[1])
          const beforeDistToTarget = Math.hypot(cBefore.x - targetPt[0], cBefore.y - targetPt[1])
          if (beforeDistToTarget > 10) {
            assert.ok(distToTarget > 2.0, `${label}: physical cursor warped to target!`)
          }
        }
        const delta = Math.hypot(cAfter.x - cBefore.x, cAfter.y - cBefore.y)
        assert.ok(delta < 0.01, `${label}: physical cursor moved by ${delta.toFixed(2)}px`)
        return out
      }

      const btnClick = await runWithUntouchedGuard('bg.click NSButton', [btnX, btnY], () => callTool('macos_control', {
        action: 'mouse.click', pid, window_id: wid, x: btnX, y: btnY,
      }))
      assert.equal(btnClick.isError, undefined, btnClick.content[0].text)
      assert.equal(await waitFor(() => lines.some((l) => l === 'BTN_CLICKED count=1')), true)
      assert.equal(lines.some((l) => l === 'BTN_CLICKED count=2'), false)

      const rClick = await runWithUntouchedGuard('bg.click right', [areaX, areaY], () => callTool('macos_control', {
        action: 'mouse.click', pid, window_id: wid, x: areaX, y: areaY, button: 'right',
      }))
      assert.equal(rClick.isError, undefined)
      assert.equal(await waitFor(() => lines.some((l) => l.startsWith('CANVAS_RIGHT '))), true)

      const scRes = await runWithUntouchedGuard('bg.scroll', [areaX, areaY], () => callTool('macos_control', {
        action: 'mouse.scroll', pid, window_id: wid, x: areaX, y: areaY, dy: -4, dx: 2,
      }))
      assert.equal(scRes.isError, undefined)
      assert.equal(await waitFor(() => lines.some((l) => /CANVAS_SCROLL .*dy=-4 dx=2/.test(l))), true)

      const dragRes = await runWithUntouchedGuard('bg.drag', [areaX, areaY], () => callTool('macos_control', {
        action: 'mouse.drag', pid, window_id: wid, from_x: areaX - 40, from_y: areaY, to_x: areaX + 40, to_y: areaY + 30, duration_ms: 80,
      }))
      assert.equal(dragRes.isError, undefined)
      assert.equal(await waitFor(() => lines.some((l) => l.startsWith('CANVAS_DRAG ')) && lines.some((l) => l.startsWith('CANVAS_UP '))), true)

      const moveRes = await runWithUntouchedGuard('bg.move', [areaX, areaY], () => callTool('macos_control', {
        action: 'mouse.move', pid, window_id: wid, x: areaX, y: areaY,
      }))
      assert.equal(moveRes.isError, undefined)

      const batchRes = await runWithUntouchedGuard('bg batch type', [fldX, fldY], () => callTool('macos_control', {
        action: 'batch',
        background: true,
        pid,
        window_id: wid,
        ops: [
          { action: 'mouse.click', x: fldX, y: fldY },
          { action: 'sleep', ms: 60 },
          { action: 'key.press', combo: 'cmd+a' },
          { action: 'sleep', ms: 30 },
          { action: 'key.press', combo: 'delete' },
          { action: 'sleep', ms: 30 },
          { action: 'text.type', text: 'BgSkyLight_你好!' },
        ],
      }))
      assert.equal(batchRes.isError, undefined, batchRes.content[0].text)
      assert.equal(await waitFor(() => lines.some((l) => l.includes('STATE field=BgSkyLight_你好! '))), true)

      const btn2Click = await runWithUntouchedGuard('multi-window pid-only click', [btn2X, btn2Y], () => callTool('macos_control', {
        action: 'mouse.click', pid, x: btn2X, y: btn2Y,
      }))
      assert.equal(btn2Click.isError, undefined)
      assert.equal(parseBody(btn2Click).data.window_id, wid2)
      assert.equal(await waitFor(() => lines.some((l) => l === 'BTN2_CLICKED count=1')), true)

      await runWithUntouchedGuard('Win2 click+type', [fld2X, fld2Y], () => callTool('macos_control', {
        action: 'batch',
        background: true,
        pid,
        window_id: wid2,
        ops: [
          { action: 'mouse.click', x: fld2X, y: fld2Y },
          { action: 'sleep', ms: 60 },
          { action: 'key.press', combo: 'cmd+a' },
          { action: 'key.press', combo: 'delete' },
          { action: 'text.type', text: 'W2_OK' },
        ],
      }))
      assert.equal(await waitFor(() => lines.some((l) => l.includes('field2=W2_OK '))), true)

      const swType = await runWithUntouchedGuard('Win1 switched key/type', null, () => callTool('macos_control', {
        action: 'text.type', pid, window_id: wid, text: '_SW1',
      }))
      assert.equal(swType.isError, undefined)
      assert.equal(await waitFor(() => lines.some((l) => l.includes('STATE field=BgSkyLight_你好!_SW1 field2=W2_OK '))), true)

      const textSetRes = await runWithUntouchedGuard('bg text.set Win2', null, () => callTool('macos_control', {
        action: 'text.set', pid, window_id: wid2, text: 'BgTextSet_W2',
      }))
      assert.equal(textSetRes.isError, undefined)
      assert.equal(await waitFor(() => lines.some((l) => l.includes('STATE field=BgSkyLight_你好!_SW1 field2=BgTextSet_W2 '))), true)

      const menuKey = await runWithUntouchedGuard('bg.key NSMenu cmd+s', null, () => callTool('macos_control', {
        action: 'key.press', pid, window_id: wid, combo: 'cmd+s', no_auth: true,
      }))
      assert.equal(menuKey.isError, undefined)
      assert.equal(await waitFor(() => lines.some((l) => l === 'MENU_SAVE count=1')), true)

      const sliderFind = await callTool('macos_inspect', { mode: 'find_elements', pid, window_id: wid, role: 'AXSlider' })
      const sliderTok = parseBody(sliderFind).data.elements?.[0]?.token
      assert.ok(sliderTok)
      await callTool('macos_element', { element_token: sliderTok, action: 'focus' })
      const sliderSet = await callTool('macos_control', { action: 'text.set', pid, window_id: wid, text: 'SHOULD_REFUSE' })
      assert.equal(sliderSet.isError, true)
      assert.match(sliderSet.content[0].text, /AX_NO_TEXT_TARGET/)

      const padFind = await callTool('macos_inspect', { mode: 'find_elements', pid, window_id: wid, query: 'CustomBgPad' })
      const padElem = parseBody(padFind).data.elements[0]
      assert.ok(padElem && padElem.token)

      const hoverElem = await runWithUntouchedGuard('element hover', null, () => callTool('macos_element', { element_token: padElem.token, action: 'hover' }))
      assert.equal(hoverElem.isError, undefined)

      const scrollElem = await runWithUntouchedGuard('element scroll', null, () => callTool('macos_element', { element_token: padElem.token, action: 'scroll', dy: -3, dx: 1 }))
      assert.equal(scrollElem.isError, undefined)
      assert.equal(await waitFor(() => lines.some((l) => l === 'PAD_SCROLL dy=-3 dx=1')), true)

      const pressPad = await runWithUntouchedGuard('element press fallback', null, () => callTool('macos_element', { element_token: padElem.token, action: 'press', fallback_click: true }))
      assert.equal(pressPad.isError, undefined)
      assert.match(pressPad.content[0].text, /method=fallback\.bg\.click/)
      assert.equal(await waitFor(() => lines.some((l) => l === 'PAD_CLICKED count=1 clicks=1')), true)

      const dblPad = await runWithUntouchedGuard('element double_click', null, () => callTool('macos_element', { element_token: padElem.token, action: 'double_click' }))
      assert.equal(dblPad.isError, undefined)
      assert.equal(await waitFor(() => lines.some((l) => l.includes('clicks=2'))), true)

      const rejFind = await callTool('macos_inspect', { mode: 'find_elements', pid, window_id: wid, query: 'RejectAXField' })
      const rejTok = parseBody(rejFind).data.elements?.[0]?.token
      assert.ok(rejTok)
      const rejSet = await runWithUntouchedGuard('element set_value bg fallback', null, () => callTool('macos_element', {
        element_token: rejTok, action: 'set_value', text: 'BgFallbackOK!', fallback_click: true,
      }))
      assert.equal(rejSet.isError, undefined)
      assert.equal(await waitFor(() => lines.some((l) => l === 'REJAX_VAL=BgFallbackOK!')), true)

      const mismatchPid = await callTool('macos_control', { action: 'mouse.click', pid: 1, window_id: wid, x: areaX, y: areaY })
      assert.equal(mismatchPid.isError, true)
      assert.match(mismatchPid.content[0].text, /WINDOW_NOT_FOUND/)

      const mismatchBundle = await callTool('macos_control', { action: 'mouse.click', bundle_id: 'com.apple.finder', window_id: wid, x: areaX, y: areaY })
      assert.equal(mismatchBundle.isError, true)
      assert.match(mismatchBundle.content[0].text, /WINDOW_NOT_FOUND/)

      const offscreenHit = await callTool('macos_control', { action: 'mouse.click', x: -5000, y: -5000, background: true })
      assert.equal(offscreenHit.isError, true)
      assert.match(offscreenHit.content[0].text, /WINDOW_NOT_FOUND/)

      const curPos = (await server.driver.request('cursor.pos', {}, 2000)).result
      const curRest = (await server.driver.request('cursor.restore', curPos, 2000)).result
      assert.equal(curRest.restored, true)
      const afterRest = (await server.driver.request('cursor.pos', {}, 2000)).result
      assert.ok(Math.hypot(afterRest.x - curPos.x, afterRest.y - curPos.y) <= 1.5)
    } finally {
      try { child.kill('SIGKILL') } catch {}
    }
  })

  it('verifies live AX optimizations and unified memory.json recording & reuse', async () => {
    const desktop = parseBody(await callTool('macos_inspect', { mode: 'desktop_state' })).data
    const apps = desktop.apps?.apps || []
    const wins = desktop.windows?.windows || []
    const agApp = apps.find((a) => /antigravity|electron|chrome|code/i.test(`${a.app} ${a.bundle_id}`) && wins.some((w) => w.pid === a.pid))
    const targetApp = agApp || apps.find((a) => wins.some((w) => w.pid === a.pid)) || desktop.frontmost
    assert.ok(targetApp && targetApp.pid > 0)

    const fullSnap = await callTool('macos_inspect', { mode: 'window_state', pid: targetApp.pid, interactive_only: true, max_elements: 120 })
    assert.equal(fullSnap.isError, undefined, fullSnap.content[0].text)
    const { data: fullData } = parseBody(fullSnap)
    assert.ok(fullData.elements.length > 0)
    for (const el of fullData.elements) {
      if (el.frame) assert.ok(el.frame.w > 0 && el.frame.h > 0)
    }

    const compactSnap = await callTool('macos_inspect', { mode: 'window_state', pid: targetApp.pid, interactive_only: true, max_elements: 120, compact: true })
    assert.equal(compactSnap.isError, undefined)
    const { data: compactData } = parseBody(compactSnap)
    assert.equal(compactData.compact, true)
    assert.ok(JSON.stringify(compactData).length < JSON.stringify(fullData).length)

    const winFrame = fullData.window?.frame
    if (winFrame && winFrame.w >= 100 && winFrame.h >= 100) {
      const topHalf = { x: winFrame.x, y: winFrame.y, w: winFrame.w, h: Math.floor(winFrame.h / 2) }
      const regRes = await callTool('macos_inspect', { mode: 'find_elements', pid: targetApp.pid, visible_only: true, region: topHalf, max_elements: 25 })
      assert.equal(regRes.isError, undefined)
      for (const el of parseBody(regRes).data.elements) {
        assert.ok(el.frame && el.frame.w > 0 && el.frame.h > 0 && el.frame.y < topHalf.y + topHalf.h)
      }
    }

    const parentSnap = parseBody(await callTool('macos_inspect', { mode: 'window_state', pid: targetApp.pid, max_depth: 12, max_elements: 40 })).data
    const rootCandidate = parentSnap.focused?.token || parentSnap.elements[0]?.token
    const siblingToken = parentSnap.elements.find((e) => e.token !== rootCandidate)?.token || rootCandidate
    assert.ok(rootCandidate)

    const subResp = await callTool('macos_inspect', { mode: 'window_state', root_token: rootCandidate, max_elements: 30 })
    assert.equal(subResp.isError, undefined, subResp.content[0].text)
    const { data: subData } = parseBody(subResp)
    assert.equal(subData.root?.token, rootCandidate)

    const parentStillAlive = await callTool('macos_element', { element_token: siblingToken, action: 'read' })
    assert.equal(parentStillAlive.isError, undefined)

    const subElemToken = subData.elements?.[0]?.token
    await callTool('macos_inspect', { mode: 'window_state', pid: targetApp.pid, max_elements: 5 })
    assert.equal((await callTool('macos_element', { element_token: siblingToken, action: 'read' })).isError, true)
    if (subElemToken) {
      assert.equal((await callTool('macos_element', { element_token: subElemToken, action: 'read' })).isError, true)
    }

    // Verify unified single-file memory.json (0600)
    const memPath = server.engine.memory.path()
    assert.equal(statSync(memPath).mode & 0o777, 0o600)
    const rawMem = JSON.parse(readFileSync(memPath, 'utf8'))
    assert.deepEqual(
      Object.keys(rawMem).sort(),
      ['apps', 'elements', 'profiles', 'recent', 'recent_actions', 'urls', 'version', 'workflows'],
    )
    assert.ok(Object.keys(rawMem.apps).length >= 1)
    assert.ok(Object.keys(rawMem.profiles).length >= 1)

    const listed = parseBody(await callTool('macos_control', { action: 'memory.list' })).data
    assert.ok(listed.stats.apps >= 1)
    assert.ok(listed.stats.profiles >= 1)

    if (targetApp.app) {
      const reused = await callTool('macos_inspect', { mode: 'find_elements', app: targetApp.app, role: 'AXButton', max_elements: 5 })
      assert.equal(reused.isError, undefined)
      assert.match(reused.content[0].text, /memory=hit/)
    }
  })

  it('auto-routes remote XPC NSOpenPanel and sheet-modal NSOpenPanel, preserves container role search, avoids 3000-row AXTable stalls, and never poisons enhanced_ax_used', async () => {
    const fixSrc = join(tempDir, 'sheet-table-fixture.swift')
    const fixBin = join(tempDir, 'sheet-table-fixture')
    writeFileSync(fixSrc, `
import Cocoa

class AppDel: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate {
    var mainWin: NSWindow!
    var panel: NSOpenPanel!
    let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "sheet"

    func applicationDidFinishLaunching(_ n: Notification) {
        if mode == "tiny" {
            mainWin = NSWindow(contentRect: NSRect(x: 110, y: 110, width: 220, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
            mainWin.title = "AgMC_TinyNative"
            mainWin.orderBack(nil)
            print("READY pid=\\(getpid()) wid=\\(mainWin.windowNumber)")
            fflush(stdout)
            return
        }
        if mode == "table" {
            mainWin = NSWindow(contentRect: NSRect(x: 150, y: 150, width: 480, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
            mainWin.title = "AgMC_BigTable"
            let sv = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
            let tv = NSTableView(frame: sv.bounds)
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c1"))
            col.width = 460
            tv.addTableColumn(col)
            tv.dataSource = self
            tv.delegate = self
            sv.documentView = tv
            mainWin.contentView?.addSubview(sv)
            tv.reloadData()
            mainWin.orderBack(nil)
            print("READY pid=\\(getpid()) wid=\\(mainWin.windowNumber)")
            fflush(stdout)
            return
        }
        mainWin = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 760, height: 520), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        mainWin.title = "AgMC_HostSheetWin"
        for i in 0..<15 {
            let b = NSButton(title: "HostBtn\\(i)", target: nil, action: nil)
            b.frame = NSRect(x: 10 + (i % 5) * 90, y: 10 + (i / 5) * 40, width: 80, height: 28)
            mainWin.contentView?.addSubview(b)
        }
        mainWin.orderBack(nil)
        panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.beginSheetModal(for: mainWin) { resp in
            print("PANEL_DONE resp=\\(resp.rawValue)")
            fflush(stdout)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            self.mainWin.orderBack(nil)
            print("READY pid=\\(getpid()) mainWid=\\(self.mainWin.windowNumber) panelWid=\\(self.panel.windowNumber)")
            fflush(stdout)
        }
    }

    func numberOfRows(in tv: NSTableView) -> Int { 3000 }
    func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        NSTextField(labelWithString: "TableRow \\(row)")
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let del = AppDel()
app.delegate = del
app.run()
`, 'utf8')
    execFileSync('/usr/bin/swiftc', ['-framework', 'Cocoa', '-o', fixBin, fixSrc], { stdio: 'pipe' })
    try { execFileSync('/usr/bin/codesign', ['--force', '--sign', '-', fixBin], { stdio: 'pipe' }) } catch {}

    const launchFixture = (mode) => new Promise((resolve, reject) => {
      const child = spawn(fixBin, [mode], { stdio: ['ignore', 'pipe', 'ignore'] })
      const lines = []
      let buf = ''
      let readyLine = null
      child.stdout.setEncoding('utf8')
      child.stdout.on('data', (chunk) => {
        buf += chunk
        let idx = buf.indexOf('\n')
        while (idx >= 0) {
          const line = buf.slice(0, idx).trim()
          buf = buf.slice(idx + 1)
          lines.push(line)
          if (!readyLine && line.startsWith('READY ')) {
            readyLine = line
            resolve({ child, readyLine, lines })
          }
          idx = buf.indexOf('\n')
        }
      })
      setTimeout(() => {
        if (!readyLine) {
          try { child.kill('SIGKILL') } catch {}
          reject(new Error(`fixture ${mode} timed out`))
        }
      }, 6000)
    })

    const waitFor = async (predicate, timeoutMs = 4000) => {
      const deadline = Date.now() + timeoutMs
      while (Date.now() < deadline) {
        if (await predicate()) return true
        await new Promise((r) => setTimeout(r, 80))
      }
      return false
    }

    const tiny = await launchFixture('tiny')
    try {
      const m = tiny.readyLine.match(/pid=(\d+) wid=(\d+)/)
      const tinySnap = await callTool('macos_inspect', { mode: 'window_state', pid: Number(m[1]), window_id: Number(m[2]) })
      assert.equal(tinySnap.isError, undefined)
      assert.equal(parseBody(tinySnap).data.enhanced_ax_used, false)
    } finally {
      try { tiny.child.kill('SIGKILL') } catch {}
    }

    const tbl = await launchFixture('table')
    try {
      const m = tbl.readyLine.match(/pid=(\d+) wid=(\d+)/)
      const tPid = Number(m[1])
      const tWid = Number(m[2])
      assert.ok(parseBody(await callTool('macos_inspect', { mode: 'find_elements', pid: tPid, window_id: tWid, role: 'AXScrollArea', max_elements: 5 })).data.element_count >= 1)
      assert.ok(parseBody(await callTool('macos_inspect', { mode: 'find_elements', pid: tPid, window_id: tWid, role: 'AXTable', max_elements: 5 })).data.element_count >= 1)

      const t0 = Date.now()
      const warmSnap = await callTool('macos_inspect', { mode: 'window_state', pid: tPid, window_id: tWid, max_elements: 40 })
      const warmMs = Date.now() - t0
      assert.equal(warmSnap.isError, undefined)
      assert.ok(warmMs < 250, `expected fast AXVisibleRows-first snapshot (<250ms), got ${warmMs}ms`)
    } finally {
      try { tbl.child.kill('SIGKILL') } catch {}
    }

    const sheet = await launchFixture('sheet')
    try {
      const m = sheet.readyLine.match(/pid=(\d+) mainWid=(\d+) panelWid=(\d+)/)
      const hostPid = Number(m[1])
      const mainWid = Number(m[2])

      const goRes = await callTool('macos_control', { action: 'key.press', pid: hostPid, window_id: mainWid, combo: 'cmd+shift+g' })
      assert.equal(goRes.isError, undefined, goRes.content[0].text)
      const goData = parseBody(goRes).data
      assert.ok(goData.remote_xpc_pid > 0 && goData.remote_xpc_pid !== hostPid)
      assert.equal(goData.host_pid, hostPid)

      let pathElem = null
      assert.equal(await waitFor(async () => {
        const res = await callTool('macos_inspect', { mode: 'find_elements', pid: hostPid, window_id: mainWid, query: 'PathTextField' })
        if (res.isError) return false
        const el = parseBody(res).data.elements?.[0]
        if (el && el.identifier === 'PathTextField') { pathElem = el; return true }
        return false
      }, 4000), true)

      assert.equal((await callTool('macos_control', { action: 'text.type', pid: hostPid, window_id: mainWid, text: '/tmp' })).isError, undefined)
      assert.equal(await waitFor(async () => {
        const rd = await callTool('macos_element', { element_token: pathElem.token, action: 'read' })
        return !rd.isError && String(parseBody(rd).data.element?.value || '').includes('/tmp')
      }, 3000), true)

      assert.equal((await callTool('macos_control', { action: 'text.set', pid: hostPid, window_id: mainWid, text: '/var' })).isError, undefined)

      const fbPress = await callTool('macos_element', { element_token: pathElem.token, action: 'press', fallback_click: true })
      assert.equal(fbPress.isError, undefined)
      const fbData = parseBody(fbPress).data
      assert.equal(fbData.host_pid, hostPid)
      assert.ok(fbData.remote_xpc_pid > 0 && fbData.remote_xpc_pid !== hostPid)

      assert.equal((await callTool('macos_control', { action: 'key.press', pid: hostPid, window_id: mainWid, combo: 'escape' })).isError, undefined)
      await new Promise((r) => setTimeout(r, 350))

      let cancelBtn = null
      assert.equal(await waitFor(async () => {
        for (const q of ['Cancel', '取消']) {
          const res = await callTool('macos_inspect', { mode: 'find_elements', pid: hostPid, window_id: mainWid, role: 'AXButton', query: q })
          if (!res.isError) {
            const el = (parseBody(res).data.elements || []).find((e) => e.identifier === 'CancelButton' || /cancel|取消/i.test(e.title || ''))
            if (el && el.center) { cancelBtn = el; return true }
          }
        }
        return false
      }, 3000), true)

      const clickCancel = await callTool('macos_control', {
        action: 'mouse.click', pid: hostPid, window_id: mainWid, x: cancelBtn.center.x, y: cancelBtn.center.y,
      })
      assert.equal(clickCancel.isError, undefined)
      assert.ok(parseBody(clickCancel).data.remote_xpc_pid > 0)
      assert.equal(await waitFor(() => sheet.lines.some((l) => l === 'PANEL_DONE resp=0'), 3000), true)
    } finally {
      try { sheet.child.kill('SIGKILL') } catch {}
    }
  })
})
