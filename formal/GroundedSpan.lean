import Lean

/-!
# `GroundedSpan` UTF-8 Byte-Offset Slicing, `--born-digital-only` Filtering & GFM Table Escaping

Formal specification and machine-checked proofs for:
1. GFM Markdown table-cell escaping (`\` -> `\\`, `|` -> `\|`, `\n`/`\r` -> `' '`):
   - Every `|` character in the escaped cell is immediately preceded by an odd number of `\`
     characters (zero unescaped `|` tokens — proving the `source2e.pdf` `\|` -> `\\|` bug impossible).
   - Explicit counterexample theorem showing `v0.1.1`'s `| -> \|` without `\ -> \\` produces an
     even backslash run (`\\|`) on input `\|`.
2. Multi-page `"\n\n"` document concatenation with `--born-digital-only` page triage filtering:
   - Every emitted document-global `GroundedSpan` has `docOffset + len ≤ docMd.length` and slices
     the exact identical UTF-8 byte sequence in `docMd` as `span.offset .. span.offset + span.len`
     in its originating `page.md`.
-/

/-! ## Part 1: GFM Table-Cell Escaping (`\` -> `\\`, `|` -> `\|`) -/

def escapeCellChars : List Char → List Char
  | [] => []
  | c :: cs =>
    if c = '\\' then '\\' :: '\\' :: escapeCellChars cs
    else if c = '|' then '\\' :: '|' :: escapeCellChars cs
    else if c = '\n' ∨ c = '\r' then ' ' :: escapeCellChars cs
    else c :: escapeCellChars cs

def escapeCellString (s : String) : String :=
  String.mk (escapeCellChars s.data)

/-- `v0.1.1` buggy cell escaper (escaped `|` -> `\|` without escaping `\` -> `\\`). -/
def buggyV011EscapeChars : List Char → List Char
  | [] => []
  | c :: cs =>
    if c = '|' then '\\' :: '|' :: buggyV011EscapeChars cs
    else if c = '\n' ∨ c = '\r' then ' ' :: buggyV011EscapeChars cs
    else c :: buggyV011EscapeChars cs

/-- Left-to-right GFM lexer check tracking the length `bsRun` of the immediately preceding
    contiguous run of `\` characters. Every `|` must see `bsRun % 2 == 1` (odd!). -/
def checkPipesEscapedAux (bsRun : Nat) : List Char → Bool
  | [] => true
  | c :: cs =>
    if c = '\\' then checkPipesEscapedAux (bsRun + 1) cs
    else if c = '|' then (bsRun % 2 == 1) && checkPipesEscapedAux 0 cs
    else checkPipesEscapedAux 0 cs

def allPipesEscaped (cs : List Char) : Bool :=
  checkPipesEscapedAux 0 cs

theorem checkPipesEscapedAux_escapeCellChars :
    ∀ (cs : List Char) (bsRun : Nat), bsRun % 2 = 0 →
      checkPipesEscapedAux bsRun (escapeCellChars cs) = true
  | [], _, _ => rfl
  | c :: cs, bsRun, heven => by
    unfold escapeCellChars
    by_cases h1 : c = '\\'
    · subst h1
      simp only [↓reduceIte, checkPipesEscapedAux]
      exact checkPipesEscapedAux_escapeCellChars cs (bsRun + 2) (by omega)
    · simp only [h1, ↓reduceIte]
      by_cases h2 : c = '|'
      · subst h2
        have hne : ('\\' = '|') = False := by decide
        have hodd : ((bsRun + 1) % 2 == 1) = true := by
          simp only [beq_iff_eq]
          omega
        simp only [↓reduceIte, checkPipesEscapedAux, hne, hodd, Bool.true_and]
        exact checkPipesEscapedAux_escapeCellChars cs 0 rfl
      · simp only [h2, ↓reduceIte]
        by_cases h3 : c = '\n' ∨ c = '\r'
        · have hsp1 : ' ' ≠ '\\' := by decide
          have hsp2 : ' ' ≠ '|' := by decide
          simp only [h3, ↓reduceIte, checkPipesEscapedAux, hsp1, hsp2]
          exact checkPipesEscapedAux_escapeCellChars cs 0 rfl
        · simp only [h3, ↓reduceIte, checkPipesEscapedAux, h1, h2]
          exact checkPipesEscapedAux_escapeCellChars cs 0 rfl

/-- Main GFM Cell Escaping Safety Theorem: `escapeCellChars` produces zero unescaped `|` tokens
    for ALL arbitrary input strings (every `|` is preceded by an odd number of `\` characters). -/
theorem escapeCellChars_allPipesEscaped (cs : List Char) :
    allPipesEscaped (escapeCellChars cs) = true :=
  checkPipesEscapedAux_escapeCellChars cs 0 rfl

def precedingBackslashes (cs : List Char) (idx : Nat) : Nat :=
  List.foldl (fun run ch => if ch = '\\' then run + 1 else 0) 0 (cs.take idx)

theorem checkPipes_implies_odd_preceding :
    ∀ (cs : List Char) (run idx : Nat) (hidx : idx < cs.length),
      checkPipesEscapedAux run cs = true →
      cs[idx] = '|' →
      (List.foldl (fun r ch => if ch = '\\' then r + 1 else 0) run (cs.take idx)) % 2 = 1
  | [], _, _, hidx, _, _ => by simp at hidx
  | ch :: rest, run, 0, _, hchk, hpipe => by
    simp only [List.getElem_cons_zero] at hpipe
    subst hpipe
    have hne : ('|' = '\\') = False := by decide
    simp only [checkPipesEscapedAux, hne, ↓reduceIte, Bool.and_eq_true, beq_iff_eq] at hchk
    simpa using hchk.1
  | ch :: rest, run, idx + 1, hidx, hchk, hpipe => by
    have hidx' : idx < rest.length := by simp at hidx; omega
    have hpipe' : rest[idx] = '|' := by simpa using hpipe
    simp only [List.take_succ_cons, List.foldl_cons]
    by_cases h1 : ch = '\\'
    · subst h1
      simp only [↓reduceIte]
      simp only [checkPipesEscapedAux, ↓reduceIte] at hchk
      exact checkPipes_implies_odd_preceding rest (run + 1) idx hidx' hchk hpipe'
    · simp only [h1, ↓reduceIte]
      by_cases h2 : ch = '|'
      · subst h2
        simp only [checkPipesEscapedAux, h1, ↓reduceIte, Bool.and_eq_true] at hchk
        exact checkPipes_implies_odd_preceding rest 0 idx hidx' hchk.2 hpipe'
      · simp only [checkPipesEscapedAux, h1, h2, ↓reduceIte] at hchk
        exact checkPipes_implies_odd_preceding rest 0 idx hidx' hchk hpipe'

/-- Positional Escaping Theorem: At EVERY character index `i` where `(escapeCellChars cs)[i] = '|'`,
    the count of immediately preceding `\` characters is odd (`% 2 = 1`). -/
theorem escapeCellChars_every_pipe_odd_backslashes (cs : List Char) (i : Nat)
    (hi : i < (escapeCellChars cs).length)
    (hpipe : (escapeCellChars cs)[i] = '|') :
    precedingBackslashes (escapeCellChars cs) i % 2 = 1 :=
  checkPipes_implies_odd_preceding (escapeCellChars cs) 0 i hi
    (escapeCellChars_allPipesEscaped cs) hpipe

/-- `source2e.pdf` Regression Theorem: LaTeX `\|` broke `v0.1.1` (`\\|` -> `allPipesEscaped = false`),
    while `escapeCellChars` emits `\\\|` (`allPipesEscaped = true`). -/
theorem source2e_latex_norm_counterexample :
    allPipesEscaped (buggyV011EscapeChars ['\\', '|']) = false ∧
    allPipesEscaped (escapeCellChars ['\\', '|']) = true ∧
    escapeCellString "\\|" = "\\\\\\|" := by
  decide

/-! ## Part 2: Multi-Page `"\n\n"` Document Concatenation & `--born-digital-only` Slicing -/

inductive PageTriage where
  | born_digital
  | image_only_scan
  | vector_outlined_text
  | garbled_encoding
  | hybrid_partial_scan
  deriving DecidableEq, Repr

def PageTriage.name : PageTriage → String
  | .born_digital => "born_digital"
  | .image_only_scan => "image_only_scan"
  | .vector_outlined_text => "vector_outlined_text"
  | .garbled_encoding => "garbled_encoding"
  | .hybrid_partial_scan => "hybrid_partial_scan"

/-- Exact `--born-digital-only` page filter matching `src/extract/extract.zig`. -/
def isExcludedByBornDigitalOnly : PageTriage → Bool
  | .garbled_encoding | .image_only_scan | .vector_outlined_text => true
  | .born_digital | .hybrid_partial_scan => false

structure LocalSpan where
  offset : Nat
  len : Nat
  deriving DecidableEq, Repr

structure PageSpec where
  pageIdx : Nat
  triage : PageTriage
  md : List UInt8
  spans : List LocalSpan
  deriving DecidableEq, Repr

structure EmittedDocSpan where
  pageIdx : Nat
  pageOffset : Nat
  docOffset : Nat
  len : Nat
  expectedBytes : List UInt8
  deriving DecidableEq, Repr

def extractSlice (bytes : List UInt8) (offset len : Nat) : List UInt8 :=
  (bytes.drop offset).take len

theorem drop_append_of_le_length {α : Type} :
    ∀ (n : Nat) (a b : List α), n ≤ a.length → (a ++ b).drop n = a.drop n ++ b
  | 0, _, _, _ => by simp
  | _ + 1, [], _, h => by simp at h
  | k + 1, _ :: xs, b, h => by
    simp only [List.cons_append, List.drop_succ_cons]
    exact drop_append_of_le_length k xs b (by simp at h; omega)

theorem take_append_of_le_length {α : Type} :
    ∀ (n : Nat) (a b : List α), n ≤ a.length → (a ++ b).take n = a.take n
  | 0, _, _, _ => rfl
  | _ + 1, [], _, h => by simp at h
  | k + 1, _ :: xs, b, h => by
    simp only [List.cons_append, List.take_succ_cons]
    rw [take_append_of_le_length k xs b (by simp at h; omega)]

theorem extractSlice_append_left (a b : List UInt8) (off len : Nat)
    (h : off + len ≤ a.length) :
    extractSlice (a ++ b) off len = extractSlice a off len := by
  unfold extractSlice
  have hoff : off ≤ a.length := by omega
  rw [drop_append_of_le_length off a b hoff]
  have hlen : len ≤ (a.drop off).length := by
    simp [List.length_drop]
    omega
  exact take_append_of_le_length len (a.drop off) b hlen

theorem drop_append_add_length {α : Type} :
    ∀ (a b : List α) (off : Nat), (a ++ b).drop (a.length + off) = b.drop off
  | [], _, _ => by simp
  | _ :: xs, b, off => by
    have hadd : (xs.length + 1) + off = (xs.length + off) + 1 := by omega
    simp only [List.length_cons, List.cons_append, hadd, List.drop_succ_cons]
    exact drop_append_add_length xs b off

theorem extractSlice_append_right (a b : List UInt8) (off len : Nat) :
    extractSlice (a ++ b) (a.length + off) len = extractSlice b off len := by
  unfold extractSlice
  rw [drop_append_add_length a b off]

def pageSep : List UInt8 := [0x0A, 0x0A] -- "\n\n"

def effectivePageMd (bornDigitalOnly : Bool) (p : PageSpec) : List UInt8 :=
  if bornDigitalOnly && isExcludedByBornDigitalOnly p.triage then [] else p.md

def effectivePageSpans (bornDigitalOnly : Bool) (p : PageSpec) : List LocalSpan :=
  if bornDigitalOnly && isExcludedByBornDigitalOnly p.triage then [] else p.spans

/-- Stepwise multi-page Markdown & `GroundedSpan` assembler mirroring `extractMarkdown` / `extractJson`. -/
def assembleStep (bornDigitalOnly : Bool) (acc : List UInt8 × List EmittedDocSpan) (p : PageSpec) :
    List UInt8 × List EmittedDocSpan :=
  let (docMd, docSpans) := acc
  let md := effectivePageMd bornDigitalOnly p
  if md.isEmpty then
    (docMd, docSpans)
  else
    let prefixMd := if docMd.isEmpty then docMd else docMd ++ pageSep
    let baseOff := prefixMd.length
    let newDocMd := prefixMd ++ md
    let newSpans := (effectivePageSpans bornDigitalOnly p).map fun sp =>
      { pageIdx := p.pageIdx
        pageOffset := sp.offset
        docOffset := baseOff + sp.offset
        len := sp.len
        expectedBytes := extractSlice p.md sp.offset sp.len }
    (newDocMd, docSpans ++ newSpans)

def assembleDocument (bornDigitalOnly : Bool) (pages : List PageSpec) :
    List UInt8 × List EmittedDocSpan :=
  pages.foldl (assembleStep bornDigitalOnly) ([], [])

def PageValid (p : PageSpec) : Prop :=
  ∀ sp ∈ p.spans, sp.offset + sp.len ≤ p.md.length

def AccValid (acc : List UInt8 × List EmittedDocSpan) : Prop :=
  ∀ ds ∈ acc.2,
    ds.docOffset + ds.len ≤ acc.1.length ∧
    extractSlice acc.1 ds.docOffset ds.len = ds.expectedBytes

theorem prefixMd_extends (docMd : List UInt8) :
    ∃ extra : List UInt8, (if docMd.isEmpty then docMd else docMd ++ pageSep) = docMd ++ extra := by
  by_cases h : docMd.isEmpty
  · exact ⟨[], by simp [h]⟩
  · exact ⟨pageSep, by simp [h]⟩

theorem assembleStep_preserves_valid (bornDigitalOnly : Bool)
    (acc : List UInt8 × List EmittedDocSpan) (p : PageSpec)
    (hacc : AccValid acc) (hp : PageValid p) :
    AccValid (assembleStep bornDigitalOnly acc p) := by
  rcases acc with ⟨docMd, docSpans⟩
  unfold assembleStep
  dsimp only
  by_cases hempty : (effectivePageMd bornDigitalOnly p).isEmpty
  · simp [hempty]
    exact hacc
  · simp only [hempty, Bool.false_eq_true, ↓reduceIte]
    intro ds hmem
    let md := effectivePageMd bornDigitalOnly p
    let prefixMd := if docMd.isEmpty then docMd else docMd ++ pageSep
    change ds ∈ docSpans ++ (effectivePageSpans bornDigitalOnly p).map _ at hmem
    change ds.docOffset + ds.len ≤ (prefixMd ++ md).length ∧
      extractSlice (prefixMd ++ md) ds.docOffset ds.len = ds.expectedBytes
    rw [List.mem_append] at hmem
    rcases hmem with hold | hnew
    · obtain ⟨olds_bound, olds_slice⟩ := hacc ds hold
      dsimp only at olds_bound olds_slice
      obtain ⟨extra, hextra⟩ := prefixMd_extends docMd
      have hnew_eq : prefixMd ++ md = docMd ++ (extra ++ md) := by
        dsimp [prefixMd]
        rw [hextra, List.append_assoc]
      rw [hnew_eq]
      refine ⟨?_, ?_⟩
      · simp only [List.length_append]
        omega
      · rw [extractSlice_append_left docMd (extra ++ md) ds.docOffset ds.len olds_bound]
        exact olds_slice
    · rw [List.mem_map] at hnew
      rcases hnew with ⟨sp, hsp_mem, rfl⟩
      have hexcl_false : (bornDigitalOnly && isExcludedByBornDigitalOnly p.triage) = false := by
        unfold effectivePageMd at hempty
        cases hflag : (bornDigitalOnly && isExcludedByBornDigitalOnly p.triage)
        · rfl
        · simp [hflag] at hempty
      have hmd_eq : md = p.md := by
        dsimp [md]
        unfold effectivePageMd
        simp [hexcl_false]
      have hsp_in_p : sp ∈ p.spans := by
        unfold effectivePageSpans at hsp_mem
        simpa [hexcl_false] using hsp_mem
      have hsp_bound : sp.offset + sp.len ≤ p.md.length := hp sp hsp_in_p
      refine ⟨?_, ?_⟩
      · dsimp [prefixMd]
        simp only [List.length_append, hmd_eq]
        omega
      · dsimp only
        rw [extractSlice_append_right prefixMd md sp.offset sp.len, hmd_eq]

theorem foldl_assemble_valid (bornDigitalOnly : Bool) :
    ∀ (pages : List PageSpec) (acc : List UInt8 × List EmittedDocSpan),
      AccValid acc → (∀ p ∈ pages, PageValid p) →
      AccValid (pages.foldl (assembleStep bornDigitalOnly) acc)
  | [], acc, hacc, _ => hacc
  | p :: ps, acc, hacc, hpages => by
    simp only [List.foldl_cons]
    apply foldl_assemble_valid bornDigitalOnly ps
    · exact assembleStep_preserves_valid bornDigitalOnly acc p hacc (hpages p List.mem_cons_self)
    · intro q hq
      exact hpages q (List.mem_cons_of_mem p hq)

/-- Main Multi-Page `GroundedSpan` Byte-Offset & Filtering Theorem:
    For any multi-page document (with or without `--born-digital-only` triage filtering),
    every emitted `GroundedSpan` stays in bounds of `docMd` and slices the exact identical
    UTF-8 byte sequence from `docMd` as from its originating `page.md`. -/
theorem assembleDocument_spans_exact (bornDigitalOnly : Bool) (pages : List PageSpec)
    (hpages : ∀ p ∈ pages, PageValid p) :
    let (docMd, docSpans) := assembleDocument bornDigitalOnly pages
    ∀ ds ∈ docSpans,
      ds.docOffset + ds.len ≤ docMd.length ∧
      extractSlice docMd ds.docOffset ds.len = ds.expectedBytes := by
  unfold assembleDocument
  have hinit : AccValid ([], []) := by
    intro ds hmem
    simp at hmem
  exact foldl_assemble_valid bornDigitalOnly pages ([], []) hinit hpages

/-! ## Deterministic JSON Test-Vector Emitter -/

def strToBytes (s : String) : List UInt8 :=
  s.toUTF8.data.toList

def bytesToStr (bs : List UInt8) : String :=
  String.fromUTF8! ⟨bs.toArray⟩

def cellCases : List (String × String) := [
  ("plain_ascii",         "Revenue 2026"),
  ("single_pipe",         "A | B"),
  ("latex_double_norm",   "\\|x\\|_2"),
  ("trailing_backslash",  "C:\\Users\\itsuki\\"),
  ("double_backslash_bar","foo\\\\|bar"),
  ("triple_combo",        "|\\|\\\\|"),
  ("cjk_with_pipes",      "売上|営業利益\\|純利益")
]

def sampleMultiPageDoc : List PageSpec :=
  let p0Md := "# Heading One\n\nFirst born-digital paragraph."
  let p1Md := "Garbled scan noise \uFFFD\uFFFD\uFFFD"
  let p2Md := "| ColA | ColB |\n| --- | --- |\n| \\\\\\|x\\\\\\| | 42 |"
  let p3Md := "Final hybrid page summary."
  [ { pageIdx := 0
      triage := .born_digital
      md := strToBytes p0Md
      spans := [⟨2, 11⟩, ⟨15, 29⟩] },
    { pageIdx := 1
      triage := .garbled_encoding
      md := strToBytes p1Md
      spans := [⟨0, 18⟩] },
    { pageIdx := 2
      triage := .born_digital
      md := strToBytes p2Md
      spans := [⟨2, 4⟩, ⟨9, 4⟩, ⟨32, 9⟩, ⟨44, 2⟩] },
    { pageIdx := 3
      triage := .hybrid_partial_scan
      md := strToBytes p3Md
      spans := [⟨0, 26⟩] } ]

def emittedSpanToJson (ds : EmittedDocSpan) : Lean.Json :=
  Lean.Json.mkObj [
    ("page", Lean.toJson ds.pageIdx),
    ("utf8Offset", Lean.toJson ds.pageOffset),
    ("docUtf8Offset", Lean.toJson ds.docOffset),
    ("utf8Len", Lean.toJson ds.len),
    ("text", .str (bytesToStr ds.expectedBytes))
  ]

def docRunToJson (bornOnly : Bool) (pages : List PageSpec) : Lean.Json :=
  let (docMd, docSpans) := assembleDocument bornOnly pages
  Lean.Json.mkObj [
    ("bornDigitalOnly", Lean.toJson bornOnly),
    ("docMarkdown", .str (bytesToStr docMd)),
    ("docByteLen", Lean.toJson docMd.length),
    ("spans", Lean.Json.arr (docSpans.map emittedSpanToJson).toArray)
  ]

def main : IO Unit := do
  let cellJson := cellCases.map fun (id, raw) =>
    let escaped := escapeCellString raw
    let buggy := String.mk (buggyV011EscapeChars raw.data)
    Lean.Json.mkObj [
      ("id", .str id),
      ("raw", .str raw),
      ("escaped", .str escaped),
      ("allPipesEscaped", Lean.toJson (allPipesEscaped escaped.data)),
      ("buggyV011", .str buggy),
      ("buggyAllPipesEscaped", Lean.toJson (allPipesEscaped buggy.data))
    ]
  let pageJson := sampleMultiPageDoc.map fun p =>
    Lean.Json.mkObj [
      ("page", Lean.toJson p.pageIdx),
      ("triage", .str p.triage.name),
      ("excludedWhenBornDigitalOnly", Lean.toJson (isExcludedByBornDigitalOnly p.triage)),
      ("markdown", .str (bytesToStr p.md))
    ]
  let root := Lean.Json.mkObj [
    ("tableCellEscaping", Lean.Json.arr cellJson.toArray),
    ("multiPagePages", Lean.Json.arr pageJson.toArray),
    ("assembledAllPages", docRunToJson false sampleMultiPageDoc),
    ("assembledBornDigitalOnly", docRunToJson true sampleMultiPageDoc)
  ]
  IO.println root.compress
