import Std.Data.HashSet
import Angelia.Crypto

/-!
# Text search

Notification content is stored encrypted (see `Angelia.Vault`), so SQLite cannot index it, and
searching by decrypting every row takes a second per thousand. The search index is therefore
*blind*: for each notification, the keyed hashes (SipHash under a key derived from the data key) of
the words in its title, author, body and attachment names, and of their first two, three and six
letters, for prefixes. A search looks up the hashes of its words, which narrows it to the
notifications that have all of them, then decrypts only those and checks the query on the text
itself (`Query.matches`): phrases, prefixes and exclusions are decided there.

The index reveals no word without the key, but it does show which notifications share words,
and how common a word is -- as the keyed thread keys show which share a thread.

## Words and folding

Text is cut into words at everything but letters and digits, and each word is *folded*, the
same in the text and in the query, so that case, accents and the German spellings without
umlauts do not matter:

- lower case, for Latin letters (other scripts match as written);
- accents dropped: `é` is `e`, `ä` is `a`, `ß` is `ss`, `æ` is `ae`;
- then `ae`, `oe` and `ue` are `a`, `o` and `u`, so `Müller`, `Mueller`, `muller` and `MÜLLER`
  are one word. (A few other words coincide with it: `Bauer` and `Baur`.)

## Query syntax

- `bootcamp bonn`: notifications with both words, anywhere (title, author, body, attachment
  names); whole words, so `boot` does not find `bootcamp`.
- `"bootcamp bonn"`: the words in this order, next to each other, within one field. A term with
  punctuation inside, such as `anna@faber.example` or `e-mail`, is such a phrase too.
- `boot*`: words starting with `boot`; at least two letters before the `*` (after folding: `mue*`
  is `mu*`). Also within a phrase: `"bootcamp bo*"`.
- `-word`, `-"a phrase"`: without it. A search needs at least one term that is not excluded.
-/

namespace Angelia.Search

/-- How a character reads in a folded word: lower case, without accents. `none` for a character
    that separates words. -/
def foldChar (c : Char) : Option String :=
  let n := c.toNat
  if c.isAlphanum then some (String.singleton c.toLower)
  else if n < 0x80 then none
  else if n < 0xC0 then none  -- Latin-1 punctuation and symbols, the no-break space
  else if n < 0x250 then
    -- Latin-1 and Latin Extended-A/B letters.
    match c with
    | 'À' | 'Á' | 'Â' | 'Ã' | 'Ä' | 'Å' | 'à' | 'á' | 'â' | 'ã' | 'ä' | 'å'
    | 'Ā' | 'ā' | 'Ă' | 'ă' | 'Ą' | 'ą' => some "a"
    | 'Æ' | 'æ' => some "ae"
    | 'Ç' | 'ç' | 'Ć' | 'ć' | 'Č' | 'č' => some "c"
    | 'Ď' | 'ď' | 'Đ' | 'đ' | 'Ð' | 'ð' => some "d"
    | 'È' | 'É' | 'Ê' | 'Ë' | 'è' | 'é' | 'ê' | 'ë' | 'Ē' | 'ē' | 'Ė' | 'ė' | 'Ę' | 'ę'
    | 'Ě' | 'ě' => some "e"
    | 'Ğ' | 'ğ' => some "g"
    | 'Ì' | 'Í' | 'Î' | 'Ï' | 'ì' | 'í' | 'î' | 'ï' | 'Ī' | 'ī' | 'Į' | 'į' | 'İ' | 'ı' => some "i"
    | 'Ł' | 'ł' => some "l"
    | 'Ñ' | 'ñ' | 'Ń' | 'ń' | 'Ň' | 'ň' => some "n"
    | 'Ò' | 'Ó' | 'Ô' | 'Õ' | 'Ö' | 'Ø' | 'ò' | 'ó' | 'ô' | 'õ' | 'ö' | 'ø' | 'Ō' | 'ō'
    | 'Ő' | 'ő' => some "o"
    | 'Œ' | 'œ' => some "oe"
    | 'Ř' | 'ř' => some "r"
    | 'Ś' | 'ś' | 'Ş' | 'ş' | 'Š' | 'š' => some "s"
    | 'ß' => some "ss"
    | 'Ţ' | 'ţ' | 'Ť' | 'ť' => some "t"
    | 'Þ' | 'þ' => some "th"
    | 'Ù' | 'Ú' | 'Û' | 'Ü' | 'ù' | 'ú' | 'û' | 'ü' | 'Ū' | 'ū' | 'Ů' | 'ů' | 'Ű' | 'ű' => some "u"
    | 'Ý' | 'ý' | 'ÿ' | 'Ÿ' => some "y"
    | 'Ź' | 'ź' | 'Ż' | 'ż' | 'Ž' | 'ž' => some "z"
    | '×' | '÷' => none
    | _ => some (String.singleton c)
  else if c == 'ẞ' then some "ss"
  -- General punctuation (dashes, quotes, zero-width spaces), CJK punctuation, the BOM, and
  -- symbols and emoji, separate words; everything else is a letter of some script.
  else if (0x2000 ≤ n && n < 0x2070) || (0x3000 ≤ n && n < 0x3040) || n == 0xFEFF
      || (0x2190 ≤ n && n < 0x2C00) || 0x1F000 ≤ n then none
  else some (String.singleton c)

