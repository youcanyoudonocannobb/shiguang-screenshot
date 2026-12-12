import AppKit
import CoreImage

enum QRCodeTools {
    /// Payloads of every QR code in the image, in reading order and without
    /// duplicates. Empty when the image holds none.
    static func codes(in image: CGImage) -> [String] {
        let context = CIContext(options: nil)
        guard let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else { return [] }
        var seen = Set<String>()
        var payloads: [String] = []
        for feature in detector.features(in: CIImage(cgImage: image)) {
            guard let code = feature as? CIQRCodeFeature,
                  let payload = code.messageString?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !payload.isEmpty, seen.insert(payload).inserted else { continue }
            payloads.append(payload)
        }
        return payloads
    }

    /// The payload as a link that can be opened, or nil when it is plain text
    /// (a Wi-Fi or contact code) that no browser can open.
    static func link(for payload: String) -> URL? {
        // URL(string:) accepts anything with a colon, so "WIFI:S:…" parses as
        // a URL with scheme "WIFI". Only web schemes open in the browser.
        guard let url = URL(string: payload),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}
