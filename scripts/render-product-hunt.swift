// macOS · swift render-product-hunt.swift Inputs Upload
// Inputs are the framed, full-resolution ReaderPod captures in the design kit.
// Product Hunt sizes: https://help.producthunt.com/en/articles/17834537-4-build-your-product-page

import AppKit
import CoreText
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 3 else {
  print("Usage: swift render-product-hunt.swift Inputs Output")
  exit(2)
}
let inputs = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
if FileManager.default.fileExists(atPath: output.path),
  !(try FileManager.default.contentsOfDirectory(atPath: output.path)).isEmpty
{
  print("Choose a new output folder to preserve existing files.")
  exit(2)
}
let gallery = output.appendingPathComponent("Gallery", isDirectory: true)
let logo = output.appendingPathComponent("Logo", isDirectory: true)
for folder in [gallery, logo] {
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
}

func image(_ name: String) -> CGImage {
  let url = inputs.appendingPathComponent(name + ".png")
  guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
    let pixels = CGImageSourceCreateImageAtIndex(source, 0, nil)
  else { fatalError("Missing or invalid input: \(url.path)") }
  return pixels
}

func rgb(_ hex: Int) -> CGColor {
  CGColor(
    srgbRed: CGFloat(hex >> 16) / 255,
    green: CGFloat((hex >> 8) & 255) / 255,
    blue: CGFloat(hex & 255) / 255, alpha: 1)
}

func canvas(_ width: Int, _ height: Int) -> CGContext {
  guard
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
  else { fatalError("Could not create the RGB canvas.") }
  context.interpolationQuality = .high
  context.setAllowsFontSmoothing(false)
  return context
}

func save(_ context: CGContext, to url: URL) throws {
  let data = NSMutableData()
  guard let bitmap = context.makeImage(),
    let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
  else { fatalError("Could not encode \(url.lastPathComponent)") }
  let info = [
    kCGImagePropertyPNGDictionary: [
      kCGImagePropertyPNGDescription:
        "ReaderPod sample library. Image credits at https://getreaderpod.app/screens/credits.txt"
    ]
  ]
  CGImageDestinationAddImage(
    writer, bitmap, url.deletingLastPathComponent() == gallery ? info as CFDictionary : nil)
  guard CGImageDestinationFinalize(writer), data.length < 2_000_000 else {
    fatalError("Could not export \(url.lastPathComponent) under 2 MB.")
  }
  try (data as Data).write(to: url, options: .atomic)
  print("\(url.lastPathComponent)  \(bitmap.width) × \(bitmap.height)  \(data.length) bytes")
}

let icon = image("Icon")
precondition(icon.width == icon.height && icon.width >= 240)
let thumbnail = canvas(240, 240)
thumbnail.draw(icon, in: CGRect(x: 0, y: 0, width: 240, height: 240))
try save(thumbnail, to: logo.appendingPathComponent("ReaderPod-240.png"))

let white = 0xFFFFFF
let ink = 0x161618
let mist = 0xF5F5F7

struct Slide {
  let context = canvas(1270, 760)

  init(_ background: Int = white) {
    context.setFillColor(rgb(background))
    context.fill(CGRect(x: 0, y: 0, width: 1270, height: 760))
  }

  // Position by ink bounds instead of font bearings, so every typeface shares an optical edge.
  func text(
    _ string: String, font name: String, size: CGFloat, tracking: CGFloat,
    x: CGFloat, baseline: CGFloat, color: Int, centered: Bool = false
  ) {
    guard let font = NSFont(name: name, size: size) else {
      fatalError("Enable \(name) in Font Book before rendering.")
    }
    let attributed = NSAttributedString(
      string: string,
      attributes: [
        .font: font, .kern: tracking, .foregroundColor: NSColor(cgColor: rgb(color))!,
      ])
    let line = CTLineCreateWithAttributedString(attributed)
    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let origin = CGPoint(x: x - (centered ? bounds.midX : bounds.minX), y: 760 - baseline)
    let frame = bounds.offsetBy(dx: origin.x, dy: origin.y)
    precondition(
      CGRect(x: 32, y: 32, width: 1206, height: 696).contains(frame),
      "Copy outside safe area: \(string)")
    context.textPosition = origin
    CTLineDraw(line, context)
  }

