import AnyDiagnostics
import CoreGraphics
import Foundation
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import Vision
import VisionKit

public struct OCRBatchResult: Equatable, Sendable {
    public let cleanedText: String
    public let pageCount: Int
    public let wordCount: Int
    public let paragraphCount: Int
    public let elapsedMS: Int64
}

public enum DocumentOCRError: LocalizedError, StructuredDiagnosticError, Sendable {
    case noImagesProvided
    case imageDecodeFailed
    case noRecognizedText
    case visionFailed(Int)

    public var errorDescription: String? {
        switch self {
        case .noImagesProvided:
            return "未选择任何图片"
        case .imageDecodeFailed:
            return "无法读取所选图片，请换一张清晰的英文书页或截图重试"
        case .noRecognizedText:
            return "未在图片中识别到清晰的英文文字"
        case .visionFailed:
            return "端上离线文字识别失败，请重试"
        }
    }

    public var diagnosticDomain: String { "ocr" }

    public var diagnosticCode: String {
        switch self {
        case .noImagesProvided: return "no_images"
        case .imageDecodeFailed: return "image_decode_failed"
        case .noRecognizedText: return "empty_text"
        case .visionFailed(let code): return "vision_\(code)"
        }
    }

    public var diagnosticHTTPStatus: Int? { nil }
}

/// 100% On-Device Offline English OCR Engine powered by Apple Vision (`VNRecognizeTextRequest`).
/// Raw image buffers are processed strictly in local memory and released immediately after recognition —
/// zero bytes ever touch network requests or diagnostic logs.
public enum DocumentOCRService {
    @MainActor
    public static var isDocumentScannerSupported: Bool {
        VNDocumentCameraViewController.isSupported
    }

