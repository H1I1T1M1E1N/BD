-- Процедура 1 резюме не принадлежит соискателю:
DO $$
DECLARE r BIGINT;
BEGIN
    CALL register_response(1, 10, 5, 1, r);
    RAISE NOTICE 'Создан отклик %', r;
END $$;

-- Процедура 1 вакансия не активна
DO $$
DECLARE
    v_id INTEGER;
    r_id BIGINT;
BEGIN
    SELECT vacancy_id INTO v_id FROM vacancy WHERE publish_status = 'закрыта' LIMIT 1;
    IF v_id IS NULL THEN RAISE NOTICE 'SKIP [T4.2]: нет закрытой вакансии'; RETURN; END IF;
    CALL register_response(1, v_id, 1, 1, r_id);
END $$;

-- Процедура 1 не существующее резюме
DO $$
DECLARE
    v_vac INTEGER;
    r_id BIGINT;
BEGIN
    SELECT vacancy_id INTO v_vac FROM vacancy WHERE publish_status = 'активна' LIMIT 1;
    CALL register_response(1, 1, 100000, 1, r_id);
END $$;

-- Процедура 1 не существующая вакансия
DO $$
DECLARE
    v_vac INTEGER;
    r_id BIGINT;
BEGIN
    SELECT vacancy_id INTO v_vac FROM vacancy WHERE publish_status = 'активна' LIMIT 1;
    CALL register_response(1, 1000000, 1, 1, r_id);
END $$;

-- Процедура 1 скрытое резюме
DO $$
DECLARE
    v_vac INTEGER;
    v_res INTEGER;
    v_owner INTEGER;
    r_id BIGINT;
BEGIN
    SELECT vacancy_id INTO v_vac FROM vacancy WHERE publish_status = 'активна' LIMIT 1;
    SELECT r.resume_id, r.applicant_id INTO v_res, v_owner
    FROM resume r WHERE r.status = 'скрыто' LIMIT 1;
    CALL register_response(v_owner, v_vac, v_res, 1, r_id);
END $$;

-- Процедура 1 дубликат активного отклика
DO $$
DECLARE
    r RECORD;
    r_id BIGINT;
BEGIN
    SELECT r0.applicant_id, r0.resume_version_id, r0.vacancy_version_id,
           rv.resume_id, vv.vacancy_id
    INTO r
    FROM response r0
    JOIN resume_version rv ON rv.resume_version_id = r0.resume_version_id
    JOIN vacancy_version vv ON vv.vacancy_version_id = r0.vacancy_version_id
    JOIN resume rs ON rv.resume_id = rs.resume_id
    WHERE r0.status = 'активен' AND rs.status = 'опубликовано'
    LIMIT 1;

    CALL register_response(r.applicant_id, r.vacancy_id, r.resume_id, 1, r_id);
END $$;

DO $$
DECLARE
    v_app   INTEGER;
    v_vac   INTEGER;
    v_res   INTEGER;
    v_resp  BIGINT;
    v_stage INTEGER;
BEGIN
    -- ищем активную вакансию с текущей версией и опубликованное резюме,
    -- для которых ещё нет активного отклика
    SELECT a.applicant_id, v.vacancy_id, r.resume_id
    INTO v_app, v_vac, v_res
    FROM applicant a
    JOIN resume r ON r.applicant_id = a.applicant_id AND r.status = 'опубликовано'
    JOIN vacancy v ON v.publish_status = 'активна'
    WHERE NOT EXISTS (
        SELECT 1 FROM response resp
        JOIN resume_version rv ON rv.resume_version_id = resp.resume_version_id
        JOIN vacancy_version vv ON vv.vacancy_version_id = resp.vacancy_version_id
        WHERE resp.applicant_id = a.applicant_id
          AND resp.status = 'активен'
          AND rv.resume_id = r.resume_id
          AND vv.vacancy_id = v.vacancy_id
    )
    LIMIT 1;

    IF v_app IS NULL THEN
        RAISE NOTICE 'SKIP [T4.7]: нет подходящей пары';
        RETURN;
    END IF;

    BEGIN
        CALL register_response(v_app, v_vac, v_res, 21001, v_resp);
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL [T4.7]: %', SQLERRM;
    END;

    IF v_resp IS NULL THEN
        RAISE EXCEPTION 'FAIL [T4.7]: процедура не вернула response_id';
    END IF;

    SELECT COUNT(*) INTO v_stage FROM response_stage
    WHERE response_id = v_resp AND stage_type = 'получен';
    IF v_stage = 0 THEN
        RAISE EXCEPTION 'FAIL [T4.7]: не создан первоначальный этап';
    END IF;

    RAISE NOTICE 'OK   [T4.7]: отклик % создан, этап «получен» есть', v_resp;

    -- очистка
    DELETE FROM response_stage WHERE response_id = v_resp;
    DELETE FROM response WHERE response_id = v_resp;
