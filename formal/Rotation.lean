import Lean

/-!
# PDF `/Rotate` and Shifted `CropBox` Coordinate Normalization

Formal specification and machine-checked proofs for ISO 32000-1 §7.7.3.3 page `/Rotate`
(`0`, `90`, `180`, `270`, and arbitrary signed `90 * k` multiples) relative to an arbitrary
shifted `CropBox [cx0, cy0, cx1, cy1]` with `cx0 ≤ cx1` and `cy0 ≤ cy1`.
-/

inductive QuarterTurn where
  | r0
  | r90
  | r180
  | r270
  deriving DecidableEq, Repr

def QuarterTurn.toDeg : QuarterTurn → Nat
  | .r0 => 0
  | .r90 => 90
  | .r180 => 180
  | .r270 => 270

def QuarterTurn.next : QuarterTurn → QuarterTurn
  | .r0 => .r90
  | .r90 => .r180
  | .r180 => .r270
  | .r270 => .r0

/-- Normalize an arbitrary integer `/Rotate` value into a canonical clockwise quarter-turn.
    Lean's `Int.emod` (`% 360`) is Euclidean (`0 ≤ deg % 360 < 360`), so negative multiples
    such as `-90` normalize to `270` (`r270`). Non-multiples of 90 fall back to `0` (`r0`). -/
def normAngle (deg : Int) : QuarterTurn :=
  let m := deg % 360
  if m = 90 then .r90
  else if m = 180 then .r180
  else if m = 270 then .r270
  else .r0

theorem normAngle_periodic (deg k : Int) :
    normAngle (deg + 360 * k) = normAngle deg := by
  unfold normAngle
  have hmod : (deg + 360 * k) % 360 = deg % 360 := by omega
  rw [hmod]

theorem QuarterTurn.next_four_fold (q : QuarterTurn) :
    q.next.next.next.next = q := by
  cases q <;> rfl

theorem normAngle_step90 (k : Int) :
    normAngle (90 * (k + 1)) = (normAngle (90 * k)).next := by
  unfold normAngle QuarterTurn.next
  have hk : (90 * k) % 360 = 0 ∨ (90 * k) % 360 = 90 ∨ (90 * k) % 360 = 180 ∨ (90 * k) % 360 = 270 := by
    omega
  rcases hk with h0 | h90 | h180 | h270
  · have h1 : (90 * (k + 1)) % 360 = 90 := by omega
    simp [h0, h1]
  · have h1 : (90 * (k + 1)) % 360 = 180 := by omega
    simp [h90, h1]
  · have h1 : (90 * (k + 1)) % 360 = 270 := by omega
    simp [h180, h1]
  · have h1 : (90 * (k + 1)) % 360 = 0 := by omega
    simp [h270, h1]

theorem normAngle_examples :
    normAngle 0 = .r0 ∧
    normAngle 90 = .r90 ∧
    normAngle 180 = .r180 ∧
    normAngle 270 = .r270 ∧
    normAngle (-90) = .r270 ∧
    normAngle (-180) = .r180 ∧
    normAngle (-270) = .r90 ∧
    normAngle 450 = .r90 ∧
    normAngle (-450) = .r270 := by
  decide

structure Box where
  x0 : Int
  y0 : Int
  x1 : Int
  y1 : Int
  deriving DecidableEq, Repr

def Box.Valid (b : Box) : Prop :=
  b.x0 ≤ b.x1 ∧ b.y0 ≤ b.y1

def Box.Inside (b crop : Box) : Prop :=
  crop.x0 ≤ b.x0 ∧ b.x0 ≤ b.x1 ∧ b.x1 ≤ crop.x1 ∧
  crop.y0 ≤ b.y0 ∧ b.y0 ≤ b.y1 ∧ b.y1 ≤ crop.y1

def Box.width (b : Box) : Int := b.x1 - b.x0
def Box.height (b : Box) : Int := b.y1 - b.y0
def Box.area (b : Box) : Int := (b.x1 - b.x0) * (b.y1 - b.y0)

def visWidth (q : QuarterTurn) (crop : Box) : Int :=
  match q with
  | .r0 | .r180 => crop.width
  | .r90 | .r270 => crop.height

def visHeight (q : QuarterTurn) (crop : Box) : Int :=
  match q with
  | .r0 | .r180 => crop.height
  | .r90 | .r270 => crop.width

