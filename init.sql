-- Эп. 66: SMD-монтаж, неверная катушка в питателе и разворот ключа микросхемы до печи оплавления.
-- Все парт-номера, питатели, партии и позиции ниже выдуманы (пример).
-- Шаблон НЕ управляет установщиком и печью: «стоп» это запрет в журнале и сообщение людям.
-- Верную этикетку с чужими деталями внутри фото не ловит: на первой плате нужен замер.

CREATE TABLE feeders (
  code        text PRIMARY KEY CHECK (code ~ '^[A-Z0-9-]{2,16}$'),
  part_number text NOT NULL                       -- что должно стоять в питателе по BOM
);

-- Разрешённые аналоги. Вносит технолог заранее по BOM; команды бота, добавляющей аналог, нет.
CREATE TABLE alternates (
  feeder_code text NOT NULL REFERENCES feeders(code),
  part_number text NOT NULL,
  approved_by text NOT NULL,
  PRIMARY KEY (feeder_code, part_number)
);

CREATE TABLE lots (
  code    text PRIMARY KEY CHECK (code ~ '^[A-Z0-9-]{2,24}$'),
  product text NOT NULL,
  boards  int NOT NULL CHECK (boards > 0)
);

-- Позиции партии. expected_pin1 задаётся только для полярных деталей:
-- угол метки первой ножки на фото, снятом в оговорённой ориентации платы.
CREATE TABLE lot_refs (
  lot_code      text NOT NULL REFERENCES lots(code),
  ref           text NOT NULL,
  feeder_code   text REFERENCES feeders(code),
  expected_pin1 text CHECK (expected_pin1 IN ('TL', 'TR', 'BL', 'BR')),
  PRIMARY KEY (lot_code, ref)
);

