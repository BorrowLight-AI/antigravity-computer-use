import CoreGraphics
import Foundation
import Vision

public enum OCRSpeedMode: Equatable {
    case accurate
    case fast
}

public enum OCREngine {
    public static func effectiveMode(fastRequested: Bool, languages: [String]) -> OCRSpeedMode {
        guard fastRequested else { return .accurate }
        let hasCJK = languages.contains { lang in
            let lower = lang.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower.hasPrefix("zh") || lower.hasPrefix("ja") || lower.hasPrefix("ko")
        }
        return hasCJK ? .accurate : .fast
    }

    public static func recommendedCaptureDim(fast: Bool) -> Int {
        fast ? 1280 : 1440
    }

    public static func cropLogicalRect(_ frame: CGRect, zone: String) -> CGRect {
        let norm = zone.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "top":
            return CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height * 0.20)
        case "bottom":
            let h = frame.height * 0.20
            return CGRect(x: frame.minX, y: frame.minY + frame.height * 0.80, width: frame.width, height: h)
        case "left":
            return CGRect(x: frame.minX, y: frame.minY, width: frame.width * 0.28, height: frame.height)
        case "right":
            let w = frame.width * 0.28
            return CGRect(x: frame.minX + frame.width * 0.72, y: frame.minY, width: w, height: frame.height)
        case "top_half":
            return CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height * 0.50)
        case "bottom_half":
            let h = frame.height * 0.50
            return CGRect(x: frame.minX, y: frame.minY + frame.height * 0.50, width: frame.width, height: h)
        default:
            return frame
        }
    }

    public static func cropPixelRect(width: Int, height: Int, zone: String) -> CGRect {
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        let cropped = cropLogicalRect(full, zone: zone)
        return CGRect(
            x: floor(cropped.minX),
            y: floor(cropped.minY),
            width: max(1, floor(cropped.width)),
            height: max(1, floor(cropped.height))
        )
    }

    public static func findText(
        query: String?,
        appQuery: String?,
        exact: Bool,
        languages: [String]?,
        zone: String = "full",
        fast: Bool = false
    ) -> Result<String, EngineError> {
        let start = CFAbsoluteTimeGetCurrent()
        let resolvedLanguages = (languages?.isEmpty == false) ? languages! : ["zh-Hans", "en-US"]
        let useFast = effectiveMode(fastRequested: fast, languages: resolvedLanguages) == .fast
        let captureDim = recommendedCaptureDim(fast: useFast)
        let rawRes = ScreenEngine.captureRawImage(
            target: "window",
            appQuery: appQuery,
            windowId: nil,
            region: nil,
            maxDim: captureDim
        )

        let captured: CapturedFrame
        switch rawRes {
        case .success(let frame): captured = frame
        case .failure(let err): return .failure(err)
        }

        let normZone = zone.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ocrImage: CGImage
        let targetLogicalFrame: CGRect
        if normZone != "full" && !normZone.isEmpty {
            let pxCrop = cropPixelRect(width: captured.image.width, height: captured.image.height, zone: normZone)
            if let croppedImg = captured.image.cropping(to: pxCrop) {
                ocrImage = croppedImg
                targetLogicalFrame = cropLogicalRect(captured.logicalFrame, zone: normZone)
            } else {
                ocrImage = captured.image
                targetLogicalFrame = captured.logicalFrame
            }
        } else {
            ocrImage = captured.image
            targetLogicalFrame = captured.logicalFrame
        }

        var recognized: [StoredOCRElement] = []
        var requestError: Error?

        let request = VNRecognizeTextRequest { req, err in
            if let err {
                requestError = err
                return
            }
            guard let observations = req.results as? [VNRecognizedTextObservation] else { return }
            let queryTrimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let queryLower = queryTrimmed.lowercased()
            let hasQuery = !queryLower.isEmpty

            var rawMatches: [(text: String, rect: CGRect, confidence: Float)] = []
            for obs in observations {
                guard let candidate = obs.topCandidates(1).first else { continue }
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }

                if hasQuery {
                    let lowerText = text.lowercased()
                    if exact ? (lowerText != queryLower) : (!lowerText.contains(queryLower)) {
                        continue
                    }
                }

                let logicalRect = ElementStore.visionBoxToLogicalRect(
                    normalizedBox: obs.boundingBox,
                    captureLogicalFrame: targetLogicalFrame
                )
                rawMatches.append((text, logicalRect, candidate.confidence))
            }

            rawMatches.sort { lhs, rhs in
                if abs(lhs.rect.minY - rhs.rect.minY) > 10 {
                    return lhs.rect.minY < rhs.rect.minY
                }
                return lhs.rect.minX < rhs.rect.minX
            }

            for (idx, match) in rawMatches.prefix(80).enumerated() {
                recognized.append(StoredOCRElement(
                    ref: "@t\(idx + 1)",
                    text: match.text,
                    frame: match.rect,
                    confidence: match.confidence,
                    appName: captured.appName,
                    bundleId: captured.bundleId,
                    pid: captured.pid,
                    windowId: captured.windowId,
                    windowFrame: captured.logicalFrame
                ))
            }
        }

        request.recognitionLevel = useFast ? .fast : .accurate
        request.usesLanguageCorrection = !useFast
        request.recognitionLanguages = resolvedLanguages

        let handler = VNImageRequestHandler(cgImage: ocrImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return .failure(.executionFailed("Vision OCR failed: \(error.localizedDescription)"))
        }

        if let requestError {
            return .failure(.executionFailed("Vision OCR error: \(requestError.localizedDescription)"))
        }

        ElementStore.shared.replaceOCRElements(recognized)
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded())

        let zoneTag = normZone.isEmpty ? "full" : normZone
        let header = "ocr \(captured.description) zone=\(zoneTag) fast=\(useFast) matches=\(recognized.count) elapsed_ms=\(elapsedMs)"
        if recognized.isEmpty {
            return .success("\(header)\n(no text matched)")
        }

        let lines = recognized.map { item -> String in
            let cx = Int(item.frame.midX.rounded())
            let cy = Int(item.frame.midY.rounded())
            let w = Int(item.frame.width.rounded())
            let h = Int(item.frame.height.rounded())
            let safeText = item.text.replacingOccurrences(of: "\"", with: "'")
            return "\(item.ref) \"\(safeText)\" (\(cx),\(cy) \(w)x\(h)) conf=\(String(format: "%.2f", item.confidence))"
        }
        return .success(([header] + lines).joined(separator: "\n"))
    }
}
