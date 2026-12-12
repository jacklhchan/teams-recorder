import AVFoundation
import Darwin
import UniformTypeIdentifiers

/// AVFoundation requests only the ranges it needs, from the admitted inode.
final class DescriptorMediaProbe: NSObject, AVAssetResourceLoaderDelegate {
    private let descriptor: Int32
    private let length: Int64
    private let contentType: String

    private init?(descriptor: Int32, fileExtension: String) {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              let type = UTType(filenameExtension: fileExtension) else { return nil }
        let retained = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard retained >= 0 else { return nil }
        self.descriptor = retained
        self.length = info.st_size
        self.contentType = type.identifier
    }
    deinit { Darwin.close(descriptor) }

    static func isPlayable(_ descriptor: Int32, name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        guard let source = DescriptorMediaProbe(descriptor: descriptor, fileExtension: ext),
              let url = URL(string: "recorder-media://local/recording." + ext) else { return false }
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(source, queue: DispatchQueue(label: "recorder.media-validation"))
        return withExtendedLifetime(source) {
            let seconds = CMTimeGetSeconds(asset.duration)
            return seconds.isFinite && seconds > 0
        }
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = length
            info.isByteRangeAccessSupported = true
        }
        if let bytes = request.dataRequest {
            let start = bytes.requestedOffset
            guard start >= 0, bytes.requestedLength >= 0 else {
                request.finishLoading(with: POSIXError(.EINVAL))
                return true
            }
            var offset = max(start, bytes.currentOffset)
            let count = start < length ? min(Int64(bytes.requestedLength), length - start) : 0
            let end = bytes.requestsAllDataToEndOfResource ? length : start + count
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while offset < end && !request.isCancelled {
                let requested = Int(min(Int64(buffer.count), end - offset))
                let n = pread(descriptor, &buffer, requested, offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else {
                    request.finishLoading(with: POSIXError(.EIO))
                    return true
                }
                autoreleasepool { bytes.respond(with: Data(buffer.prefix(n))) }
                offset += Int64(n)
            }
        }
        if !request.isCancelled { request.finishLoading() }
        return true
    }
}
