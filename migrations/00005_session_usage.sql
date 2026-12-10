-- +goose Up

-- What each session used: the tokens and cost of its whole file, summed as pi's session stats
-- do (every branch, usage entries such as cache warming and subagents, and summaries). Written
-- on every accepted upload from now on; metadata stored before has no row until the session's
-- next accepted upload, and reads its metrics' totals instead.
CREATE TABLE session_usage (
    type               TEXT    NOT NULL,
    machine_id         TEXT    NOT NULL,
    session_id         TEXT    NOT NULL,
    tokens_input       INTEGER NOT NULL,
    tokens_output      INTEGER NOT NULL,
    tokens_cache_read  INTEGER NOT NULL,
    tokens_cache_write INTEGER NOT NULL,
    cost_usd           REAL    NOT NULL,
    PRIMARY KEY (type, machine_id, session_id),
    FOREIGN KEY (type, machine_id, session_id) REFERENCES session_metadata ON DELETE CASCADE
) STRICT, WITHOUT ROWID;

-- pi-agent.metrics version 2 entries have no token and cost totals: keep the payload version,
-- and let the totals be NULL. Every row stored before is version 1 (the only one read then).
ALTER TABLE session_metrics ADD COLUMN version INTEGER NOT NULL DEFAULT 1;

-- SQLite cannot drop NOT NULL from a column: move each total to a new nullable column of
-- the same name.
ALTER TABLE session_metrics ADD COLUMN tokens_input_n INTEGER;
ALTER TABLE session_metrics ADD COLUMN tokens_output_n INTEGER;
ALTER TABLE session_metrics ADD COLUMN tokens_cache_read_n INTEGER;
ALTER TABLE session_metrics ADD COLUMN tokens_cache_write_n INTEGER;
ALTER TABLE session_metrics ADD COLUMN cost_usd_n REAL;
UPDATE session_metrics SET tokens_input_n = tokens_input, tokens_output_n = tokens_output,
    tokens_cache_read_n = tokens_cache_read, tokens_cache_write_n = tokens_cache_write,
    cost_usd_n = cost_usd;
ALTER TABLE session_metrics DROP COLUMN tokens_input;
ALTER TABLE session_metrics DROP COLUMN tokens_output;
ALTER TABLE session_metrics DROP COLUMN tokens_cache_read;
ALTER TABLE session_metrics DROP COLUMN tokens_cache_write;
ALTER TABLE session_metrics DROP COLUMN cost_usd;
ALTER TABLE session_metrics RENAME COLUMN tokens_input_n TO tokens_input;
ALTER TABLE session_metrics RENAME COLUMN tokens_output_n TO tokens_output;
ALTER TABLE session_metrics RENAME COLUMN tokens_cache_read_n TO tokens_cache_read;
ALTER TABLE session_metrics RENAME COLUMN tokens_cache_write_n TO tokens_cache_write;
ALTER TABLE session_metrics RENAME COLUMN cost_usd_n TO cost_usd;
