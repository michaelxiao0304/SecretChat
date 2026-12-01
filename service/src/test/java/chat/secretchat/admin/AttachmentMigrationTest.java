package chat.secretchat.admin;

import static org.assertj.core.api.Assertions.assertThat;
import org.junit.jupiter.api.Test;
import org.springframework.core.io.ClassPathResource;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.datasource.DriverManagerDataSource;
import org.springframework.jdbc.datasource.init.ResourceDatabasePopulator;

class AttachmentMigrationTest {
    @Test void reapplyingQueueMigrationPreservesPartialUploadsAndEarlierMailboxSchema() {
        var source=new DriverManagerDataSource("jdbc:h2:mem:attachment_upgrade;MODE=MySQL;DB_CLOSE_DELAY=-1","sa","");
        new ResourceDatabasePopulator(new ClassPathResource("mailbox.sql")).execute(source);
        var migration=new ResourceDatabasePopulator(new ClassPathResource("attachments.sql"));
        migration.execute(source);
        var db=new JdbcTemplate(source);
        db.update("INSERT INTO attachment_manifest VALUES ('a','o','d','r',NULL,28,1000)");
        db.update("INSERT INTO attachment_chunk VALUES ('a',0,?)",new byte[28]);
        db.update("INSERT INTO attachment_reader VALUES ('a','r1')");
        migration.execute(source);
        assertThat(db.queryForObject("SELECT COUNT(*) FROM attachment_quota_lock",Integer.class)).isOne();
        assertThat(db.queryForObject("SELECT ciphertext FROM attachment_chunk",byte[].class)).hasSize(28);
        db.update("DELETE FROM attachment_manifest");
        assertThat(db.queryForObject("SELECT COUNT(*) FROM attachment_reader",Integer.class)).isZero();
        assertThat(db.queryForObject("SELECT COUNT(*) FROM attachment_chunk",Integer.class)).isZero();
        assertThat(db.queryForObject("SELECT COUNT(*) FROM mailbox_delivery",Integer.class)).isZero();
    }
}
