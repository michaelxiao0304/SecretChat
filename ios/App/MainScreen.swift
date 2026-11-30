// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

enum AppStart {
    case loading, registration, tabs

    init(profile: Profile?) {
        guard let profile else { self = .loading; return }
        self = profile.account == nil ? .registration : .tabs
    }
}

enum MainTab: String, CaseIterable {
    case messages = "消息", contacts = "通讯录", me = "我"
    static let initial = Self.messages
}

struct MainScreen: View {
    @ObservedObject var model: DeviceModel
    @State private var selection = MainTab.initial
    @State private var messagesPath: [ChatDestination] = []
    @State private var creatingGroup = false
    @State private var createdGroup: UUID?

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack(path: $messagesPath) {
                MessagesScreen(model: model) { selection = .contacts }
                    .navigationTitle(MainTab.messages.rawValue)
                    .navigationBarTitleDisplayMode(.inline)
                    .navigationDestination(for: ChatDestination.self, destination: conversation)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("发起群聊", systemImage: "person.3.fill") { creatingGroup = true }
                        }
                    }
            }
            .tabItem { Label(MainTab.messages.rawValue, systemImage: "bubble.left.and.bubble.right") }
            .tag(MainTab.messages)

            NavigationStack {
                ContactsScreen(model: model)
                    .navigationBarTitleDisplayMode(.inline)
                    .navigationDestination(for: ChatDestination.self, destination: conversation)
            }
            .tabItem { Label(MainTab.contacts.rawValue, systemImage: "person.2") }
            .tag(MainTab.contacts)

            NavigationStack {
                MyProfileScreen(model: model)
                    .navigationTitle(MainTab.me.rawValue)
                    .navigationBarTitleDisplayMode(.inline)
            }
            .tabItem { Label(MainTab.me.rawValue, systemImage: "person.crop.circle") }
            .tag(MainTab.me)
        }
        .sheet(isPresented: $creatingGroup, onDismiss: {
            if let id = createdGroup { messagesPath.append(.group(id)); createdGroup = nil }
        }) {
            NavigationStack {
                GroupCreationScreen(model: model) { id in
                    createdGroup = id
                    creatingGroup = false
                }
            }.protectedSurface()
        }
    }

    @ViewBuilder private func conversation(_ destination: ChatDestination) -> some View {
        switch destination {
        case .direct(let peer):
            ConversationScreen(model: model, id: peer).toolbar(.hidden, for: .tabBar)
        case .group(let id):
            GroupConversationScreen(model: model, id: id).toolbar(.hidden, for: .tabBar)
        }
    }
}
