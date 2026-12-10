-- Qualitätsmessung dp_verkauf (RB-302, ADR 0012)
--
-- Aktueller Wert je Kriterium und Lieferung, berechnet in jedem Pipeline-Lauf aus genau dem
-- Stand, aus dem auch Silver gebaut wurde. Historisiert wird nicht hier, sondern im Job:
-- die Task qualitaet_verkauf hängt diese Zeilen an betrieb.dq_messwerte an.

CREATE MATERIALIZED VIEW dq_messung
COMMENT 'Qualitätsmessung dp_verkauf: aktueller Wert je Kriterium und Lieferung (intern, RB-302)'
AS
WITH

-- Kriterienkatalog: Dimension, Richtung und Schwellen (NULL = Stufe gibt es nicht)
katalog AS (
  SELECT * FROM VALUES
    ('V1', 'validity',     'HOECHSTENS',   0.50,   5.00),
    ('V2', 'validity',     'HOECHSTENS',   NULL,   0.00),
    ('A1', 'accuracy',     'HOECHSTENS',   0.00,   1.00),
    ('C1', 'completeness', 'MINDESTENS', 100.00,  80.00),
    ('C2', 'completeness', 'HOECHSTENS',   0.00,   NULL),
    ('T1', 'timeliness',   'HOECHSTENS',   0.00,   NULL),
    ('T2', 'timeliness',   'HOECHSTENS',  30.00, 120.00),
    ('U1', 'uniqueness',   'HOECHSTENS',   NULL,   0.00),
    ('U2', 'uniqueness',   'HOECHSTENS',   5.00,   NULL),
    ('K1', 'consistency',  'HOECHSTENS',   0.00,   NULL),
    ('K2', 'consistency',  'HOECHSTENS',   NULL,   0.00)
  AS t(kriterium, dimension, richtung, schwelle_warnung, schwelle_kritisch)
),

-- Hilfstabellen
positionen AS (
  SELECT e.lieferung, p.steuer_kz
  FROM bon_events e LATERAL VIEW explode(e.positionen) x AS p
  WHERE e.event_typ IN ('VERKAUF', 'RUECKGABE')
),
zbons AS (
  SELECT
    regexp_extract(_quelle_datei, 'batch_[^/]+', 0) AS lieferung,
    geschaeftstag, markt_id, kasse_nr, anzahl_verkaufsbons
  FROM silver_kassenabschluesse
),
bons_je_kassentag AS (
  SELECT geschaeftstag, markt_id, kasse_nr, count(*) AS anzahl
  FROM silver_bons
  WHERE event_typ = 'VERKAUF'
  GROUP BY geschaeftstag, markt_id, kasse_nr
),
verkaufte_bon_ids AS (
  SELECT DISTINCT bon_id FROM bon_events WHERE ist_gueltig AND event_typ = 'VERKAUF'
),
bronze_je_lieferung AS (
  SELECT
    regexp_extract(_quelle_datei, 'batch_[^/]+', 0) AS lieferung,
    count(*) AS zeilen,
    max(timestampdiff(MINUTE, _datei_geaendert_am, _geladen_am)) AS max_minuten
  FROM bronze_bons
  GROUP BY regexp_extract(_quelle_datei, 'batch_[^/]+', 0)
),
events_je_lieferung AS (
  SELECT lieferung, count(*) AS events FROM bon_events GROUP BY lieferung
),

