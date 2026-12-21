// Renders Portoid's app icon (variant Q = dark, QL = light). Usage: swift Support/make-icon.swift <out.png> [size]
// A phone screen as a Mac window (traffic lights, app tiles), with a second window behind it,
// on a teal-to-indigo tile shaped like other macOS icons.
import AppKit

let args = CommandLine.arguments
let out = args.count > 1 ? args[1] : "icon.png"
let S = CGFloat(args.count > 2 ? Double(args[2])! : 1024)
let k = S / 1024

let cs = CGColorSpace(name: CGColorSpace.displayP3)!
let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.scaleBy(x: k, y: k)

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [CGFloat((hex >> 16) & 0xff) / 255, CGFloat((hex >> 8) & 0xff) / 255,
                                         CGFloat(hex & 0xff) / 255, a])!
}
func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    // Continuous-ish corners (squircle-like), as macOS draws icons.
    let p = CGMutablePath()
    let c = radius * 1.28, x0 = r.minX, x1 = r.maxX, y0 = r.minY, y1 = r.maxY
    p.move(to: CGPoint(x: x0 + c, y: y0))
    p.addLine(to: CGPoint(x: x1 - c, y: y0))
    p.addCurve(to: CGPoint(x: x1, y: y0 + c), control1: CGPoint(x: x1 - c * 0.25, y: y0), control2: CGPoint(x: x1, y: y0 + c * 0.25))
    p.addLine(to: CGPoint(x: x1, y: y1 - c))
    p.addCurve(to: CGPoint(x: x1 - c, y: y1), control1: CGPoint(x: x1, y: y1 - c * 0.25), control2: CGPoint(x: x1 - c * 0.25, y: y1))
    p.addLine(to: CGPoint(x: x0 + c, y: y1))
    p.addCurve(to: CGPoint(x: x0, y: y1 - c), control1: CGPoint(x: x0 + c * 0.25, y: y1), control2: CGPoint(x: x0, y: y1 - c * 0.25))
    p.addLine(to: CGPoint(x: x0, y: y0 + c))
    p.addCurve(to: CGPoint(x: x0 + c, y: y0), control1: CGPoint(x: x0, y: y0 + c * 0.25), control2: CGPoint(x: x0 + c * 0.25, y: y0))
    p.closeSubpath()
    return p
}
func gradient(_ path: CGPath, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    ctx.saveGState(); ctx.addPath(path); ctx.clip()
    let g = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

let v = args.count > 3 ? args[3] : "A"
// FULLBLEED=1: the art fills the whole square, for Icon Composer (.icon), where macOS draws the tile.
let fullBleed = ProcessInfo.processInfo.environment["FULLBLEED"] != nil
let tile = fullBleed ? CGRect(x: 0, y: 0, width: 1024, height: 1024) : CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = fullBleed ? CGPath(rect: tile, transform: nil) : rounded(tile, 185)
if fullBleed {  // keep the art's size relative to the tile: the tile was 824 of 1024
    ctx.translateBy(x: 512, y: 512); ctx.scaleBy(x: 1024 / 824, y: 1024 / 824); ctx.translateBy(x: -512, y: -512)
}
func shadowTile(_ c: UInt32) {
    if fullBleed { fill(tilePath, color(c)); return }
    ctx.saveGState(); ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: color(0x000000, 0.35))
    ctx.addPath(tilePath); ctx.setFillColor(color(c)); ctx.fillPath(); ctx.restoreGState()
}
func fill(_ p: CGPath, _ c: CGColor) { ctx.addPath(p); ctx.setFillColor(c); ctx.fillPath() }
func stroke(_ p: CGPath, _ c: CGColor, _ w: CGFloat) { ctx.addPath(p); ctx.setStrokeColor(c); ctx.setLineWidth(w); ctx.strokePath() }
func shadowed(_ blur: CGFloat, _ a: CGFloat, _ body: () -> Void) {
    ctx.saveGState(); ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: blur, color: color(0x000000, a)); body(); ctx.restoreGState()
}

