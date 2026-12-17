-- Триггер 1: должен упасть, если есть отклик на версию
UPDATE vacancy_version SET change_reason = 'test'
WHERE vacancy_version_id = (SELECT vacancy_version_id FROM response LIMIT 1);
-- ERROR: Нельзя изменить версию вакансии А: на неё ссылается N отклик(ов)

DELETE FROM vacancy_version WHERE vacancy_version_id = (SELECT vacancy_version_id FROM response LIMIT 1);
-- ERROR: Нельзя удалить версию вакансии А: на неё ссылается N отклик(ов)

-- Триггер 2: пересечение по переговорной
INSERT INTO interview (response_id, applicant_id, start_at, end_at, format, status, room_id)
VALUES (1, 1, NOW(), NOW() + INTERVAL '1 hour', 'офлайн', 'запланировано', 1);
-- Повторная вставка в тот же интервал в ту же комнату -> ERROR с номером конфликтующего интервью

BEGIN;  -- начало транзакции тестов T2

-- В DO-блоке так:
DO $$
DECLARE
    v_company_id  INTEGER;
    v_room_id     BIGINT;
    v_recruiter   INTEGER;
    v_applicant   INTEGER;
    v_response1   INTEGER;
    v_response2   INTEGER;
    v_interview1  BIGINT;
    v_interview2  BIGINT;
    v_start       TIMESTAMP := date_trunc('hour', NOW()) + INTERVAL '10 days';
