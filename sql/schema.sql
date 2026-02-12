-- ============================================================
-- PSA Collection Valuation - Core Schema
-- ============================================================

-- 1) Your inventory: one row per graded card you own.
CREATE TABLE IF NOT EXISTS psa_cards (
    card_id            BIGSERIAL PRIMARY KEY,

    -- Card identity
    sport              TEXT NOT NULL DEFAULT 'baseball',
    player             TEXT NOT NULL,
    year               INT  NOT NULL,
    set_name           TEXT NOT NULL,         -- e.g., "Topps Chrome"
    card_number        TEXT,                  -- e.g., "201", "US150"
    insert_name        TEXT,                  -- e.g., "Refractor", "Auto", "Gold /50"
    parallel           TEXT,                  -- e.g., "Refractor", "Gold", "XFractor"
    serial_numbered_to INT,                   -- e.g., 50 if /50, else NULL

    -- Grading
    grading_company    TEXT NOT NULL DEFAULT 'PSA',
    grade              INT  NOT NULL,         -- 1-10
    cert_number        TEXT,                  -- optional but useful
    qualifiers         TEXT,                  -- PSA qualifiers if any (OC, MK, etc.)

    -- Acquisition metadata (optional but nice)
    acquired_date      DATE,
    acquired_price     NUMERIC(12,2),         -- what you paid, if you track it
    notes              TEXT,

    created_at         TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at         TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
);

-- Helpful index for searching your own inventory
CREATE INDEX IF NOT EXISTS idx_psa_cards_player_year_set_grade
    ON psa_cards (player, year, set_name, grade);


-- 2) Comparable sales: one row per observed sale (usually eBay sold).
-- This is intentionally source-agnostic: you can pull from eBay, 130point, PWCC, etc.
CREATE TABLE IF NOT EXISTS sales_comps (
    comp_id        BIGSERIAL PRIMARY KEY,

    -- What was sold (as text fields; we’ll link to inventory separately)
    sport          TEXT NOT NULL DEFAULT 'baseball',
    player         TEXT NOT NULL,
    year           INT  NOT NULL,
    set_name       TEXT NOT NULL,
    card_number    TEXT,
    insert_name    TEXT,
    parallel       TEXT,
    serial_numbered_to INT,

    grading_company TEXT NOT NULL DEFAULT 'PSA',
    grade           INT  NOT NULL,

    -- Sale details
    sale_date      DATE NOT NULL,
    sale_price     NUMERIC(12,2) NOT NULL,   -- price paid (not including shipping unless you decide)
    currency       TEXT NOT NULL DEFAULT 'USD',
    source         TEXT NOT NULL DEFAULT 'ebay', -- 'ebay', '130point', etc.
    source_item_id TEXT,                      -- listing id / auction id
    title          TEXT,                      -- raw listing title if you store it
    url            TEXT,                      -- optional

    -- Cleaning controls
    is_outlier     BOOLEAN NOT NULL DEFAULT FALSE,  -- mark weird comps
    condition_note TEXT,                             -- e.g., "low pop", "bad photo", etc.

    created_at     TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_sales_comps_match_keys
    ON sales_comps (player, year, set_name, grade);


-- 3) Optional: explicit mapping table (inventory card -> comp rows).
-- If you don’t want fuzzy matching (player/year/set/grade), you can map comps to a specific card.
-- This is useful if you have variants where text matching is ambiguous.
CREATE TABLE IF NOT EXISTS card_comp_links (
    card_id BIGINT NOT NULL REFERENCES psa_cards(card_id) ON DELETE CASCADE,
    comp_id BIGINT NOT NULL REFERENCES sales_comps(comp_id) ON DELETE CASCADE,
    PRIMARY KEY (card_id, comp_id)
);


-- ============================================================
-- Valuation Views
-- ============================================================

