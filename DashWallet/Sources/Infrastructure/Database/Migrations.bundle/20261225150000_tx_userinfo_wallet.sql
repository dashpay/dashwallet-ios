-- Two wallets on this device can hold the same transaction, so its metadata is kept per wallet.
-- Rows written before keep an empty walletId and serve every wallet that has no row of its own.
CREATE TABLE tx_userinfo_by_wallet (
    txHash BLOB NOT NULL,
    walletId BLOB NOT NULL DEFAULT x'',
    taxCategory INT NOT NULL DEFAULT 0,
    rate INT NULL,
    rateCurrencyCode VARCHAR(3) NULL,
    rateMaximumFractionDigits INT NULL,
    timestamp BIGINT NULL,
    memo TEXT NULL,
    service TEXT NULL,
    customIconId BLOB NULL,
    PRIMARY KEY (txHash, walletId)
);

INSERT INTO tx_userinfo_by_wallet (
    txHash, taxCategory, rate, rateCurrencyCode, rateMaximumFractionDigits,
    timestamp, memo, service, customIconId)
SELECT txHash, COALESCE(taxCategory, 0), rate, rateCurrencyCode, rateMaximumFractionDigits,
    timestamp, memo, service, customIconId
FROM tx_userinfo WHERE txHash IS NOT NULL;

DROP TABLE tx_userinfo;
ALTER TABLE tx_userinfo_by_wallet RENAME TO tx_userinfo;