CREATE TABLE reel_checks (
  id          bigserial PRIMARY KEY,
  feeder_code text NOT NULL REFERENCES feeders(code),
  status      text NOT NULL DEFAULT 'NEED_PHOTO' CHECK (status IN ('NEED_PHOTO', 'OK', 'OK_ALT', 'MISMATCH', 'SUPERSEDED')),
  read_part   text NOT NULL DEFAULT '',
  attempts    int NOT NULL DEFAULT 0,
  file_id     text NOT NULL DEFAULT '',            -- идентификатор фото в Telegram
  created_by  bigint NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE key_checks (
  id          bigserial PRIMARY KEY,
  lot_code    text NOT NULL,
  ref         text NOT NULL,
  status      text NOT NULL DEFAULT 'NEED_PHOTO' CHECK (status IN ('NEED_PHOTO', 'OK', 'HOLD', 'TECH_OK', 'REWORK', 'SUPERSEDED')),
  read_pin1   text NOT NULL DEFAULT '',
  file_id     text NOT NULL DEFAULT '',
  created_by  bigint NOT NULL,
  decided_by  bigint,                              -- кто из технологов принял решение
  decided_at  timestamptz,                         -- и когда
  created_at  timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (lot_code, ref) REFERENCES lot_refs(lot_code, ref)
);

CREATE TABLE events (
  id          bigserial PRIMARY KEY,
  event       text NOT NULL,
  subject     text NOT NULL DEFAULT '',
  detail      text NOT NULL DEFAULT '',
  actor       bigint NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION norm_part(p text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT upper(regexp_replace(coalesce(p, ''), '\s+', '', 'g'))
$$;

CREATE FUNCTION reel_json(p_id bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('ok', true, 'check_id', c.id, 'feeder', c.feeder_code, 'status', c.status,
    'expected', f.part_number, 'read', c.read_part, 'attempts', c.attempts)
  FROM reel_checks c JOIN feeders f ON f.code = c.feeder_code WHERE c.id = p_id
$$;

CREATE FUNCTION key_json(p_id bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('ok', true, 'check_id', c.id, 'lot', c.lot_code, 'ref', c.ref, 'status', c.status,
    'expected', r.expected_pin1, 'read', c.read_pin1)
  FROM key_checks c JOIN lot_refs r ON r.lot_code = c.lot_code AND r.ref = c.ref WHERE c.id = p_id
$$;

-- Оператор сообщает о смене катушки. Питатель заперт, пока новая этикетка не совпадёт.
-- Если в питателе полярная деталь, прежние проверки ключа по нему больше не действуют.
CREATE FUNCTION open_reload(p_feeder text, p_actor bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_id bigint; v_feeder text := upper(p_feeder);
BEGIN
  PERFORM 1 FROM feeders WHERE code = v_feeder FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'такого питателя нет в карте'); END IF;
  UPDATE reel_checks SET status = 'SUPERSEDED' WHERE feeder_code = v_feeder AND status = 'NEED_PHOTO';
  INSERT INTO reel_checks (feeder_code, created_by) VALUES (v_feeder, p_actor) RETURNING id INTO v_id;
  UPDATE key_checks k SET status = 'SUPERSEDED' FROM lot_refs r
   WHERE r.lot_code = k.lot_code AND r.ref = k.ref AND r.feeder_code = v_feeder AND k.status NOT IN ('SUPERSEDED', 'HOLD');
  -- остановленную проверку (HOLD) перезарядкой не снять: она остаётся за технологом
  INSERT INTO events (event, subject, detail, actor) VALUES ('RELOAD', v_feeder, 'проверка ' || v_id, p_actor);
  RETURN reel_json(v_id);
END $$;

-- Номер, прочитанный моделью с этикетки. Ожидаемый номер модели не передаётся: сравнивает база.
CREATE FUNCTION record_reel(p_id bigint, p_part text, p_file text, p_actor bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c reel_checks%ROWTYPE; f feeders%ROWTYPE; v_read text := norm_part(p_part); v_status text;
BEGIN
  SELECT * INTO c FROM reel_checks WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'проверка не найдена'); END IF;
  IF c.status <> 'NEED_PHOTO' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'проверка уже в статусе ' || c.status || '; после замены катушки начните заново: /reload ' || c.feeder_code);
  END IF;
  SELECT * INTO f FROM feeders WHERE code = c.feeder_code;
  IF v_read = '' THEN v_status := 'NEED_PHOTO';
  ELSIF v_read = norm_part(f.part_number) THEN v_status := 'OK';
  ELSIF EXISTS (SELECT 1 FROM alternates a WHERE a.feeder_code = f.code AND norm_part(a.part_number) = v_read) THEN v_status := 'OK_ALT';
  ELSE v_status := 'MISMATCH';
  END IF;
  UPDATE reel_checks SET status = v_status, read_part = v_read, attempts = attempts + 1, file_id = coalesce(p_file, '') WHERE id = p_id;
  INSERT INTO events (event, subject, detail, actor)
  VALUES (CASE WHEN v_status = 'NEED_PHOTO' THEN 'LABEL_UNREADABLE' ELSE 'REEL_' || v_status END, f.code, 'проверка ' || p_id || ': ' || v_read, p_actor);
  RETURN reel_json(p_id);
END $$;

CREATE FUNCTION open_key(p_lot text, p_ref text, p_actor bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_id bigint; v_lot text := upper(p_lot); v_ref text := upper(p_ref); v_last text;
BEGIN
  PERFORM 1 FROM lot_refs WHERE lot_code = v_lot AND ref = v_ref AND expected_pin1 IS NOT NULL FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'в этой партии нет такой полярной позиции'); END IF;
  SELECT status INTO v_last FROM key_checks WHERE lot_code = v_lot AND ref = v_ref ORDER BY id DESC LIMIT 1;
  IF v_last = 'HOLD' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'партия стоит: переснимать «до нужного ответа» нельзя, решает технолог');
  END IF;
  UPDATE key_checks SET status = 'SUPERSEDED' WHERE lot_code = v_lot AND ref = v_ref AND status <> 'SUPERSEDED';
  INSERT INTO key_checks (lot_code, ref, created_by) VALUES (v_lot, v_ref, p_actor) RETURNING id INTO v_id;
  INSERT INTO events (event, subject, detail, actor) VALUES ('KEY_OPEN', v_lot || ' ' || v_ref, 'проверка ' || v_id, p_actor);
  RETURN key_json(v_id);
END $$;

-- Угол метки, прочитанный моделью. Всё, что не совпало или не прочиталось: партия стоит.
CREATE FUNCTION record_key(p_id bigint, p_pin text, p_file text, p_actor bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c key_checks%ROWTYPE; v_expected text; v_status text;
BEGIN
  SELECT * INTO c FROM key_checks WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'проверка не найдена'); END IF;
  IF c.status <> 'NEED_PHOTO' THEN RETURN jsonb_build_object('ok', false, 'reason', 'проверка уже в статусе ' || c.status); END IF;
  SELECT expected_pin1 INTO v_expected FROM lot_refs WHERE lot_code = c.lot_code AND ref = c.ref;
  v_status := CASE WHEN p_pin = v_expected THEN 'OK' ELSE 'HOLD' END;
  UPDATE key_checks SET status = v_status, read_pin1 = coalesce(p_pin, ''), file_id = coalesce(p_file, '') WHERE id = p_id;
  INSERT INTO events (event, subject, detail, actor) VALUES ('KEY_' || v_status, c.lot_code || ' ' || c.ref, 'проверка ' || p_id || ': ' || coalesce(p_pin, ''), p_actor);
  RETURN key_json(p_id);
END $$;

-- Только технолог и только для остановленной проверки.
-- admit: «проверил лично: допустить» (в журнале кто и когда). rework: «исправить и переснять».
CREATE FUNCTION decide_key(p_id bigint, p_action text, p_tech bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c key_checks%ROWTYPE; v_new bigint;
BEGIN
  SELECT * INTO c FROM key_checks WHERE id = p_id FOR UPDATE;
  IF NOT FOUND OR c.status <> 'HOLD' THEN RETURN jsonb_build_object('ok', false, 'reason', 'нет остановленной проверки с таким номером'); END IF;
  IF p_action = 'admit' THEN
    IF EXISTS (SELECT 1 FROM reel_checks rc JOIN lot_refs r ON r.feeder_code = rc.feeder_code
               WHERE r.lot_code = c.lot_code AND r.ref = c.ref AND rc.created_at > c.created_at) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'после этого снимка меняли катушку: выберите «Исправить и переснять»');
    END IF;
    UPDATE key_checks SET status = 'TECH_OK', decided_by = p_tech, decided_at = now() WHERE id = p_id;
    INSERT INTO events (event, subject, detail, actor) VALUES ('TECH_ADMIT', c.lot_code || ' ' || c.ref, 'проверка ' || p_id, p_tech);
    RETURN key_json(p_id);
  ELSIF p_action = 'rework' THEN
    UPDATE key_checks SET status = 'REWORK', decided_by = p_tech, decided_at = now() WHERE id = p_id;
    INSERT INTO key_checks (lot_code, ref, created_by) VALUES (c.lot_code, c.ref, p_tech) RETURNING id INTO v_new;
    INSERT INTO events (event, subject, detail, actor) VALUES ('TECH_REWORK', c.lot_code || ' ' || c.ref, 'проверка ' || p_id || ', новая ' || v_new, p_tech);
    RETURN key_json(v_new) || jsonb_build_object('reworked', p_id);
  END IF;
  RETURN jsonb_build_object('ok', false, 'reason', 'неизвестное действие');
END $$;

-- Ворота печи: партию можно вести дальше, только если все питатели открыты и все ключи подтверждены.
CREATE FUNCTION oven_gate(p_lot text) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE v_lot text := upper(p_lot); v_reasons jsonb;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM lots WHERE code = v_lot) THEN RETURN jsonb_build_object('ok', false, 'reason', 'такой партии нет'); END IF;
  WITH f AS (
    SELECT DISTINCT r.feeder_code AS code,
      (SELECT status FROM reel_checks c WHERE c.feeder_code = r.feeder_code AND c.status <> 'SUPERSEDED' ORDER BY id DESC LIMIT 1) AS last
    FROM lot_refs r WHERE r.lot_code = v_lot AND r.feeder_code IS NOT NULL
  ), k AS (
    SELECT r.ref,
      (SELECT status FROM key_checks c WHERE c.lot_code = r.lot_code AND c.ref = r.ref AND c.status <> 'SUPERSEDED' ORDER BY id DESC LIMIT 1) AS last
    FROM lot_refs r WHERE r.lot_code = v_lot AND r.expected_pin1 IS NOT NULL
  )
  SELECT coalesce(jsonb_agg(x.reason ORDER BY x.reason), '[]'::jsonb) INTO v_reasons FROM (
    SELECT 'питатель ' || code || ': ' || last AS reason FROM f WHERE last IS NOT NULL AND last NOT IN ('OK', 'OK_ALT')
    UNION ALL
    SELECT 'ключ ' || ref || ': ' || coalesce(last, 'не проверен') FROM k WHERE last IS NULL OR last NOT IN ('OK', 'TECH_OK')
  ) x;
  RETURN jsonb_build_object('ok', true, 'lot', v_lot, 'allowed', jsonb_array_length(v_reasons) = 0, 'reasons', v_reasons);
END $$;

-- Выдуманные примеры. Замените своей картой питателей и BOM.
INSERT INTO feeders (code, part_number) VALUES ('F03', 'DEMO-104K16'), ('F04', 'DEMO-105K16'), ('F07', 'DEMO-MCU-48');
INSERT INTO alternates (feeder_code, part_number, approved_by) VALUES ('F03', 'ALT-104K16', 'технолог (пример)');
INSERT INTO lots (code, product, boards) VALUES ('LOT-001', 'Контроллер (пример)', 500);
INSERT INTO lot_refs (lot_code, ref, feeder_code, expected_pin1) VALUES
  ('LOT-001', 'C12', 'F03', NULL),
  ('LOT-001', 'C14', 'F04', NULL),
  ('LOT-001', 'U4', 'F07', 'BL');
