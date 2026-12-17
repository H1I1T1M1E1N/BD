SET work_mem = '64MB';

CREATE MATERIALIZED VIEW mv_rr AS
SELECT DISTINCT recruiter_id, response_id
FROM response_stage
WITH DATA;

CREATE UNIQUE INDEX idx_mv_rr_pk
    ON mv_rr (recruiter_id, response_id);

ANALYZE mv_rr;

CREATE MATERIALIZED VIEW mv_rsf AS
SELECT
    rs.response_id,
    BOOL_OR(rs.stage_type IN ('приглашен', 'интервью')) AS reached_interview,
    BOOL_OR(rs.stage_type = 'предложение') AS reached_offer
FROM response_stage rs
GROUP BY rs.response_id
WITH DATA;

CREATE UNIQUE INDEX idx_mv_rsf_pk
    ON mv_rsf (response_id);

ANALYZE mv_rsf;

CREATE MATERIALIZED VIEW mv_rfv AS
SELECT
    rs.response_id,
    EXTRACT(EPOCH FROM (MIN(rs.date_from) - r.created_at)) AS first_view_delay
FROM response_stage rs
JOIN response r ON rs.response_id = r.response_id
WHERE rs.stage_type = 'просмотрен'
GROUP BY rs.response_id, r.created_at
WITH DATA;

CREATE UNIQUE INDEX idx_mv_rfv_pk
    ON mv_rfv (response_id);

ANALYZE mv_rfv;

CREATE MATERIALIZED VIEW mv_rrm AS
SELECT
    rr.recruiter_id,
    COUNT(DISTINCT rr.response_id) AS processed_responses,
    COUNT(DISTINCT rr.response_id) FILTER (WHERE rs.stage_type = 'просмотрен') AS viewed_responses,
    COUNT(DISTINCT rr.response_id) FILTER (WHERE rs.stage_type = 'отказ') AS rejected_responses,
    COUNT(rs.stage_id) FILTER (WHERE rs.date_to < CURRENT_TIMESTAMP AND rs.date_to IS NOT NULL) AS overdue_stages,
    COUNT(rs.stage_id) AS total_stages,
    AVG(rfv.first_view_delay) AS avg_time_to_view,
    COUNT(DISTINCT rr.response_id) FILTER (WHERE rsf.reached_interview) AS reached_interview,
    COUNT(DISTINCT rr.response_id) FILTER (WHERE rsf.reached_offer) AS reached_offer
FROM mv_rr rr
LEFT JOIN response_stage rs
       ON rr.response_id = rs.response_id
      AND rr.recruiter_id = rs.recruiter_id
LEFT JOIN mv_rsf rsf ON rr.response_id = rsf.response_id
LEFT JOIN mv_rfv rfv ON rr.response_id = rfv.response_id
GROUP BY rr.recruiter_id
WITH DATA;

CREATE UNIQUE INDEX idx_mv_rrm_pk
    ON mv_rrm (recruiter_id);

ANALYZE mv_rrm;

CREATE MATERIALIZED VIEW mv_rim AS
SELECT
    ip.recruiter_id,
    COUNT(DISTINCT i.interview_id) AS conducted_interviews,
    COUNT(DISTINCT i.interview_id) FILTER (WHERE i.status = 'отменено') AS cancelled_interviews,
    COUNT(DISTINCT i.interview_id) FILTER (WHERE i.result = 'положительный') AS positive_interviews,
    AVG(EXTRACT(EPOCH FROM (i.end_at - i.start_at))) AS avg_interview_duration
FROM interview_participant ip
JOIN interview i ON ip.interview_id = i.interview_id
GROUP BY ip.recruiter_id
WITH DATA;

CREATE UNIQUE INDEX idx_mv_rim_pk
    ON mv_rim (recruiter_id);

ANALYZE mv_rim;

CREATE MATERIALIZED VIEW mv_rom AS
SELECT
    rr.recruiter_id,
    COUNT(DISTINCT jo.offer_id) AS sent_offers,
    COUNT(DISTINCT jo.offer_id) FILTER (WHERE jo.status = 'принято') AS accepted_offers,
    COUNT(DISTINCT jo.offer_id) FILTER (WHERE jo.status = 'отклонено') AS rejected_offers,
    AVG(EXTRACT(EPOCH FROM (jo.offer_date::TIMESTAMP - r.created_at))) AS avg_time_to_offer
FROM mv_rr rr
JOIN response r ON rr.response_id = r.response_id
LEFT JOIN job_offer jo ON rr.response_id = jo.response_id
GROUP BY rr.recruiter_id
WITH DATA;