def clampInt (v lo hi : Int) : Int :=
  if v < lo then lo else if hi < v then hi else v

/-- Order and clamp a raw bounding box into `crop`. -/
def clampBox (raw crop : Box) : Box :=
  let lx0 := if raw.x0 ≤ raw.x1 then raw.x0 else raw.x1
  let lx1 := if raw.x0 ≤ raw.x1 then raw.x1 else raw.x0
  let ly0 := if raw.y0 ≤ raw.y1 then raw.y0 else raw.y1
  let ly1 := if raw.y0 ≤ raw.y1 then raw.y1 else raw.y0
  { x0 := clampInt lx0 crop.x0 crop.x1
    y0 := clampInt ly0 crop.y0 crop.y1
    x1 := clampInt lx1 crop.x0 crop.x1
    y1 := clampInt ly1 crop.y0 crop.y1 }

theorem clampBox_inside (raw crop : Box) (hc : crop.Valid) :
    (clampBox raw crop).Inside crop := by
  rcases raw with ⟨rx0, ry0, rx1, ry1⟩
  rcases crop with ⟨cx0, cy0, cx1, cy1⟩
  rcases hc with ⟨hx, hy⟩
  dsimp [clampBox, Box.Inside, clampInt] at *
  omega

theorem clampBox_id_of_inside (b crop : Box) (h : b.Inside crop) :
    clampBox b crop = b := by
  rcases b with ⟨bx0, by0, bx1, by1⟩
  rcases crop with ⟨cx0, cy0, cx1, cy1⟩
  dsimp [Box.Inside] at h
  rcases h with ⟨h1, h2, h3, h4, h5, h6⟩
  dsimp [clampBox, clampInt]
  have hmk :
      (if bx0 < cx0 then cx0 else if cx1 < bx0 then cx1 else bx0) = bx0 ∧
      (if by0 < cy0 then cy0 else if cy1 < by0 then cy1 else by0) = by0 ∧
      (if bx1 < cx0 then cx0 else if cx1 < bx1 then cx1 else bx1) = bx1 ∧
      (if by1 < cy0 then cy0 else if cy1 < by1 then cy1 else by1) = by1 := by
    omega
  simp [h2, h5, hmk.1, hmk.2.1, hmk.2.2.1, hmk.2.2.2]

/-- Single 90° clockwise rotation of `(w, h, dx, dy)` in CropBox-local coordinates. -/
def step90Point (s : Int × Int × Int × Int) : Int × Int × Int × Int :=
  match s with
  | (w, h, dx, dy) => (h, w, dy, w - dx)

theorem step90Point_four_fold (w h dx dy : Int) :
    step90Point (step90Point (step90Point (step90Point (w, h, dx, dy)))) = (w, h, dx, dy) := by
  dsimp [step90Point]
  have h1 : w - (w - dx) = dx := by omega
  have h2 : h - (h - dy) = dy := by omega
  rw [h1, h2]

def rotateLocalPoint (q : QuarterTurn) (w h dx dy : Int) : Int × Int :=
  match q with
  | .r0 => (dx, dy)
  | .r90 => (dy, w - dx)
  | .r180 => (w - dx, h - dy)
  | .r270 => (h - dy, dx)

def rotateLocalBox (q : QuarterTurn) (w h : Int) (b : Box) : Box :=
  match q with
  | .r0 => b
  | .r90 => { x0 := b.y0, y0 := w - b.x1, x1 := b.y1, y1 := w - b.x0 }
  | .r180 => { x0 := w - b.x1, y0 := h - b.y1, x1 := w - b.x0, y1 := h - b.y0 }
  | .r270 => { x0 := h - b.y1, y0 := b.x0, x1 := h - b.y0, y1 := b.x1 }

def step90Box (s : Int × Int × Box) : Int × Int × Box :=
  match s with
  | (w, h, b) => (h, w, rotateLocalBox .r90 w h b)

theorem step90Box_four_fold (w h : Int) (b : Box) :
    step90Box (step90Box (step90Box (step90Box (w, h, b)))) = (w, h, b) := by
  rcases b with ⟨x0, y0, x1, y1⟩
  dsimp [step90Box, rotateLocalBox]
  have hx0 : w - (w - x0) = x0 := by omega
  have hx1 : w - (w - x1) = x1 := by omega
  have hy0 : h - (h - y0) = y0 := by omega
  have hy1 : h - (h - y1) = y1 := by omega
  rw [hx0, hx1, hy0, hy1]

