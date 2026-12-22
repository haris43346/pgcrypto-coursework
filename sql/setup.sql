-- Только в новой пустой учебной БД. Все изменения, включая роли, откатываются.
\set ON_ERROR_STOP on
\pset pager off
BEGIN;
SET LOCAL jit = off;
SET LOCAL max_parallel_workers_per_gather = 0;
SET LOCAL client_min_messages = warning;
SET LOCAL search_path = pg_catalog, pg_temp;
SELECT 'lab_owner_'||pg_backend_pid() AS owner, 'lab_app_'||pg_backend_pid() AS app \gset
CREATE ROLE :"owner" NOLOGIN;
CREATE ROLE :"app" NOLOGIN;
CREATE SCHEMA cryptox;
CREATE EXTENSION pgcrypto WITH SCHEMA cryptox;
GRANT USAGE ON SCHEMA cryptox TO :"owner", :"app";
CREATE SCHEMA vault AUTHORIZATION :"owner";
CREATE SCHEMA api AUTHORIZATION :"owner";
SET LOCAL ROLE :"owner";
-- Два случайных секрета только на время транзакции. Не выводить их в протокол.
DO $$
BEGIN
  PERFORM set_config('lab.enc', encode(cryptox.gen_random_bytes(32),'hex'), true);
  PERFORM set_config('lab.mac', encode(cryptox.gen_random_bytes(32),'hex'), true);
END $$;

CREATE TABLE vault.guard (
  singleton boolean PRIMARY KEY CHECK (singleton),
  enc_hash bytea NOT NULL, mac_hash bytea NOT NULL
);
INSERT INTO vault.guard VALUES
  (true, cryptox.digest(current_setting('lab.enc'),'sha256'),
         cryptox.digest(current_setting('lab.mac'),'sha256'));
CREATE TABLE vault.contacts (
  id integer PRIMARY KEY,
  team smallint NOT NULL CHECK(team BETWEEN 0 AND 9),
  email_box bytea NOT NULL,
  email_tag bytea NOT NULL CHECK(octet_length(email_tag)=32)
);
CREATE INDEX contacts_tag_idx ON vault.contacts(email_tag);
-- Контрольная таблица нужна исключительно для измерений.
CREATE TABLE vault.plain (
  id integer PRIMARY KEY,
  team smallint NOT NULL CHECK(team BETWEEN 0 AND 9),
  email text NOT NULL CHECK (email <> '')
);
CREATE INDEX plain_email_idx ON vault.plain(email);