/-- `ae`, `oe` and `ue` as `a`, `o` and `u`, as German is written without umlauts. -/
def foldDigraphs (w : String) : String := Id.run do
  let mut out := ""
  let mut skip := false
  for c in w.toList do
    -- An `e` after a vowel that kept the one before it is dropped.
    if skip && c == 'e' then skip := false; continue
    out := out.push c
    skip := (c == 'a' || c == 'o' || c == 'u')
  return out

/-- The folded words of a text, in order. -/
def words (s : String) : Array String := Id.run do
  let mut out := #[]
  let mut cur := ""
  for c in s.toList do
    -- Plain ASCII, most of what there is, without a string for each character.
    if c.toNat < 0x80 && c.isAlphanum then cur := cur.push c.toLower
    else match foldChar c with
      | some f => cur := cur ++ f
      | none =>
        if !cur.isEmpty then
          out := out.push (foldDigraphs cur)
          cur := ""
  if !cur.isEmpty then out := out.push (foldDigraphs cur)
  return out

/-- One word of a query: matched whole, or as the start of a word. -/
structure Piece where
  word : String
  isPrefix : Bool := false
deriving Inhabited, Repr, BEq

/-- A query term: words that must stand together, in this order. Most are a single word. -/
abbrev Phrase := Array Piece

structure Query where
  must : Array Phrase := #[]
  mustNot : Array Phrase := #[]
deriving Inhabited, Repr, BEq

/-- The shortest prefix a query may ask for (`bo*`). -/
def minPrefix : Nat := 2

/-- The prefix lengths whose hashes are indexed. A prefix query of `n` letters looks up the
    longest of them that is at most `n`, and so starts with a short list of candidates for every
    length from `minPrefix` on. -/
def prefixLengths : Array Nat := #[2, 3, 6]

/-- The pieces of one term as written: its words, and whether it ends in `*`. -/
private def piecesOf (text : String) : Except String Phrase := do
  -- A `*` marks the word it follows as a prefix; elsewhere it separates words like any other
  -- punctuation.
  let mut out : Phrase := #[]
  for part in text.splitOn " " do
    let star := part.endsWith "*"
    let ws := words part
    for h : i in [0:ws.size] do
      let p := star && i + 1 == ws.size
      if p && ws[i].length < minPrefix then
        throw s!"'{part}': a prefix needs at least {minPrefix} letters before the '*'"
      out := out.push { word := ws[i], isPrefix := p }
  return out

