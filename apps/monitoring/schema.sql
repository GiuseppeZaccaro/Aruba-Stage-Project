CREATE TABLE IF NOT EXISTS wp_status_events (
    id BIGINT AUTO_INCREMENT PRIMARY KEY,
    wp_id BIGINT NOT NULL,
    wp_subject VARCHAR(255) NOT NULL,
    project_name VARCHAR(255) NOT NULL,
    status VARCHAR(64) NOT NULL,
    target_env VARCHAR(64) NULL,      -- ambiente target del wp in quel momento (customField1); determina il ruolo
    entered_at DATETIME(3) NOT NULL,
    lock_version INT NOT NULL,
    CONSTRAINT uq_wp_lock_version UNIQUE (wp_id, lock_version),
    INDEX idx_wp_timeline (wp_id, entered_at, id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- sequenza dei cambi di stato O di ambiente (l'handover cambia solo l'ambiente, quindi va tenuto)
CREATE OR REPLACE VIEW v_wp_clean_events AS
WITH ranked_events AS (
    SELECT
        id, wp_id, wp_subject, project_name, status, target_env, entered_at, lock_version,
        LAG(status)     OVER w AS prev_status,
        LAG(target_env) OVER w AS prev_env
    FROM wp_status_events
    WINDOW w AS (PARTITION BY wp_id ORDER BY entered_at ASC, id ASC)
)
SELECT id, wp_id, wp_subject, project_name, status, target_env, entered_at, lock_version
FROM ranked_events
WHERE prev_status IS NULL
   OR status <> prev_status
   OR NOT (target_env <=> prev_env);  -- <=> è l'uguaglianza che gestisce anche i NULL

-- intervalli di tempo per stato, con il ruolo derivato dall'ambiente target
CREATE OR REPLACE VIEW v_wp_time_in_state AS
SELECT
    id, wp_id, wp_subject, project_name, status, target_env,
    CASE UPPER(target_env) -- introduce condizionalità per definire una mappa delle responsabilità
        WHEN 'INTEGRATION' THEN 'Sviluppatore'
        WHEN 'TEST'        THEN 'QA'
        WHEN 'PERFORMANCE' THEN 'QA'
        WHEN 'DEMO'        THEN 'PO'
        WHEN 'PRODUZIONE'  THEN 'PO'
    END AS role,
    entered_at AS state_entered_at,
    LEAD(entered_at) OVER w AS state_exited_at,   -- NULL per l'ultimo stato del wp
    ROUND(
        TIMESTAMPDIFF(MICROSECOND, entered_at, LEAD(entered_at) OVER w) / 1000000.0,
        3
    ) AS duration_seconds
FROM v_wp_clean_events
WINDOW w AS (PARTITION BY wp_id ORDER BY entered_at ASC, id ASC);