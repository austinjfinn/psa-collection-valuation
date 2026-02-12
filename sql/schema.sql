-- Schema for tracking PSA graded cards
CREATE TABLE psa_cards (
    id INTEGER PRIMARY KEY,
    player TEXT,
    year INTEGER,
    set_name TEXT,
    grade INTEGER,
    cert_number TEXT,
    purchase_price NUMERIC
);