    /// Downscales arbitrary image `Data` safely via ImageIO thumbnailing so multi-page 48MP photos stay low-memory.
    public static func decodeSafeCGImage(from data: Data, maxPixelSize: Int = 3000) -> CGImage? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, srcOpts as CFDictionary) else {
            return UIImage(data: data)?.cgImage
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary)
    }

    /// Normalizes a `UIImage` orientation and caps max pixel dimension for accurate Vision OCR.
    public static func normalizedCGImage(from image: UIImage, maxPixelSize: CGFloat = 3000) -> CGImage? {
        if image.imageOrientation == .up,
           let cg = image.cgImage,
           CGFloat(max(cg.width, cg.height)) <= maxPixelSize {
            return cg
        }
        let size = image.size
        guard size.width > 1, size.height > 1 else { return image.cgImage }
        let scaleFactor = min(1.0, maxPixelSize / max(size.width, size.height))
        let targetSize = CGSize(width: floor(size.width * scaleFactor), height: floor(size.height * scaleFactor))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.cgImage
    }

    /// Recognizes ordered pages on a background thread using `.accurate` + `usesLanguageCorrection = true` + `["en-US"]`.
    public static func recognizePages(
        cgImages: [CGImage],
        source: String,
        traceId: String? = nil,
        onPageProgress: (@MainActor @Sendable (Int, Int) -> Void)? = nil
    ) async throws -> OCRBatchResult {
        let safeSource = AppDiagnostics.safeLabel(source)
        guard !cgImages.isEmpty else {
            throw DocumentOCRError.noImagesProvided
        }
        let trace = traceId ?? AppDiagnostics.newTraceId()
        let start = AppDiagnostics.nowMonotonic()

        AppDiagnostics.logger.log(
            .info,
            module: "library",
            event: "ocr_started",
            traceId: trace,
            fields: [
                "source": .string(safeSource),
                "page_count": .integer(Int64(cgImages.count)),
            ]
        )

        do {
            let total = cgImages.count
            var recognizedPages: [[OCRRecognizedLine]] = []
            recognizedPages.reserveCapacity(total)

            for (idx, cgImage) in cgImages.enumerated() {
                try Task.checkCancellation()
                if let onPageProgress {
                    await onPageProgress(idx + 1, total)
                }
                let pageLines = try await recognizeSingleCGImageCancellable(cgImage)
                try Task.checkCancellation()
                recognizedPages.append(pageLines)
            }

            try Task.checkCancellation()
            let pagesSnapshot = recognizedPages
            let cleanWorker = Task.detached(priority: .userInitiated) { () throws -> String in
                try Task.checkCancellation()
                return OCRTextPostProcessor.cleanPages(pagesSnapshot) { candidate in
                    LocalDictionaryEngine.shared.isRecognizedWord(candidate)
                }
            }
            let cleaned = try await withTaskCancellationHandler {
                try await cleanWorker.value
            } onCancel: {
                cleanWorker.cancel()
            }
            try Task.checkCancellation()

            let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DocumentOCRError.noRecognizedText
            }

            let wordCount = LocalDictionaryEngine.tokenizeWords(trimmed).count
            let paraCount = ReadLibraryStore.splitPlainTextLocally(trimmed).count
            let elapsed = AppDiagnostics.elapsedMS(since: start)

            AppDiagnostics.logger.log(
                .info,
                module: "library",
                event: "ocr_succeeded",
                traceId: trace,
                fields: [
                    "source": .string(safeSource),
                    "page_count": .integer(Int64(total)),
                    "char_count": .integer(Int64(trimmed.count)),
                    "word_count": .integer(Int64(wordCount)),
                    "para_count": .integer(Int64(paraCount)),
                    "elapsed_ms": .integer(elapsed),
                ]
            )

            return OCRBatchResult(
                cleanedText: trimmed,
                pageCount: total,
                wordCount: wordCount,
                paragraphCount: paraCount,
                elapsedMS: elapsed
            )
        } catch {
            let elapsed = AppDiagnostics.elapsedMS(since: start)
            if AppDiagnostics.isCancellation(error) {
                AppDiagnostics.logger.log(
                    .debug,
                    module: "library",
                    event: "ocr_cancelled",
                    traceId: trace,
                    fields: [
                        "source": .string(safeSource),
                        "page_count": .integer(Int64(cgImages.count)),
                        "elapsed_ms": .integer(elapsed),
                    ]
                )
            } else {
                AppDiagnostics.logger.log(
                    .warning,
                    module: "library",
                    event: "ocr_failed",
                    traceId: trace,
                    fields: AppDiagnostics.errorFields(error, extra: [
                        "source": .string(safeSource),
                        "page_count": .integer(Int64(cgImages.count)),
                        "elapsed_ms": .integer(elapsed),
                    ])
                )
            }
            throw error
        }
    }

    private final class VisionRequestCancelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var request: VNRecognizeTextRequest?
        private var cancelled = false

        func attach(_ req: VNRecognizeTextRequest) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled {
                req.cancel()
                return false
            }
            request = req
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let req = request
            lock.unlock()
            req?.cancel()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private static func recognizeSingleCGImageCancellable(_ cgImage: CGImage) async throws -> [OCRRecognizedLine] {
        let cancelBox = VisionRequestCancelBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[OCRRecognizedLine], Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    if cancelBox.isCancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let lines = try recognizeSingleCGImage(cgImage, cancelBox: cancelBox)
                        if cancelBox.isCancelled {
                            cont.resume(throwing: CancellationError())
                        } else {
                            cont.resume(returning: lines)
                        }
                    } catch {
                        if cancelBox.isCancelled {
                            cont.resume(throwing: CancellationError())
                        } else {
                            cont.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
    }

    private static func recognizeSingleCGImage(
        _ cgImage: CGImage,
        cancelBox: VisionRequestCancelBox? = nil
    ) throws -> [OCRRecognizedLine] {
        var capturedError: Error?
        var observations: [VNRecognizedTextObservation] = []

        let request = VNRecognizeTextRequest { req, err in
            if let err {
                capturedError = err
                return
            }
            observations = (req.results as? [VNRecognizedTextObservation]) ?? []
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["en-US"]
        if #available(iOS 16.0, *) {
            request.automaticallyDetectsLanguage = false
        }
        if let cancelBox, !cancelBox.attach(request) {
            throw CancellationError()
        }

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            let ns = error as NSError
            throw DocumentOCRError.visionFailed(ns.code)
        }
        if let err = capturedError {
            let ns = err as NSError
            throw DocumentOCRError.visionFailed(ns.code)
        }

        // Convert Vision bottom-left boundingBox to top-down normalized coordinates & merge horizontal fragments on same baseline
        struct Fragment {
            let text: String
            let minX: Double
            let maxX: Double
            let topY: Double
            let height: Double
            var midY: Double { topY + height * 0.5 }
        }

        let rawFragments: [Fragment] = observations.compactMap { obs in
            guard let topCandidate = obs.topCandidates(1).first else { return nil }
            let str = topCandidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !str.isEmpty else { return nil }
            let box = obs.boundingBox
            let h = max(0.006, Double(box.height))
            let topY = max(0.0, min(1.0, 1.0 - Double(box.origin.y) - h))
            return Fragment(
                text: str,
                minX: Double(box.minX),
                maxX: Double(box.maxX),
                topY: topY,
                height: h
            )
        }.sorted { a, b in
            if abs(a.midY - b.midY) > max(a.height, b.height) * 0.52 {
                return a.topY < b.topY
            }
            return a.minX < b.minX
        }

        // Coalesce fragments sitting on the same horizontal line (left-to-right)
        var mergedLines: [OCRRecognizedLine] = []
        var bucket: [Fragment] = []

        func flushBucket() {
            guard !bucket.isEmpty else { return }
            let ordered = bucket.sorted { $0.minX < $1.minX }
            let combinedText = ordered.map(\.text).joined(separator: " ")
            let minX = ordered.map(\.minX).min() ?? 0
            let maxX = ordered.map(\.maxX).max() ?? 1
            let topY = ordered.map(\.topY).min() ?? 0
            let avgH = ordered.reduce(0.0) { $0 + $1.height } / Double(ordered.count)
            mergedLines.append(OCRRecognizedLine(text: combinedText, minX: minX, maxX: maxX, topY: topY, height: avgH))
            bucket.removeAll(keepingCapacity: true)
        }

        for frag in rawFragments {
            if let anchor = bucket.first {
                let tolerance = max(anchor.height, frag.height) * 0.55
                if abs(frag.midY - anchor.midY) <= tolerance {
                    bucket.append(frag)
                } else {
                    flushBucket()
                    bucket.append(frag)
                }
            } else {
                bucket.append(frag)
            }
        }
        flushBucket()
        return mergedLines
    }
}

