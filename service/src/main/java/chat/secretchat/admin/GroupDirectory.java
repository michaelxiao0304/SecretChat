package chat.secretchat.admin;

import static org.springframework.http.HttpStatus.*;
import java.text.Normalizer;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.context.ApplicationEventPublisher;
import org.springframework.context.event.EventListener;
import org.springframework.dao.DuplicateKeyException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.RowCallbackHandler;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.server.ResponseStatusException;

@Service
@Transactional(isolation=Isolation.READ_COMMITTED)
class GroupDirectory {
    private static final Logger log = LoggerFactory.getLogger(GroupDirectory.class);
    private static final int MAX_GROUPS_PER_MEMBER = 128;
    record Group(String id, String title, String ownerId, List<String> members) {}
    record ClosingAccount(String id) {}
    record Dissolved(String id) {}
    record Creation(UUID id, String title, List<UUID> members) {
        Group validated(String owner) {
            if (id == null || members == null || members.size() < 3 || members.size() > 32 || members.stream().anyMatch(java.util.Objects::isNull)) {
                throw new ResponseStatusException(BAD_REQUEST);
            }
            var ids = members.stream().map(UUID::toString).distinct().sorted().toList();
            if (ids.size() != members.size() || !ids.contains(owner)) throw new ResponseStatusException(BAD_REQUEST);
            return new Group(id.toString(), normalizeTitle(title), owner, ids);
        }
        private static String normalizeTitle(String value) {
            if (value == null || value.codePoints().anyMatch(cp -> Character.isISOControl(cp) || Character.getType(cp)==Character.SURROGATE)) {
                throw new ResponseStatusException(BAD_REQUEST);
            }
            int start=0, end=value.length();
            while (start<end && Character.isSpaceChar(value.charAt(start))) start++;
            while (end>start && Character.isSpaceChar(value.charAt(end-1))) end--;
            String name=Normalizer.normalize(value.substring(start,end),Normalizer.Form.NFC);
            if (name.isEmpty() || name.codePointCount(0,name.length()) > 64) throw new ResponseStatusException(BAD_REQUEST);
            return name;
        }
    }
    private final DirectoryService directory;
    private final JdbcTemplate db;
    private final ApplicationEventPublisher events;

    GroupDirectory(DirectoryService directory, JdbcTemplate db, ApplicationEventPublisher events) {
        this.directory=directory;
        this.db=db;
        this.events=events;
    }

    public Group create(DeviceIdentity owner, Creation input) {
        Group group=input.validated(owner.accountId());
        for (String member : group.members()) {
            if (member.equals(owner.accountId())) directory.lockActive(owner);
            else directory.lockAccount(member, NOT_FOUND);
        }
        var existing=locked(group.id());
        if (existing != null) return sameOrConflict(existing,group);
        for (String member : group.members()) {
            if (!member.equals(owner.accountId())) {
                directory.requireContact(owner.accountId(),member);
                directory.requireUnblocked(owner.accountId(),member);
            }
            int count=db.queryForObject("SELECT COUNT(*) FROM sc_directory.group_members WHERE account_id=?",Integer.class,member);
            if (count>=MAX_GROUPS_PER_MEMBER) throw new ResponseStatusException(TOO_MANY_REQUESTS,"Group limit reached");
        }
        try {
            db.update("INSERT INTO sc_directory.group_ids(group_id) VALUES (?)",group.id());
        } catch (DuplicateKeyException simultaneous) {
            return sameOrConflict(locked(group.id()),group);
        }
        db.update("INSERT INTO sc_directory.chat_groups(group_id,owner_id,title) VALUES (?,?,?)",
            group.id(),owner.accountId(),group.title());
        for (String member : group.members()) {
            db.update("INSERT INTO sc_directory.group_members(group_id,account_id) VALUES (?,?)",group.id(),member);
        }
        wakeMembers(group.id(), owner.accountId());
        log.info("event=group_created members={}", group.members().size());
        return group;
    }

    private Group locked(String id) {
        var rows=db.query("SELECT title,owner_id FROM sc_directory.chat_groups WHERE group_id=? FOR UPDATE",
            (rs,n)->new Group(id,rs.getString(1),rs.getString(2),List.of()),id);
        if (rows.isEmpty()) return null;
        var row=rows.get(0);
        var members=db.queryForList("SELECT account_id FROM sc_directory.group_members WHERE group_id=? ORDER BY account_id",String.class,id);
        return new Group(id,row.title(),row.ownerId(),members);
    }

