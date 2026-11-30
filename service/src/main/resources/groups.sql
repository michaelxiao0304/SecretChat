-- Account closure dissolves a fixed group. Reserve its opaque ID so a different group cannot reopen its history.
CREATE TABLE IF NOT EXISTS sc_directory.group_ids (
    group_id CHAR(36) PRIMARY KEY
);
CREATE TABLE IF NOT EXISTS sc_directory.chat_groups (
    group_id CHAR(36) PRIMARY KEY,
    owner_id CHAR(36) NOT NULL,
    title VARCHAR(256) NOT NULL,
    FOREIGN KEY (group_id) REFERENCES sc_directory.group_ids(group_id),
    FOREIGN KEY (owner_id) REFERENCES sc_directory.accounts(account_id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS sc_directory.group_members (
    group_id CHAR(36) NOT NULL,
    account_id CHAR(36) NOT NULL,
    PRIMARY KEY (group_id,account_id),
    INDEX member_groups (account_id,group_id),
    FOREIGN KEY (group_id) REFERENCES sc_directory.chat_groups(group_id) ON DELETE CASCADE,
    FOREIGN KEY (account_id) REFERENCES sc_directory.accounts(account_id) ON DELETE CASCADE
);
-- Direct messages keep their original UUID. Group keys use group UUID + "/" + message UUID.
ALTER TABLE mailbox_delivery MODIFY COLUMN message_id VARCHAR(73) NOT NULL;
