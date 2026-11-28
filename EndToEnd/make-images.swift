import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum Shape { case circle, square, triangle, stripes }

let images: [(name: String, shape: Shape, color: (CGFloat, CGFloat, CGFloat))] = [
    ("red-circle", .circle, (0.9, 0.1, 0.1)),
    ("blue-square", .square, (0.1, 0.2, 0.9)),
    ("green-triangle", .triangle, (0.1, 0.7, 0.2)),
    ("yellow-stripes", .stripes, (0.95, 0.8, 0.1)),
    ("purple-circle", .circle, (0.5, 0.1, 0.6)),
    ("orange-square", .square, (1.0, 0.5, 0.0)),
]

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift make-images.swift <folder>\n".utf8))
    exit(64)
}
let folder = URL(filePath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let side = 384
for image in images {
    guard let context = CGContext(
        data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { fatalError("no bitmap context") }
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    context.setFillColor(red: image.color.0, green: image.color.1, blue: image.color.2, alpha: 1)
    let inset = CGRect(x: 64, y: 64, width: side - 128, height: side - 128)
    switch image.shape {
    case .circle:
        context.fillEllipse(in: inset)
    case .square:
        context.fill(inset)
    case .triangle:
        context.move(to: CGPoint(x: inset.minX, y: inset.minY))
        context.addLine(to: CGPoint(x: inset.maxX, y: inset.minY))
        context.addLine(to: CGPoint(x: inset.midX, y: inset.maxY))
        context.fillPath()
    case .stripes:
        for row in stride(from: 0, to: side, by: 64) {
            context.fill(CGRect(x: 0, y: row, width: side, height: 32))
        }
    }
    let url = folder.appending(path: "\(image.name).png")
    guard let cgImage = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { fatalError("cannot write \(url.path)") }
    CGImageDestinationAddImage(destination, cgImage, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("cannot write \(url.path)") }
}
print(images.count)
