package chat.secretchat.admin;

import static org.assertj.core.api.Assertions.assertThat;
import org.junit.jupiter.api.Test;
import org.springframework.core.io.ClassPathResource;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.datasource.DriverManagerDataSource;
import org.springframework.jdbc.datasource.init.ResourceDatabasePopulator;

class GroupMigrationTest {
    @Test void wideningTheLiveQueuePreservesLegacyReferencesAndRepeatability() {
        var source = new DriverManagerDataSource("jdbc:h2:mem:group_upgrade;MODE=MySQL;DB_CLOSE_DELAY=-1", "sa", "");
        new ResourceDatabasePopulator(new ClassPathResource("directory.sql"),new ClassPathResource("mailbox.sql")).execute(source);
        var db = new JdbcTemplate(source);
        String message=java.util.UUID.randomUUID().toString();
        db.update("""
            INSERT INTO mailbox_delivery(envelope_ref,sender_account,sender_device,recipient_account,recipient_device,
                message_id,expires_ms,ciphertext_hash,phase) VALUES ('r','a','b','c','d',?,1234,?,'accepted')
            """,message,new byte[32]);
        var migration=new ResourceDatabasePopulator(new ClassPathResource("groups.sql"));
        migration.execute(source);
        migration.execute(source);
        assertThat(db.queryForObject("SELECT message_id FROM mailbox_delivery WHERE envelope_ref='r'",String.class)).isEqualTo(message);
        String grouped=java.util.UUID.randomUUID()+"/"+message;
        db.update("UPDATE mailbox_delivery SET message_id=? WHERE envelope_ref='r'",grouped);
        assertThat(db.queryForObject("SELECT message_id FROM mailbox_delivery WHERE envelope_ref='r'",String.class)).isEqualTo(grouped);
    }
}