/-- Shift a clamped box to `CropBox` origin `(cx0, cy0)` and rotate into upright visual space. -/
def normalizeClampedBox (q : QuarterTurn) (crop clamped : Box) : Box :=
  let localBox : Box :=
    { x0 := clamped.x0 - crop.x0
      y0 := clamped.y0 - crop.y0
      x1 := clamped.x1 - crop.x0
      y1 := clamped.y1 - crop.y0 }
  rotateLocalBox q crop.width crop.height localBox

/-- Full `/Rotate` + `CropBox` bounding-box normalization pipeline. -/
def normalizeBbox (deg : Int) (crop raw : Box) : Box :=
  normalizeClampedBox (normAngle deg) crop (clampBox raw crop)

theorem normalizeClampedBox_bounds (q : QuarterTurn) (crop b : Box) (hb : b.Inside crop) :
    let out := normalizeClampedBox q crop b
    0 ≤ out.x0 ∧ out.x0 ≤ out.x1 ∧ out.x1 ≤ visWidth q crop ∧
    0 ≤ out.y0 ∧ out.y0 ≤ out.y1 ∧ out.y1 ≤ visHeight q crop := by
  rcases crop with ⟨cx0, cy0, cx1, cy1⟩
  rcases b with ⟨bx0, by0, bx1, by1⟩
  dsimp [Box.Inside] at hb
  rcases hb with ⟨hx0, hx01, hx1, hy0, hy01, hy1⟩
  cases q <;>
    dsimp [normalizeClampedBox, rotateLocalBox, visWidth, visHeight, Box.width, Box.height] <;>
    omega

theorem normalizeBbox_bounds (deg : Int) (crop raw : Box) (hc : crop.Valid) :
    let out := normalizeBbox deg crop raw
    let q := normAngle deg
    0 ≤ out.x0 ∧ out.x0 ≤ out.x1 ∧ out.x1 ≤ visWidth q crop ∧
    0 ≤ out.y0 ∧ out.y0 ≤ out.y1 ∧ out.y1 ≤ visHeight q crop := by
  unfold normalizeBbox
  exact normalizeClampedBox_bounds (normAngle deg) crop (clampBox raw crop) (clampBox_inside raw crop hc)

theorem normalizeClampedBox_area (q : QuarterTurn) (crop b : Box) :
    (normalizeClampedBox q crop b).area = b.area := by
  cases q with
  | r0 =>
    dsimp [normalizeClampedBox, rotateLocalBox, Box.area]
    have hx : b.x1 - crop.x0 - (b.x0 - crop.x0) = b.x1 - b.x0 := by omega
    have hy : b.y1 - crop.y0 - (b.y0 - crop.y0) = b.y1 - b.y0 := by omega
    rw [hx, hy]
  | r90 =>
    dsimp [normalizeClampedBox, rotateLocalBox, Box.area, Box.width]
    have hx : b.y1 - crop.y0 - (b.y0 - crop.y0) = b.y1 - b.y0 := by omega
    have hy : crop.x1 - crop.x0 - (b.x0 - crop.x0) - (crop.x1 - crop.x0 - (b.x1 - crop.x0)) = b.x1 - b.x0 := by omega
    rw [hx, hy, Int.mul_comm]
  | r180 =>
    dsimp [normalizeClampedBox, rotateLocalBox, Box.area, Box.width, Box.height]
    have hx : crop.x1 - crop.x0 - (b.x0 - crop.x0) - (crop.x1 - crop.x0 - (b.x1 - crop.x0)) = b.x1 - b.x0 := by omega
    have hy : crop.y1 - crop.y0 - (b.y0 - crop.y0) - (crop.y1 - crop.y0 - (b.y1 - crop.y0)) = b.y1 - b.y0 := by omega
    rw [hx, hy]
  | r270 =>
    dsimp [normalizeClampedBox, rotateLocalBox, Box.area, Box.height]
    have hx : crop.y1 - crop.y0 - (b.y0 - crop.y0) - (crop.y1 - crop.y0 - (b.y1 - crop.y0)) = b.y1 - b.y0 := by omega
    have hy : b.x1 - crop.x0 - (b.x0 - crop.x0) = b.x1 - b.x0 := by omega
    rw [hx, hy, Int.mul_comm]