CREATE UNIQUE INDEX idx_mv_rom_pk
    ON mv_rom (recruiter_id);

ANALYZE mv_rom;


-- 1. Обновляем независимые MV
REFRESH MATERIALIZED VIEW CONCURRENTLY mv_rr;
REFRESH MATERIALIZED VIEW CONCURRENTLY mv_rsf;
REFRESH MATERIALIZED VIEW CONCURRENTLY mv_rfv;
REFRESH MATERIALIZED VIEW CONCURRENTLY mv_rim;

-- 2. Обновляем зависимые MV (после того как обновились их источники)
REFRESH MATERIALIZED VIEW CONCURRENTLY mv_rrm;
REFRESH MATERIALIZED VIEW CONCURRENTLY mv_rom;

-- 3. Выполняем ANALYZE, чтобы планировщих мог лучше работать
ANALYZE mv_rr;
ANALYZE mv_rsf;
ANALYZE mv_rfv;
ANALYZE mv_rim;
ANALYZE mv_rrm;
ANALYZE mv_rom;

-- Финальный запрос: соединяем MV, считаем конверсии и ранги
EXPLAIN (ANALYZE, BUFFERS)
SELECT
    c.name AS company_name,
    d.name AS department_name,
    rec.full_name AS recruiter,
    rrm.processed_responses,
    rrm.viewed_responses,
    rrm.rejected_responses,
    ROUND(rrm.avg_time_to_view / 3600, 2) AS avg_hours_to_view,
    rrm.overdue_stages,
    rrm.total_stages,
    COALESCE(rim.conducted_interviews, 0) AS conducted_interviews,
    COALESCE(rim.cancelled_interviews, 0) AS cancelled_interviews,
    COALESCE(rim.positive_interviews, 0) AS positive_interviews,
    ROUND(rim.avg_interview_duration / 3600, 2) AS avg_interview_hours,
    COALESCE(rom.sent_offers, 0) AS sent_offers,
    COALESCE(rom.accepted_offers, 0) AS accepted_offers,
    COALESCE(rom.rejected_offers, 0) AS rejected_offers,
    ROUND(rom.avg_time_to_offer / 3600, 2) AS avg_hours_to_offer,
    rrm.reached_interview,
    rrm.reached_offer,
    ROUND(rrm.reached_interview::NUMERIC / NULLIF(rrm.processed_responses, 0) * 100, 2) AS interview_conversion,
    ROUND(rrm.reached_offer::NUMERIC / NULLIF(rrm.reached_interview, 0) * 100, 2) AS offer_conversion,
    ROUND(rom.accepted_offers::NUMERIC / NULLIF(rom.accepted_offers + rom.rejected_offers, 0) * 100, 2) AS acceptance_rate,
    ROUND(rrm.overdue_stages::NUMERIC / NULLIF(rrm.total_stages, 0) * 100, 2) AS overdue_rate,
    DENSE_RANK() OVER (
        PARTITION BY c.company_id
        ORDER BY COALESCE(rom.accepted_offers, 0) DESC,
                 ROUND(rrm.reached_offer::NUMERIC / NULLIF(rrm.reached_interview, 0) * 100, 2) DESC,
                 ROUND(rrm.overdue_stages::NUMERIC / NULLIF(rrm.total_stages, 0) * 100, 2) ASC,
                 ROUND(rrm.avg_time_to_view / 3600, 2) ASC,
                 rrm.processed_responses DESC
    ) AS company_rank,
    DENSE_RANK() OVER (
        ORDER BY COALESCE(rom.accepted_offers, 0) DESC,
                 ROUND(rom.accepted_offers::NUMERIC / NULLIF(rom.accepted_offers + rom.rejected_offers, 0) * 100, 2) DESC,
                 COALESCE(rim.conducted_interviews, 0) DESC,
                 ROUND(rrm.avg_time_to_view / 3600, 2) ASC,
                 rrm.overdue_stages ASC
    ) AS overall_rank
FROM mv_rrm rrm
JOIN recruiter rec ON rrm.recruiter_id = rec.recruiter_id
JOIN department d ON rec.department_id = d.department_id
JOIN company c ON d.company_id = c.company_id
LEFT JOIN mv_rim rim ON rrm.recruiter_id = rim.recruiter_id
LEFT JOIN mv_rom rom ON rrm.recruiter_id = rom.recruiter_id
ORDER BY overall_rank;