-- Messwerte: eine Zeile je Kriterium und Lieferung
werte AS (
  -- V1 Validity: Anteil ungültiger Events in % (falscher Typ, ohne Markt, Menge <= 0)
  SELECT 'V1' AS kriterium, lieferung, 100 * count_if(NOT ist_gueltig) / count(*) AS wert
  FROM bon_events
  GROUP BY lieferung

  UNION ALL
  -- V2 Validity: Positionen mit unbekanntem Steuerkennzeichen (Anzahl)
  SELECT 'V2', lieferung, count_if(steuer_kz IS NULL OR steuer_kz NOT IN ('A', 'B'))
  FROM positionen
  GROUP BY lieferung

  UNION ALL
  -- A1 Accuracy: Anteil Bons in %, deren Bonsumme der Kasse von der Summe der Positionen abweicht
  SELECT 'A1', lieferung,
    100 * count_if(abs(abs(bon_summe_kasse) - betrag_positionen) > 0.01) / count(*)
  FROM bon_events
  WHERE event_typ IN ('VERKAUF', 'RUECKGABE') AND betrag_positionen IS NOT NULL
  GROUP BY lieferung

  UNION ALL
  -- C1 Completeness: Anteil Kassentage in %, an denen Silver so viele Verkaufsbons hat wie der Z-Bon
  SELECT 'C1', z.lieferung,
    100 * count_if(coalesce(b.anzahl, 0) = z.anzahl_verkaufsbons) / count(*)
  FROM zbons z
  LEFT JOIN bons_je_kassentag b
    ON b.geschaeftstag = z.geschaeftstag AND b.markt_id = z.markt_id AND b.kasse_nr = z.kasse_nr
  GROUP BY z.lieferung

  UNION ALL
  -- C2 Completeness: Kassentage mit Verkaufsbons, aber ohne Z-Bon (Anzahl)
  SELECT 'C2', regexp_extract(s._quelle_datei, 'batch_[^/]+', 0),
    count(DISTINCT CASE WHEN z.kasse_nr IS NULL
      THEN concat_ws('|', s.geschaeftstag, s.markt_id, s.kasse_nr) END)
  FROM silver_bons s
  LEFT JOIN zbons z
    ON z.geschaeftstag = s.geschaeftstag AND z.markt_id = s.markt_id AND z.kasse_nr = s.kasse_nr
  WHERE s.event_typ = 'VERKAUF'
  GROUP BY regexp_extract(s._quelle_datei, 'batch_[^/]+', 0)

  UNION ALL
  -- T1 Timeliness: Anteil Events in % mit mehr als 24 h zwischen Kassenvorgang und Übertragung
  SELECT 'T1', lieferung,
    100 * count_if(gesendet_am > bon_zeitpunkt + INTERVAL 24 HOURS) / count(*)
  FROM bon_events
  GROUP BY lieferung

  UNION ALL
  -- T2 Timeliness: längste Dauer in Minuten von Dateiankunft bis geladen in Bronze
  SELECT 'T2', lieferung, max_minuten
  FROM bronze_je_lieferung

  UNION ALL
  -- U1 Uniqueness: doppelte Schlüssel in Silver (Anzahl, über den Gesamtbestand)
  SELECT 'U1', 'gesamt',
    (SELECT count(*) - count(DISTINCT bon_id) FROM silver_bons)
    + (SELECT count(*) - count(DISTINCT event_id, pos_nr) FROM silver_bon_positionen)

  UNION ALL
  -- U2 Uniqueness: Duplikatquote der Quelle in % (Zeilen in Bronze, deren Event schon bekannt war)
  SELECT 'U2', b.lieferung, 100 * (b.zeilen - coalesce(e.events, 0)) / b.zeilen
  FROM bronze_je_lieferung b
  LEFT JOIN events_je_lieferung e ON e.lieferung = b.lieferung

  UNION ALL
  -- K1 Consistency: Storno oder Rückgabe ohne passenden Verkaufsbon (Anzahl)
  SELECT 'K1', e.lieferung, count_if(v.bon_id IS NULL)
  FROM bon_events e
  LEFT JOIN verkaufte_bon_ids v
    ON v.bon_id = CASE WHEN e.event_typ = 'STORNO' THEN e.bon_id ELSE e.referenz_bon_id END
  WHERE e.ist_gueltig AND e.event_typ IN ('STORNO', 'RUECKGABE')
  GROUP BY e.lieferung

  UNION ALL
  -- K2 Consistency: Markt oder Kasse in der bon_id passt nicht zu markt_id / kasse_nr (Anzahl)
  SELECT 'K2', lieferung,
    count_if(
      split(bon_id, '-')[0] <> CAST(markt_id AS STRING)
      OR CAST(split(bon_id, '-')[1] AS INT) <> kasse_nr
    )
  FROM bon_events
  WHERE ist_gueltig AND event_typ IN ('VERKAUF', 'RUECKGABE')
  GROUP BY lieferung
),

gerundet AS (
  SELECT kriterium, lieferung, CAST(round(wert, 2) AS DECIMAL(12, 2)) AS wert FROM werte
)

-- Bewertung: zuerst kritisch, dann Warnung, sonst OK
SELECT
  g.kriterium,
  k.dimension,
  g.lieferung,
  g.wert,
  k.richtung,
  CAST(k.schwelle_warnung AS DECIMAL(12, 2)) AS schwelle_warnung,
  CAST(k.schwelle_kritisch AS DECIMAL(12, 2)) AS schwelle_kritisch,
  CASE
    WHEN k.richtung = 'HOECHSTENS' AND g.wert > k.schwelle_kritisch THEN 'KRITISCH'
    WHEN k.richtung = 'MINDESTENS' AND g.wert < k.schwelle_kritisch THEN 'KRITISCH'
    WHEN k.richtung = 'HOECHSTENS' AND g.wert > k.schwelle_warnung THEN 'WARNUNG'
    WHEN k.richtung = 'MINDESTENS' AND g.wert < k.schwelle_warnung THEN 'WARNUNG'
    ELSE 'OK'
  END AS status
FROM gerundet g
JOIN katalog k ON k.kriterium = g.kriterium;