END $$;

-- Процедура 2
-- несуществующий отклик
CALL advance_response_stage(-999999, 'просмотрен', 1, NULL);

-- завершённый отклик
DO $$
DECLARE v_id INTEGER;
BEGIN
    SELECT response_id INTO v_id FROM response WHERE status = 'завершён' LIMIT 1;
    IF v_id IS NULL THEN RAISE NOTICE 'SKIP [T5.2]: нет завершённых'; RETURN; END IF;

    CALL advance_response_stage(v_id, 'просмотрен', 1, NULL);
END $$;

-- тот же этап
DO $$
DECLARE v_id INTEGER; v_stage VARCHAR(100);
BEGIN
    SELECT response_id, current_stage INTO v_id, v_stage
    FROM response WHERE status = 'активен' LIMIT 1;
    IF v_id IS NULL THEN RAISE NOTICE 'SKIP [T5.3]: нет активных'; RETURN; END IF;

    CALL advance_response_stage(v_id, v_stage, 1, NULL);
END $$;

-- недопустимый переход
DO $$
DECLARE v_id INTEGER;
BEGIN
    -- отклик на 'получен', пробуем сразу 'предложение' (недопустимо)
    SELECT response_id INTO v_id FROM response
    WHERE status = 'активен' AND current_stage = 'получен' LIMIT 1;
    IF v_id IS NULL THEN RAISE NOTICE 'SKIP [T5.4]: нет отклика на «получен»'; RETURN; END IF;

    CALL advance_response_stage(v_id, 'предложение', 1, NULL);
END $$;

-- нет полномочий у рекрутера
DO $$
DECLARE
    v_resp  INTEGER;
    v_rec   INTEGER;
BEGIN
    -- отклик на 'получен'
    SELECT response_id INTO v_resp FROM response
    WHERE status = 'активен' AND current_stage = 'получен' LIMIT 1;
    IF v_resp IS NULL THEN RAISE NOTICE 'SKIP [T5.5]: нет отклика на «получен»'; RETURN; END IF;

    -- рекрутер без действующих полномочий (или с несуществующим id)
    SELECT recruiter_id INTO v_rec FROM recruiter
    WHERE recruiter_id NOT IN (
        SELECT recruiter_id FROM recruiter_authority
        WHERE status = 'действует'
          AND CURRENT_DATE BETWEEN date_from AND COALESCE(date_to, CURRENT_DATE)
    ) LIMIT 1;
    IF v_rec IS NULL THEN
        v_rec := -999999;
    END IF;

    CALL advance_response_stage(v_resp, 'просмотрен', v_rec, NULL);
END $$;

-- успешный запуск
DO $$
DECLARE
    v_resp      INTEGER;
    v_company   INTEGER;
    v_rec       INTEGER;
    v_before    INTEGER;
    v_after     INTEGER;
    v_stage_cnt INTEGER;
