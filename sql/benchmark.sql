\ir setup.sql
\if :quick
\set sizes '{100,1000}'
\set repeats 3
\else
\set sizes '{100,1000,5000,20000}'
\set repeats 7
\endif
SET LOCAL ROLE :"owner";
CREATE TABLE vault.bare(id integer PRIMARY KEY,team smallint NOT NULL,email_box bytea NOT NULL);
CREATE TABLE vault.measurements(n int, series int, scenario text, variant text,
    statement text, plan jsonb, PRIMARY KEY(n,series,scenario,variant));
CREATE TABLE vault.sizes(n int, variant text, heap bigint, indexes bigint, total bigint,
    source_bytes int, box_bytes int, tag_bytes int);
CREATE FUNCTION vault.measure(sz int, r int, op text, v text, stmt text, expected int)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE result jsonb;
BEGIN
 EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, SUMMARY ON, FORMAT JSON) '||stmt INTO result;
 IF (result->0->'Plan'->>'Actual Rows')::numeric IS DISTINCT FROM expected THEN
   RAISE EXCEPTION 'Число строк не совпало: % / %',op,v;
 END IF;
 INSERT INTO vault.measurements VALUES(sz,r,op,v,stmt,result->0);
END $$;

CREATE FUNCTION vault.experiment(sizes int[],reps int) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
 n0 int; r int; v text; rel text; q text; s text; opt int;
 vars text[]; first_id int; target text;
