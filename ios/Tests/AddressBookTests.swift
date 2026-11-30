// SPDX-License-Identifier: AGPL-3.0-only
import XCTest
@testable import SecretChat

final class AddressBookTests: XCTestCase {
    private func contact(_ suffix: Int, named name: String?) -> Contact {
        let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", suffix))!
        return Contact(accountId: id, deviceId: UUID(), identityKey: Data(), blocked: false, nickname: name)
    }

    func testChineseAndLatinNamesShareAlphabeticalSections() {
        let zhang = contact(3, named: "张三")
        let bao = contact(2, named: "包子")
        let abby = contact(6, named: " Ａbby ")
        let alice = contact(4, named: "Álice")
        let chen = contact(5, named: "陈一")
        let emoji = contact(1, named: "🌙")
        let groups = AddressBookSection.group([emoji, zhang, chen, alice, abby, bao])
        XCTAssertEqual(groups.map(\.title), ["A", "B", "C", "Z", "#"])
        XCTAssertEqual(groups.flatMap(\.contacts).map(\.id), [abby.id, alice.id, bao.id, chen.id, zhang.id, emoji.id])
    }

    func testDuplicateNamesAndMissingNicknamesSortByFullAccountID() {
        let names = [contact(80, named: "阿明"), contact(11, named: "阿明")]
        let unnamed = [contact(25, named: nil), contact(17, named: "   "), contact(21, named: nil)]
        let groups = AddressBookSection.group([unnamed[0], names[0], unnamed[2], names[1], unnamed[1]])
        XCTAssertEqual(groups.map(\.title), ["A", "未设置昵称"])
        XCTAssertEqual(groups.flatMap(\.contacts).map(\.id), [names[1].id, names[0].id, unnamed[1].id, unnamed[2].id, unnamed[0].id])
    }
}
