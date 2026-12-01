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

    static func prepare(_ source: CGImageSource) throws -> Data {
        let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                      kCGImageSourceCreateThumbnailWithTransform: true,
                                      kCGImageSourceThumbnailMaxPixelSize: side * 2]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw invalid }
        let edge = min(thumbnail.width, thumbnail.height)
        let frame = CGRect(x: (thumbnail.width - edge) / 2, y: (thumbnail.height - edge) / 2, width: edge, height: edge)
        let size = min(edge, side)
        guard size > 0, let square = thumbnail.cropping(to: frame),
              let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw invalid }
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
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