CREATE FUNCTION api.secret(kind text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE k text;
BEGIN
  IF kind NOT IN ('enc','mac') OR kind IS NULL THEN RAISE EXCEPTION 'Неизвестный параметр'; END IF;
  k := nullif(current_setting('lab.'||kind,true),'');
  IF k IS NULL THEN RAISE EXCEPTION 'Ключ не задан' USING ERRCODE='22023'; END IF;
  RETURN k;
END $$;
CREATE FUNCTION vault.check_keys() RETURNS void
LANGUAGE plpgsql STABLE AS $$
BEGIN
  IF NOT EXISTS (SELECT FROM vault.guard
       WHERE enc_hash=cryptox.digest(api.secret('enc'),'sha256')
         AND mac_hash=cryptox.digest(api.secret('mac'),'sha256')) THEN
    RAISE EXCEPTION 'Неверная пара ключей' USING ERRCODE='22023';
  END IF;
END $$;
CREATE FUNCTION vault.seal(s text) RETURNS bytea
LANGUAGE sql VOLATILE STRICT AS $$
  SELECT cryptox.pgp_sym_encrypt(s,api.secret('enc'),
     'cipher-algo=aes256,compress-algo=0,s2k-mode=3,s2k-count=65536')
$$;
CREATE FUNCTION vault.tag(s text) RETURNS bytea
LANGUAGE sql STABLE STRICT AS $$
  SELECT cryptox.hmac(s,api.secret('mac'),'sha256')
$$;

CREATE VIEW api.contacts AS
SELECT id, team, cryptox.pgp_sym_decrypt(email_box,api.secret('enc')) AS email
FROM vault.contacts;
CREATE FUNCTION vault.write_contact() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM vault.check_keys();
  IF TG_OP <> 'DELETE' AND (NEW.email IS NULL OR NEW.email='') THEN
    RAISE EXCEPTION 'Пустой адрес' USING ERRCODE='23514';
  END IF;
  IF TG_OP='INSERT' THEN
    INSERT INTO vault.contacts(id,team,email_box,email_tag)
    VALUES(NEW.id,NEW.team,vault.seal(NEW.email),vault.tag(NEW.email));
    RETURN NEW;
  ELSIF TG_OP='UPDATE' THEN
    IF NEW.id IS DISTINCT FROM OLD.id THEN
      RAISE EXCEPTION 'Изменение id запрещено' USING ERRCODE='22023';
    END IF;
    UPDATE vault.contacts SET team=NEW.team,
      email_box=CASE WHEN NEW.email=OLD.email THEN email_box ELSE vault.seal(NEW.email) END,
      email_tag=CASE WHEN NEW.email=OLD.email THEN email_tag ELSE vault.tag(NEW.email) END
    WHERE id=OLD.id AND team=OLD.team AND email_tag=vault.tag(OLD.email);
  ELSE
    DELETE FROM vault.contacts WHERE id=OLD.id AND team=OLD.team AND email_tag=vault.tag(OLD.email);
  END IF;
  IF NOT FOUND THEN RAISE EXCEPTION 'Конфликт изменения' USING ERRCODE='40001'; END IF;
  IF TG_OP='DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER contact_dml INSTEAD OF INSERT OR UPDATE OR DELETE
ON api.contacts FOR EACH ROW EXECUTE FUNCTION vault.write_contact();

-- Отдельная точка входа для точного поиска. Дешёвый отбор до расшифрования.
CREATE FUNCTION api.by_email(q text) RETURNS TABLE(id integer,team smallint,email text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM vault.check_keys();
  RETURN QUERY WITH candidates AS MATERIALIZED (
    SELECT v.id, v.team, v.email_box FROM vault.contacts v
    WHERE v.email_tag=vault.tag(q)
  ), opened AS MATERIALIZED (
    SELECT c.id, c.team, cryptox.pgp_sym_decrypt(c.email_box,api.secret('enc')) AS email
    FROM candidates c
  ) SELECT o.* FROM opened o WHERE o.email=q;
END $$;

-- Такой же построчный интерфейс записи для открытой группы.
CREATE VIEW api.plain AS SELECT id,team,email FROM vault.plain;
CREATE FUNCTION vault.write_plain() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF TG_OP='INSERT' THEN
    INSERT INTO vault.plain VALUES(NEW.id,NEW.team,NEW.email);
  ELSIF TG_OP='UPDATE' THEN
    IF NEW.id IS DISTINCT FROM OLD.id THEN RAISE EXCEPTION 'Изменение id запрещено'; END IF;
    UPDATE vault.plain SET team=NEW.team,email=NEW.email
    WHERE id=OLD.id AND team=OLD.team AND email=OLD.email;
  ELSE
    DELETE FROM vault.plain WHERE id=OLD.id AND team=OLD.team AND email=OLD.email;
    RETURN OLD;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER plain_dml INSTEAD OF INSERT OR UPDATE OR DELETE
ON api.plain FOR EACH ROW EXECUTE FUNCTION vault.write_plain();
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA vault,api FROM PUBLIC;
REVOKE ALL ON SCHEMA vault FROM PUBLIC;
GRANT USAGE ON SCHEMA api TO :"app";
GRANT EXECUTE ON FUNCTION api.secret(text),api.by_email(text) TO :"app";
GRANT SELECT, INSERT, UPDATE, DELETE ON api.contacts TO :"app";
RESET ROLE;
