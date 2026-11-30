package chat.secretchat.admin;

import static org.assertj.core.api.Assertions.*;
import org.junit.jupiter.api.Test;
import org.springframework.web.server.ResponseStatusException;

class NicknameTest {
    @Test void countsNormalizedUnicodeScalarsAndStripsOnlyBoundaryWhitespace() {
        String composed = "é".repeat(32);
        assertThat(DirectoryFriends.normalize("\t" + "e\u0301".repeat(32) + "\r")).isEqualTo(composed);
        assertThat(DirectoryFriends.normalize("\u0085小 满\u00a0")).isEqualTo("小 满");
        assertThat(DirectoryFriends.normalize("😀".repeat(32))).isEqualTo("😀".repeat(32));
        for (String invalid : new String[]{ null, "", " ", "\t\r", "e".repeat(33), "a\u0000b", "a\ud800" }) {
            assertThatThrownBy(() -> DirectoryFriends.normalize(invalid)).isInstanceOf(ResponseStatusException.class);
        }
    }
}