// MARK: - Native VisionKit Document Camera Wrapper (Multi-Page Auto-Crop & Perspective Correction)

public struct DocumentCameraScannerSheet: UIViewControllerRepresentable {
    public let onScanCompleted: @MainActor @Sendable ([CGImage]) -> Void
    public let onCancel: @MainActor @Sendable () -> Void
    public let onError: @MainActor @Sendable (Error) -> Void

    public init(
        onScanCompleted: @escaping @MainActor @Sendable ([CGImage]) -> Void,
        onCancel: @escaping @MainActor @Sendable () -> Void,
        onError: @escaping @MainActor @Sendable (Error) -> Void
    ) {
        self.onScanCompleted = onScanCompleted
        self.onCancel = onCancel
        self.onError = onError
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onScanCompleted: onScanCompleted, onCancel: onCancel, onError: onError)
    }

    public func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let vc = VNDocumentCameraViewController()
        vc.delegate = context.coordinator
        return vc
    }

    public func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    public final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate, @unchecked Sendable {
        let onScanCompleted: @MainActor @Sendable ([CGImage]) -> Void
        let onCancel: @MainActor @Sendable () -> Void
        let onError: @MainActor @Sendable (Error) -> Void

        init(
            onScanCompleted: @escaping @MainActor @Sendable ([CGImage]) -> Void,
            onCancel: @escaping @MainActor @Sendable () -> Void,
            onError: @escaping @MainActor @Sendable (Error) -> Void
        ) {
            self.onScanCompleted = onScanCompleted
            self.onCancel = onCancel
            self.onError = onError
        }

        public func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFinishWith scan: VNDocumentCameraScan
        ) {
            var pages: [CGImage] = []
            pages.reserveCapacity(scan.pageCount)
            for idx in 0..<scan.pageCount {
                autoreleasepool {
                    let uiImg = scan.imageOfPage(at: idx)
                    if let cg = DocumentOCRService.normalizedCGImage(from: uiImg) {
                        pages.append(cg)
                    }
                }
            }
            let cb = self.onScanCompleted
            let copiedPages = pages
            Task { @MainActor in
                cb(copiedPages)
            }
        }

        public func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            let cb = self.onCancel
            Task { @MainActor in
                cb()
            }
        }

        public func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFailWithError error: Error
        ) {
            let cb = self.onError
            Task { @MainActor in
                cb(error)
            }
        }
    }
}

// MARK: - Zero-Permission Multi-Select Photo Picker (`PHPickerViewController`)

public struct MultiPhotoOCRPickerSheet: UIViewControllerRepresentable {
    public let maxSelection: Int
    public let onImagesLoaded: @MainActor @Sendable ([CGImage]) -> Void
    public let onCancel: @MainActor @Sendable () -> Void

