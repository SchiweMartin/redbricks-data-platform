-- Historisiert die aktuelle Qualitätsmessung eines Data Products (RB-302, ADR 0012).
--
-- Läuft als SQL-Task im Job "verarbeitung" NACH der Pipeline. Hängt den Inhalt von
-- <schema_dp>.dq_messung an <schema_betrieb>.dq_messwerte an. Nie UPDATE oder DELETE.
--
-- Parameter (aus resources/verarbeitung.job.yml):
--   :catalog         Catalog der Umgebung, z. B. redbricks_dev
--   :schema_dp       Schema des Data Products, z. B. dev_mschiwe_dp_verkauf
--   :schema_betrieb  Schema für Betriebsdaten, z. B. dev_mschiwe_betrieb
--   :data_product    Name des Data Products, z. B. verkauf
--   :lauf_id         ID des Job-Laufs ({{job.run_id}})

-- 1. Zieltabelle anlegen, falls es sie in dieser Umgebung noch nicht gibt
CREATE TABLE IF NOT EXISTS IDENTIFIER(:catalog || '.' || :schema_betrieb || '.dq_messwerte') (
  gemessen_am TIMESTAMP NOT NULL COMMENT 'Zeitpunkt der Messung (UTC)',
  lauf_id STRING COMMENT 'Job-Lauf, der gemessen hat',
  data_product STRING NOT NULL COMMENT 'Gemessenes Data Product',
  kriterium STRING NOT NULL COMMENT 'Kriterium aus ADR 0012, z. B. V1',
  dimension STRING NOT NULL COMMENT 'Qualitätsdimension',
  lieferung STRING NOT NULL COMMENT 'Batch oder gesamt',
  wert DECIMAL(12, 2) COMMENT 'Gemessener Wert',
  richtung STRING NOT NULL COMMENT 'HOECHSTENS oder MINDESTENS',
  schwelle_warnung DECIMAL(12, 2) COMMENT 'Schwelle Warnung zum Messzeitpunkt',
  schwelle_kritisch DECIMAL(12, 2) COMMENT 'Schwelle kritisch zum Messzeitpunkt',
  status STRING NOT NULL COMMENT 'OK, WARNUNG oder KRITISCH'
)
COMMENT 'Historisierte Qualitätsmesswerte (RB-302), nur anhängen'
TBLPROPERTIES ('delta.appendOnly' = 'true');

-- 2. Erlaubte Werte sicherstellen (idempotent: erst entfernen, dann neu anlegen)
ALTER TABLE IDENTIFIER(:catalog || '.' || :schema_betrieb || '.dq_messwerte')
  DROP CONSTRAINT IF EXISTS status_gueltig;
ALTER TABLE IDENTIFIER(:catalog || '.' || :schema_betrieb || '.dq_messwerte')
  ADD CONSTRAINT status_gueltig CHECK (status IN ('OK', 'WARNUNG', 'KRITISCH'));
ALTER TABLE IDENTIFIER(:catalog || '.' || :schema_betrieb || '.dq_messwerte')
  DROP CONSTRAINT IF EXISTS richtung_gueltig;
ALTER TABLE IDENTIFIER(:catalog || '.' || :schema_betrieb || '.dq_messwerte')
  ADD CONSTRAINT richtung_gueltig CHECK (richtung IN ('HOECHSTENS', 'MINDESTENS'));

-- 3. Aktuelle Messung anhängen
INSERT INTO IDENTIFIER(:catalog || '.' || :schema_betrieb || '.dq_messwerte')
SELECT
  current_timestamp() AS gemessen_am,
  :lauf_id AS lauf_id,
  :data_product AS data_product,
  kriterium,
  dimension,
  lieferung,
  wert,
  richtung,
  schwelle_warnung,
  schwelle_kritisch,
  status
FROM IDENTIFIER(:catalog || '.' || :schema_dp || '.dq_messung');
