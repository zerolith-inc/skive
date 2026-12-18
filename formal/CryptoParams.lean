import Lean

/-!
# ISO 32000-1/2 §7.6.1 Table 20 Standard Security Handler Key-Length & Revision Validation

Formal specification and machine-checked proofs for PDF `/Encrypt` parameter resolution:
- `V` in `1..5`, `R` in `2..6`
- Optional top-level `/Length` (in bits; ISO 32000-1 Table 20 applies `/Length` only to `V = 2, 3`,
  with `V = 1` fixed at `40` bits and `V = 5` fixed at `256` bits)
- Optional `/CF /StdCF /Length` (Table 25 bytes `5..16` / `32`, or tolerant bit multiples `40..128` / `256`)
-/

structure CryptoInput where
  v : Nat
  r : Nat
  topLength : Option Nat
  cfLength : Option Nat
  deriving DecidableEq, Repr

/-- Valid explicit bit-length for 40..128-bit RC4/AES-128 security handlers (ISO 32000-1 Table 20). -/
def isValidBits40To128 (bits : Nat) : Bool :=
  decide (40 ≤ bits ∧ bits ≤ 128 ∧ bits % 8 = 0)

/-- Normalize `/CF /StdCF /Length` for `V = 4` (ISO 32000-1 Table 25 specifies byte length 5..16,
    while some legacy writers emit bit length 40..128 directly). -/
def resolveV4CfBits (cfLen : Nat) : Option Nat :=
  if 5 ≤ cfLen ∧ cfLen ≤ 16 then
    some (cfLen * 8)
  else if isValidBits40To128 cfLen then
    some cfLen
  else
    none

/-- Normalize `/CF /StdCF /Length` for `V = 5` (AES-256: 32 bytes or 256 bits, or omitted). -/
def validV5CfLength (cfLen : Option Nat) : Bool :=
  match cfLen with
  | none => true
  | some n => decide (n = 32 ∨ n = 256)

/-- Resolve the canonical file-encryption key length in bits per ISO 32000-1/2 §7.6.1 Table 20. -/
def resolveKeyBits (inp : CryptoInput) : Option Nat :=
  if inp.v = 1 then
    if 2 ≤ inp.r ∧ inp.r ≤ 4 then
      some 40
    else
      none
  else if inp.v = 2 ∨ inp.v = 3 then
    if 2 ≤ inp.r ∧ inp.r ≤ 4 then
      match inp.topLength with
      | none => some 40
      | some bits => if isValidBits40To128 bits then some bits else none
    else
      none
  else if inp.v = 4 then
    if inp.r = 4 then
      match inp.cfLength with
      | some cf => resolveV4CfBits cf
      | none =>
        match inp.topLength with
        | none => some 128
        | some bits => if isValidBits40To128 bits then some bits else none
    else
      none
  else if inp.v = 5 then
    if (inp.r = 5 ∨ inp.r = 6) ∧ validV5CfLength inp.cfLength then
      some 256
    else
      none
  else
    none

/-- Theorem 1a: `V = 1` unconditionally yields `40` bits for both `R = 2` and `R = 3`
    regardless of top-level `/Length` or `/CF` length. -/
theorem v1_yields_40 (r : Nat) (topLen cfLen : Option Nat) (hr : 2 ≤ r ∧ r ≤ 4) :
    resolveKeyBits ⟨1, r, topLen, cfLen⟩ = some 40 := by
  unfold resolveKeyBits
  simp [hr]

/-- Theorem 1b: Every accepted `V = 1` configuration yields `40` bits. -/
theorem v1_always_40 (r : Nat) (topLen cfLen : Option Nat) (bits : Nat)
    (h : resolveKeyBits ⟨1, r, topLen, cfLen⟩ = some bits) :
    bits = 40 := by
  unfold resolveKeyBits at h
  simp only [↓reduceIte] at h
  split at h
  · simp at h; omega
  · contradiction

/-- Theorem 2a: `V = 2` or `3` with omitted `/Length` (`none`) yields the Table 20 default `40` bits. -/
theorem v2_v3_default_40 (v r : Nat) (cfLen : Option Nat)
    (hv : v = 2 ∨ v = 3) (hr : 2 ≤ r ∧ r ≤ 4) :
    resolveKeyBits ⟨v, r, none, cfLen⟩ = some 40 := by
  unfold resolveKeyBits
  rcases hv with rfl | rfl <;> simp [hr]

/-- Theorem 2b: `V = 2` or `3` with any explicit valid multiple of 8 in `40..128` yields that bit length. -/
theorem v2_v3_explicit_valid (v r bits : Nat) (cfLen : Option Nat)
    (hv : v = 2 ∨ v = 3) (hr : 2 ≤ r ∧ r ≤ 4)
    (hbits : 40 ≤ bits ∧ bits ≤ 128 ∧ bits % 8 = 0) :
    resolveKeyBits ⟨v, r, some bits, cfLen⟩ = some bits := by
  unfold resolveKeyBits isValidBits40To128
  rcases hv with rfl | rfl <;> simp [hr, hbits]