BEGIN
 FOREACH n0 IN ARRAY sizes LOOP
  RAISE INFO 'Объём: % строк. Число серий после прогрева: %.',n0,reps;
  TRUNCATE vault.contacts, vault.plain, vault.bare;
  INSERT INTO vault.plain
    SELECT i,i%10,'user'||lpad(i::text,6,'0')||'@example.test' FROM generate_series(1,n0) g(i);
  INSERT INTO api.contacts SELECT * FROM vault.plain ORDER BY id;
  INSERT INTO vault.bare SELECT id,team,email_box FROM vault.contacts ORDER BY id;
  ANALYZE vault.contacts; ANALYZE vault.plain; ANALYZE vault.bare;
  IF EXISTS(SELECT FROM api.contacts c FULL JOIN vault.plain p USING(id)
            WHERE c.team IS DISTINCT FROM p.team OR c.email IS DISTINCT FROM p.email)
     THEN RAISE EXCEPTION 'Данные расходятся'; END IF;
  FOREACH rel IN ARRAY ARRAY['plain','bare','contacts'] LOOP
    s:='vault.'||rel;
    INSERT INTO vault.sizes
      SELECT n0,rel,pg_relation_size(s::regclass),pg_indexes_size(s::regclass),
          pg_total_relation_size(s::regclass),octet_length(p.email),
          octet_length(c.email_box),octet_length(c.email_tag)
      FROM vault.plain p JOIN vault.contacts c USING(id) WHERE id=1;
  END LOOP;
  first_id:=n0/2-49;
  SELECT email INTO target FROM vault.plain WHERE id=n0/2;
  IF (SELECT array_agg(id) FROM api.by_email(target)) IS DISTINCT FROM ARRAY[n0/2]
     THEN RAISE EXCEPTION 'Нет совпадения'; END IF;
  FOR r IN 0..reps LOOP
    vars:=CASE WHEN r%2=1 THEN ARRAY['plain','contacts'] ELSE ARRAY['contacts','plain'] END;
    FOREACH v IN ARRAY vars LOOP
      rel:='api.'||v;
      PERFORM vault.measure(n0,r,'public100',v,
        format('SELECT id, team FROM %s WHERE id BETWEEN %s AND %s',rel,first_id,first_id+99),100);
      PERFORM vault.measure(n0,r,'point',v,format('SELECT * FROM %s WHERE id=%s',rel,n0/2),1);
      PERFORM vault.measure(n0,r,'read100',v,
        format('SELECT * FROM %s WHERE id BETWEEN %s AND %s',rel,first_id,first_id+99),100);
      PERFORM vault.measure(n0,r,'find',v,
        format('SELECT * FROM %s WHERE email=%L',rel,target),1);
    END LOOP;
    PERFORM vault.measure(n0,r,'find','tag',format('SELECT * FROM api.by_email(%L)',target),1);
    PERFORM vault.measure(n0,r,'prefilter','tag',
        format('SELECT id,team,email_box FROM vault.contacts WHERE email_tag=vault.tag(%L)',target),1);
    PERFORM vault.measure(n0,r,'find','scan',
        format('SELECT * FROM api.plain WHERE (email || '''')=%L',target),1);
  END LOOP;
  -- Отдельная серия для оценки S2K. Целевая колонка вычисляется для 100 строк.
  IF n0=sizes[array_length(sizes,1)] THEN
   FOR r IN 0..reps LOOP
    FOREACH opt IN ARRAY (CASE WHEN r%2=1 THEN ARRAY[65536,131072,262144]
                                ELSE ARRAY[262144,131072,65536] END) LOOP
      PERFORM vault.measure(n0,r,'s2k',opt::text,format(
        'SELECT cryptox.pgp_sym_encrypt(email,api.secret(''enc''),%L) FROM vault.plain WHERE id<=100',
        'cipher-algo=aes256,compress-algo=0,s2k-mode=3,s2k-count='||opt),100);
    END LOOP;
   END LOOP;
  END IF;
  -- Запись после чтений и оценки объёма. RETURNING нужен для проверки числа строк.
  FOR r IN 0..reps LOOP
    vars:=CASE WHEN r%2=1 THEN ARRAY['plain','contacts'] ELSE ARRAY['contacts','plain'] END;
    FOREACH v IN ARRAY vars LOOP
      rel:='api.'||v;
      q:=format('INSERT INTO %s SELECT -i,(i%%10)::smallint,''add-''||lpad(i::text,6,''0'')||''@example.test'' FROM generate_series(1,100) g(i) RETURNING id',rel);
      PERFORM vault.measure(n0,r,'insert100',v,q,100);
      q:=format('UPDATE %s SET email=''new-''||lpad((-id)::text,6,''0'')||''@example.test'' WHERE id<0 RETURNING id',rel);
      PERFORM vault.measure(n0,r,'update100',v,q,100);
      EXECUTE format('SELECT count(*) FROM %s WHERE id<0 AND email LIKE ''new-%%''',rel) INTO opt;
      IF opt<>100 THEN RAISE EXCEPTION 'Ошибка проверки записи'; END IF;
      EXECUTE format('DELETE FROM %s WHERE id<0',rel);
    END LOOP;
  END LOOP;
  IF n0=sizes[array_length(sizes,1)] THEN
   -- После всех основных замеров: один адрес с разным числом совпадений.
   FOREACH opt IN ARRAY ARRAY[0,1,10,100,1000,5000] LOOP
    IF opt>n0 THEN CONTINUE; END IF;
    UPDATE api.contacts SET email='same000000@example.test'
       WHERE id<=opt AND id>0;
    ANALYZE vault.contacts;
    FOR r IN 0..reps LOOP
      PERFORM vault.measure(n0,r,'matches',opt::text,
        'SELECT * FROM api.by_email(''same000000@example.test'')',opt);
    END LOOP;
   END LOOP;
  END IF;
 END LOOP;
END $$;
SELECT vault.experiment(:'sizes'::int[],:repeats);
SELECT jsonb_build_object('type','environment','version',version(),
 'pgcrypto',(SELECT extversion FROM pg_extension WHERE extname='pgcrypto'),
 'encoding',current_setting('server_encoding'),'jit',current_setting('jit'),
 'parallel_workers',current_setting('max_parallel_workers_per_gather'),
 'shared_buffers',current_setting('shared_buffers'),'work_mem',current_setting('work_mem'),
 'fsync',current_setting('fsync'),'block_size',current_setting('block_size'),
 'time',transaction_timestamp(),'repeats',:repeats);
SELECT to_jsonb(s)||'{"type":"size"}'::jsonb FROM vault.sizes s ORDER BY n,variant;
SELECT to_jsonb(m)||'{"type":"run"}'::jsonb FROM vault.measurements m ORDER BY n,series,scenario,variant;
ROLLBACK;
