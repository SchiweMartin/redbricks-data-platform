# ADR 0012: Qualitätskriterien dp_verkauf

- Status: akzeptiert
- Datum: 2026-12-10
- Ticket: RB-302

## Kontext

`aufgabe.html` verlangt je Data Product Qualitätskriterien in allen sechs Dimensionen nach
Databricks (Accuracy, Validity, Completeness, Timeliness, Uniqueness, Consistency), mit
Schwellwerten, einer Entscheidung, was kritisch ist, und Messwerten, die bei jedem Lauf
historisiert werden. Nach Batch 003 sollen die Kriterien sichtbar anschlagen.

Die Eigenheiten der Kassendaten sind aus RB-301 bekannt (ADR 0011). Silver behandelt sie
bereits fachlich korrekt. RB-302 macht sie messbar.

## Entscheidung

### Zwei Stufen

| Stufe | Bedeutung | Folge |
|---|---|---|
| OK | im Rahmen | keine |
| WARNUNG | auffällig, die veröffentlichten Zahlen sind aber richtig berechnet | sichtbar im DQ-Dashboard (RB-603), Data Owner prüft |
| KRITISCH | die veröffentlichten Zahlen wären falsch | Weitergabe an die Use Cases stoppt (Umsetzung RB-303) |

Gestoppt wird nur wegen der jeweils aktuellen Lieferung, nicht wegen historischer Befunde.

### Kriterienkatalog

| ID | Dimension | Kriterium | Einheit | Warnung | Kritisch | Begründung |
|---|---|---|---|---|---|---|
| V1 | Validity | Anteil ungültiger Events je Lieferung (falscher Typ, ohne Markt, Menge ≤ 0) | % | > 0,5 | > 5 | Ungültige Bons fehlen im Umsatz. Einzelne sind Kassenfehler, ab 5 % ist eine Kasse oder Software systematisch defekt |
| V2 | Validity | Positionen mit unbekanntem Steuerkennzeichen (nicht A/B) | Anzahl | – | > 0 | Ohne MwSt-Satz ist der Nettoumsatz falsch |
| A1 | Accuracy | Bons, deren Bonsumme der Kasse von der Summe der Positionsbeträge abweicht (> 1 Cent) | % | > 0 | > 1 | Die Kasse rechnet anders als ihre eigenen Positionen, Hinweis auf falsche Werte |
| C1 | Completeness | Kassentage, an denen Silver so viele Verkaufsbons hat wie der Z-Bon | % | < 100 | < 80 | Der Z-Bon ist die Referenz. Fehlen über 20 % der Kassen, fehlen ganze Märkte |
| C2 | Completeness | Kassentage mit Verkaufsbons, aber ohne Z-Bon | Anzahl | > 0 | – | Ohne Z-Bon ist die Vollständigkeit nicht prüfbar |
| T1 | Timeliness | Events mit mehr als 24 h zwischen Kassenvorgang und Übertragung | % | > 0 | – | Verspätete Bons ändern schon berichtete Tage. Die Zahlen bleiben richtig, daher keine Stufe kritisch |
| T2 | Timeliness | Längste Dauer von Dateiankunft bis geladen in Bronze | Minuten | > 30 | > 120 | Die Vertriebsleitung will morgens die Zahlen vom Vortag |
| U1 | Uniqueness | Doppelte Schlüssel in Silver (`bon_id`, `event_id` + `pos_nr`), Gesamtbestand | Anzahl | – | > 0 | Dubletten in Silver bedeuten doppelten Umsatz |
| U2 | Uniqueness | Duplikatquote der Quelle (Zeilen in Bronze, deren Event schon bekannt war) | % | > 5 | – | In Silver behandelt, eine hohe Quote zeigt aber ein Problem an Kasse oder Transport |
| K1 | Consistency | Storno oder Rückgabe ohne passenden Verkaufsbon | Anzahl | > 0 | – | Kann vorübergehend sein (Storno vor Verkauf), daher nur Warnung |
| K2 | Consistency | Markt oder Kasse aus der `bon_id` passt nicht zu `markt_id` / `kasse_nr` | Anzahl | – | > 0 | Umsatz würde dem falschen Markt zugeordnet |

Die zweite Bedeutung von Consistency („auch bei gleichzeitigem Lesen und Schreiben bekommt
jeder die richtigen Daten“) deckt Delta Lake über ACID-Transaktionen ab: Materialized Views
werden atomar ersetzt, kein Leser sieht einen halben Stand. Dafür gibt es kein eigenes
Messkriterium.

Die Schwelle kritisch für T1 war zunächst > 1 %. Beim Kalibrieren an den Testdaten lag
Batch 005 (Nachlieferung Kasse 3007/3) bei 1,73 %, obwohl alle Zahlen stimmen. Eine Stufe
kritisch hätte die Weitergabe grundlos gestoppt, deshalb wurde sie gestrichen.

