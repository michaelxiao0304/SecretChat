package chat.secretchat.admin;

import static org.assertj.core.api.Assertions.assertThat;
import org.junit.jupiter.api.Test;
import org.springframework.core.io.ClassPathResource;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.datasource.DriverManagerDataSource;
import org.springframework.jdbc.datasource.init.ResourceDatabasePopulator;

class DirectoryMigrationTest {
    @Test void existingAccountsKeepTheirContactsAcrossRepeatedNicknameMigration() {
        var dataSource = new DriverManagerDataSource("jdbc:h2:mem:friends_migration;MODE=MySQL;DB_CLOSE_DELAY=-1", "sa", "");
        new ResourceDatabasePopulator(new ClassPathResource("directory.sql")).execute(dataSource);
        var db = new JdbcTemplate(dataSource);
        db.update("INSERT INTO sc_directory.accounts(account_id,email) VALUES ('a','a@test.example'),('b','b@test.example')");
        db.update("INSERT INTO sc_directory.contacts(first_id,second_id) VALUES ('a','b')");
        var migration = new ResourceDatabasePopulator(new ClassPathResource("friends.sql"));
        migration.execute(dataSource);
        var avatars = new ResourceDatabasePopulator(new ClassPathResource("avatars.sql"));
        avatars.execute(dataSource);
        var friends = new DirectoryFriends(db);
        assertThat(friends.profile("a").avatarVersion()).isNull();
        db.update("INSERT INTO sc_directory.account_avatars(account_id,sha256,jpeg) VALUES (?,?,?)",
            "a", "f".repeat(64), new byte[]{1});
        avatars.execute(dataSource);
        assertThat(friends.profile("a").avatarVersion()).isEqualTo("f".repeat(64));
        assertThat(friends.profile("a").nickname()).isNull();
        friends.rename("a","旧友");
        migration.execute(dataSource);
        assertThat(friends.profile("a").nickname()).isEqualTo("旧友");
        assertThat(friends.connected("a","b")).isTrue();
    }
}