    public init(
        maxSelection: Int = 12,
        onImagesLoaded: @escaping @MainActor @Sendable ([CGImage]) -> Void,
        onCancel: @escaping @MainActor @Sendable () -> Void
    ) {
        self.maxSelection = maxSelection
        self.onImagesLoaded = onImagesLoaded
        self.onCancel = onCancel
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onImagesLoaded: onImagesLoaded, onCancel: onCancel)
    }

    public func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = maxSelection
        config.preferredAssetRepresentationMode = .current
        if #available(iOS 15.0, *) {
            config.selection = .ordered
        }
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    public func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    public static func dismantleUIViewController(_ uiViewController: PHPickerViewController, coordinator: Coordinator) {
        coordinator.cancelPendingLoad()
    }

    public final class Coordinator: NSObject, PHPickerViewControllerDelegate, @unchecked Sendable {
        private struct SendableProviderBox: @unchecked Sendable {
            let provider: NSItemProvider
        }

        private final class ProgressCancelBox: @unchecked Sendable {
            private let lock = NSLock()
            private var progress: Progress?
            private var cancelled = false

            func bind(_ p: Progress?) {
                lock.lock()
                let alreadyCancelled = cancelled
                progress = p
                lock.unlock()
                if alreadyCancelled {
                    p?.cancel()
                }
            }

            func cancel() {
                lock.lock()
                cancelled = true
                let p = progress
                lock.unlock()
                p?.cancel()
            }
        }

        private final class LoadTaskCancelBox: @unchecked Sendable {
            private let lock = NSLock()
            private var task: Task<Void, Never>? = nil

            func replace(with next: Task<Void, Never>?) {
                lock.lock()
                let prev = task
                task = next
                lock.unlock()
                prev?.cancel()
            }

            func clear() {
                lock.lock()
                task = nil
                lock.unlock()
            }
        }

        private let loadTaskBox = LoadTaskCancelBox()
        let onImagesLoaded: @MainActor @Sendable ([CGImage]) -> Void
        let onCancel: @MainActor @Sendable () -> Void

        init(
            onImagesLoaded: @escaping @MainActor @Sendable ([CGImage]) -> Void,
            onCancel: @escaping @MainActor @Sendable () -> Void
        ) {
            self.onImagesLoaded = onImagesLoaded
            self.onCancel = onCancel
        }

        deinit {
            loadTaskBox.replace(with: nil)
        }

        public nonisolated func cancelPendingLoad() {
            loadTaskBox.replace(with: nil)
        }

        private nonisolated func setLoadTask(_ task: Task<Void, Never>?) {
            loadTaskBox.replace(with: task)
        }

        private nonisolated func clearLoadTaskIfFinished() {
            loadTaskBox.clear()
        }

        public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let onLoaded = self.onImagesLoaded
            let onCancel = self.onCancel
            guard !results.isEmpty else {
                cancelPendingLoad()
                Task { @MainActor in
                    onCancel()
                }
                return
            }
            let boxes = results.map { SendableProviderBox(provider: $0.itemProvider) }

            let task = Task(priority: .userInitiated) { [weak self] in
                var orderedImages: [CGImage] = []
                orderedImages.reserveCapacity(boxes.count)
                for box in boxes {
                    guard !Task.isCancelled else { return }
                    if let cg = await Self.loadSingleCGImage(from: box) {
                        guard !Task.isCancelled else { return }
                        orderedImages.append(cg)
                    }
                }
                guard !Task.isCancelled else { return }
                self?.clearLoadTaskIfFinished()
                let finalImages = orderedImages
                await MainActor.run {
                    if finalImages.isEmpty {
                        onCancel()
                    } else {
                        onLoaded(finalImages)
                    }
                }
            }
            setLoadTask(task)
        }

        nonisolated private static func loadSingleCGImage(from box: SendableProviderBox) async -> CGImage? {
            guard !Task.isCancelled else { return nil }
            let provider = box.provider
            if provider.hasItemConformingToTypeIdentifier("public.image") {
                let pBox = ProgressCancelBox()
                let rawData: Data? = await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        let prog = provider.loadDataRepresentation(forTypeIdentifier: "public.image") { data, _ in
                            cont.resume(returning: data)
                        }
                        pBox.bind(prog)
                    }
                } onCancel: {
                    pBox.cancel()
                }
                guard !Task.isCancelled else { return nil }
                if let rawData, let cg = DocumentOCRService.decodeSafeCGImage(from: rawData) {
                    return cg
                }
            }
            guard !Task.isCancelled else { return nil }
            if provider.canLoadObject(ofClass: UIImage.self) {
                let pBox = ProgressCancelBox()
                let cgImg: CGImage? = await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        let prog = provider.loadObject(ofClass: UIImage.self) { obj, _ in
                            if let uiImg = obj as? UIImage {
                                cont.resume(returning: DocumentOCRService.normalizedCGImage(from: uiImg))
                            } else {
                                cont.resume(returning: nil)
                            }
                        }
                        pBox.bind(prog)
                    }
                } onCancel: {
                    pBox.cancel()
                }
                if !Task.isCancelled, let cgImg {
                    return cgImg
                }
            }
            return nil
        }
    }
}