/-- Parse a query (see the module documentation). -/
def parse (q : String) : Except String Query := do
  let cs := q.toList.toArray
  let mut must := #[]
  let mut mustNot := #[]
  let mut i := 0
  while i < cs.size do
    if cs[i]!.isWhitespace then i := i + 1; continue
    let neg := cs[i]! == '-' && i + 1 < cs.size && !cs[i + 1]!.isWhitespace
    if neg then i := i + 1
    let mut text := ""
    if cs[i]! == '"' then
      i := i + 1
      while i < cs.size && cs[i]! != '"' do
        text := text.push (if cs[i]!.isWhitespace then ' ' else cs[i]!)
        i := i + 1
      i := i + 1
      -- `"…"*`: the phrase's last word as a prefix.
      if i < cs.size && cs[i]! == '*' then text := text.push '*'; i := i + 1
    else
      while i < cs.size && !cs[i]!.isWhitespace do
        text := text.push cs[i]!
        i := i + 1
    let p ← piecesOf text
    if p.isEmpty then continue
    if neg then mustNot := mustNot.push p else must := must.push p
  if must.isEmpty then
    throw "nothing to search for: a search needs at least one word, not excluded"
  return { must, mustNot }

/-- Whether `phrase` occurs in the words of one field. -/
def Phrase.occursIn (phrase : Phrase) (ws : Array String) : Bool :=
  phrase.size > 0 && phrase.size ≤ ws.size &&
    (List.range (ws.size + 1 - phrase.size)).any fun start =>
      (List.range phrase.size).all fun j =>
        let p := phrase[j]!
        let w := ws[start + j]!
        if p.isPrefix then w.startsWith p.word else w == p.word

/-- Whether a query matches a notification, given the words of each of its fields: every term
    must occur in one of them, and no excluded one in any. -/
def Query.matches (q : Query) (fields : Array (Array String)) : Bool :=
  q.must.all (fun p => fields.any p.occursIn) && !q.mustNot.any (fun p => fields.any p.occursIn)

/-! ## The index -/

/-- Bumped when what is indexed changes (folding, prefix lengths): notifications indexed by an
    earlier version are indexed again. -/
def version : Int64 := 1

/-- The key terms are hashed under. -/
abbrev Key := Crypto.SipKey

/-- A keyed hash of a word (`w`) or prefix (`p`), as a non-negative 47-bit integer, which SQLite
    stores in six bytes. Collisions among the words of one database are vanishingly rare, and
    harmless: candidates are checked on their text. -/
def hashTerm (k : Key) (kind : String) (s : String) : Int64 :=
  (Crypto.sipHash24 k (kind ++ "\x00" ++ s).toUTF8 &&& 0x7FFFFFFFFFFF).toInt64

/-- The terms a notification is indexed under, given the words of its fields: each word, and
    each prefix of the lengths in `prefixLengths` of each word at least that long. -/
def indexTerms (k : Key) (fields : Array (Array String)) : Array Int64 := Id.run do
  let mut ws : Std.HashSet String := {}
  let mut ps : Std.HashSet String := {}
  for f in fields do
    for w in f do
      ws := ws.insert w
      for n in prefixLengths do
        if w.length ≥ n then ps := ps.insert (w.take n).toString
  let mut out := #[]
  for w in ws do out := out.push (hashTerm k "w" w)
  for p in ps do out := out.push (hashTerm k "p" p)
  -- Distinct, should two hashes collide: the table's key is (term, notification).
  return (out.qsort (· < ·)).toList.eraseDups.toArray

/-- The terms a notification must be indexed under to match a phrase: its words, and for a
    prefix the longest indexed prefix of it. -/
def Phrase.terms (k : Key) (phrase : Phrase) : Array Int64 :=
  phrase.map fun p =>
    if p.isPrefix then
      let n := (prefixLengths.filter (· ≤ p.word.length)).foldl max 0
      hashTerm k "p" (String.ofList (p.word.toList.take n))
    else hashTerm k "w" p.word

/-- The terms every match of the query is indexed under, distinct. -/
def Query.terms (k : Key) (q : Query) : Array Int64 :=
  (q.must.flatMap (·.terms k)).toList.eraseDups.toArray

end Angelia.Search