  func heading(
    _ copy: String, x: CGFloat, y: CGFloat, size: CGFloat, color: Int = ink, centered: Bool = false
  ) {
    for (index, line) in copy.components(separatedBy: "\n").enumerated() {
      text(
        line, font: "BodoniSvtyTwoITCTT-Book", size: size, tracking: -0.019 * size,
        x: x, baseline: y + CGFloat(index) * size * 0.94, color: color, centered: centered)
    }
  }

  func detail(_ copy: String, x: CGFloat, y: CGFloat, color: Int = 0x424248) {
    for (index, line) in copy.components(separatedBy: "\n").enumerated() {
      text(
        line, font: "HelveticaNeue", size: 30, tracking: -0.6,
        x: x, baseline: y + CGFloat(index) * 38, color: color)
    }
  }

  func device(_ name: String, center: CGFloat, top: CGFloat, height: CGFloat) {
    let screen = image(name)
    precondition(screen.width == 1350 && screen.height == 2760, "Unexpected device: \(name)")
    let width = height * CGFloat(screen.width) / CGFloat(screen.height)
    let frame = CGRect(x: center - width / 2, y: 760 - top - height, width: width, height: height)
    precondition(
      CGRect(x: 32, y: 32, width: 1206, height: 696).contains(frame), "Clipped device: \(name)")
    context.draw(screen, in: frame)
  }

  func export(_ filename: String) throws {
    try save(context, to: gallery.appendingPathComponent(filename + ".png"))
  }
}

let cover = Slide()
let mark = CGRect(x: 74, y: 523, width: 54, height: 54)
cover.context.saveGState()
cover.context.addPath(CGPath(roundedRect: mark, cornerWidth: 12, cornerHeight: 12, transform: nil))
cover.context.clip()
cover.context.draw(icon, in: mark)
cover.context.restoreGState()
cover.text(
  "ReaderPod", font: "HelveticaNeue-Bold", size: 33, tracking: -1.3, x: 143, baseline: 222,
  color: ink)
cover.heading("Great reads,\npicked for you.", x: 74, y: 345, size: 87)
cover.detail("A personal library of articles,\nshaped by what you read and save.", x: 76, y: 502)
cover.device("Discover", center: 744, top: 52, height: 603)
cover.device("Reader", center: 1063, top: 105, height: 603)
try cover.export("01-Discover")

let reader = Slide(0xF9F8F5)
reader.context.setFillColor(rgb(0x1C1D22))
reader.context.fill(CGRect(x: 635, y: 0, width: 635, height: 760))
reader.heading("A beautiful page.", x: 317.5, y: 112, size: 74, centered: true)
reader.heading("Even after dark.", x: 952.5, y: 112, size: 74, color: white, centered: true)
reader.device("Day", center: 317.5, top: 162, height: 558)
reader.device("Night", center: 952.5, top: 162, height: 558)
try reader.export("02-Reader")

let library = Slide()
library.device("Queue", center: 208, top: 102, height: 605)
library.device("Search", center: 527, top: 53, height: 605)
library.heading("Saved for later.\nEasy to find.", x: 754, y: 321, size: 86)
library.detail("A few words can bring back\na story you saved months ago.", x: 757, y: 477)
try library.export("03-Library")

let feeds = Slide(mist)
feeds.device("Feeds", center: 333, top: 47, height: 666)
feeds.heading("Your writers,\nin one place.", x: 620, y: 319, size: 101)
feeds.detail(
  "New posts from writers you follow and\nnewsletters you forward, grouped by day.", x: 623, y: 494)
try feeds.export("04-Feeds")

let listen = Slide(0x18181C)
listen.heading("Your articles,\nread aloud.", x: 99, y: 317, size: 98, color: white)
listen.detail(
  "The original or a translation,\nin your favorite voice.", x: 102, y: 487, color: 0xE2E2E7)
listen.device("Voices", center: 948, top: 47, height: 666)
try listen.export("05-Listen")

let folio = Slide(mist)
folio.device("Space", center: 208, top: 53, height: 605)
folio.device("Folio", center: 527, top: 102, height: 605)
folio.heading("Meet Folio.", x: 747, y: 352, size: 99)
folio.detail("Your AI reading assistant explains\ntricky passages as you read.", x: 750, y: 429)
try folio.export("06-Folio")