theorem normalizeBbox_area_preserved (deg : Int) (crop b : Box) (hb : b.Inside crop) :
    (normalizeBbox deg crop b).area = b.area := by
  unfold normalizeBbox
  rw [clampBox_id_of_inside b crop hb]
  exact normalizeClampedBox_area (normAngle deg) crop b

/-! ## Deterministic JSON Test-Vector Emitter -/

structure TokenPlacement where
  token : String
  /-- Text matrix `[a, b, c, d, tx, ty]` in unrotated PDF user space so the token appears
      upright after clockwise `/Rotate` display rotation. -/
  tm : Int × Int × Int × Int × Int × Int
  /-- Unrotated bounding box `[x0, y0, x1, y1]` in PDF user space. -/
  rawBox : Box

structure RotationCase where
  id : String
  rotateDeg : Int
  mediaBox : Box
  cropBox : Box
  tokens : List TokenPlacement
  decoyOutsideCrop : TokenPlacement
  expectedOrder : List String

def boxToJson (b : Box) : Lean.Json :=
  Lean.Json.arr #[Lean.toJson b.x0, Lean.toJson b.y0, Lean.toJson b.x1, Lean.toJson b.y1]

def tmToJson (tm : Int × Int × Int × Int × Int × Int) : Lean.Json :=
  let (a, b, c, d, tx, ty) := tm
  Lean.Json.arr #[Lean.toJson a, Lean.toJson b, Lean.toJson c, Lean.toJson d, Lean.toJson tx, Lean.toJson ty]