/-- Theorem 2c: `V = 4, R = 4` `/CF /<Name> /Length` overrides any legacy top-level `/Length` (ISO 32000-1 Table 20). -/
theorem v4_cf_overrides_top_length (topLen : Option Nat) (cfLen : Nat) :
    resolveKeyBits ⟨4, 4, topLen, some cfLen⟩ = resolveV4CfBits cfLen := by
  unfold resolveKeyBits
  simp

/-- Theorem 3a: `V = 5` (`R = 5` or `6`) always yields `256` bits regardless of any legacy top-level `/Length`. -/
theorem v5_ignores_legacy_top_length (r : Nat) (topLen cfLen : Option Nat)
    (hr : r = 5 ∨ r = 6) (hcf : validV5CfLength cfLen = true) :
    resolveKeyBits ⟨5, r, topLen, cfLen⟩ = some 256 := by
  unfold resolveKeyBits
  simp [hr, hcf]

/-- Theorem 3b: Every accepted `V = 5` configuration yields `256` bits. -/
theorem v5_always_256 (r : Nat) (topLen cfLen : Option Nat) (bits : Nat)
    (h : resolveKeyBits ⟨5, r, topLen, cfLen⟩ = some bits) :
    bits = 256 := by
  unfold resolveKeyBits at h
  simp only [Nat.reduceEqDiff, false_or, ↓reduceIte] at h
  split at h
  · simp at h; omega
  · contradiction

/-- Theorem 4: Every accepted configuration produces `40 ≤ bits ∧ bits ≤ 256 ∧ bits % 8 = 0`. -/
theorem accepted_key_bits_valid (inp : CryptoInput) (bits : Nat)
    (h : resolveKeyBits inp = some bits) :
    40 ≤ bits ∧ bits ≤ 256 ∧ bits % 8 = 0 := by
  rcases inp with ⟨v, r, topLen, cfLen⟩
  unfold resolveKeyBits at h
  by_cases hv1 : v = 1
  · subst hv1
    have h40 : bits = 40 := v1_always_40 r topLen cfLen bits (by unfold resolveKeyBits; simpa using h)
    omega
  · simp only [hv1, ↓reduceIte] at h
    by_cases hv23 : v = 2 ∨ v = 3
    · simp only [hv23, ↓reduceIte] at h
      by_cases hr23 : 2 ≤ r ∧ r ≤ 4
      · simp only [hr23, ↓reduceIte] at h
        cases topLen with
        | none => simp at h; omega
        | some n =>
          unfold isValidBits40To128 at h
          by_cases hn : 40 ≤ n ∧ n ≤ 128 ∧ n % 8 = 0
          · simp [hn] at h; omega
          · simp [hn] at h
      · simp [hr23] at h
    · simp only [hv23, ↓reduceIte] at h
      by_cases hv4 : v = 4
      · simp only [hv4, ↓reduceIte] at h
        by_cases hr4 : r = 4
        · simp only [hr4, ↓reduceIte] at h
          cases cfLen with
          | some cf =>
            unfold resolveV4CfBits isValidBits40To128 at h
            by_cases hcf1 : 5 ≤ cf ∧ cf ≤ 16
            · simp [hcf1] at h; omega
            · simp only [hcf1, ↓reduceIte] at h
              by_cases hcf2 : 40 ≤ cf ∧ cf ≤ 128 ∧ cf % 8 = 0
              · simp [hcf2] at h; omega
              · simp [hcf2] at h
          | none =>
            cases topLen with
            | none => simp at h; omega
            | some n =>
              unfold isValidBits40To128 at h
              by_cases hn : 40 ≤ n ∧ n ≤ 128 ∧ n % 8 = 0
              · simp [hn] at h; omega
              · simp [hn] at h
        · simp [hr4] at h
      · simp only [hv4, ↓reduceIte] at h
        by_cases hv5 : v = 5
        · simp only [hv5, ↓reduceIte] at h
          split at h
          · simp at h; omega
          · contradiction
        · simp [hv5] at h

/-! ## Deterministic JSON Test-Vector Emitter -/

def optNatToJson : Option Nat → Lean.Json
  | none => .null
  | some n => Lean.toJson n

/-- Conforming ISO 32000-1/2 cipher algorithm availability (`V = 3` is Table 20's unpublished
    non-conforming placeholder algorithm; `V ∈ {1, 2, 4, 5}` are standard RC4/AES handlers). -/
def isStandardCipher (v : Nat) : Bool :=
  decide (v = 1 ∨ v = 2 ∨ v = 4 ∨ v = 5)

