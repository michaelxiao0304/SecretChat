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
    @State private var path: [ChatDestination] = []
    @State private var creatingGroup = false
    @State private var createdGroup: UUID?

    var body: some View {
        NavigationStack(path: $path) {
            TabView(selection: $selection) {
                MessagesScreen(model: model) { selection = .contacts }
                    .tabItem { Label(MainTab.messages.rawValue, systemImage: "bubble.left.and.bubble.right") }
                    .tag(MainTab.messages)
                ContactsScreen(model: model)
                    .tabItem { Label(MainTab.contacts.rawValue, systemImage: "person.2") }
                    .tag(MainTab.contacts)
                MyProfileScreen(model: model)
                    .tabItem { Label(MainTab.me.rawValue, systemImage: "person.crop.circle") }
                    .tag(MainTab.me)
            }
            .navigationTitle(selection.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if selection == .messages {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("发起群聊", systemImage: "person.3.fill") { creatingGroup = true }
                    }
                }
            }
            .sheet(isPresented: $creatingGroup, onDismiss: {
                if let id = createdGroup { path.append(.group(id)); createdGroup = nil }
            }) {
                NavigationStack {
                    GroupCreationScreen(model: model) { id in
                        createdGroup = id
                        creatingGroup = false
                    }
                }.protectedSurface()
            }
            .navigationDestination(for: ChatDestination.self) { destination in
                switch destination {
                case .direct(let peer):
                    ConversationScreen(model: model, id: peer)
                case .group(let id):
                    GroupConversationScreen(model: model, id: id)
                }
            }
        }
    }
}
