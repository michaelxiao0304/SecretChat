CREATE TABLE IF NOT EXISTS sc_directory.account_avatars (
    account_id CHAR(36) PRIMARY KEY,
    sha256 CHAR(64) NOT NULL,
    jpeg MEDIUMBLOB NOT NULL,
    FOREIGN KEY (account_id) REFERENCES sc_directory.accounts(account_id) ON DELETE CASCADE
);
