import AVFoundation
import ImageIO
import UIKit

/// One photo for the counter: the picture, its LiDAR depth and the camera geometry, all in the
/// sensor's own orientation (landscape), plus the HEIC file to keep as evidence.
struct StackPhoto {
    var image: CGImage
    var fileData: Data?
    var depth: DepthImage?
    var intrinsics: CameraIntrinsics          // for `image`
    var depthIntrinsics: CameraIntrinsics?    // for `depth`
}

/// Photo capture with the LiDAR depth camera: a preview, a live distance reading from the
/// depth stream, the torch, and full-resolution photos with embedded depth.
final class StockCamera: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate, AVCaptureDepthDataOutputDelegate {
    @Published private(set) var ready = false
    @Published private(set) var hasLiDAR = false
    @Published private(set) var distance: Double?
    @Published private(set) var errorText: String?
    @Published private(set) var torchOn = false

    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let depthOutput = AVCaptureDepthDataOutput()
    private let queue = DispatchQueue(label: "stock.camera")
    private let depthQueue = DispatchQueue(label: "stock.camera.depth")
    private var device: AVCaptureDevice?
    private var completion: ((Result<StackPhoto, Error>) -> Void)?
    /// Normalized sensor rectangle (0..1) where the live distance is measured.
    private var distanceROI = CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)
    private var lastDistanceUpdate = 0.0

    struct CaptureError: LocalizedError {
        var errorDescription: String?
    }

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else {
                DispatchQueue.main.async { self.errorText = StockCopy.cameraOff }
                return
            }
            self.queue.async { self.configure() }
        }
    }

    func stop() {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func setDistanceROI(_ rect: CGRect) {
        depthQueue.async { self.distanceROI = rect }
    }

    private func configure() {
        if session.isRunning || !session.inputs.isEmpty {
            if !session.isRunning { session.startRunning() }
            return
        }
        session.beginConfiguration()
        session.sessionPreset = .photo
        let lidar = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)
        guard let camera = lidar ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else {
            session.commitConfiguration()
            DispatchQueue.main.async { self.errorText = StockCopy.cameraFailed }
            return
        }
        session.addInput(input)
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        photoOutput.maxPhotoQualityPrioritization = .quality
        if let largest = camera.activeFormat.supportedMaxPhotoDimensions.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
            photoOutput.maxPhotoDimensions = largest
        }
        let depthPhotos = photoOutput.isDepthDataDeliverySupported
        photoOutput.isDepthDataDeliveryEnabled = depthPhotos
        var liveDepth = false
        if lidar != nil, session.canAddOutput(depthOutput) {
            session.addOutput(depthOutput)
            depthOutput.isFilteringEnabled = true
            depthOutput.alwaysDiscardsLateDepthData = true
            depthOutput.setDelegate(self, callbackQueue: depthQueue)
            liveDepth = true
        }
        session.commitConfiguration()
        if (try? camera.lockForConfiguration()) != nil {
            // Prefer the finest 32-bit depth the format offers.
            let formats = camera.activeFormat.supportedDepthDataFormats.filter {
                CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat32
            }
            if let best = formats.max(by: {
                CMVideoFormatDescriptionGetDimensions($0.formatDescription).width < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width
            }) {
                camera.activeDepthDataFormat = best
            }
            if camera.isFocusModeSupported(.continuousAutoFocus) { camera.focusMode = .continuousAutoFocus }
            if camera.isExposureModeSupported(.continuousAutoExposure) { camera.exposureMode = .continuousAutoExposure }
            camera.unlockForConfiguration()
        }
        device = camera
        session.startRunning()
        LogStore.shared.write("stock camera started: lidar \(lidar != nil), depth photos \(depthPhotos), live depth \(liveDepth), max photo \(photoOutput.maxPhotoDimensions.width)x\(photoOutput.maxPhotoDimensions.height)", category: "stock")
        DispatchQueue.main.async {
            self.hasLiDAR = lidar != nil && depthPhotos
            self.ready = true
        }
    }

    func setTorch(_ on: Bool) {
        queue.async {
            guard let d = self.device, d.hasTorch, (try? d.lockForConfiguration()) != nil else { return }
            if on, d.isTorchModeSupported(.on) {
                try? d.setTorchModeOn(level: min(0.8, AVCaptureDevice.maxAvailableTorchLevel))
            } else {
                d.torchMode = .off
            }
            d.unlockForConfiguration()
            DispatchQueue.main.async { self.torchOn = on && d.torchMode == .on }
        }
    }

    // MARK: - Live distance

    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData, timestamp: CMTime, connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - lastDistanceUpdate > 0.2 else { return }
        lastDistanceUpdate = now
        let map = (depthData.depthDataType == kCVPixelFormatType_DepthFloat32 ? depthData : depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)).depthDataMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), row = CVPixelBufferGetBytesPerRow(map)
        let r = distanceROI
        let x0 = max(0, Int(r.minX * CGFloat(w))), x1 = min(w, Int(r.maxX * CGFloat(w)))
        let y0 = max(0, Int(r.minY * CGFloat(h))), y1 = min(h, Int(r.maxY * CGFloat(h)))
        guard x0 < x1, y0 < y1 else { return }
        var values: [Double] = []
        for j in stride(from: y0, to: y1, by: 2) {
            let p = (base + j * row).assumingMemoryBound(to: Float32.self)
            for i in stride(from: x0, to: x1, by: 2) where p[i].isFinite && p[i] > 0.05 { values.append(Double(p[i])) }
        }
        // The box is placed loosely, so much of it can be the wall behind the stack: on both
        // first real photos the middle depth of the box was the wall (4.2 m) with the stack at
        // 1.7 and 1.9 m. The nearest quarter of the box is the stack.
        let d = values.count >= 10 ? StackMath.percentile(values, 25) : nil
        DispatchQueue.main.async { self.distance = d }
    }

    // MARK: - Photo

    func capture(completion: @escaping (Result<StackPhoto, Error>) -> Void) {
        queue.async {
            guard self.completion == nil else { return }
            self.completion = completion
            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings()
            }
            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            settings.isDepthDataDeliveryEnabled = self.photoOutput.isDepthDataDeliveryEnabled
            settings.embedsDepthDataInPhoto = self.photoOutput.isDepthDataDeliveryEnabled
            settings.photoQualityPrioritization = .quality
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        queue.async {
            let done = self.completion
            self.completion = nil
            if let error {
                LogStore.shared.write("stock photo failed: \(error.localizedDescription)", category: "stock")
                DispatchQueue.main.async { done?(.failure(error)) }
                return
            }
            guard let image = photo.cgImageRepresentation() else {
                DispatchQueue.main.async { done?(.failure(CaptureError(errorDescription: StockCopy.photoFailed))) }
                return
            }
            var depth: DepthImage?
            var Kd: CameraIntrinsics?
            var K: CameraIntrinsics?
            if let data = photo.depthData {
                depth = StockImageIO.depthImage(from: data)
                K = StockImageIO.intrinsics(of: data, forWidth: image.width, height: image.height)
                if let depth { Kd = StockImageIO.intrinsics(of: data, forWidth: depth.width, height: depth.height) }
            }
            // Without calibration data, assume the iPhone main camera's field of view (about 69 degrees).
            let intrinsics = K ?? CameraIntrinsics(fx: Double(image.width) * 0.725, fy: Double(image.width) * 0.725,
                                                   cx: Double(image.width) / 2, cy: Double(image.height) / 2)
            let orientation = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue ?? 0
            LogStore.shared.write("stock photo \(image.width)x\(image.height), exif orientation \(orientation), depth \(depth.map { "\($0.width)x\($0.height)" } ?? "none"), fx \(String(format: "%.0f", intrinsics.fx)) cx \(String(format: "%.0f", intrinsics.cx)) cy \(String(format: "%.0f", intrinsics.cy))", category: "stock")
            let result = StackPhoto(image: image, fileData: photo.fileDataRepresentation(), depth: depth,
                                    intrinsics: intrinsics, depthIntrinsics: Kd)
            DispatchQueue.main.async { done?(.success(result)) }
        }
    }
}
