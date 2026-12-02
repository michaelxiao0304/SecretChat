// SPDX-License-Identifier: AGPL-3.0-only
import Photos

@MainActor
struct OriginalPhotoLibrary {
    enum SaveError: LocalizedError {
        case permission, restricted

        var errorDescription: String? {
            switch self {
            case .permission: return "未获相册添加权限。可在系统设置中允许 SecretChat 添加照片。"
            case .restricted: return "此设备限制了向相册添加照片。"
            }
        }
    }

    let requestAccess: (PHAccessLevel) async -> PHAuthorizationStatus
    let addFile: (URL) async throws -> Void

    static let system = Self(requestAccess: { level in
        let status = PHPhotoLibrary.authorizationStatus(for: level)
        if status != .notDetermined { return status }
        return await PHPhotoLibrary.requestAuthorization(for: level)
    }, addFile: { url in
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = url.lastPathComponent
            PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: options)
        }
    })

    func save(_ url: URL, allowed: () -> Bool) async throws {
        guard allowed() else { throw CancellationError() }
        let status = await requestAccess(.addOnly)
        try Task.checkCancellation()
        guard allowed() else { throw CancellationError() }
        switch status {
        case .authorized, .limited: try await addFile(url)
        case .restricted: throw SaveError.restricted
        default: throw SaveError.permission
        }
    }
}
