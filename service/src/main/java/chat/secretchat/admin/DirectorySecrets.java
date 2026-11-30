package chat.secretchat.admin;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.security.SecureRandom;
import java.util.Base64;
import java.util.HexFormat;

final class DirectorySecrets {
    static final SecureRandom RANDOM = new SecureRandom();
    private DirectorySecrets() {}

    static String token() {
        byte[] bytes = new byte[32];
        RANDOM.nextBytes(bytes);
        return Base64.getUrlEncoder().withoutPadding().encodeToString(bytes);
    }

    static String digest(String token) {
        return digest(token.getBytes(StandardCharsets.US_ASCII));
    }

    static String digest(byte[] bytes) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(bytes));
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }

    static String pushRoute(String deviceTokenHash, String reference) {
        try {
            var hmac = javax.crypto.Mac.getInstance("HmacSHA256");
            hmac.init(new javax.crypto.spec.SecretKeySpec(HexFormat.of().parseHex(deviceTokenHash), "HmacSHA256"));
            return HexFormat.of().formatHex(hmac.doFinal(("SecretChat push v1\n" + reference).getBytes(StandardCharsets.UTF_8)));
        } catch (java.security.GeneralSecurityException e) {
            throw new IllegalStateException(e);
        }
    }

    static boolean validToken(String token) {
        return token != null && token.matches("[A-Za-z0-9_-]{43}");
    }
}