func lights(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ gap: CGFloat) {
    for (i, c) in [0xff5f57, 0xfebc2e, 0x28c840].enumerated() as EnumeratedSequence<[UInt32]> {
        let cx = x + CGFloat(i) * gap
        fill(CGPath(ellipseIn: CGRect(x: cx - r, y: y - r, width: 2 * r, height: 2 * r), transform: nil), color(c))
    }
}
func glass(_ r: CGRect, _ rad: CGFloat) {
    ctx.saveGState(); ctx.addPath(rounded(r, rad)); ctx.clip()
    let p = CGMutablePath(); p.move(to: CGPoint(x: r.minX, y: r.maxY)); p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
    p.addLine(to: CGPoint(x: r.minX, y: r.minY + r.height * 0.4)); p.closeSubpath()
    fill(p, color(0xffffff, 0.14)); ctx.restoreGState()
}
// Two panes split by a mullion (the original app name), inside a frame; panes green|blue.
func splitWindow(frame f: CGRect, frameRadius: CGFloat, inset: CGFloat, bar: CGFloat, frameColor: UInt32,
                 left: [UInt32], right: [UInt32], withLights: Bool) {
    shadowed(44, 0.32) { fill(rounded(f, frameRadius), color(frameColor)) }
    let inner = f.insetBy(dx: inset, dy: inset)
    let pw = (inner.width - bar) / 2
    let lr = CGRect(x: inner.minX, y: inner.minY, width: pw, height: inner.height)
    let rr = CGRect(x: inner.minX + pw + bar, y: inner.minY, width: pw, height: inner.height)
    let pr = frameRadius - inset
    gradient(rounded(lr, pr), left.map { color($0) }, from: CGPoint(x: lr.minX, y: lr.maxY), to: CGPoint(x: lr.maxX, y: lr.minY))
    gradient(rounded(rr, pr), right.map { color($0) }, from: CGPoint(x: rr.minX, y: rr.maxY), to: CGPoint(x: rr.maxX, y: rr.minY))
    glass(lr, pr); glass(rr, pr)
    if withLights { lights(lr.minX + pr * 0.75 + 8, lr.maxY - pr * 0.75 - 8, 15, 42) }
}
let green = [0x5ff2b6, 0x13a57a] as [UInt32], blue = [0x6db7ff, 0x2f62e0] as [UInt32]
func graphite() {
    shadowTile(0x1d1f24)
    gradient(tilePath, [color(0x3a3f4a), color(0x16181d)], from: CGPoint(x: 512, y: 924), to: CGPoint(x: 512, y: 100))
}
func silver() {
    shadowTile(0xe9ecf2)
    gradient(tilePath, [color(0xffffff), color(0xdfe3ea)], from: CGPoint(x: 512, y: 924), to: CGPoint(x: 512, y: 100))
}
func pane(_ r: CGRect, _ rad: CGFloat, _ cs: [UInt32]) {
    gradient(rounded(r, rad), cs.map { color($0) }, from: CGPoint(x: r.minX, y: r.maxY), to: CGPoint(x: r.maxX, y: r.minY))
    glass(r, rad)
}
let vivid = [0x7a5cff, 0x2fb8ff, 0x2ee6a8] as [UInt32]
func phone(_ cx: CGFloat, _ cy: CGFloat, _ w: CGFloat, _ h: CGFloat, _ angle: CGFloat, _ cs: [UInt32], titleBar: Bool, frame: UInt32 = 0x0c0d10) {
    ctx.saveGState(); ctx.translateBy(x: cx, y: cy); ctx.rotate(by: angle)
    let body = CGRect(x: -w / 2, y: -h / 2, width: w, height: h)
    shadowed(56, 0.45) { fill(rounded(body, w * 0.22), color(frame)) }
    let scr = body.insetBy(dx: w * 0.055, dy: w * 0.055)
    let rad = w * 0.17
    if titleBar {
        // Screen with a darker title-bar strip on top, as Portoid's windows look.
        pane(scr, rad, cs)
        ctx.saveGState(); ctx.addPath(rounded(scr, rad)); ctx.clip()
        fill(CGPath(rect: CGRect(x: scr.minX, y: scr.maxY - w * 0.2, width: scr.width, height: w * 0.2), transform: nil), color(0x000000, 0.28))
        ctx.restoreGState()
        lights(scr.minX + w * 0.13, scr.maxY - w * 0.1, w * 0.042, w * 0.12)
    } else {
        pane(scr, rad, cs)
        lights(scr.minX + w * 0.15, scr.maxY - w * 0.15, w * 0.045, w * 0.12)
    }
    ctx.restoreGState()
}
func glowBehind(_ c: UInt32) {
    ctx.saveGState(); ctx.addPath(tilePath); ctx.clip()
    let g = CGGradient(colorsSpace: cs, colors: [color(c, 0.55), color(c, 0)] as CFArray, locations: nil)!
    ctx.drawRadialGradient(g, startCenter: CGPoint(x: 512, y: 540), startRadius: 0, endCenter: CGPoint(x: 512, y: 540), endRadius: 420, options: [])
    ctx.restoreGState()
}
// A robot head: dome with antennae and two eyes. (cx, base y), width.
func robot(_ cx: CGFloat, _ by: CGFloat, _ w: CGFloat, _ c: UInt32, eye: UInt32, _ angle: CGFloat = 0) {
    ctx.saveGState(); ctx.translateBy(x: cx, y: by); ctx.rotate(by: angle)
    let r = w / 2
    let dome = CGMutablePath()
    dome.move(to: CGPoint(x: -r, y: 0))
    dome.addArc(center: .zero, radius: r, startAngle: .pi, endAngle: 0, clockwise: true)
    dome.closeSubpath()
    ctx.setLineCap(.round)
    for s in [CGFloat(-1), 1] {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: s * r * 0.45, y: r * 0.8))
        p.addLine(to: CGPoint(x: s * r * 0.72, y: r * 1.25))
        stroke(p, color(c), w * 0.07)
    }
    shadowed(20, 0.25) { fill(dome, color(c)) }
    for s in [CGFloat(-1), 1] {
        let e = w * 0.085
        fill(CGPath(ellipseIn: CGRect(x: s * r * 0.42 - e, y: r * 0.42 - e, width: 2 * e, height: 2 * e), transform: nil), color(eye))
    }
    ctx.restoreGState()
}
func screenRect(_ w: CGFloat, _ h: CGFloat, _ cy: CGFloat = 512) -> CGRect {
    CGRect(x: 512 - w / 2, y: cy - h / 2, width: w, height: h).insetBy(dx: w * 0.055, dy: w * 0.055)
}
switch v {
case "Q":
    // Robot peeking up from the bottom of the screen.
    graphite(); glowBehind(0x2fb8ff)
    phone(512, 512, 410, 700, 0, vivid, titleBar: true)
    let scr = screenRect(410, 700)
    ctx.saveGState(); ctx.addPath(rounded(scr, 410 * 0.17)); ctx.clip()
    robot(512, scr.minY, 250, 0xffffff, eye: 0x2a6fd6)
    ctx.restoreGState()
case "QL":
    // Q, light: silver tile, graphite phone body, no glow.
    silver()
    phone(512, 512, 410, 700, 0, vivid, titleBar: true, frame: 0x2a2d34)
    let scr = screenRect(410, 700)
    ctx.saveGState(); ctx.addPath(rounded(scr, 410 * 0.17)); ctx.clip()
    robot(512, scr.minY, 250, 0xffffff, eye: 0x2a6fd6)
    ctx.restoreGState()
case "FG":
    // Foreground only (transparent background): the phone and robot, for Icon Composer's layer.
    phone(512, 512, 410, 700, 0, vivid, titleBar: true, frame: 0x1a1c21)
    let scr = screenRect(410, 700)
    ctx.saveGState(); ctx.addPath(rounded(scr, 410 * 0.17)); ctx.clip()
    robot(512, scr.minY, 250, 0xffffff, eye: 0x2a6fd6)
    ctx.restoreGState()
case "R":
    // Robot centred on the screen, like an app's splash.
    graphite(); glowBehind(0x2fb8ff)
    phone(512, 512, 410, 700, 0, vivid, titleBar: true)
    robot(512, 440, 220, 0xffffff, eye: 0x2a6fd6)
    fill(rounded(CGRect(x: 402, y: 300, width: 220, height: 120), 34), color(0xffffff))
case "S":
    // Robot peeking over the phone from behind, tilted.
    graphite(); glowBehind(0x2ee6a8)
    robot(600, 690, 230, 0x3ddc97, eye: 0x0c0d10, 0.32)
    phone(500, 470, 380, 650, 0, vivid, titleBar: true)
case "T":
    // An original robot face: rounded visor with two eyes and antenna, on the screen.
    graphite(); glowBehind(0x2fb8ff)
    phone(512, 512, 410, 700, 0, vivid, titleBar: true)
    let face = CGRect(x: 392, y: 380, width: 240, height: 190)
    ctx.setLineCap(.round)
    let ant = CGMutablePath(); ant.move(to: CGPoint(x: 512, y: face.maxY)); ant.addLine(to: CGPoint(x: 512, y: face.maxY + 55))
    stroke(ant, color(0xffffff), 16)
    fill(CGPath(ellipseIn: CGRect(x: 494, y: face.maxY + 45, width: 36, height: 36), transform: nil), color(0xffffff))
    shadowed(20, 0.25) { fill(rounded(face, 70), color(0xffffff)) }
    fill(rounded(face.insetBy(dx: 26, dy: 40), 40), color(0x1b2140))
    for x in [CGFloat(465), 559] {
        fill(rounded(CGRect(x: x - 16, y: 455, width: 32, height: 40), 16), color(0x2ee6a8))
    }
default: break
}
let img = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: img)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
