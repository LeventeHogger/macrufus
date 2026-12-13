import Foundation
import Vision
import AppKit

// ocr <png>...: prints the recognized text of each image (one line per text block)
for path in CommandLine.arguments.dropFirst() {
    guard let img = NSImage(contentsOfFile: path),
          let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { print("== \(path): unreadable"); continue }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.usesLanguageCorrection = false
    req.recognitionLanguages = ["en-US", "hu-HU"]
    try? VNImageRequestHandler(cgImage: cg).perform([req])
    print("== \(path)")
    for o in req.results ?? [] { if let t = o.topCandidates(1).first { print(t.string) } }
}
