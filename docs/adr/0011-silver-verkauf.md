# ADR 0011: Silver Verkauf nach Fachregeln

- Status: akzeptiert
- Datum: 2026-12-01
- Ticket: RB-301

## Kontext

Bronze (`bronze_bons`, `bronze_kassenabschluesse`) enthält die Kassendaten roh, alle Spalten als
`STRING`, append-only (ADR 0009). Silver soll daraus einen fachlich korrekten Bestand nach den
Fachregeln aus `aufgabe.html` machen. Die Abstimmwerte des Controllings (`kontrollwerte.json`)
müssen nach jedem Batch stimmen.

Beim Profiling von Bronze und beim Verarbeiten der Batches 001 bis 005 wurden diese Eigenheiten
gefunden:

| # | Eigenheit | Batch | Behandlung |
|---|---|---|---|
| 1 | Doppelte Events: gleiche `event_id` in zwei Dateien, Byte-gleich | 001 | Dedup über `event_id`, erste Ankunft gewinnt |
| 2 | Replay einer ganzen Datei Tage später (`pos_20261102_1_wiederholung.jsonl`) | 005 | Wie 1. Dedup über den Gesamtbestand, nicht über ein Zeitfenster |
| 3 | Verspätete Bons: Kasse 3007/3 puffert den 02.11. und liefert am 06.11. nach | 001/005 | Geschäftstag aus `bon_zeitpunkt` (Europe/Berlin), nicht aus dem Ankunftstag |
| 4 | Storno ohne Positionen, Verweis nur über `bon_id` | alle | Storno-Kennzeichen am Verkaufsbon per Join über den Gesamtbestand, reihenfolgeunabhängig |
| 5 | Fremder Event-Typ `PREISABFRAGE` (kein Bon, ohne `bon_id`, ohne Preis) | 003 | Ungültig, nicht in Silver (Behandlung in RB-303) |
| 6 | `markt_id` fehlt, obwohl der Markt in der `bon_id` steht | 003 | Ganzer Bon ungültig (Fachregel). Bewusst NICHT aus der `bon_id` repariert |
| 7 | Negative Menge in einzelnen Positionen, `bon_summe` rechnet positiv | 003 | Ganzer Bon ungültig („ein Bon ist ein Ganzes“) |
| 8 | Neue Felder `kanal`, `tse_signatur` ohne Ankündigung | 004 | Bronze ergänzt automatisch (`addNewColumns`), Silver wählt Spalten explizit und veröffentlicht sie nicht |
| 9 | Z-Bon mit 0 Verkaufsbons | 000 | Im Vollständigkeitsabgleich `coalesce(…, 0)` |

## Entscheidung

### Silver als Materialized Views

`silver_bons`, `silver_bon_positionen` und `silver_kassenabschluesse` sind Materialized Views in
der Pipeline `verkauf`. Bronze bleibt Streaming Table mit Auto Loader.

- Storno muss unabhängig von der Reihenfolge wirken. Eine MV rechnet bei jedem Lauf über den
  Gesamtbestand, ein später eintreffender Storno korrigiert den Verkaufsbon automatisch.
- Replays kommen Tage später (Eigenheit 2). Eine MV dedupliziert über alle Daten.
- Auf Serverless werden MVs inkrementell aktualisiert, wo es möglich ist.

### Deduplizierung

- Bons: `row_number()` je `event_id`, sortiert nach `_geladen_am`, `_quelle_datei`. Die erste
  Ankunft gewinnt, damit bleibt die Herkunft der Originaldatei erhalten.
- Events ohne `event_id` werden nicht zusammengefasst, damit keiner verloren geht.
- Z-Bons: `row_number()` je Geschäftstag, Markt und Kasse, neuester `erstellt_am` gewinnt.
  Ein zweiter Z-Bon ist eine Korrektur, keine Kopie.

### Gültigkeit (`ist_gueltig`)

Ein Event ist gültig, wenn `event_id`, `bon_id` und `bon_zeitpunkt` vorhanden sind, der Typ
VERKAUF, STORNO oder RUECKGABE ist und bei Verkauf und Rückgabe ein Markt vorhanden ist und alle
Positionen eine Menge > 0 haben. Nur gültige Events kommen in `silver_*`. Wo die ungültigen
landen, entscheidet RB-303.

### Fachregeln an genau einer Stelle

`src/redbricks/verkauf/regeln.py` enthält Positionsschema, Geschäftstag, MwSt-Satz,
Positionsbetrag und Nettobetrag. Beträge sind `DECIMAL(12,2)`, Rechnung in `Decimal`, Rundung
HALF_UP auf Cent je Position. Die Pipeline importiert nur diese Funktionen, Unit-Tests folgen in
RB-401.

### Veröffentlichte Tabellen

| Tabelle | Granularität | Schlüssel |
|---|---|---|
| `silver_bons` | 1 Zeile je Verkaufs- oder Rückgabebon | `bon_id` |
| `silver_bon_positionen` | 1 Zeile je Position | `event_id`, `pos_nr` |
| `silver_kassenabschluesse` | 1 Zeile je Geschäftstag, Markt, Kasse | `geschaeftstag`, `markt_id`, `kasse_nr` |

## Verworfene Alternativen

- **Streaming Table mit `dropDuplicatesWithinWatermark`:** Die Watermark vergisst nach einer
  festen Zeit. Ein Replay nach mehr Tagen würde doppelt gezählt oder als „zu spät“ verworfen.
  Ein Storno vor seinem Verkauf ließe sich nachträglich nicht mehr zuordnen.
- **AUTO CDC (SCD 1) mit Schlüssel `event_id`:** Dedupliziert dauerhaft, aber die Zieltabelle
  ist nicht append-only. Für den Storno-Join wäre trotzdem eine MV nötig. Mehr Bausteine ohne
  Mehrwert.
- **Markt aus der `bon_id` reparieren:** Technisch einfach, widerspricht aber der Fachregel und
  den Abstimmwerten. Reparaturen sind eine Entscheidung des Data Owners.

## Konsequenzen

- Abstimmwerte nach Batch 001, 002, 003, 004 und 005 stimmen auf den Cent
  (Bons, Stornos, Brutto, Erstattungen, Netto, nach Retouren, Ø Bonwert, Retourenquote).
- Der Z-Bon-Abgleich zeigt nach Batch 005 nur noch die 8 Kassentage vom 04.11., an denen
  ungültige Bons (Eigenheiten 6 und 7) bewusst ausgeschlossen sind. Die Lücke 3007/3 vom 02.11.
  ist durch die Nachlieferung geschlossen.
- MVs rechnen bei jedem Lauf. Bei großen Datenmengen ist zu prüfen, ob die Aktualisierung
  inkrementell bleibt.
- Neue Quellspalten erscheinen erst nach bewusster Contract-Änderung in Silver (RB-304).
