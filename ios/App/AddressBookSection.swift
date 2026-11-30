// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

struct AddressBookSection: Identifiable {
    enum Index: Hashable, Comparable {
        case letter(Character)
        case symbol
        case unnamed
    }

    let id: Index
    let contacts: [Contact]

    var title: String {
        switch id {
        case .letter(let initial): return String(initial)
        case .symbol: return "#"
        case .unnamed: return "未设置昵称"
        }
    }

    static func group(_ contacts: [Contact]) -> [Self] {
        let groups = Dictionary(grouping: contacts.map(Entry.init), by: \.index)
        return groups.sorted { $0.key < $1.key }.map { index, entries in
            Self(id: index, contacts: entries.sorted(by: Entry.precedes).map(\.contact))
        }
    }

    private struct Entry {
        let contact: Contact
        let index: Index
        let key: String

        init(_ contact: Contact) {
            self.contact = contact
            guard let nickname = contact.nickname.flatMap(Nickname.normalize) else {
                index = .unnamed
                key = ""
                return
            }
            let latin = nickname.applyingTransform(.mandarinToLatin, reverse: false) ?? nickname
            let locale = Locale(identifier: "zh_Hans_CN")
            key = latin.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: locale)
            if let first = key.uppercased(with: locale).first, first.isASCII, first.isLetter {
                index = .letter(first)
            } else {
                index = .symbol
            }
        }

        static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
            if lhs.key != rhs.key { return lhs.key < rhs.key }
            return lhs.contact.id.wire < rhs.contact.id.wire
        }
    }
}