BEGIN
    SELECT company_id INTO v_company_id FROM company LIMIT 1;
    INSERT INTO meeting_room (name, company_id)
    VALUES ('TEST-ROOM-T2', v_company_id) RETURNING room_id INTO v_room_id;

    SELECT recruiter_id INTO v_recruiter FROM recruiter LIMIT 1;
    SELECT applicant_id INTO v_applicant FROM applicant LIMIT 1;

    -- Нужны два отклика (интервью ссылается на response_id)
    SELECT response_id INTO v_response1 FROM response LIMIT 1;
    SELECT response_id INTO v_response2 FROM response OFFSET 1 LIMIT 1;

    -- T2.1: первое интервью — успех
    BEGIN
        INSERT INTO interview (response_id, applicant_id, start_at, end_at, format, status, room_id)
        VALUES (v_response1, v_applicant, v_start, v_start + INTERVAL '1 hour',
                'Офлайн', 'запланировано', v_room_id)
        RETURNING interview_id INTO v_interview1;
        RAISE NOTICE 'OK   [T2.1]: первое интервью создано (id=%)', v_interview1;
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL [T2.1]: %', SQLERRM;
    END;

    -- T2.2: то же время, та же комната, другой соискатель -> конфликт по комнате
    BEGIN
        -- нужен другой соискатель, иначе сработает проверка по соискателю раньше
        DECLARE v_applicant2 INTEGER;
        BEGIN
            SELECT applicant_id INTO v_applicant2 FROM applicant OFFSET 1 LIMIT 1;
            INSERT INTO interview (response_id, applicant_id, start_at, end_at, format, status, room_id)
            VALUES (v_response2, v_applicant2, v_start, v_start + INTERVAL '1 hour',
                    'Офлайн', 'запланировано', v_room_id);
            RAISE EXCEPTION 'FAIL [T2.2]: конфликт по комнате не пойман';
        EXCEPTION WHEN OTHERS THEN
            IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF;
            IF position('переговорная' IN SQLERRM) = 0 THEN
                RAISE EXCEPTION 'FAIL [T2.2]: не та ошибка: %', SQLERRM;
            END IF;
            RAISE NOTICE 'OK   [T2.2]: конфликт по комнате -> %', SQLERRM;
        END;
    END;

    -- T2.3: тот же соискатель, другая комната -> конфликт по соискателю
    BEGIN
        DECLARE v_room2 BIGINT;
        BEGIN
            INSERT INTO meeting_room (name, company_id)
            VALUES ('TEST-ROOM-T2-b', v_company_id) RETURNING room_id INTO v_room2;
            INSERT INTO interview (response_id, applicant_id, start_at, end_at, format, status, room_id)
            VALUES (v_response2, v_applicant, v_start, v_start + INTERVAL '1 hour',
                    'Офлайн', 'запланировано', v_room2);
            RAISE EXCEPTION 'FAIL [T2.3]: конфликт по соискателю не пойман';
        EXCEPTION WHEN OTHERS THEN
            IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF;
            IF position('соискатель' IN SQLERRM) = 0 THEN
                RAISE EXCEPTION 'FAIL [T2.3]: не та ошибка: %', SQLERRM;
            END IF;
            RAISE NOTICE 'OK   [T2.3]: конфликт по соискателю -> %', SQLERRM;
        END;
    END;

    -- T2.4: отменённое интервью не мешает
    BEGIN
        INSERT INTO interview (response_id, applicant_id, start_at, end_at, format, status, room_id)
        VALUES (v_response2, v_applicant, v_start, v_start + INTERVAL '1 hour',
                'Офлайн', 'отменено', v_room_id)
        RETURNING interview_id INTO v_interview2;
        RAISE NOTICE 'OK   [T2.4]: отменённое интервью создано (id=%)', v_interview2;
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL [T2.4]: %', SQLERRM;
    END;

    -- T2.5: непересекающийся интервал — успех
    BEGIN
        INSERT INTO interview (response_id, applicant_id, start_at, end_at, format, status, room_id)
        VALUES (v_response1, v_applicant, v_start + INTERVAL '2 hours',
                v_start + INTERVAL '3 hours', 'Офлайн', 'запланировано', v_room_id);
        RAISE NOTICE 'OK   [T2.5]: непересекающийся интервал принят';
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL [T2.5]: %', SQLERRM;
    END;

    -- T2.6: граница [start; end) не пересекается с [end; ...)
    BEGIN
        INSERT INTO interview (response_id, applicant_id, start_at, end_at, format, status, room_id)
        VALUES (v_response1, v_applicant, v_start + INTERVAL '1 hour',
                v_start + INTERVAL '2 hours', 'Офлайн', 'запланировано', v_room_id);
        RAISE NOTICE 'OK   [T2.6]: смежные интервалы не считаются пересечением';
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL [T2.6]: %', SQLERRM;
    END;

    -- T2.7: конфликт по рекрутеру (AFTER-триггер на interview_participant)
    BEGIN
        DECLARE v_rec2 INTEGER;
        BEGIN
            SELECT recruiter_id INTO v_rec2 FROM recruiter OFFSET 1 LIMIT 1;
            INSERT INTO interview_participant (interview_id, recruiter_id)
            VALUES (v_interview1, v_recruiter);

            -- второе интервью с пересечением по времени, другой соискатель,
            -- другая комната — конфликт должен поймать AFTER-триггер по рекрутеру
            DECLARE v_applicanT2 INTEGER;
            BEGIN
                SELECT applicant_id INTO v_applicanT2 FROM applicant OFFSET 2 LIMIT 1;
                INSERT INTO interview (response_id, applicant_id, start_at, end_at, format, status, room_id)
                VALUES (v_response2, v_applicanT2, v_start, v_start + INTERVAL '1 hour',
                        'Онлайн', 'запланировано', NULL)
                RETURNING interview_id INTO v_interview2;

                BEGIN
                    INSERT INTO interview_participant (interview_id, recruiter_id)
                    VALUES (v_interview2, v_recruiter);
                    RAISE EXCEPTION 'FAIL [T2.7]: конфликт по рекрутеру не пойман';
                EXCEPTION WHEN OTHERS THEN
                    IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF;
                    IF position('уже занят в интервью' IN SQLERRM) = 0 THEN
                        RAISE EXCEPTION 'FAIL [T2.7]: не та ошибка: %', SQLERRM;
                    END IF;
                    RAISE NOTICE 'OK   [T2.7]: конфликт по рекрутеру -> %', SQLERRM;
                END;
            END;
        END;
    END;

    RAISE NOTICE '--- T2 завершён ---';
END $$;

ROLLBACK;  -- откатываем всё, что создали в T2