BEGIN
    -- отклик на 'получен' + компания его вакансии
    SELECT r.response_id, v.company_id
    INTO v_resp, v_company
    FROM response r
    JOIN vacancy_version vv ON vv.vacancy_version_id = r.vacancy_version_id
    JOIN vacancy v ON v.vacancy_id = vv.vacancy_id
    WHERE r.status = 'активен' AND r.current_stage = 'получен'
    LIMIT 1;

    IF v_resp IS NULL THEN
        RAISE NOTICE 'SKIP [T5.6]: нет отклика на «получен»';
        RETURN;
    END IF;

    -- рекрутер с действующим полномочием на эту компанию
    SELECT ra.recruiter_id INTO v_rec
    FROM recruiter_authority ra
    WHERE ra.status = 'действует'
      AND CURRENT_DATE BETWEEN ra.date_from AND COALESCE(ra.date_to, CURRENT_DATE)
      AND ra.object = 'компания:' || v_company
    LIMIT 1;

    IF v_rec IS NULL THEN
        RAISE NOTICE 'SKIP [T5.6]: нет рекрутера с полномочием на компанию %', v_company;
        RETURN;
    END IF;

    SELECT COUNT(*) INTO v_before FROM response_stage WHERE response_id = v_resp;

    BEGIN
        CALL advance_response_stage(v_resp, 'просмотрен', v_rec, (NOW() + INTERVAL '2 days')::TIMESTAMP);
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL [T5.6]: %', SQLERRM;
    END;

    -- проверяем: текущий этап обновился
    PERFORM 1 FROM response WHERE response_id = v_resp AND current_stage = 'просмотрен';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'FAIL [T5.6]: current_stage не обновился';
    END IF;

    -- проверяем: история выросла на 1
    SELECT COUNT(*) INTO v_after FROM response_stage WHERE response_id = v_resp;
    IF v_after <> v_before + 1 THEN
        RAISE EXCEPTION 'FAIL [T5.6]: история не выросла (% -> %)', v_before, v_after;
    END IF;

    -- проверяем: предыдущий этап закрыт (date_to IS NOT NULL)
    PERFORM 1 FROM response_stage
    WHERE response_id = v_resp AND stage_type = 'получен' AND date_to IS NOT NULL;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'FAIL [T5.6]: предыдущий этап не закрыт';
    END IF;

    RAISE NOTICE 'OK   [T5.6]: переход выполнен, история % -> %', v_before, v_after;

    -- очистка (возвращаем как было)
    UPDATE response SET current_stage = 'получен', status = 'активен' WHERE response_id = v_resp;
    DELETE FROM response_stage
    WHERE response_id = v_resp AND stage_type = 'просмотрен';
    UPDATE response_stage SET date_to = NULL
    WHERE response_id = v_resp AND stage_type = 'получен';
END $$;

-- завершение отклика на отказе
DO $$
DECLARE
    v_resp    INTEGER;
    v_company INTEGER;
    v_rec     INTEGER;
BEGIN
    SELECT r.response_id, v.company_id
    INTO v_resp, v_company
    FROM response r
    JOIN vacancy_version vv ON vv.vacancy_version_id = r.vacancy_version_id
    JOIN vacancy v ON v.vacancy_id = vv.vacancy_id
    WHERE r.status = 'активен' AND r.current_stage = 'просмотрен'
    LIMIT 1;

    IF v_resp IS NULL THEN
        RAISE NOTICE 'SKIP [T5.7]: нет отклика на «просмотрен»';
        RETURN;
    END IF;

    SELECT ra.recruiter_id INTO v_rec
    FROM recruiter_authority ra
    WHERE ra.status = 'действует'
      AND CURRENT_DATE BETWEEN ra.date_from AND COALESCE(ra.date_to, CURRENT_DATE)
      AND ra.object = 'компания:' || v_company
    LIMIT 1;

    IF v_rec IS NULL THEN
        RAISE NOTICE 'SKIP [T5.7]: нет рекрутера с полномочием';
        RETURN;
    END IF;

    BEGIN
        CALL advance_response_stage(v_resp, 'отказ', v_rec, NULL);
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL [T5.7]: %', SQLERRM;
    END;

    PERFORM 1 FROM response
    WHERE response_id = v_resp AND current_stage = 'отказ' AND status = 'завершён';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'FAIL [T5.7]: статус не стал «завершён»';
    END IF;

    RAISE NOTICE 'OK   [T5.7]: отклик % завершён на этапе «отказ»', v_resp;

    -- очистка
    UPDATE response SET current_stage = 'просмотрен', status = 'активен' WHERE response_id = v_resp;
    DELETE FROM response_stage WHERE response_id = v_resp AND stage_type = 'отказ';
    UPDATE response_stage SET date_to = NULL
    WHERE response_id = v_resp AND stage_type = 'просмотрен';
END $$;