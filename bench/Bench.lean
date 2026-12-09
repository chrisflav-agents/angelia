import Angelia

/-!
# Search benchmark

`lake exe bench <db> [count]` fills a database with `count` (default 50 000) generated
notifications, unless it holds some already, and times text searches against it the way
`GET /api/notifications?q=` runs them. Synthetic text from a fixed seed, so runs compare. A
database from before the search index is migrated and indexed first, which is timed too.
-/

open Lean Angelia

/-- A linear congruential generator; good enough to pick words. -/
structure Rng where
  s : UInt64

def Rng.next (r : Rng) : Nat × Rng :=
  let s := r.s * 6364136223846793005 + 1442695040888963407
  ((s >>> 33).toNat, { s })

def syllables : Array String :=
  #["ka", "be", "ri", "mo", "tu", "lan", "ser", "ung", "ver", "ein", "sch", "ach", "ten", "dor",
    "pel", "ma", "ni", "zu", "gra", "hei", "o", "a", "fra", "mü", "lö", "ä", "ß", "ion", "er", "st"]

def vocabulary : Array String := Id.run do
  let mut r : Rng := { s := 42 }
  let mut out := #["der", "die", "das", "und", "the", "and", "of", "Bonn", "Woche", "Termin",
    "Treffen", "Uni", "Seminar", "Vorlesung", "meeting", "pull", "request", "issue", "review"]
  for _ in [0:8000] do
    let (n, r') := r.next; r := r'
    let mut w := ""
    for _ in [0:2 + n % 3] do
      let (i, r'') := r.next; r := r''
      w := w ++ syllables[i % syllables.size]!
    out := out.push w
  return out

def authors : Array String := Id.run do
  let first := #["Anna", "Ben", "Clara", "David", "Eva", "Felix", "Greta", "Hannah", "Jonas", "Lea"]
  let last := #["Müller", "Schmidt", "Schneider", "Fischer", "Weber", "Meyer", "Wagner", "Becker",
    "Schulz", "Hoffmann", "Koch", "Richter", "Klein", "Wolf", "Schröder", "Neumann", "Braun",
    "Zimmermann", "Krüger", "Hartmann"]
  let mut out := #["Anna Faber <anna@faber.example>"]
  for f in first do
    for l in last do
      out := out.push s!"{f} {l} <{f.toLower}@example.org>"
  return out

def generate (db : Db.Conn) (count : Nat) : IO Unit := do
  let vocab := vocabulary
  let mut r : Rng := { s := 7 }
  let now := 1796000000
  let mut i := 0
  while i < count do
    let mut batch := #[]
    for _ in [0:500] do
      if i ≥ count then break
      let (n, r1) := r.next; r := r1
      let words := 120 + n % 300
      let mut body := ""
      for _ in [0:words] do
        let (j, r2) := r.next; r := r2
        body := body ++ vocab[j % vocab.size]! ++ (if j % 13 == 0 then ".\n" else " ")
      -- About one in 400 mentions the bootcamp, one in 2 000 the one in Bonn.
      if n % 400 == 3 then body := body ++ " Anmeldung zum Bootcamp bis Freitag."
      if n % 2000 == 5 then body := body ++ " Das Bootcamp Bonn beginnt am Montag."
      let (a, r3) := r.next; r := r3
      let (t, r4) := r.next; r := r4
      let title := s!"{vocab[t % vocab.size]!} {vocab[(t / 7) % vocab.size]!} {vocab[(t / 49) % vocab.size]!}"
      let kind := if n % 3 == 0 then "mail" else "message"
      let author := authors[a % authors.size]!
      let data : NotificationData :=
        { kind, author, title, body, sentAt := some (now - (count - i) * 60) }
      let ev : RawEvent := { externalId := s!"bench-{i}", payload := Json.str "x" }
      batch := batch.push (ev, data, now - (count - i) * 60 + 5)
      i := i + 1
    -- As `ingest` stores a batch: prepared first, then written in one transaction.
    let src := if i % 2 == 0 then "mail" else "bench"
    let prepared ← batch.mapM fun (ev, data, recv) => do
      return (← Db.prepareRaw src ev, ← Db.prepareNotification src ev.externalId data, recv)
    Db.withTransaction db do
      let mut index := #[]
      for (p, pn, recv) in prepared do
        let some rawId ← Db.insertPrepared db src p recv | continue
        let id ← Db.upsertPrepared db rawId src pn recv false false (index := false)
        index := index.push (id, pn.terms)
      Db.writeIndex db index
    IO.eprint s!"\r{i}/{count}"
  IO.eprintln ""

def time (label : String) (act : IO α) : IO α := do
  let t0 ← IO.monoMsNow
  let a ← act
  IO.println s!"{label}: {(← IO.monoMsNow) - t0} ms"
  return a

def main (args : List String) : IO UInt32 := do
  let path := args.headD "/tmp/angelia-bench.sqlite"
  let count := (args[1]? >>= String.toNat?).getD 50000
  let db ← Db.connect path
  Db.migrate db
  Db.unlock db "bench"
  let n := (← (← db query!"SELECT count(*) FROM notification" as Int64).toArray)[0]!.toInt.toNat
  if n == 0 then time s!"generate {count}" (generate db count)
  let indexed ← time "index what is not yet indexed" (Db.indexPending db)
  IO.println s!"  {indexed} notification(s)"
  let rows ← (← db query!"SELECT count(*), sum(length(ids)) / 2 FROM search_block"
    as (Int64 × Int64)).toArray
  IO.println s!"  {rows[0]!.2} entries in {rows[0]!.1} rows of the index"
  let run (label : String) (f : Db.Filter) : IO Unit := do
    let ns ← time label (Db.listNotifications db Scope.full f)
    IO.println s!"  {ns.size} result(s)"
  let q (text : String) : Option Search.Query := (Search.parse text).toOption
  let base : Db.Filter := { state := "all", preview := true }
  run "list, no search" base
  for text in ["bootcamp", "Faber", "Bootcamp Bonn", "\"Bootcamp Bonn\"", "zzzznothing", "boot*",
      "der", "der die das"] do
    run s!"q={text}" { base with q := q text }
  let middle := (1796000000 - 25000 * 60, 0)
  run "q=bootcamp, a page from the middle" { base with q := q "bootcamp", before := some middle }
  run "q=bootcamp&source=mail&kind=mail" { base with q := q "bootcamp", source := some "mail", kind := some "mail" }
  run "author=Faber" { base with author := q "Faber" }
  run "author=Faber&q=bootcamp" { base with author := q "Faber", q := q "bootcamp" }
  let since := some (1796000000 - 20000 * 60)
  let «until» := some (1796000000 - 10000 * 60)
  run "kind=mail&since=&until= (a week)" { base with kind := some "mail", since, «until» }
  return 0
