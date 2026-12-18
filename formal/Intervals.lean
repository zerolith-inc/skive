import Lean

/-!
# Overlapping/Nested CMap `bfrange` & CID `/W` Interval Lookup and `codespacerange` Slicing

Formal specification and machine-checked proofs for:
1. Arbitrary-depth overlapping/nested interval lookup (`[lo, hi] -> value`, last-wins override):
   - Equivalence of sorted prefix max-priority lookup (`fastLookup`) with canonical last-wins
     specification (`specLookup`) for ALL interval lists regardless of nesting depth.
   - Universal counterexample theorem proving that ANY fixed backward window `K` (`back < K`,
     such as `v0.1.1`'s `K = 8`) fails at nesting depth `K + 1`.
2. 64-bit wide span length `(hi : Nat) - lo + 1` freedom from 32-bit wrap-around on `[0, 0xFFFFFFFF]`.
3. Unicode `<FFFE>` / `<FFFF>` noncharacter rejection and variable-length (`1..4` byte)
   `codespacerange` byte-stream partitioning.
-/

structure RawInterval where
  lo : Nat
  hi : Nat
  base : Nat
  /-- `true` for affine CMap `bfrange`/`cidrange` (`base + (q - lo)`),
      `false` for constant CID `/W` range (`base`). -/
  affine : Bool
  deriving DecidableEq, Repr

def RawInterval.contains (iv : RawInterval) (q : Nat) : Bool :=
  decide (iv.lo ≤ q ∧ q ≤ iv.hi)

def RawInterval.eval (iv : RawInterval) (q : Nat) : Nat :=
  if iv.affine then iv.base + (q - iv.lo) else iv.base

/-- Canonical last-wins interval lookup in declaration order. -/
def findLastCovering : List RawInterval → Nat → Option RawInterval
  | [], _ => none
  | iv :: rest, q =>
    match findLastCovering rest q with
    | some later => some later
    | none => if iv.contains q then some iv else none

def specLookup (ivs : List RawInterval) (q : Nat) : Option Nat :=
  (findLastCovering ivs q).map (·.eval q)

structure IndexedInterval where
  seq : Nat
  raw : RawInterval
  deriving DecidableEq, Repr

def indexFrom : Nat → List RawInterval → List IndexedInterval
  | _, [] => []
  | idx, iv :: rest => ⟨idx, iv⟩ :: indexFrom (idx + 1) rest

def indexIntervals (ivs : List RawInterval) : List IndexedInterval :=
  indexFrom 0 ivs

def insertByLo (x : IndexedInterval) : List IndexedInterval → List IndexedInterval
  | [] => [x]
  | y :: ys =>
    if x.raw.lo < y.raw.lo ∨ (x.raw.lo = y.raw.lo ∧ x.seq ≤ y.seq) then
      x :: y :: ys
    else
      y :: insertByLo x ys

def sortByLo : List IndexedInterval → List IndexedInterval
  | [] => []
  | x :: xs => insertByLo x (sortByLo xs)

/-- Prefix of entries with `e.raw.lo ≤ q` (corresponding to `0 .. upperBound(lo, q)`). -/
def takeWhileLeLo (q : Nat) : List IndexedInterval → List IndexedInterval
  | [] => []
  | e :: es => if e.raw.lo ≤ q then e :: takeWhileLeLo q es else []

/-- Select the covering interval with highest declaration sequence number `seq`. -/
def bestCovering (q : Nat) : List IndexedInterval → Option IndexedInterval
  | [] => none
  | e :: es =>
    let tailBest := bestCovering q es
    if e.raw.contains q then
      match tailBest with
      | none => some e
      | some b => if b.seq < e.seq then some e else some b
    else
      tailBest

/-- Fast lookup over `lo`-sorted intervals without arbitrary lookback truncation. -/
def fastLookup (sorted : List IndexedInterval) (q : Nat) : Option Nat :=
  (bestCovering q (takeWhileLeLo q sorted)).map (·.raw.eval q)

/-- Fixed-window `back < K` lookup (models `v0.1.1`'s `K = 8` backward scan from `upperBound`). -/
def windowedLookup (K : Nat) (sorted : List IndexedInterval) (q : Nat) : Option Nat :=
  let candidates := (takeWhileLeLo q sorted).reverse.take K
  (bestCovering q candidates).map (·.raw.eval q)

/-! ## Proof of `fastLookup = specLookup` for Arbitrary Interval Lists & Depths -/

def AllGeLo (bound : Nat) : List IndexedInterval → Prop
  | [] => True
  | e :: es => bound ≤ e.raw.lo ∧ AllGeLo bound es

def SortedLo : List IndexedInterval → Prop
  | [] => True
  | e :: es => AllGeLo e.raw.lo es ∧ SortedLo es

theorem allGeLo_mono {a b : Nat} (hab : a ≤ b) :
    ∀ xs : List IndexedInterval, AllGeLo b xs → AllGeLo a xs
  | [], _ => trivial
  | _ :: es, ⟨h1, h2⟩ => ⟨Nat.le_trans hab h1, allGeLo_mono hab es h2⟩

theorem allGeLo_insert (bound : Nat) (x : IndexedInterval) (hx : bound ≤ x.raw.lo) :
    ∀ xs : List IndexedInterval, AllGeLo bound xs → AllGeLo bound (insertByLo x xs)
  | [], _ => ⟨hx, trivial⟩
  | y :: ys, ⟨hy, hys⟩ => by
    unfold insertByLo
    split
    · exact ⟨hx, hy, hys⟩
    · exact ⟨hy, allGeLo_insert bound x hx ys hys⟩

theorem insertByLo_sorted (x : IndexedInterval) :
    ∀ xs : List IndexedInterval, SortedLo xs → SortedLo (insertByLo x xs)
  | [], _ => ⟨trivial, trivial⟩
  | y :: ys, ⟨hall, hsort⟩ => by
    unfold insertByLo
    by_cases hcmp : x.raw.lo < y.raw.lo ∨ (x.raw.lo = y.raw.lo ∧ x.seq ≤ y.seq)
    · simp only [hcmp, ↓reduceIte]
      have hxy : x.raw.lo ≤ y.raw.lo := by omega
      exact ⟨⟨hxy, allGeLo_mono hxy ys hall⟩, hall, hsort⟩
    · simp only [hcmp, ↓reduceIte]
      have hyx : y.raw.lo ≤ x.raw.lo := by omega
      exact ⟨allGeLo_insert y.raw.lo x hyx ys hall, insertByLo_sorted x ys hsort⟩

theorem sortByLo_sorted : ∀ xs : List IndexedInterval, SortedLo (sortByLo xs)
  | [] => trivial
  | x :: xs => insertByLo_sorted x (sortByLo xs) (sortByLo_sorted xs)

theorem bestCovering_none_of_gt_lo (q : Nat) :
    ∀ xs : List IndexedInterval, AllGeLo (q + 1) xs → bestCovering q xs = none
  | [], _ => rfl
  | e :: es, ⟨he, hes⟩ => by
    unfold bestCovering
    have hnc : e.raw.contains q = false := by
      unfold RawInterval.contains
      simp only [decide_eq_false_iff_not]
      omega
    rw [hnc]
    simp [bestCovering_none_of_gt_lo q es hes]

theorem bestCovering_takeWhileLeLo (q : Nat) :
    ∀ xs : List IndexedInterval, SortedLo xs →
      bestCovering q (takeWhileLeLo q xs) = bestCovering q xs
  | [], _ => rfl
  | e :: es, ⟨hall, hsort⟩ => by
    unfold takeWhileLeLo
    by_cases hle : e.raw.lo ≤ q
    · simp only [hle, ↓reduceIte, bestCovering]
      rw [bestCovering_takeWhileLeLo q es hsort]
    · simp only [hle, ↓reduceIte]
      have hgt : q + 1 ≤ e.raw.lo := by omega
      have hall_gt : AllGeLo (q + 1) (e :: es) := ⟨hgt, allGeLo_mono hgt es hall⟩
      rw [bestCovering_none_of_gt_lo q (e :: es) hall_gt]
      rfl

def AllSeqNe (s : Nat) : List IndexedInterval → Prop
  | [] => True
  | e :: es => e.seq ≠ s ∧ AllSeqNe s es

def UniqueSeq : List IndexedInterval → Prop
  | [] => True
  | e :: es => AllSeqNe e.seq es ∧ UniqueSeq es

theorem allSeqNe_insert (s : Nat) (x : IndexedInterval) (hx : x.seq ≠ s) :
    ∀ xs : List IndexedInterval, AllSeqNe s xs → AllSeqNe s (insertByLo x xs)
  | [], _ => ⟨hx, trivial⟩
  | y :: ys, ⟨hy, hys⟩ => by
    unfold insertByLo
    split
    · exact ⟨hx, hy, hys⟩
    · exact ⟨hy, allSeqNe_insert s x hx ys hys⟩

theorem bestCovering_swap_head (q : Nat) (x y : IndexedInterval) (ys : List IndexedInterval)
    (hne : x.seq ≠ y.seq) :
    bestCovering q (x :: y :: ys) = bestCovering q (y :: x :: ys) := by
  simp only [bestCovering]
  cases hxc : x.raw.contains q <;> cases hyc : y.raw.contains q
  · simp
  · simp
  · simp
  · simp only [↓reduceIte]
    cases bestCovering q ys with
    | none =>
      by_cases hlt : y.seq < x.seq
      · have hnot : ¬(x.seq < y.seq) := by omega
        simp [hlt, hnot]
      · have hyx : x.seq < y.seq := by omega
        simp [hlt, hyx]
    | some b =>
      by_cases hby : b.seq < y.seq
      · by_cases hbx : b.seq < x.seq
        · by_cases hyx : y.seq < x.seq
          · have hnot : ¬(x.seq < y.seq) := by omega
            simp [hby, hbx, hyx, hnot]
          · have hxy : x.seq < y.seq := by omega
            simp [hby, hbx, hyx, hxy]
        · have hxy : x.seq < y.seq := by omega
          have hnot : ¬(y.seq < x.seq) := by omega
          simp [hby, hbx, hxy, hnot]
      · by_cases hbx : b.seq < x.seq
        · have hyx : y.seq < x.seq := by omega
          have hnot : ¬(x.seq < y.seq) := by omega
          simp [hby, hbx, hyx, hnot]
        · simp [hby, hbx]

theorem bestCovering_insertByLo (q : Nat) (x : IndexedInterval) :
    ∀ xs : List IndexedInterval, AllSeqNe x.seq xs →
      bestCovering q (insertByLo x xs) = bestCovering q (x :: xs)
  | [], _ => rfl
  | y :: ys, ⟨hy, hys⟩ => by
    unfold insertByLo
    split
    · rfl
    · have ih := bestCovering_insertByLo q x ys hys
      have hswap := bestCovering_swap_head q y x ys hy
      simp only [bestCovering] at ih hswap ⊢
      rw [ih]
      exact hswap

theorem allSeqGe_indexFrom (s bound : Nat) (hs : s < bound) :
    ∀ ivs : List RawInterval, AllSeqNe s (indexFrom bound ivs)
  | [] => trivial
  | _ :: rest => ⟨by dsimp; omega, allSeqGe_indexFrom s (bound + 1) (by omega) rest⟩

theorem allSeqNe_sortByLo (s : Nat) :
    ∀ xs : List IndexedInterval, AllSeqNe s xs → AllSeqNe s (sortByLo xs)
  | [], _ => trivial
  | x :: xs, ⟨hx, hxs⟩ => allSeqNe_insert s x hx (sortByLo xs) (allSeqNe_sortByLo s xs hxs)

theorem uniqueSeq_indexFrom : ∀ (ivs : List RawInterval) (idx : Nat), UniqueSeq (indexFrom idx ivs)
  | [], _ => trivial
  | _ :: rest, idx => ⟨allSeqGe_indexFrom idx (idx + 1) (by omega) rest, uniqueSeq_indexFrom rest (idx + 1)⟩

theorem bestCovering_sortByLo (q : Nat) :
    ∀ xs : List IndexedInterval, UniqueSeq xs →
      bestCovering q (sortByLo xs) = bestCovering q xs
  | [], _ => rfl
  | x :: xs, ⟨hneq, huniq⟩ => by
    unfold sortByLo
    rw [bestCovering_insertByLo q x (sortByLo xs) (allSeqNe_sortByLo x.seq xs hneq)]
    simp only [bestCovering]
    rw [bestCovering_sortByLo q xs huniq]

theorem bestCovering_seq_ge (q : Nat) :
    ∀ (ivs : List RawInterval) (idx : Nat) (b : IndexedInterval),
      bestCovering q (indexFrom idx ivs) = some b → idx ≤ b.seq
  | [], _, _, h => by simp [indexFrom, bestCovering] at h
  | iv :: rest, idx, b, h => by
    simp only [indexFrom, bestCovering] at h
    by_cases hc : iv.contains q
    · simp only [hc, ↓reduceIte] at h
      cases htail : bestCovering q (indexFrom (idx + 1) rest) with
      | none =>
        simp [htail] at h
        subst h
        exact Nat.le_refl idx
      | some tb =>
        have htb := bestCovering_seq_ge q rest (idx + 1) tb htail
        have hnot : ¬(tb.seq < idx) := by omega
        simp [htail, hnot] at h
        subst h
        omega
    · simp only [hc, Bool.false_eq_true, ↓reduceIte] at h
      have htb := bestCovering_seq_ge q rest (idx + 1) b h
      omega

theorem bestCovering_indexFrom_eq_findLast (q : Nat) :
    ∀ (ivs : List RawInterval) (idx : Nat),
      (bestCovering q (indexFrom idx ivs)).map (·.raw) = findLastCovering ivs q
  | [], _ => rfl
  | iv :: rest, idx => by
    simp only [indexFrom, bestCovering, findLastCovering]
    have ih := bestCovering_indexFrom_eq_findLast q rest (idx + 1)
    cases htail : bestCovering q (indexFrom (idx + 1) rest) with
    | none =>
      rw [htail] at ih
      dsimp at ih
      rw [← ih]
      cases iv.contains q <;> rfl
    | some tb =>
      rw [htail] at ih
      dsimp at ih
      rw [← ih]
      have hge := bestCovering_seq_ge q rest (idx + 1) tb htail
      have hnot : ¬(tb.seq < idx) := by omega
      cases iv.contains q <;> simp [hnot]

/-- Main Equivalence Theorem: `fastLookup` on `lo`-sorted intervals equals `specLookup`
    for ALL interval lists and ALL nesting depths. -/
theorem fastLookup_eq_specLookup (ivs : List RawInterval) (q : Nat) :
    fastLookup (sortByLo (indexIntervals ivs)) q = specLookup ivs q := by
  unfold fastLookup specLookup indexIntervals
  rw [bestCovering_takeWhileLeLo q _ (sortByLo_sorted _)]
  rw [bestCovering_sortByLo q _ (uniqueSeq_indexFrom ivs 0)]
  have hmap := bestCovering_indexFrom_eq_findLast q ivs 0
  cases hbest : bestCovering q (indexFrom 0 ivs) with
  | none =>
    rw [hbest] at hmap
    dsimp at hmap
    rw [← hmap]
    rfl
  | some b =>
    rw [hbest] at hmap
    dsimp at hmap
    rw [← hmap]
    rfl

/-! ## Universal Counterexample Theorem: Any Fixed Lookback Window `K` Fails at Depth `K + 1` -/

/-- Generate `count` disjoint singleton override intervals `[start, start]`, `[start + 2, start + 2]`, ... -/
def mkNestedOverrides : Nat → Nat → List RawInterval
  | _, 0 => []
  | start, c + 1 => ⟨start, start, 1000 + c, false⟩ :: mkNestedOverrides (start + 2) c

/-- An outer interval `[0, 2 * K + 4]` enclosing `K + 1` nested singleton overrides at `1, 3, ..., 2 * K + 1`. -/
def depthCounterexample (K : Nat) : List RawInterval :=
  ⟨0, 2 * K + 4, 42, false⟩ :: mkNestedOverrides 1 (K + 1)

theorem mkNestedOverrides_miss_above (q : Nat) :
    ∀ (start count : Nat), start + 2 * count ≤ q + 1 →
      findLastCovering (mkNestedOverrides start count) q = none
  | _, 0, _ => rfl
  | start, c + 1, hbound => by
    unfold mkNestedOverrides findLastCovering
    rw [mkNestedOverrides_miss_above q (start + 2) c (by omega)]
    have hnc : (RawInterval.mk start start (1000 + c) false).contains q = false := by
      unfold RawInterval.contains
      simp only [decide_eq_false_iff_not]
      omega
    simp [hnc]

theorem specLookup_depthCounterexample (K : Nat) :
    specLookup (depthCounterexample K) (2 * K + 3) = some 42 := by
  unfold specLookup depthCounterexample findLastCovering
  rw [mkNestedOverrides_miss_above (2 * K + 3) 1 (K + 1) (by omega)]
  have hc : (RawInterval.mk 0 (2 * K + 4) 42 false).contains (2 * K + 3) = true := by
    unfold RawInterval.contains
    simp only [decide_eq_true_eq]
    omega
  simp [hc, RawInterval.eval]

theorem insertByLo_already_head (x : IndexedInterval) :
    ∀ xs : List IndexedInterval, AllGeLo (x.raw.lo + 1) xs → insertByLo x xs = x :: xs
  | [], _ => rfl
  | y :: ys, ⟨hy, _⟩ => by
    unfold insertByLo
    have hlt : x.raw.lo < y.raw.lo := by omega
    simp [hlt]

theorem allGeLo_indexFrom_overrides :
    ∀ (count start idx : Nat), AllGeLo start (indexFrom idx (mkNestedOverrides start count))
  | 0, _, _ => trivial
  | c + 1, start, idx => by
    simp only [mkNestedOverrides, indexFrom, AllGeLo]
    exact ⟨Nat.le_refl start, allGeLo_mono (by omega) _ (allGeLo_indexFrom_overrides c (start + 2) (idx + 1))⟩

theorem sortByLo_indexFrom_overrides :
    ∀ (count start idx : Nat),
      sortByLo (indexFrom idx (mkNestedOverrides start count)) =
        indexFrom idx (mkNestedOverrides start count)
  | 0, _, _ => rfl
  | c + 1, start, idx => by
    simp only [mkNestedOverrides, indexFrom, sortByLo]
    rw [sortByLo_indexFrom_overrides c (start + 2) (idx + 1)]
    apply insertByLo_already_head
    apply allGeLo_mono (b := start + 2)
    · dsimp; omega
    · exact allGeLo_indexFrom_overrides c (start + 2) (idx + 1)

theorem takeWhileLeLo_overrides (q : Nat) :
    ∀ (count start idx : Nat), start + 2 * count ≤ q + 2 →
      takeWhileLeLo q (indexFrom idx (mkNestedOverrides start count)) =
        indexFrom idx (mkNestedOverrides start count)
  | 0, _, _, _ => rfl
  | c + 1, start, idx, hb => by
    simp only [mkNestedOverrides, indexFrom, takeWhileLeLo]
    have hle : start ≤ q := by omega
    simp only [hle, ↓reduceIte]
    rw [takeWhileLeLo_overrides q c (start + 2) (idx + 1) (by omega)]

theorem indexFrom_overrides_length :
    ∀ (count start idx : Nat), (indexFrom idx (mkNestedOverrides start count)).length = count
  | 0, _, _ => rfl
  | c + 1, start, idx => by
    simp [mkNestedOverrides, indexFrom, indexFrom_overrides_length c (start + 2) (idx + 1)]

theorem bestCovering_all_noncovering (q : Nat) :
    ∀ xs : List IndexedInterval, (∀ e ∈ xs, e.raw.contains q = false) → bestCovering q xs = none
  | [], _ => rfl
  | e :: es, hall => by
    unfold bestCovering
    have he : e.raw.contains q = false := hall e List.mem_cons_self
    have hes : ∀ x ∈ es, x.raw.contains q = false := fun x hx => hall x (List.mem_cons_of_mem e hx)
    simp [he, bestCovering_all_noncovering q es hes]

theorem overrides_noncovering (q : Nat) :
    ∀ (count start idx : Nat), start + 2 * count ≤ q + 1 →
      ∀ e ∈ indexFrom idx (mkNestedOverrides start count), e.raw.contains q = false
  | 0, _, _, _, _, hmem => by simp [mkNestedOverrides, indexFrom] at hmem
  | c + 1, start, idx, hb, e, hmem => by
    simp only [mkNestedOverrides, indexFrom, List.mem_cons] at hmem
    rcases hmem with rfl | htail
    · unfold RawInterval.contains
      simp only [decide_eq_false_iff_not]
      omega
    · exact overrides_noncovering q c (start + 2) (idx + 1) (by omega) e htail

theorem take_append_of_le_length {α : Type} :
    ∀ (n : Nat) (xs ys : List α), n ≤ xs.length → (xs ++ ys).take n = xs.take n
  | 0, _, _, _ => rfl
  | _ + 1, [], _, h => by simp at h
  | k + 1, x :: xs, ys, h => by
    simp only [List.cons_append, List.take_succ_cons]
    rw [take_append_of_le_length k xs ys (by simp at h; omega)]

/-- Universal Window Failure Theorem: For EVERY fixed lookback limit `K` (`back < K`),
    `windowedLookup K` fails on `depthCounterexample K` at `q = 2 * K + 3` (`none ≠ some 42`),
    whereas `fastLookup` succeeds and matches `specLookup`! -/
theorem fixed_window_fails_at_depth_succ (K : Nat) :
    let ivs := depthCounterexample K
    let sorted := sortByLo (indexIntervals ivs)
    let q := 2 * K + 3
    windowedLookup K sorted q = none ∧
    fastLookup sorted q = some 42 ∧
    windowedLookup K sorted q ≠ specLookup ivs q := by
  dsimp only
  have hspec : specLookup (depthCounterexample K) (2 * K + 3) = some 42 :=
    specLookup_depthCounterexample K
  have hfast : fastLookup (sortByLo (indexIntervals (depthCounterexample K))) (2 * K + 3) = some 42 := by
    rw [fastLookup_eq_specLookup, hspec]
  have hsort :
      sortByLo (indexIntervals (depthCounterexample K)) =
        ⟨0, ⟨0, 2 * K + 4, 42, false⟩⟩ :: indexFrom 1 (mkNestedOverrides 1 (K + 1)) := by
    unfold depthCounterexample indexIntervals indexFrom sortByLo
    rw [sortByLo_indexFrom_overrides (K + 1) 1 1]
    apply insertByLo_already_head
    exact allGeLo_indexFrom_overrides (K + 1) 1 1
  have htw :
      takeWhileLeLo (2 * K + 3) (sortByLo (indexIntervals (depthCounterexample K))) =
        ⟨0, ⟨0, 2 * K + 4, 42, false⟩⟩ :: indexFrom 1 (mkNestedOverrides 1 (K + 1)) := by
    rw [hsort]
    unfold takeWhileLeLo
    have h0 : (0 : Nat) ≤ 2 * K + 3 := by omega
    simp only [h0, ↓reduceIte]
    rw [takeWhileLeLo_overrides (2 * K + 3) (K + 1) 1 1 (by omega)]
  have hwin :
      windowedLookup K (sortByLo (indexIntervals (depthCounterexample K))) (2 * K + 3) = none := by
    unfold windowedLookup
    rw [htw, List.reverse_cons]
    let revSubs := (indexFrom 1 (mkNestedOverrides 1 (K + 1))).reverse
    have hlen : K ≤ revSubs.length := by
      simp [revSubs, List.length_reverse, indexFrom_overrides_length]
    rw [take_append_of_le_length K revSubs [⟨0, ⟨0, 2 * K + 4, 42, false⟩⟩] hlen]
    have hnone : bestCovering (2 * K + 3) (revSubs.take K) = none := by
      apply bestCovering_all_noncovering
      intro e he
      have hmem_rev : e ∈ revSubs := List.mem_of_mem_take he
      have hmem_orig : e ∈ indexFrom 1 (mkNestedOverrides 1 (K + 1)) := by
        simpa [revSubs] using hmem_rev
      exact overrides_noncovering (2 * K + 3) (K + 1) 1 1 (by omega) e hmem_orig
    simp [hnone]
  exact ⟨hwin, hfast, by rw [hwin, hspec]; simp⟩

/-! ## 64-Bit Wide Span Length & Noncharacter / `codespacerange` Proofs -/

def wideSpanLen (lo hi : Nat) : Nat :=
  if lo ≤ hi then hi - lo + 1 else 0

theorem wideSpanLen_no_overflow (lo hi : Nat) (hlo : lo ≤ hi) (hhi : hi ≤ 0xFFFFFFFF) :
    1 ≤ wideSpanLen lo hi ∧
    wideSpanLen lo hi ≤ 0x100000000 ∧
    wideSpanLen lo hi < 2 ^ 64 := by
  unfold wideSpanLen
  simp only [hlo, ↓reduceIte]
  omega

/-- `[0, 0xFFFFFFFF]` wraps 32-bit `UInt32` (`hi - lo + 1 = 0`), whereas wide `Nat`/`UInt64`
    arithmetic yields exact `0x100000000` (`4294967296`). -/
theorem u32_span_wraps_while_wide_succeeds :
    wideSpanLen 0 0xFFFFFFFF = 0x100000000 ∧
    ((0xFFFFFFFF : UInt32) - (0 : UInt32) + (1 : UInt32)) = 0 := by
  decide

/-- Valid Unicode CMap destination scalar: excludes surrogates (`D800..DFFF`), out-of-range
    values (`> 10FFFF`), and `<FFFE>` / `<FFFF>` CMap sentinel noncharacters. -/
def isValidCMapScalar (cp : Nat) : Bool :=
  decide (cp ≤ 0x10FFFF ∧ ¬(0xD800 ≤ cp ∧ cp ≤ 0xDFFF) ∧ cp ≠ 0xFFFE ∧ cp ≠ 0xFFFF)

theorem noncharacters_rejected :
    isValidCMapScalar 0xFFFE = false ∧
    isValidCMapScalar 0xFFFF = false ∧
    isValidCMapScalar 0xD800 = false ∧
    isValidCMapScalar 0xFFFD = true ∧
    isValidCMapScalar 0x10FFFF = true := by
  decide

/-- Variable-length (1..4 byte) `codespacerange` entry. -/
structure CodeSpaceRange where
  byteLen : Nat
  low : List Nat
  high : List Nat
  deriving DecidableEq, Repr

def bytesInRange : List Nat → List Nat → List Nat → Bool
  | [], [], _ => true
  | l :: ls, h :: hs, b :: bs => decide (l ≤ b ∧ b ≤ h) && bytesInRange ls hs bs
  | _, _, _ => false

def CodeSpaceRange.matches (cs : CodeSpaceRange) (bytes : List Nat) : Bool :=
  decide (1 ≤ cs.byteLen ∧ cs.byteLen ≤ 4 ∧ cs.byteLen ≤ bytes.length ∧
          cs.low.length = cs.byteLen ∧ cs.high.length = cs.byteLen) &&
  bytesInRange cs.low cs.high (bytes.take cs.byteLen)

def matchFirstCodeSpace : List CodeSpaceRange → List Nat → Option Nat
  | [], _ => none
  | cs :: rest, bytes =>
    if cs.matches bytes then some cs.byteLen else matchFirstCodeSpace rest bytes

theorem matchFirstCodeSpace_bounds :
    ∀ (ranges : List CodeSpaceRange) (bytes : List Nat) (n : Nat),
      matchFirstCodeSpace ranges bytes = some n → 1 ≤ n ∧ n ≤ 4 ∧ n ≤ bytes.length
  | [], _, _, h => by simp [matchFirstCodeSpace] at h
  | cs :: rest, bytes, n, h => by
    unfold matchFirstCodeSpace at h
    by_cases hm : cs.matches bytes
    · simp only [hm, ↓reduceIte, Option.some.injEq] at h
      subst h
      unfold CodeSpaceRange.matches at hm
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hm
      exact ⟨hm.1.1, hm.1.2.1, hm.1.2.2.1⟩
    · simp only [hm, Bool.false_eq_true, ↓reduceIte] at h
      exact matchFirstCodeSpace_bounds rest bytes n h

def nextCodeLen (ranges : List CodeSpaceRange) (bytes : List Nat) : Nat :=
  match matchFirstCodeSpace ranges bytes with
  | some n => n
  | none => if bytes.isEmpty then 0 else 1

theorem nextCodeLen_pos_and_le (ranges : List CodeSpaceRange) (b : Nat) (bs : List Nat) :
    1 ≤ nextCodeLen ranges (b :: bs) ∧
    nextCodeLen ranges (b :: bs) ≤ 4 ∧
    nextCodeLen ranges (b :: bs) ≤ (b :: bs).length := by
  unfold nextCodeLen
  cases hm : matchFirstCodeSpace ranges (b :: bs) with
  | some n => exact matchFirstCodeSpace_bounds ranges (b :: bs) n hm
  | none => simp

def decodeBigEndian : List Nat → Nat
  | [] => 0
  | b :: bs => List.foldl (fun acc x => acc * 256 + x) b bs

def sliceCodeStream (ranges : List CodeSpaceRange) : List Nat → List (Nat × Nat)
  | [] => []
  | b :: bs =>
    let n := nextCodeLen ranges (b :: bs)
    have _hpos := (nextCodeLen_pos_and_le ranges b bs).1
    let chunk := (b :: bs).take n
    let rest := (b :: bs).drop n
    have _hlt : rest.length < (b :: bs).length := by
      simp [rest, List.length_drop]
      omega
    (n, decodeBigEndian chunk) :: sliceCodeStream ranges rest
termination_by bytes => bytes.length

/-! ## Deterministic JSON Test-Vector Emitter -/

def optNatJson : Option Nat → Lean.Json
  | none => .null
  | some n => Lean.toJson n

def intervalToJson (iv : RawInterval) : Lean.Json :=
  Lean.Json.mkObj [
    ("lo", Lean.toJson iv.lo),
    ("hi", Lean.toJson iv.hi),
    ("base", Lean.toJson iv.base),
    ("affine", Lean.toJson iv.affine)
  ]

/-- 1 outer `[0x0001, 0x00FF]` affine `bfrange` (`base = 0x0100`)
    plus 15 nested override sub-ranges inside `[0x0001, 0x00FF]` (exceeding `v0.1.1`'s `back < 8`). -/
def nested15BfRanges : List RawInterval :=
  let outer : RawInterval := ⟨0x0001, 0x00FF, 0x0100, true⟩
  let overrides : List RawInterval :=
    (List.range 15).map fun i =>
      let code := 0x0010 + i * 8
      ⟨code, code + 1, 0x0041 + i * 2, true⟩
  outer :: overrides

def nested15Queries : List Nat :=
  [ 0x0001, 0x000F, 0x0010, 0x0011, 0x0012,
    0x0048, 0x0050, 0x0080, 0x0081, 0x0082,
    0x0090, 0x00C0, 0x00C1, 0x00C2, 0x00E0, 0x00FE, 0x00FF ]

def mixedCodespaces : List CodeSpaceRange := [
  ⟨1, [0x00], [0x7F]⟩,
  ⟨2, [0x81, 0x40], [0x9F, 0xFC]⟩,
  ⟨3, [0xA0, 0x00, 0x00], [0xAF, 0xFF, 0xFF]⟩,
  ⟨4, [0xF0, 0x00, 0x00, 0x00], [0xF7, 0xFF, 0xFF, 0xFF]⟩
]

def sampleStreamBytes : List Nat :=
  [0x41, 0x81, 0x40, 0xA2, 0x10, 0x20, 0xF1, 0x02, 0x03, 0x04, 0x7A]

def main : IO Unit := do
  let sorted15 := sortByLo (indexIntervals nested15BfRanges)
  let queryResults := nested15Queries.map fun q =>
    let expected := fastLookup sorted15 q
    let buggyK8 := windowedLookup 8 sorted15 q
    Lean.Json.mkObj [
      ("code", Lean.toJson q),
      ("expectedCp", optNatJson expected),
      ("buggyWindow8Cp", optNatJson buggyK8),
      ("exposesWindow8Bug", Lean.toJson (expected != buggyK8))
    ]
  let noncharCases := ([0x0041, 0x007E, 0xD800, 0xDFFF, 0xFFFD, 0xFFFE, 0xFFFF, 0x10FFFF, 0x110000] : List Nat).map fun cp =>
    Lean.Json.mkObj [
      ("cp", Lean.toJson cp),
      ("valid", Lean.toJson (isValidCMapScalar cp))
    ]
  let sliced := (sliceCodeStream mixedCodespaces sampleStreamBytes).map fun (len, code) =>
    Lean.Json.mkObj [
      ("byteLen", Lean.toJson len),
      ("code", Lean.toJson code)
    ]
  let root := Lean.Json.mkObj [
    ("nested15BfRange", Lean.Json.mkObj [
      ("intervals", Lean.Json.arr (nested15BfRanges.map intervalToJson).toArray),
      ("queries", Lean.Json.arr queryResults.toArray)
    ]),
    ("noncharacterChecks", Lean.Json.arr noncharCases.toArray),
    ("codespaceStreamTest", Lean.Json.mkObj [
      ("inputBytes", Lean.Json.arr (sampleStreamBytes.map Lean.toJson).toArray),
      ("expectedTokens", Lean.Json.arr sliced.toArray)
    ]),
    ("wideSpanMaxU32", Lean.toJson (wideSpanLen 0 0xFFFFFFFF))
  ]
  IO.println root.compress
