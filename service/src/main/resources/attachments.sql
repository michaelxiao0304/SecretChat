-- Ephemeral queue schema. Device and group retirement removes affected records in the directory transaction.
CREATE TABLE IF NOT EXISTS attachment_quota_lock (
    lock_id INT PRIMARY KEY
);
INSERT INTO attachment_quota_lock(lock_id) VALUES (1) ON DUPLICATE KEY UPDATE lock_id=1;
CREATE TABLE IF NOT EXISTS attachment_manifest (
    attachment_id CHAR(36) PRIMARY KEY,
    owner_account CHAR(36) NOT NULL,
    owner_device CHAR(36) NOT NULL,
    recipient_account CHAR(36),
    group_id CHAR(36),
    byte_count INT NOT NULL,
    expires_ms BIGINT NOT NULL,
    INDEX attachment_owner (owner_account,byte_count),
    INDEX attachment_owner_device (owner_device),
    INDEX attachment_recipient (recipient_account),
    INDEX attachment_group (group_id),
    INDEX attachment_expiry (expires_ms),
    CHECK ((recipient_account IS NULL) <> (group_id IS NULL)),
    CHECK (byte_count BETWEEN 28 AND 16777244)
);
CREATE TABLE IF NOT EXISTS attachment_reader (
    attachment_id CHAR(36) NOT NULL,
    device_id CHAR(36) NOT NULL,
    PRIMARY KEY (attachment_id,device_id),
    INDEX attachment_reader_device (device_id),
    FOREIGN KEY (attachment_id) REFERENCES attachment_manifest(attachment_id) ON DELETE CASCADE
);
CREATE TABLE IF NOT EXISTS attachment_chunk (
    attachment_id CHAR(36) NOT NULL,
    chunk_index INT NOT NULL,
    ciphertext MEDIUMBLOB NOT NULL,
    PRIMARY KEY (attachment_id,chunk_index),
    FOREIGN KEY (attachment_id) REFERENCES attachment_manifest(attachment_id) ON DELETE CASCADE
);
