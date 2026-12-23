import SwiftUI
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import PhotosUI

struct Movie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: url)
            return Movie(url: url)
        }
    }
}

struct MediaError: Error {}

func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 600) }

func fit(_ image: CIImage, _ size: CGSize) -> CIImage {
    let e = image.extent
    let k = min(size.width / e.width, size.height / e.height)
    return image
        .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        .transformed(by: CGAffineTransform(scaleX: k, y: k))
        .transformed(by: CGAffineTransform(translationX: (size.width - e.width * k) / 2, y: (size.height - e.height * k) / 2))
        .composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)))
}

func render(_ asset: AVAsset, _ video: AVVideoComposition, to url: URL) async throws {
    guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else { throw MediaError() }
    session.videoComposition = video
    session.outputURL = url
    session.outputFileType = .mp4
    await session.export()
    if session.status != .completed { throw session.error ?? MediaError() }
}

// Every import is converted to the project's frame size, so mixed photos and videos line up.
func importMedia(_ item: PhotosPickerItem, size: CGSize, folder: URL) async throws -> Clip {
    let name = UUID().uuidString + ".mp4"
    let out = folder.appendingPathComponent(name)
    if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
        guard let movie = try await item.loadTransferable(type: Movie.self) else { throw MediaError() }
        defer { try? FileManager.default.removeItem(at: movie.url) }
        let asset = AVURLAsset(url: movie.url)
        _ = try await asset.loadTracks(withMediaType: .video)
        let length = try await asset.load(.duration).seconds
        if length < 0.3 { throw MediaError() }
        let video = AVMutableVideoComposition(asset: asset) { request in
            request.finish(with: fit(request.sourceImage, size), context: nil)
        }
        video.renderSize = size
        try await render(asset, video, to: out)
        return Clip(file: name, length: length, end: length)
    }
    guard let data = try await item.loadTransferable(type: Data.self),
          let photo = CIImage(data: data, options: [.applyOrientationProperty: true]) else { throw MediaError() }
    try await stillVideo(fit(photo, size), size: size, to: out)
    return Clip(file: name, length: 15, end: 4)
}

func stillVideo(_ image: CIImage, size: CGSize, to url: URL) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height)])
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? MediaError() }
    writer.startSession(atSourceTime: .zero)
    guard let pool = adaptor.pixelBufferPool else { throw MediaError() }
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
    guard let frame = buffer else { throw MediaError() }
    CIContext().render(image, to: frame)
    for i in 0..<150 {
        while !input.isReadyForMoreMediaData {
            if writer.status == .failed { throw writer.error ?? MediaError() }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        if !adaptor.append(frame, withPresentationTime: CMTime(value: Int64(i), timescale: 10)) { throw writer.error ?? MediaError() }
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: time(15))
    await writer.finishWriting()
    if writer.status != .completed { throw writer.error ?? MediaError() }
}

func style(_ image: CIImage, _ look: String) -> CIImage {
    switch look {
    case "Mono": return image.applyingFilter("CIPhotoEffectMono")
    case "Sepia": return image.applyingFilter("CISepiaTone")
    case "Vivid": return image.applyingFilter("CIColorControls", parameters: ["inputSaturation": 1.6])
    case "Chrome": return image.applyingFilter("CIPhotoEffectChrome")
    case "Invert": return image.applyingFilter("CIColorInvert")
    case "Blur": return image.clampedToExtent().applyingGaussianBlur(sigma: 14).cropped(to: image.extent)
    case "Vignette": return image.applyingFilter("CIVignette", parameters: ["inputIntensity": 2, "inputRadius": 2])
    default: return image
    }
}

func caption(_ text: String, over image: CIImage) -> CIImage {
    let filter = CIFilter.attributedTextImageGenerator()
    filter.text = NSAttributedString(string: text, attributes: [.font: UIFont.boldSystemFont(ofSize: 80), .foregroundColor: UIColor.white])
    filter.scaleFactor = 1
    guard let label = filter.outputImage else { return image }
    let x = (image.extent.width - label.extent.width) / 2
    return label.transformed(by: CGAffineTransform(translationX: x, y: image.extent.height * 0.15)).composited(over: image).cropped(to: image.extent)
}

func build(_ p: Project, folder: URL) async throws -> (AVMutableComposition, AVMutableVideoComposition) {
    let comp = AVMutableComposition()
    guard let videoTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw MediaError() }
    var audioTrack: AVMutableCompositionTrack?
    var cursor = CMTime.zero
    var spans: [(at: Double, clip: Clip)] = []
    for clip in p.clips {
        let asset = AVURLAsset(url: folder.appendingPathComponent(clip.file))
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw MediaError() }
        let range = CMTimeRange(start: time(clip.start), duration: time(clip.end - clip.start))
        try videoTrack.insertTimeRange(range, of: video, at: cursor)
        if !clip.mute, let audio = try await asset.loadTracks(withMediaType: .audio).first {
            if audioTrack == nil { audioTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) }
            try? audioTrack?.insertTimeRange(range, of: audio, at: cursor)
        }
        let length = time(clip.duration)
        comp.scaleTimeRange(CMTimeRange(start: cursor, duration: range.duration), toDuration: length)
        spans.append((cursor.seconds, clip))
        cursor = cursor + length
    }
    if let music = p.music {
        let asset = AVURLAsset(url: folder.appendingPathComponent(music))
        if let audio = try await asset.loadTracks(withMediaType: .audio).first {
            let length = CMTimeMinimum(try await asset.load(.duration), cursor)
            let track = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            try track?.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: audio, at: .zero)
        }
    }
    let timeline = spans
    let video = AVMutableVideoComposition(asset: comp) { request in
        let now = request.compositionTime.seconds
        var image = request.sourceImage
        if let span = timeline.last(where: { $0.at <= now + 0.001 }) {
            image = style(image, span.clip.look)
            if !span.clip.text.isEmpty { image = caption(span.clip.text, over: image) }
            let k = (now - span.at) / 0.6
            if span.clip.fade && k < 1 {
                let black = CIImage(color: .black).cropped(to: image.extent)
                image = black.applyingFilter("CIDissolveTransition", parameters: ["inputTargetImage": image, "inputTime": max(0, k)]).cropped(to: black.extent)
            }
        }
        request.finish(with: image, context: nil)
    }
    video.renderSize = p.size
    video.frameDuration = CMTime(value: 1, timescale: 30)
    return (comp, video)
}
