package chat.secretchat.admin;

import static org.springframework.http.HttpStatus.*;
import java.time.Clock;
import java.time.Duration;
import java.util.Arrays;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.event.EventListener;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.server.ResponseStatusException;

@Service
class Attachments {
    static final int CHUNK_SIZE = 512 * 1024;
    private static final int OVERHEAD = 28, MAX_BYTES = 16 * 1024 * 1024 + OVERHEAD;
    private static final long TTL = Duration.ofDays(14).toMillis();
    private static final Logger log = LoggerFactory.getLogger(Attachments.class);
    record Scope(int bytes, String recipient, String group) {
        Scope {
            if (bytes < OVERHEAD || bytes > MAX_BYTES || (recipient == null) == (group == null)) {
                throw new ResponseStatusException(BAD_REQUEST);
            }
        }
        int chunkBytes(int index) {
            if (index < 0 || index > (bytes - 1) / CHUNK_SIZE) throw new ResponseStatusException(BAD_REQUEST);
            return Math.min(bytes - index * CHUNK_SIZE, CHUNK_SIZE);
        }
    }
    private record Manifest(DeviceIdentity owner, Scope scope, long expires) {}
    private record Usage(long count, long bytes) {
        boolean cannotReserve(int size, long maxCount, long maxBytes) { return count >= maxCount || size > maxBytes - bytes; }
    }
    private final DirectoryService directory;
    private final GroupDirectory groups;
    private final JdbcTemplate db;
    private final Clock clock;
    private final long accountCount, accountBytes, globalCount, globalBytes;

    Attachments(DirectoryService directory, GroupDirectory groups, JdbcTemplate db, Clock clock,
                @Value("${secretchat.attachments.account-count:128}") long accountCount,
                @Value("${secretchat.attachments.account-bytes:134217728}") long accountBytes,
                @Value("${secretchat.attachments.global-count:65536}") long globalCount,
                @Value("${secretchat.attachments.global-bytes:4294967296}") long globalBytes) {
        this.directory=directory; this.groups=groups; this.db=db; this.clock=clock;
        this.accountCount=accountCount; this.accountBytes=accountBytes;
        this.globalCount=globalCount; this.globalBytes=globalBytes;
    }

    @Transactional(isolation=Isolation.READ_COMMITTED)
    public void reserve(DeviceIdentity owner, String id, Scope scope) {
        requireUploadScope(owner,scope);
        // Every service instance reserves against the same budget; chunk transfers never take this lock.
        db.queryForObject("SELECT lock_id FROM attachment_quota_lock WHERE lock_id=1 FOR UPDATE",Integer.class);
        Manifest prior=find(id,true);
        if (prior != null) {
            if (!owner.equals(prior.owner()) || prior.expires() <= clock.millis()) throw new ResponseStatusException(NOT_FOUND);
            if (!scope.equals(prior.scope())) throw new ResponseStatusException(CONFLICT);
            return;
        }
        var account = usage(" WHERE owner_account=?",owner.accountId());
        if (account.cannotReserve(scope.bytes(),accountCount,accountBytes)
                || usage("").cannotReserve(scope.bytes(),globalCount,globalBytes)) {
            throw new ResponseStatusException(TOO_MANY_REQUESTS);
        }
        db.update("""
            INSERT INTO attachment_manifest(attachment_id,owner_account,owner_device,recipient_account,group_id,byte_count,expires_ms)
            VALUES (?,?,?,?,?,?,?)
            """, id,owner.accountId(),owner.deviceId(),scope.recipient(),scope.group(),scope.bytes(),clock.millis()+TTL);
        if (scope.recipient() != null) {
            db.update("INSERT INTO attachment_reader(attachment_id,device_id) VALUES (?,?)",id,directory.deviceForAccount(scope.recipient()));
        } else {
            db.update("""
                INSERT INTO attachment_reader(attachment_id,device_id)
                SELECT ?,d.device_id FROM sc_directory.group_members m JOIN sc_directory.devices d ON d.account_id=m.account_id
                WHERE m.group_id=? AND m.account_id<>? AND NOT EXISTS (
                    SELECT 1 FROM sc_directory.blocks b WHERE (b.account_id=? AND b.peer_id=m.account_id)
                    OR (b.account_id=m.account_id AND b.peer_id=?))
                """,id,scope.group(),owner.accountId(),owner.accountId(),owner.accountId());
        }
    }

    private Usage usage(String filter, Object... parameters) {
        return db.queryForObject("SELECT COUNT(*), COALESCE(SUM(byte_count),0) FROM attachment_manifest"+filter,
            (rs,row) -> new Usage(rs.getLong(1), rs.getLong(2)),parameters);
    }