### Messung und Historisierung

```
Job "verarbeitung"
  ├── Task verkauf            Pipeline: Bronze → bon_events → Silver → dq_messung
  └── Task qualitaet_verkauf  SQL: dq_messung anhängen an betrieb.dq_messwerte
```

- **Messen in der Pipeline:** `data_products/verkauf/transformations/dq_messung.sql` ist eine
  Materialized View. Sie misst alle Kriterien je Lieferung aus genau dem Stand, aus dem Silver
  im selben Lauf gebaut wurde. Der Katalog (Dimension, Richtung, Schwellen) steht dort als
  `VALUES`-Tabelle.
- **Regeln nur an einer Stelle:** Die Gültigkeit kommt aus `bon_events.ist_gueltig`, die
  Positionssumme für A1 aus `bon_events.betrag_positionen`, berechnet mit
  `redbricks.verkauf.regeln.positionsbetrag`. Dafür ist `bon_events` jetzt eine
  Materialized View statt einer temporären View.
- **Je Lieferung:** Die Lieferung ergibt sich aus `_quelle_datei` (Herkunft aus RB-203). So
  lässt sich jede Lieferung auch nachträglich einzeln bewerten.
- **Historisieren im Job:** `data_products/verkauf/qualitaet/historisieren.sql` läuft als
  SQL-File-Task auf dem SQL Warehouse nach der Pipeline (`depends_on`). Parameter `:catalog`,
  `:schema_dp`, `:schema_betrieb`, `:data_product` und `:lauf_id` (`{{job.run_id}}`), Namen
  per `IDENTIFIER()`. Dieselbe Datei läuft in dev, test und prod.
- **Ergebnistabelle `<schema_betrieb>.dq_messwerte`:** append-only (`delta.appendOnly = true`),
  CHECK-Constraints für `status` und `richtung`. Die Schwellen werden je Zeile mitgespeichert,
  damit alte Bewertungen nach einer Schwellenänderung nachvollziehbar bleiben.

## Verworfene Alternativen

- **Nur Expectations (`@dp.expect`):** Prüfen Zeilen, aber keine Anteile, Abgleiche mit dem
  Z-Bon oder Dubletten über den Gesamtbestand. Sie kommen in RB-303 für den Umgang mit
  fehlerhaften Zeilen zum Einsatz.
- **Data Quality Monitoring (Lakehouse Monitoring):** Profile und Drift, aber keine fachlichen
  Regeln wie „Kassentag vollständig laut Z-Bon“. In der Free Edition eingeschränkt.
- **Messung komplett als SQL im Job:** Die Gültigkeitsregel stünde ein zweites Mal im SQL,
  und die Messung könnte einen anderen Stand sehen als Silver, wenn zwischen Pipeline und
  Messung neue Dateien ankommen.
- **`bon_events` als normale View:** würde bei jeder Abfrage neu rechnen und könnte einen
  anderen Stand zeigen als Silver.

## Konsequenzen

- Erster Messlauf (Job-Lauf 1075939064637839, 10.12.2026): 61 Messwerte, 6 Warnungen,
  1 kritisch.
  - Batch 003: V1 2,05 %, A1 0,52 %, C1 90,48 %, jeweils WARNUNG (drei Dimensionen).
  - Batch 001: U2 6,24 % WARNUNG. Batch 005: U2 25,91 %, T1 1,73 %, WARNUNG.
  - Batch 000: T2 1357 min KRITISCH. Die Lieferung lag vor der Orchestrierung (RB-205) fast
    einen Tag ungeladen. Der Wert ist richtig und rein historisch.
- Messwerte vor dem 10.12. sind nachträglich aus dem heutigen Datenstand berechnet. Echte
  Historie je Lauf entsteht ab jetzt mit jeder Lieferung.
- Neue Kriterien oder geänderte Schwellen: Katalog in `dq_messung.sql` ändern, ADR anpassen.

## Betriebsvorfall während RB-302

Am 02.12.2026 schlug jedes Pipeline-Update mit `ModuleNotFoundError: redbricks` fehl. Das
Event Log zeigte bei gleicher Runtime (DBR 18.3, Kanal CURRENT) einen neuen Build
(`image_key` …commit-2819f76 → …commit-80d2163). Die editierbare Installation
(`--editable ${workspace.file_path}`) wirkte danach nicht mehr. Lösung: normale Installation
(`- ${workspace.file_path}` in `data_products/verkauf/verkauf.yml`). Im Development-Modus
bleibt das Compute warm, daher vor dem nächsten Lauf `databricks pipelines stop verkauf`.
Langfristig wird das Paket als Wheel gebaut (Modul 4).
