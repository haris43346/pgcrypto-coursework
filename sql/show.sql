\ir setup.sql
\pset border 1
\echo
\echo '01   ЗАПИСЬ ЧЕРЕЗ ПРЕДСТАВЛЕНИЕ     /     роль приложения'
SET LOCAL ROLE :"app";
\echo 'INSERT INTO api.contacts VALUES'
\echo '  (1,3,''anna@example.test''), (2,4,''anna@example.test'');'
INSERT INTO api.contacts VALUES(1,3,'anna@example.test'),(2,4,'anna@example.test');
\echo 'SELECT * FROM api.contacts ORDER BY id;'
SELECT * FROM api.contacts ORDER BY id;
\if :pause
\prompt 'Нажмите Enter, чтобы посмотреть хранение ... ' next
\endif
\echo '02   ФИЗИЧЕСКАЯ ТАБЛИЦА     /     роль владельца'
SET LOCAL ROLE :"owner";
SELECT id, octet_length(email_box) AS "Байт", left(encode(email_box,'hex'),32) AS "Начало шифротекста",
  left(encode(email_tag,'hex'),16) AS "Начало HMAC" FROM vault.contacts ORDER BY id;
SELECT count(DISTINCT email_box) AS "Разных шифротекстов",
       count(DISTINCT email_tag) AS "Разных меток" FROM vault.contacts;
DO $$ BEGIN
 IF (SELECT count(DISTINCT email_box)<>2 OR count(DISTINCT email_tag)<>1 FROM vault.contacts)
 THEN RAISE EXCEPTION 'Нарушена проверка повторов'; END IF;
END $$;
\if :pause
\prompt 'Enter: проверить доступ ... ' next
\endif
\echo '03   ГРАНИЦЫ ДОСТУПА     /     роль приложения'
SET LOCAL ROLE :"app";
DO $$ BEGIN
 BEGIN
   PERFORM * FROM vault.contacts;
   RAISE EXCEPTION 'Ожидался отказ';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
   PERFORM set_config('lab.enc','',true);
   PERFORM email FROM api.contacts WHERE id=1;
   RAISE EXCEPTION 'Нет отказа при пустом ключе';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 BEGIN
   PERFORM set_config('lab.enc','wrong',true);
   PERFORM email FROM api.contacts WHERE id=1;
   RAISE EXCEPTION 'Нет отказа при неверном ключе';
 EXCEPTION WHEN SQLSTATE '39000' THEN NULL; END;
 BEGIN
   PERFORM set_config('lab.mac','wrong',true);
   INSERT INTO api.contacts VALUES(3,3,'x@example.test');
   RAISE EXCEPTION 'Ожидался отказ записи';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 BEGIN
   INSERT INTO api.contacts VALUES (3,1,'');
   RAISE EXCEPTION 'Принят пустой адрес';
 EXCEPTION WHEN check_violation THEN NULL; END;
 BEGIN
   UPDATE api.contacts SET id=9 WHERE id=1;
   RAISE EXCEPTION 'Изменён id';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 IF (SELECT count(*) FROM api.by_email('anna@example.test'))<>2 OR
    EXISTS (SELECT FROM api.by_email('ANNA@example.test')) THEN RAISE EXCEPTION 'Ошибка сравнения'; END IF;
END $$;
\echo 'OK   Прямое чтение vault.contacts отклонено (42501).'
\echo 'OK   Без ключа и с неверным ключом адрес недоступен (22023, 39000).'
\echo 'OK   Неверный ключ HMAC, пустой адрес и изменение id отклонены.'
\echo 'OK   Точный поиск вернул две строки. Регистр имеет значение.'
\if :pause
\prompt 'Enter: изменить адрес и найти его ... ' next
\endif
\echo '04   ИЗМЕНЕНИЕ И ПОИСК ПО МЕТКЕ'
\echo 'UPDATE api.contacts SET email=''vera@example.test'' WHERE id=1;'
UPDATE api.contacts SET email='vera@example.test' WHERE id=1;
\echo 'SELECT * FROM api.by_email(''vera@example.test'');'
SELECT * FROM api.by_email('vera@example.test');
DO $$ BEGIN
 IF (SELECT array_agg(id) FROM api.by_email('vera@example.test')) IS DISTINCT FROM ARRAY[1]
 OR (SELECT array_agg(id) FROM api.by_email('anna@example.test')) IS DISTINCT FROM ARRAY[2]
 THEN RAISE EXCEPTION 'Ошибка обновления'; END IF;
END $$;
SET LOCAL ROLE :"owner";
DO $$ DECLARE b bytea; BEGIN
 SELECT email_box INTO b FROM vault.contacts WHERE id=1;
 UPDATE api.contacts SET team=9 WHERE id=1;
 IF NOT EXISTS(SELECT FROM vault.contacts WHERE id=1 AND email_box=b AND team=9)
 THEN RAISE EXCEPTION 'Изменился шифротекст'; END IF;
 BEGIN
   UPDATE vault.contacts SET email_box=set_byte(b,octet_length(b)-1,get_byte(b,octet_length(b)-1)#1) WHERE id=1;
   PERFORM email FROM api.contacts WHERE id=1;
   RAISE EXCEPTION 'Нарушение целостности не выявлено';
 EXCEPTION WHEN SQLSTATE '39000' THEN NULL; END;
END $$;
\echo 'OK   При смене группы пакет сохранился. Искажение пакета обнаружено.'
\if :pause
\prompt 'Enter: удалить запись и завершить проверку ... ' next
\endif
\echo '05   УДАЛЕНИЕ И ОТКАТ'
SET LOCAL ROLE :"app";
\echo 'DELETE FROM api.contacts WHERE id=2;'
DELETE FROM api.contacts WHERE id=2;
SELECT * FROM api.contacts;
DO $$ BEGIN
 IF (SELECT count(*) FROM api.contacts)<>1 OR EXISTS(SELECT FROM api.by_email('anna@example.test'))
 THEN RAISE EXCEPTION 'Ошибка удаления'; END IF;
END $$;
ROLLBACK;
DO $$ BEGIN
 IF nullif(current_setting('lab.enc',true),'') IS NOT NULL OR
    nullif(current_setting('lab.mac',true),'') IS NOT NULL THEN
    RAISE EXCEPTION 'Остался параметр транзакции';
 END IF;
END $$;
SELECT nullif(current_setting('lab.enc',true),'') IS NULL
 AND nullif(current_setting('lab.mac',true),'') IS NULL AS "Оба ключа сброшены";
\echo 'Проверки пройдены. Изменения отменены.'
