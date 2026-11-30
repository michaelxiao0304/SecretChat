package chat.secretchat.admin;

import static org.springframework.http.HttpStatus.*;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.io.InputStream;
import javax.imageio.ImageIO;
import javax.imageio.stream.MemoryCacheImageInputStream;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.server.ResponseStatusException;

@Service
class AccountAvatars {
    private static final int MAX_BYTES = 65536;
    private static final int MAX_SIDE = 256;
    private final JdbcTemplate db;
    private final DirectoryService directory;

    AccountAvatars(JdbcTemplate db, DirectoryService directory) {
        this.db = db;
        this.directory = directory;
    }

    static byte[] readUpload(InputStream input) throws IOException {
        byte[] jpeg = input.readNBytes(MAX_BYTES + 1);
        if (jpeg.length > MAX_BYTES) throw new ResponseStatusException(CONTENT_TOO_LARGE);
        if (jpeg.length < 4 || jpeg[jpeg.length - 2] != (byte)0xff || jpeg[jpeg.length - 1] != (byte)0xd9) {
            throw new ResponseStatusException(BAD_REQUEST, "Incomplete JPEG");
        }
        var reader = ImageIO.getImageReadersByFormatName("JPEG").next();
        try (var stream = new MemoryCacheImageInputStream(new ByteArrayInputStream(jpeg))) {
            reader.setInput(stream, true, true);
            if (reader.getWidth(0) > MAX_SIDE || reader.getHeight(0) > MAX_SIDE) {
                throw new ResponseStatusException(BAD_REQUEST, "Avatar exceeds dimensions");
            }
            reader.read(0);
            return jpeg;
        } catch (IOException | IllegalArgumentException invalid) {
            throw new ResponseStatusException(BAD_REQUEST, "Invalid JPEG");
        } finally {
            reader.dispose();
        }
    }

    @Transactional
    public void replace(DeviceIdentity owner, byte[] jpeg) {
        directory.lockActive(owner);
        db.update("""
            INSERT INTO sc_directory.account_avatars(account_id,sha256,jpeg) VALUES (?,?,?)
            ON DUPLICATE KEY UPDATE sha256=VALUES(sha256), jpeg=VALUES(jpeg)
            """, owner.accountId(), DirectorySecrets.digest(jpeg), jpeg);
    }

    @Transactional
    public void remove(DeviceIdentity owner) {
        directory.lockActive(owner);
        db.update("DELETE FROM sc_directory.account_avatars WHERE account_id=?", owner.accountId());
    }

    @Transactional
    public byte[] read(DeviceIdentity viewer, String owner, String version) {
        String account = viewer.accountId();
        if (account.equals(owner)) {
            directory.lockActive(viewer);
        } else {
            directory.lockPeers(viewer, owner);
            directory.requireContact(account, owner);
            if (directory.isBlocked(account, owner) || directory.isBlocked(owner, account)) {
                throw new ResponseStatusException(NOT_FOUND);
            }
        }
        if (!version.matches("[a-f0-9]{64}")) throw new ResponseStatusException(NOT_FOUND);
        var rows = db.queryForList("SELECT jpeg FROM sc_directory.account_avatars WHERE account_id=? AND sha256=?",
            byte[].class, owner, version);
        if (rows.isEmpty()) throw new ResponseStatusException(NOT_FOUND);
        return rows.get(0);
    }
}