def vectorToJson (id : String) (inp : CryptoInput) : Lean.Json :=
  let resolved := resolveKeyBits inp
  Lean.Json.mkObj [
    ("id", .str id),
    ("v", Lean.toJson inp.v),
    ("r", Lean.toJson inp.r),
    ("topLength", optNatToJson inp.topLength),
    ("cfLength", optNatToJson inp.cfLength),
    ("valid", Lean.toJson resolved.isSome),
    ("standardCipher", Lean.toJson (resolved.isSome && isStandardCipher inp.v)),
    ("expectedBits", optNatToJson resolved)
  ]

def generatedCases : List (String × CryptoInput) := [
  -- V = 1 (always 40 bits across R = 2 and R = 3, even with stale topLength)
  ("v1_r2_omitted_len",         ⟨1, 2, none,     none⟩),
  ("v1_r2_explicit_40",         ⟨1, 2, some 40,  none⟩),
  ("v1_r3_omitted_len_40",      ⟨1, 3, none,     none⟩),
  ("v1_r3_explicit_40",         ⟨1, 3, some 40,  none⟩),
  ("v1_r3_stale_top_128_still40",⟨1, 3, some 128, none⟩),
  ("v1_r4_tolerant_40",         ⟨1, 4, none,     none⟩),
  ("v1_r5_invalid_rev",         ⟨1, 5, none,     none⟩),
  -- V = 2 and V = 3 (default 40 bits when omitted; 40..128 multiples of 8 when explicit)
  ("v2_r2_omitted_default_40",  ⟨2, 2, none,     none⟩),
  ("v2_r3_omitted_default_40",  ⟨2, 3, none,     none⟩),
  ("v2_r3_len_40",              ⟨2, 3, some 40,  none⟩),
  ("v2_r3_len_56",              ⟨2, 3, some 56,  none⟩),
  ("v2_r3_len_64",              ⟨2, 3, some 64,  none⟩),
  ("v2_r3_len_96",              ⟨2, 3, some 96,  none⟩),
  ("v2_r3_len_128",             ⟨2, 3, some 128, none⟩),
  ("v3_r3_omitted_default_40",  ⟨3, 3, none,     none⟩),
  ("v3_r3_len_128",             ⟨3, 3, some 128, none⟩),
  ("v2_r3_invalid_32",          ⟨2, 3, some 32,  none⟩),
  ("v2_r3_invalid_44_unaligned",⟨2, 3, some 44,  none⟩),
  ("v2_r3_invalid_136",         ⟨2, 3, some 136, none⟩),
  ("v2_r5_invalid_rev",         ⟨2, 5, some 128, none⟩),
  -- V = 4, R = 4 (Crypt Filters: CF byte length 5..16 or bit length 40..128 overrides legacy topLength)
  ("v4_r4_defaults_128",        ⟨4, 4, none,     none⟩),
  ("v4_r4_cf_bytes_16",         ⟨4, 4, none,     some 16⟩),
  ("v4_r4_top40_cf_bytes_16",   ⟨4, 4, some 40,  some 16⟩),
  ("v4_r4_top40_cf_bits_128",   ⟨4, 4, some 40,  some 128⟩),
  ("v4_r4_cf_bytes_5_40bit",    ⟨4, 4, none,     some 5⟩),
  ("v4_r4_cf_bits_128",         ⟨4, 4, some 128, some 128⟩),
  ("v4_r4_cf_invalid_3",        ⟨4, 4, none,     some 3⟩),
  ("v4_r3_invalid_rev",         ⟨4, 3, some 128, some 16⟩),
  -- V = 5, R = 5 or 6 (always 256 bits regardless of legacy top-level /Length)
  ("v5_r5_omitted_all",         ⟨5, 5, none,     none⟩),
  ("v5_r5_legacy_top_40",       ⟨5, 5, some 40,  some 32⟩),
  ("v5_r5_legacy_top_128",      ⟨5, 5, some 128, some 32⟩),
  ("v5_r6_standard_256",        ⟨5, 6, some 256, some 32⟩),
  ("v5_r6_legacy_top_128",      ⟨5, 6, some 128, some 32⟩),
  ("v5_r6_legacy_top_0",        ⟨5, 6, some 0,   none⟩),
  ("v5_r6_cf_bits_256",         ⟨5, 6, none,     some 256⟩),
  ("v5_r6_invalid_cf_16",       ⟨5, 6, some 256, some 16⟩),
  ("v5_r4_invalid_rev",         ⟨5, 4, some 256, some 32⟩),
  -- Out-of-range V or R
  ("v0_r2_invalid",             ⟨0, 2, none,     none⟩),
  ("v6_r6_invalid",             ⟨6, 6, some 256, some 32⟩)
]

def main : IO Unit := do
  IO.println (Lean.Json.arr (generatedCases.map fun (id, inp) => vectorToJson id inp).toArray).compress
