// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct AvatarView: View {
    @ObservedObject var model: DeviceModel
    let id: UUID
    let nickname: String?
    let version: String?
    var size: CGFloat = 44

    private struct Revision: Equatable {
        let id: UUID
        let version: String?
    }
    @State private var loaded: (Revision, UIImage)?
    private var revision: Revision { Revision(id: id, version: model.visibleAvatarVersion(for: id) == version ? version : nil) }

    var body: some View {
        let current = revision
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.23)
                .fill(InvitationStyle.ink.opacity(0.12))
            if let (key, image) = loaded, key == current {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Text(Avatar.initial(nickname: nickname, id: id))
                    .font(.system(size: size * 0.43, weight: .semibold))
                    .foregroundStyle(InvitationStyle.ink)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.23))
        .accessibilityHidden(true)
        .task(id: current) {
            loaded = nil
            guard let version = current.version, let data = try? await model.avatar(for: id, version: version),
                  let image = UIImage(data: data), !Task.isCancelled else { return }
            loaded = (current, image)
        }
    }
}