def tokenToJson (deg : Int) (crop : Box) (t : TokenPlacement) : Lean.Json :=
  let norm := normalizeBbox deg crop t.rawBox
  let q := normAngle deg
  let (tx', ty') := rotateLocalPoint q crop.width crop.height (t.tm.2.2.2.2.1 - crop.x0) (t.tm.2.2.2.2.2 - crop.y0)
  Lean.Json.mkObj [
    ("token", .str t.token),
    ("tm", tmToJson t.tm),
    ("rawBox", boxToJson t.rawBox),
    ("normBox", boxToJson norm),
    ("normOrigin", Lean.Json.arr #[Lean.toJson tx', Lean.toJson ty']),
    ("area", Lean.toJson norm.area)
  ]

def caseToJson (c : RotationCase) : Lean.Json :=
  let q := normAngle c.rotateDeg
  Lean.Json.mkObj [
    ("id", .str c.id),
    ("rotateDeg", Lean.toJson c.rotateDeg),
    ("normQuarterTurn", Lean.toJson q.toDeg),
    ("mediaBox", boxToJson c.mediaBox),
    ("cropBox", boxToJson c.cropBox),
    ("visWidth", Lean.toJson (visWidth q c.cropBox)),
    ("visHeight", Lean.toJson (visHeight q c.cropBox)),
    ("tokens", Lean.Json.arr (c.tokens.map (tokenToJson c.rotateDeg c.cropBox)).toArray),
    ("decoyOutsideCrop", tokenToJson c.rotateDeg c.cropBox c.decoyOutsideCrop),
    ("expectedOrder", Lean.Json.arr (c.expectedOrder.map Lean.Json.str).toArray)
  ]

/-- Build upright tokens in unrotated user space for a given `/Rotate` angle and shifted `CropBox`:
    - Top line left token `ALPHA`, top line right token `BETA`
    - Bottom line token `GAMMA`
    Drawn in reverse order (`GAMMA`, `BETA`, `ALPHA`) in the PDF content stream so naive
    stream-order or unrotated-coordinate extractors emit the wrong reading order. -/
def mkRotatedCase (id : String) (deg : Int) (media crop : Box) : RotationCase :=
  let q := normAngle deg
  let cx0 := crop.x0
  let cy0 := crop.y0
  let cx1 := crop.x1
  let cy1 := crop.y1
  let decoy : TokenPlacement := {
    token := "DECOY_OFF_CROP"
    tm := (1, 0, 0, 1, media.x0 + 4, media.y0 + 4)
    rawBox := ⟨media.x0 + 4, media.y0 + 4, media.x0 + 30, media.y0 + 16⟩
  }
  let tokens : List TokenPlacement :=
    match q with
    | .r0 =>
      [ { token := "GAMMA", tm := (1, 0, 0, 1, cx0 + 60, cy0 + 80), rawBox := ⟨cx0 + 60, cy0 + 80, cx0 + 120, cy0 + 94⟩ },
        { token := "BETA",  tm := (1, 0, 0, 1, cx0 + 240, cy1 - 60), rawBox := ⟨cx0 + 240, cy1 - 60, cx0 + 290, cy1 - 46⟩ },
        { token := "ALPHA", tm := (1, 0, 0, 1, cx0 + 60, cy1 - 60), rawBox := ⟨cx0 + 60, cy1 - 60, cx0 + 120, cy1 - 46⟩ } ]
    | .r90 =>
      [ { token := "GAMMA", tm := (0, 1, -1, 0, cx1 - 80, cy0 + 60), rawBox := ⟨cx1 - 94, cy0 + 60, cx1 - 80, cy0 + 120⟩ },
        { token := "BETA",  tm := (0, 1, -1, 0, cx0 + 60, cy0 + 240), rawBox := ⟨cx0 + 46, cy0 + 240, cx0 + 60, cy0 + 290⟩ },
        { token := "ALPHA", tm := (0, 1, -1, 0, cx0 + 60, cy0 + 60), rawBox := ⟨cx0 + 46, cy0 + 60, cx0 + 60, cy0 + 120⟩ } ]
    | .r180 =>
      [ { token := "GAMMA", tm := (-1, 0, 0, -1, cx1 - 60, cy1 - 80), rawBox := ⟨cx1 - 120, cy1 - 94, cx1 - 60, cy1 - 80⟩ },
        { token := "BETA",  tm := (-1, 0, 0, -1, cx1 - 240, cy0 + 60), rawBox := ⟨cx1 - 290, cy0 + 46, cx1 - 240, cy0 + 60⟩ },
        { token := "ALPHA", tm := (-1, 0, 0, -1, cx1 - 60, cy0 + 60), rawBox := ⟨cx1 - 120, cy0 + 46, cx1 - 60, cy0 + 60⟩ } ]
    | .r270 =>
      [ { token := "GAMMA", tm := (0, -1, 1, 0, cx0 + 80, cy1 - 60), rawBox := ⟨cx0 + 80, cy1 - 120, cx0 + 94, cy1 - 60⟩ },
        { token := "BETA",  tm := (0, -1, 1, 0, cx1 - 60, cy1 - 240), rawBox := ⟨cx1 - 60, cy1 - 290, cx1 - 46, cy1 - 240⟩ },
        { token := "ALPHA", tm := (0, -1, 1, 0, cx1 - 60, cy1 - 60), rawBox := ⟨cx1 - 60, cy1 - 120, cx1 - 46, cy1 - 60⟩ } ]
  { id := id
    rotateDeg := deg
    mediaBox := media
    cropBox := crop
    tokens := tokens
    decoyOutsideCrop := decoy
    expectedOrder := ["ALPHA", "BETA", "GAMMA"] }

def generatedCases : List RotationCase :=
  let media : Box := ⟨0, 0, 612, 792⟩
  let shiftedCrop : Box := ⟨50, 60, 550, 760⟩
  let asymCrop : Box := ⟨40, 80, 520, 680⟩
  [ mkRotatedCase "rot0_shifted_crop"     0     media shiftedCrop,
    mkRotatedCase "rot90_shifted_crop"    90    media shiftedCrop,
    mkRotatedCase "rot180_shifted_crop"   180   media shiftedCrop,
    mkRotatedCase "rot270_shifted_crop"   270   media shiftedCrop,
    mkRotatedCase "rot_neg90_shifted"     (-90) media asymCrop,
    mkRotatedCase "rot_neg180_shifted"   (-180) media asymCrop,
    mkRotatedCase "rot_neg270_shifted"   (-270) media asymCrop,
    mkRotatedCase "rot450_periodic"       450   media asymCrop,
    mkRotatedCase "rot_neg450_periodic"  (-450) media shiftedCrop,
    mkRotatedCase "rot360_identity"       360   media shiftedCrop ]

def main : IO Unit := do
  IO.println (Lean.Json.arr (generatedCases.map caseToJson).toArray).compress
