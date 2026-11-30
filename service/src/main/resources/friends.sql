CREATE TABLE IF NOT EXISTS sc_directory.account_nicknames (
    account_id CHAR(36) PRIMARY KEY,
    nickname VARBINARY(128) NOT NULL,
    INDEX nickname_lookup (nickname,account_id),
    FOREIGN KEY (account_id) REFERENCES sc_directory.accounts(account_id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS sc_directory.contact_requests (
    sender_id CHAR(36) NOT NULL,
    recipient_id CHAR(36) NOT NULL,
    PRIMARY KEY (sender_id,recipient_id),
    INDEX incoming_requests (recipient_id,sender_id),
    FOREIGN KEY (sender_id) REFERENCES sc_directory.accounts(account_id) ON DELETE CASCADE,
    FOREIGN KEY (recipient_id) REFERENCES sc_directory.accounts(account_id) ON DELETE CASCADE
);