-- A) “Comps by card” using explicit links when available,
-- otherwise falls back to fuzzy matching on player/year/set/grade + optional fields.
-- (This design lets you start easy and later tighten accuracy.)
CREATE VIEW IF NOT EXISTS v_card_comps AS
WITH linked AS (
    SELECT
        c.card_id,
        s.sale_date,
        s.sale_price
    FROM card_comp_links l
    JOIN psa_cards c ON c.card_id = l.card_id
    JOIN sales_comps s ON s.comp_id = l.comp_id
    WHERE s.is_outlier = FALSE
),
fuzzy AS (
    SELECT
        c.card_id,
        s.sale_date,
        s.sale_price
    FROM psa_cards c
    JOIN sales_comps s
      ON s.player = c.player
     AND s.year = c.year
     AND s.set_name = c.set_name
     AND s.grade = c.grade
     AND s.grading_company = c.grading_company
     AND (s.card_number IS NULL OR c.card_number IS NULL OR s.card_number = c.card_number)
     AND (s.parallel    IS NULL OR c.parallel    IS NULL OR s.parallel = c.parallel)
     AND (s.insert_name IS NULL OR c.insert_name IS NULL OR s.insert_name = c.insert_name)
     AND (s.serial_numbered_to IS NULL OR c.serial_numbered_to IS NULL OR s.serial_numbered_to = c.serial_numbered_to)
    WHERE s.is_outlier = FALSE
),
unioned AS (
    SELECT * FROM linked
    UNION ALL
    SELECT * FROM fuzzy
)
SELECT
    card_id,
    sale_date,
    sale_price
FROM unioned;


-- B) Percentile-based valuation per card.
-- Interpreting range:
--   low_value  = “quick sale” (30th percentile)
--   mid_value  = median (50th percentile)
--   high_value = “patient sale” (70th percentile)
CREATE VIEW IF NOT EXISTS v_card_valuation AS
SELECT
    c.card_id,
    c.player,
    c.year,
    c.set_name,
    c.card_number,
    c.parallel,
    c.insert_name,
    c.grade,
    COUNT(vc.sale_price) AS comp_count,

    -- Percentiles (Postgres syntax)
    PERCENTILE_CONT(0.30) WITHIN GROUP (ORDER BY vc.sale_price) AS low_value,
    PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY vc.sale_price) AS mid_value,
    PERCENTILE_CONT(0.70) WITHIN GROUP (ORDER BY vc.sale_price) AS high_value,

    MIN(vc.sale_date) AS earliest_comp_date,
    MAX(vc.sale_date) AS latest_comp_date
FROM psa_cards c
LEFT JOIN v_card_comps vc
  ON vc.card_id = c.card_id
GROUP BY
    c.card_id, c.player, c.year, c.set_name, c.card_number, c.parallel, c.insert_name, c.grade;


-- C) Portfolio rollup with a fee/shipping haircut.
-- Adjust these constants to taste.
CREATE VIEW IF NOT EXISTS v_portfolio_summary AS
WITH params AS (
    SELECT
        0.135::NUMERIC AS fee_rate,       -- ~eBay + payment processing (rough)
        4.50::NUMERIC  AS ship_cost       -- average net shipping cost you eat per card
)
SELECT
    COUNT(*) AS card_count,
    SUM(COALESCE(low_value, 0))  AS gross_low,
    SUM(COALESCE(high_value, 0)) AS gross_high,

    -- net proceeds estimates
    SUM(COALESCE(low_value, 0)  * (1 - p.fee_rate) - p.ship_cost)  AS net_low,
    SUM(COALESCE(high_value, 0) * (1 - p.fee_rate) - p.ship_cost)  AS net_high,

    -- coverage metrics
    SUM(CASE WHEN comp_count >= 5 THEN 1 ELSE 0 END) AS cards_with_5plus_comps,
    SUM(CASE WHEN comp_count = 0 THEN 1 ELSE 0 END)  AS cards_with_no_comps
FROM v_card_valuation
CROSS JOIN params p;