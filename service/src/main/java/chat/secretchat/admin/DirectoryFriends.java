package chat.secretchat.admin;

import static java.nio.charset.StandardCharsets.UTF_8;
import static org.springframework.http.HttpStatus.BAD_REQUEST;
import static org.springframework.http.HttpStatus.NOT_FOUND;
import java.text.Normalizer;
import java.util.List;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Repository;
import org.springframework.web.server.ResponseStatusException;

/** Operations on account profiles and relationships run under DirectoryService's account locks. */
@Repository
class DirectoryFriends {
    record Profile(String accountId, String nickname) {}
    record AccountProfile(String accountId, String nickname, String avatarVersion) {}
    private final JdbcTemplate db;

    DirectoryFriends(JdbcTemplate db) { this.db = db; }

    static String normalize(String input) {
        if (input == null) throw new ResponseStatusException(BAD_REQUEST, "Missing nickname");
        String name = Normalizer.normalize(stripSpaces(input), Normalizer.Form.NFC);
        if (name.isEmpty() || name.codePointCount(0, name.length()) > 32) {
            throw new ResponseStatusException(BAD_REQUEST, "Nickname must contain 1 to 32 characters");
        }
        if (name.codePoints().anyMatch(cp -> Character.isISOControl(cp) || Character.getType(cp) == Character.SURROGATE)) {
            throw new ResponseStatusException(BAD_REQUEST, "Invalid nickname");
        }
        return name;
    }

    private static String stripSpaces(String input) {
        int start = 0;
        int end = input.length();
        while (start < end && isSpace(input.charAt(start))) start++;
        while (end > start && isSpace(input.charAt(end - 1))) end--;
        return input.substring(start, end);
    }

    private static boolean isSpace(char value) {
        return Character.isSpaceChar(value) || (value >= 0x09 && value <= 0x0D) || value == 0x85;
    }

    static String decode(byte[] nickname) { return nickname == null ? null : new String(nickname, UTF_8); }

    void rename(String account, String input) {
        db.update("""
            INSERT INTO sc_directory.account_nicknames(account_id,nickname) VALUES (?,?)
            ON DUPLICATE KEY UPDATE nickname=VALUES(nickname)
            """, account, normalize(input).getBytes(UTF_8));
    }

    AccountProfile profile(String account) {
        return db.queryForObject("""
            SELECT n.nickname,a.sha256 FROM sc_directory.accounts u
            LEFT JOIN sc_directory.account_nicknames n ON n.account_id=u.account_id
            LEFT JOIN sc_directory.account_avatars a ON a.account_id=u.account_id
            WHERE u.account_id=?
            """, (rs, row) -> new AccountProfile(account, decode(rs.getBytes(1)), rs.getString(2)), account);
    }

    List<Profile> search(String account, String input) {
        return db.query("""
            SELECT n.account_id,n.nickname FROM sc_directory.account_nicknames n
            WHERE n.nickname=? AND n.account_id<>?
              AND NOT EXISTS (SELECT 1 FROM sc_directory.blocks b
                              WHERE (b.account_id=? AND b.peer_id=n.account_id)
                                 OR (b.account_id=n.account_id AND b.peer_id=?))
            ORDER BY n.account_id
            """, (rs, row) -> new Profile(rs.getString(1), decode(rs.getBytes(2))),
            normalize(input).getBytes(UTF_8), account, account, account);
    }

    List<Profile> pending(String account) {
        return db.query("""
            SELECT r.sender_id,n.nickname FROM sc_directory.contact_requests r
            LEFT JOIN sc_directory.account_nicknames n ON n.account_id=r.sender_id
            WHERE r.recipient_id=? ORDER BY r.sender_id
            """, (rs, row) -> new Profile(rs.getString(1), decode(rs.getBytes(2))), account);
    }

    private record Pair(String first, String second) {
        static Pair of(String a, String b) { return a.compareTo(b) < 0 ? new Pair(a, b) : new Pair(b, a); }
    }

    boolean connected(String a, String b) {
        var pair = Pair.of(a, b);
        return !db.queryForList("SELECT first_id FROM sc_directory.contacts WHERE first_id=? AND second_id=? FOR UPDATE",
            String.class, pair.first(), pair.second()).isEmpty();
    }

    void connect(String a, String b) {
        var pair = Pair.of(a, b);
        db.update("""
            INSERT INTO sc_directory.contacts(first_id,second_id) VALUES (?,?)
            ON DUPLICATE KEY UPDATE first_id=VALUES(first_id)
            """, pair.first(), pair.second());
        db.update("""
            DELETE FROM sc_directory.contact_requests WHERE (sender_id=? AND recipient_id=?) OR (sender_id=? AND recipient_id=?)
            """, a, b, b, a);
    }

    void request(String sender, String recipient) {
        if (connected(sender, recipient)) return;
        db.update("""
            INSERT INTO sc_directory.contact_requests(sender_id,recipient_id) VALUES (?,?)
            ON DUPLICATE KEY UPDATE sender_id=VALUES(sender_id)
            """, sender, recipient);
    }

    int dismiss(String sender, String recipient) {
        return db.update("DELETE FROM sc_directory.contact_requests WHERE sender_id=? AND recipient_id=?", sender, recipient);
    }

    void accept(String sender, String recipient) {
        if (connected(sender, recipient)) return;
        if (dismiss(sender, recipient) == 0) throw new ResponseStatusException(NOT_FOUND);
        connect(sender, recipient);
    }
}
