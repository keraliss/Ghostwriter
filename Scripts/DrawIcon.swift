// Render the same vector mark at every native Finder and status bar resolution.
import CoreGraphics
import Foundation
import ImageIO

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func tint(_ n: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: rgb, components: [CGFloat((n>>16)&255)/255, CGFloat((n>>8)&255)/255, CGFloat(n&255)/255, alpha])!
}
func render(_ size: Int, _ path: String, template: Bool = false) {
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                      space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size)/(template ? 644 : 1024)
    c.scaleBy(x: scale, y: -scale)
    c.translateBy(x: template ? -190 : 0, y: template ? -834 : -1024)
    func gradient(_ path: CGPath, colors: [Int], from: CGPoint, to: CGPoint) {
        c.saveGState()
        c.addPath(path)
        c.clip()
        let grad = CGGradient(colorsSpace: rgb, colors: colors.map { tint($0) } as CFArray, locations: nil)!
        c.drawLinearGradient(grad, start: from, end: to, options: [.drawsAfterEndLocation,.drawsBeforeStartLocation])
        c.restoreGState()
    }
    if !template {
        let tile = CGPath(roundedRect: CGRect(x: 100,y: 100,width: 824,height: 824), cornerWidth: 187,cornerHeight: 187,transform:nil)
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0,height: -12*scale), blur: 26*scale, color: tint(0x19163c,0.38))
        c.addPath(tile); c.setFillColor(tint(0x4031bc)); c.fillPath()
        c.restoreGState()
        gradient(tile,colors:[0x9486ff,0x6144e9,0x302089],from:CGPoint(x:320,y:95),to:CGPoint(x:680,y:930))
        c.setLineWidth(7); c.setStrokeColor(tint(0xffffff,0.21)); c.addPath(tile); c.strokePath()
    }
    // A ghost with a swept hem. Its right edge becomes the nib of a fountain pen.
    let ghost = CGMutablePath()
    ghost.move(to: CGPoint(x:246,y:730))
    ghost.addCurve(to:CGPoint(x:276,y:479),control1:CGPoint(x:279,y:646),control2:CGPoint(x:276,y:563))
    ghost.addCurve(to:CGPoint(x:511,y:238),control1:CGPoint(x:276,y:331),control2:CGPoint(x:379,y:238))
    ghost.addCurve(to:CGPoint(x:748,y:471),control1:CGPoint(x:650,y:238),control2:CGPoint(x:748,y:338))
    ghost.addLine(to:CGPoint(x:748,y:490))
    ghost.addCurve(to:CGPoint(x:500,y:747),control1:CGPoint(x:622,y:526),control2:CGPoint(x:535,y:613))
    ghost.addCurve(to:CGPoint(x:401,y:719),control1:CGPoint(x:460,y:773),control2:CGPoint(x:438,y:687))
    ghost.addCurve(to:CGPoint(x:281,y:775),control1:CGPoint(x:357,y:756),control2:CGPoint(x:331,y:775))
    ghost.addCurve(to:CGPoint(x:246,y:730),control1:CGPoint(x:253,y:775),control2:CGPoint(x:236,y:756))
    ghost.closeSubpath()
    let ink = CGMutablePath()
    ink.move(to:CGPoint(x:545,y:775)); ink.addLine(to:CGPoint(x:600,y:620))
    ink.addLine(to:CGPoint(x:723,y:539)); ink.addLine(to:CGPoint(x:788,y:604))
    ink.addLine(to:CGPoint(x:705,y:727)); ink.closeSubpath()
    if template {
        c.setFillColor(tint(0)); c.addPath(ghost); c.addPath(ink); c.fillPath()
        c.setBlendMode(.clear)
    } else {
        c.saveGState()
        c.setShadow(offset: CGSize(width:0,height:-18*scale),blur:30*scale,color:tint(0x180e67,0.5))
        c.setFillColor(tint(0xdad5ff)); c.addPath(ghost); c.fillPath()
        c.restoreGState()
        gradient(ghost,colors:[0xffffff,0xf9f9ff,0xc9c4ff],from:CGPoint(x:410,y:300),to:CGPoint(x:545,y:758))
        gradient(ink,colors:[0xc7fffe,0x54e4ed],from:CGPoint(x:650,y:535),to:CGPoint(x:745,y:761))
        c.setFillColor(tint(0x312081))
    }
    for x in [420,556] {
        c.fillEllipse(in:CGRect(x:x,y:414,width:63,height:98))
    }
    c.setStrokeColor(tint(0x4030a2)); c.setFillColor(tint(0x4030a2))
    c.fillEllipse(in:CGRect(x:629,y:635,width:57,height:57))
    c.setLineWidth(template ? 35 : 23)
    c.move(to:CGPoint(x:658,y:663)); c.addLine(to:CGPoint(x:543,y:778)); c.strokePath()
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath:path) as CFURL,"public.png" as CFString,1,nil)!
    CGImageDestinationAddImage(dest,c.makeImage()!,nil)
    precondition(CGImageDestinationFinalize(dest))
}
for size in [16,32,128,256,512] {
    let name = ".local/Ghostwriter.iconset/icon_\(size)x\(size)"
    render(size,name+".png")
    render(size*2,name+"@2x.png")
}
render(64,"Ghostwriter/Ghostwriter/MenuGhost.png",template:true)

// ICNS uses a big-endian type and length followed by each PNG representation.
func record(_ tag: String, _ bytes: Data) -> Data {
    let length = withUnsafeBytes(of: UInt32(bytes.count + 8).bigEndian) { Data($0) }
    return Data(tag.utf8) + length + bytes
}
var contents = Data()
for (tag, size, suffix) in [("icp4",16,""), ("ic11",16,"@2x"), ("icp5",32,""), ("ic12",32,"@2x"),
                             ("ic07",128,""), ("ic13",128,"@2x"), ("ic08",256,""), ("ic14",256,"@2x"),
                             ("ic09",512,""), ("ic10",512,"@2x")] {
    let url = URL(fileURLWithPath:".local/Ghostwriter.iconset/icon_\(size)x\(size)\(suffix).png")
    contents.append(record(tag,try Data(contentsOf:url)))
}
try record("icns",contents).write(to: URL(fileURLWithPath:"Ghostwriter/Ghostwriter/Ghostwriter.icns"))