    private Group sameOrConflict(Group stored, Group submitted) {
        if (!submitted.equals(stored)) throw new ResponseStatusException(CONFLICT);
        return stored;
    }

    public List<Group> list(DeviceIdentity viewer) {
        directory.lockActive(viewer);
        var result=new LinkedHashMap<String, Group>();
        db.query("""
            SELECT g.group_id,g.title,g.owner_id,m.account_id FROM sc_directory.group_members own
            JOIN sc_directory.chat_groups g ON g.group_id=own.group_id
            JOIN sc_directory.group_members m ON m.group_id=g.group_id
            WHERE own.account_id=? ORDER BY g.group_id,m.account_id
            """, (RowCallbackHandler) rs -> {
                String id=rs.getString(1);
                Group group=result.get(id);
                if (group==null) {
                    group=new Group(id,rs.getString(2),rs.getString(3),new ArrayList<>());
                    result.put(id,group);
                }
                group.members().add(rs.getString(4));
            },viewer.accountId());
        return List.copyOf(result.values());
    }

    public List<DirectoryService.Contact> contacts(DeviceIdentity viewer, String id) {
        directory.lockActive(viewer);
        requireMember(id,viewer.accountId());
        String account=viewer.accountId();
        return db.query("""
            SELECT d.account_id,d.device_id,d.identity_key,
                   CASE WHEN b.peer_id IS NOT NULL OR rev.peer_id IS NOT NULL THEN 1 ELSE 0 END,n.nickname,
                   CASE WHEN c.first_id IS NOT NULL AND b.peer_id IS NULL AND rev.peer_id IS NULL THEN a.sha256 END
            FROM sc_directory.group_members m JOIN sc_directory.devices d ON d.account_id=m.account_id
            LEFT JOIN sc_directory.account_nicknames n ON n.account_id=m.account_id
            LEFT JOIN sc_directory.blocks b ON b.account_id=? AND b.peer_id=m.account_id
            LEFT JOIN sc_directory.blocks rev ON rev.account_id=m.account_id AND rev.peer_id=?
            LEFT JOIN sc_directory.contacts c ON (c.first_id=? AND c.second_id=m.account_id) OR (c.first_id=m.account_id AND c.second_id=?)
            LEFT JOIN sc_directory.account_avatars a ON a.account_id=m.account_id
            WHERE m.group_id=? AND m.account_id<>? ORDER BY d.account_id
            """,(rs,n)->new DirectoryService.Contact(rs.getString(1),rs.getString(2),DirectoryService.encode(rs.getBytes(3)),
                rs.getBoolean(4),DirectoryFriends.decode(rs.getBytes(5)),rs.getString(6)),account,account,account,account,id,account);
    }

    void requireMember(String id, String account) {
        Group group=locked(id);
        if (group==null || !group.members().contains(account)) throw new ResponseStatusException(NOT_FOUND);
    }

    void requirePair(String id,String sender,String recipient) {
        Group group=locked(id);
        if (group==null || sender.equals(recipient) || !group.members().contains(sender) || !group.members().contains(recipient)) {
            throw new ResponseStatusException(NOT_FOUND);
        }
        directory.requireUnblocked(sender,recipient);
    }

    private void wakeMembers(String group,String excluded) {
        var devices=db.queryForList("""
            SELECT d.device_id FROM sc_directory.devices d JOIN sc_directory.group_members m ON m.account_id=d.account_id
            WHERE m.group_id=? AND m.account_id<>?
            """,String.class,group,excluded);
        for (var device : devices) events.publishEvent(new MailboxService.Signal(device,MailboxService.Hint.GROUPS));
    }

    @EventListener
    public void dissolve(ClosingAccount closing) {
        var ids=db.queryForList("SELECT group_id FROM sc_directory.group_members WHERE account_id=? ORDER BY group_id",String.class,closing.id());
        for (String id : ids) {
            if (locked(id)==null) continue;
            wakeMembers(id,closing.id());
            String pattern=id+"/%";
            db.update("UPDATE mailbox_delivery SET push_due_ms=NULL WHERE message_id LIKE ?",pattern);
            db.update("DELETE FROM queued_envelope WHERE id IN (SELECT envelope_ref FROM mailbox_delivery WHERE message_id LIKE ?)",pattern);
            db.update("DELETE FROM mailbox_delivery WHERE message_id LIKE ?",pattern);
            db.update("DELETE FROM sc_directory.chat_groups WHERE group_id=?",id);
            events.publishEvent(new Dissolved(id));
        }
        if (!ids.isEmpty()) log.info("event=groups_dissolved count={}",ids.size());
    }
}
