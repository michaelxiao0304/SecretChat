// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct GroupCreationScreen: View {
    @ObservedObject var model: DeviceModel
    let created: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft = GroupDraft()
    @State private var issue: String?
    @State private var creating = false

    var body: some View {
        Form {
            Section("群名称") {
                TextField("输入群名称", text: $draft.title)
            }
            Section {
                let eligible = model.profile?.contacts.filter { model.profile?.allows($0) == true } ?? []
                if eligible.count < 2 { Text("需要至少两位可联系的好友才能发起群聊。").foregroundStyle(.secondary) }
                ForEach(AddressBookSection.group(eligible).flatMap(\.contacts)) { contact in
                    Toggle(isOn: Binding(get: { draft.invited.contains(contact.id) }, set: { selected in
                        if selected { draft.invited.insert(contact.id) } else { draft.invited.remove(contact.id) }
                    })) {
                        HStack {
                            AvatarView(model: model, id: contact.id, nickname: contact.nickname, version: contact.avatarVersion, size: 34)
                            VStack(alignment: .leading) {
                                Text(contact.displayName)
                                Text(String(contact.id.wire.prefix(8))).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }.disabled(!draft.invited.contains(contact.id) && draft.invited.count >= 31)
                }
            } header: { Text("选择好友（已选 \(draft.invited.count)）") } footer: {
                Text("群成员将在创建时确定。每条消息会分别加密给这些成员。")
            }
            if let issue { Text(issue).foregroundStyle(.red) }
        }
        .disabled(creating)
        .navigationTitle("发起群聊").navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(creating)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(creating) }
            ToolbarItem(placement: .confirmationAction) {
                Button("创建") { create() }.disabled(creating || model.profile.flatMap { draft.members(in: $0) } == nil)
            }
        }
    }

    private func create() {
        guard !creating else { return }
        creating = true
        issue = nil
        Task {
            defer { creating = false }
            await model.perform {
                do { created(try await model.createGroup(draft)) }
                catch { issue = error.localizedDescription }
            }
        }
    }
}