    private void requireUploadScope(DeviceIdentity owner, Scope scope) {
        if (scope.group() != null) {
            directory.lockActive(owner);
            groups.requireMember(scope.group(),owner.accountId());
        } else {
            if (owner.accountId().equals(scope.recipient())) throw new ResponseStatusException(BAD_REQUEST);
            directory.lockPeers(owner,scope.recipient());
            directory.requireContact(owner.accountId(),scope.recipient());
            directory.requireUnblocked(owner.accountId(),scope.recipient());
        }
    }

    private Manifest find(String id, boolean lock) {
        return db.query("""
            SELECT owner_account,owner_device,byte_count,recipient_account,group_id,expires_ms FROM attachment_manifest WHERE attachment_id=?
            """ + (lock ? " FOR UPDATE" : ""), (rs,n) -> new Manifest(new DeviceIdentity(rs.getString(1),rs.getString(2)),
                new Scope(rs.getInt(3),rs.getString(4),rs.getString(5)),rs.getLong(6)),id).stream().findFirst().orElse(null);
    }

    private Manifest live(String id) {
        var file=find(id,false);
        if (file==null || file.expires() <= clock.millis()) throw new ResponseStatusException(NOT_FOUND);
        return file;
    }

    private void lockUnchanged(String id, Manifest file) {
        // Participant and group locks precede the manifest lock, as in account retirement and group dissolution.
        if (!file.equals(find(id,true)) || file.expires() <= clock.millis()) throw new ResponseStatusException(NOT_FOUND);
    }

    @Transactional(isolation=Isolation.READ_COMMITTED)
    public void upload(DeviceIdentity owner, String id, int index, byte[] bytes) {
        Manifest file=live(id);
        if (!owner.equals(file.owner())) throw new ResponseStatusException(NOT_FOUND);
        requireUploadScope(owner,file.scope());
        lockUnchanged(id,file);
        if (bytes.length != file.scope().chunkBytes(index)) throw new ResponseStatusException(BAD_REQUEST);
        var prior=chunk(id,index);
        if (prior == null) {
            db.update("INSERT INTO attachment_chunk(attachment_id,chunk_index,ciphertext) VALUES (?,?,?)",id,index,bytes);
        } else if (!Arrays.equals(prior,bytes)) {
            throw new ResponseStatusException(CONFLICT);
        }
    }

    private byte[] chunk(String id, int index) {
        return db.query("SELECT ciphertext FROM attachment_chunk WHERE attachment_id=? AND chunk_index=?",
            (rs,n) -> rs.getBytes(1),id,index).stream().findFirst().orElse(null);
    }

    @Transactional(isolation=Isolation.READ_COMMITTED)
    public byte[] download(DeviceIdentity viewer, String id, int index) {
        var file=live(id);
        if (viewer.equals(file.owner())) {
            directory.lockActive(viewer);
            if (file.scope().group()!=null) groups.requireMember(file.scope().group(),viewer.accountId());
        } else {
            requireReader(viewer,id,file);
        }
        lockUnchanged(id,file);
        file.scope().chunkBytes(index);
        byte[] bytes=chunk(id,index);
        if (bytes == null) throw new ResponseStatusException(NOT_FOUND);
        return bytes;
    }

    private void requireReader(DeviceIdentity viewer, String id, Manifest file) {
        String sender=file.owner().accountId();
        if (db.queryForList("SELECT device_id FROM attachment_reader WHERE attachment_id=? AND device_id=?",
                String.class,id,viewer.deviceId()).isEmpty()) throw new ResponseStatusException(NOT_FOUND);
        directory.lockPeers(viewer,sender);
        if (file.scope().group() == null) {
            directory.requireContact(sender,viewer.accountId());
            directory.requireUnblocked(sender,viewer.accountId());
        } else {
            groups.requirePair(file.scope().group(),sender,viewer.accountId());
        }
    }

    @Scheduled(fixedDelay=5000,initialDelayString="${secretchat.mailbox.initial-delay-ms:1000}")
    public void expire() {
        long now=clock.millis();
        var due=db.queryForList("SELECT attachment_id FROM attachment_manifest WHERE expires_ms<=? ORDER BY expires_ms LIMIT 32",String.class,now);
        int deleted=0;
        for (String id:due) deleted+=db.update("DELETE FROM attachment_manifest WHERE attachment_id=? AND expires_ms<=?",id,now);
        if (deleted>0) log.info("event=attachment_expiry deleted={}",deleted);
    }

    @EventListener
    public void retire(DeviceRetired device) {
        db.update("DELETE FROM attachment_manifest WHERE owner_device=? OR recipient_account=?",device.deviceId(),device.accountId());
        db.update("DELETE FROM attachment_reader WHERE device_id=?",device.deviceId());
    }

    @EventListener
    public void dissolve(GroupDirectory.Dissolved group) {
        db.update("DELETE FROM attachment_manifest WHERE group_id=?",group.id());
    }
}
