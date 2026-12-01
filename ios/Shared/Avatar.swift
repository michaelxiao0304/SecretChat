// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum Avatar: LocalizedError {
    case invalid
    case missingEndpoint(requestID: UUID?)

    var errorDescription: String? {
        switch self {
        case .invalid: return "无法读取头像，请重新选择一张照片。"
        case .missingEndpoint(let requestID):
            let message = "当前服务找不到头像接口（HTTP 404）。请联系服务管理员。"
            return requestID.map { message + " 请求编号 " + $0.wire } ?? message
        }
    }

    private static let side = 256
    private static let byteLimit = 65_536

    static func initial(nickname: String?, id: UUID) -> String {
        nickname?.trimmingCharacters(in: .whitespacesAndNewlines).first.map(String.init) ?? String(id.wire.prefix(1)).uppercased()
    }

    static func version(of bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func isVersion(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func isValidJPEG(_ bytes: Data) -> Bool {
        guard (1...byteLimit).contains(bytes.count),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString:Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...side).contains(width), (1...side).contains(height) else { return false }
        return CGImageSourceCreateImageAtIndex(source, 0, nil) != nil && CGImageSourceGetStatus(source) == .statusComplete
    }

    static func orientedPreview(_ source: CGImageSource) throws -> CGImage {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 2048,
                                       kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw invalid }
        return image
    }

    static func jpeg(_ preview: CGImage, crop: AvatarCrop) throws -> Data {
        guard let square = preview.cropping(to: crop.rect) else { throw invalid }
        let size = min(square.width, side)
        guard size > 0,
              let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw invalid }
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        // JPEG has no alpha. Keep the pixels outside the visible circle private in the encoded file.
        context.addEllipse(in: bounds)
        context.clip()
        context.interpolationQuality = .high
        context.draw(square, in: bounds)
        guard let pixels = context.makeImage() else { throw invalid }
        let bytes = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else { throw invalid }
        // The encoder sees only the new RGB canvas. Camera, GPS and source file metadata stay on the device.
        CGImageDestinationAddImage(writer, pixels, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        guard CGImageDestinationFinalize(writer), bytes.length <= byteLimit else { throw invalid }
        return bytes as Data
    }
}

/// Crop coordinates use the top-left origin of the orientation-corrected CGImage.
struct AvatarCrop {
    static let zoomRange: ClosedRange<CGFloat> = 1...4
    private let imageSize: CGSize
    private var center: CGPoint
    private(set) var zoom: CGFloat = 1

    init(width: Int, height: Int) {
        imageSize = CGSize(width: width, height: height)
        center = CGPoint(x: imageSize.width / 2, y: imageSize.height / 2)
    }

    private var side: CGFloat { max(1, floor(min(imageSize.width, imageSize.height) / zoom)) }

    var rect: CGRect {
        CGRect(x: (center.x - side / 2).rounded(), y: (center.y - side / 2).rounded(), width: side, height: side)
    }

    mutating func move(by translation: CGSize, in viewportSide: CGFloat) {
        guard viewportSide > 0 else { return }
        let scale = side / viewportSide
        center.x -= translation.width * scale
        center.y -= translation.height * scale
        constrainCenter()
    }

    mutating func setZoom(_ value: CGFloat) {
        zoom = min(max(value, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        constrainCenter()
    }

    private mutating func constrainCenter() {
        let radius = side / 2
        center.x = min(max(center.x, radius), imageSize.width - radius)
        center.y = min(max(center.y, radius), imageSize.height - radius)
    }
}
