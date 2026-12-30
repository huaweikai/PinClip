import CoreGraphics

enum CaptureExportAction {
    case pin
    case ocr
    case copy
    case save
    case translate
    case ocrCopy
    case ocrTable
    case qr
}

/// Pure export policy mapping each capture action to whether annotations, mosaic, and beautify frame apply.
struct CaptureExportPolicy: Equatable {
    let includeAnnotations: Bool
    let includeMosaic: Bool
    let includeBeautify: Bool

    static func forAction(_ action: CaptureExportAction) -> CaptureExportPolicy {
        switch action {
        case .pin, .ocr, .copy, .save:
            return CaptureExportPolicy(includeAnnotations: true, includeMosaic: true, includeBeautify: true)
        case .translate, .ocrCopy, .ocrTable:
            return CaptureExportPolicy(includeAnnotations: true, includeMosaic: true, includeBeautify: false)
        case .qr:
            return CaptureExportPolicy(includeAnnotations: false, includeMosaic: false, includeBeautify: false)
        }
    }
}

/// Chooses the export strategy per screenshot action and delegates cropping to `ScreenFreezeCapture`.
enum CaptureExport {
    static func exportPNG(
        from snapshot: FrozenScreenSnapshot,
        payload: ScreenshotCapturePayload,
        action: CaptureExportAction
    ) -> String? {
        let policy = CaptureExportPolicy.forAction(action)
        return ScreenFreezeCapture.exportCroppedPNG(
            from: snapshot,
            localRect: payload.rect,
            viewSize: snapshot.screen.frame.size,
            annotations: policy.includeAnnotations ? payload.annotations : [],
            mosaicImage: policy.includeMosaic ? payload.mosaicImage : nil,
            beautify: policy.includeBeautify ? payload.beautify : false,
            beautifyPreset: payload.beautifyPreset
        )
    }
}
