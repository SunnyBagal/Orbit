# Orbit Notch UI — Design Options (Phase 6)

Static HTML mockups exploring three visual and layout directions for Orbit's notch-anchored clipboard panels before any AppKit UI code is written (`SPEC.md` § Implementation Decisions — Panels and interaction — Look).

Open any `.html` file directly in Safari or Chrome — each file is 100% self-contained (inline CSS + inline SVG tiled noise grain, no external assets or network requests) and uses **placeholder content only** (never real clipboard data). Each mockup includes mode toggles at the bottom of the frame to inspect **Keyboard mode**, **Hover mode** (with right-click menu), and the **v1.1 Drop-to-notch sketch** (specified in `SPEC.md`, deferred to v1.1).

## Decision (Artu, 2026-12-02)

**Chosen direction: Option A's shell, with the following changes** (Options A, B, and C below remain archived as considered design explorations):

1. **Panels:** `440×360 pt`, `20 pt` continuous corners, flush under the menu bar, no `6 pt` gap. `SPEC.md` says they hang from the menu bar either side of the notch. This also removes the gap that Option A listed as a con for the hover union (`A011`). Same geometry on screens without a notch (`A022`), top centre of the active screen.
2. **Left (images):** red `#EE5B53`, 3-column square grid (from Option A). No 2-column or 4-column variant.
3. **Right (text):** blue `#62A4F5`, `32 pt` fixed rows (from Option A).
4. **Text:** `#000000` at 100 % for titles. Secondary text at 80 % black or darker, never the 72 % in the mockups, with the 4.5:1 rule on rendered pixels (`A026`), noise included.
5. **Surface:** opaque panel fill plus a tiled `64×64` noise texture (from Option C). No `NSVisualEffectView`, no blur, no risograph keylines, no hard shadow: this protects `B1`, `B2`, `B4`, and `B5`. Noise a little stronger on the blue panel.
6. **Keycaps:** `⌘1`–`⌘9` left-aligned in the text rows (from Option B); on tiles, in the top-left corner.
7. **Search:** centred pill under the notch (keyboard mode, faint text) or magnifier (hover mode). No dark notch bridge (Option B).
8. **Not decided here:** the drop-to-notch sketch stays a v1.1 note. Nothing in this PR changes code.

*(Implementation note for the UI slice, not this PR: `App/Sources/OrbitApp.swift:55` currently uses `#D9332E` at 4.46:1 on black text and will change to `#EE5B53` in images app issue 25.)*

## Shared spec invariants (held by all three options)

- **Two fixed-size panels** hanging from the menu bar either side of the MacBook notch (or top centre on screens without a notch): **grainy red image grid on the left**, **grainy blue text list on the right** (`DD-11`, `Q10`).
- **Black text (`#000000`)** on both panels, identical in light and dark macOS appearance (`SPEC.md` story 74, `A026`).
- **Tiled noise grain:** implemented as a tiny repeatable tile (64×64 / 96×96 SVG/CGImage pattern, slightly grainier on the blue panel per `Q10`), never a full-size bitmap, so it does not move `B1`/`B2`.
- **Two interaction modes (`Q11`, `DD-17`):**
  - **Hover mode:** pointer dwell (~200 ms) opens non-key panels; search shows only a small magnifier under the notch; right-click menu exposes Paste, Paste as plain text, Pin/Unpin, Preview, Delete; closes ~300 ms after pointer leaves the union of notch + both panels + gap.
  - **Keyboard mode:** hotkey opens key (still non-activating) panels; faint `"Type to search"` pill appears under the notch; initial selection is the **newest unpinned item overall** (never a pin); `⌘1`–`⌘9` badges number only the nine newest unpinned items across both panels; pins sit in their own top section per panel.
- **Drop-to-notch (v1.1):** shown only as a labelled sketch (~280×180 pt white dotted-grid card under the notch); **not** part of the v1 build.

## Verified WCAG 2.1 contrast (black `#000000` text)

> **Finding on current walking skeleton:** `App/Sources/OrbitApp.swift` currently uses `srgbRed: 0.85, green: 0.20, blue: 0.18` (`#D9332E`), whose WCAG contrast ratio against `#000000` is **4.46:1** — just below the **≥ 4.5:1** requirement (`SPEC.md` story 74, `A026`). All three options below shift the red slightly lighter/warmer so rendered pixels stay comfortably above 4.5:1 even under noise-grain modulation.

| Option | Left panel (Images — Red) | CR vs `#000` | Right panel (Text — Blue) | CR vs `#000` |
|---|---|---:|---|---:|
| Walking skeleton (current) | `#D9332E` | 4.46:1 *(fails)* | `#599EF2` | 7.60:1 |
| **Option A — Floating Wings** | `#EE5B53` | **6.26:1** | `#62A4F5` | **8.15:1** |
| **Option B — Notch-Fused Ears** | `#F26B5B` | **7.03:1** | `#73B4FA` | **9.64:1** |
| **Option C — Compact Utility Cards** | `#F06458` | **6.67:1** | `#78B2F7` | **9.51:1** |

*(Note: the archived HTML mockups used `#000000` at 72–74 % opacity for secondary metadata; per **Decision (Artu, 2026-12-02)** item 4 above, production UI uses **≥ 80 % black** for secondary text so rendered pixels stay ≥ 4.5:1 with noise included.)*

---

## Options considered and trade-offs

All three options below were considered; see **Decision (Artu, 2026-12-02)** above for the adopted hybrid.

### Option A — Floating Wings (`option-a-floating-wings.html`) — *Considered (shell adopted, flush under menu bar)*

Two detached `440×360 pt` panels with `20 pt` continuous corners floating `6 pt` below the menu bar on either side of the notch, with a centred pill directly beneath the notch. 3-column square image grid on the left; clean 32 pt fixed-height text rows on the right with subtle `⌘1`–`⌘9` keycaps and a pinned section header.

- **Pros**
  - Closest 1-to-1 match to `SPEC.md` dimensions (`~440×360 pt`, `~20 pt` radius) and existing `NotchGeometry` in `App/Sources/Panels.swift`.
  - Graceful on **external displays without a notch (`A022`)**: floating rounded cards look intentional hanging from top-centre without relying on a physical bezel seam.
  - Balanced 3-column thumbnail grid (6–9 tiles visible without scrolling) keeps screenshots identifiable while showing enough history.
  - Zero custom masking paths: standard `CALayer.cornerRadius = 20` + `.continuous` corner curve.
- **Cons**
  - Visual gap between menu bar and panels means the hover-mode pointer-left union (`A011`) must include the 6 pt top strip as well as the central notch gap, or diagonal mouse movement can feel loose.
  - Slightly less "born out of the notch" hardware drama than Option B.

### Option B — Notch-Fused Ears (`option-b-notch-ears.html`) — *Considered (left-aligned keycaps adopted)*

Panels dock flush against the menu bar with squared/tight top-inner shoulders (`6 pt` top-inner radius, `22 pt` outer/bottom radius) and a dark notch-extension bridge holding the search pill / magnifier directly under the camera housing. 2-column larger image tiles on the left; structured text rows with left-aligned `⌘N` keycaps and right-aligned kind/age badges on the right.

- **Pros**
  - Strongest visual connection to the MacBook notch — clearly reads as a native notch extension and makes the hover hit-zone union (`A011`, toggleable in the mockup) visually obvious.
  - 2-column larger thumbnails make 16:9 / 5K screenshots much easier to distinguish at a glance (important because v1 has no image OCR, `DD-12`).
  - Left-aligned `⌘1`–`⌘9` column makes keyboard chord scanning faster than right-aligned badges.
- **Cons**
  - **Non-notch displays (`A022`) need a fallback chrome:** flat top-inner shoulders and a dark notch bridge look awkward on an external monitor without a physical notch (requires switching to Option A's floating corners when `auxiliaryTopLeftArea == nil`).
  - Asymmetric corner radii (`CACornerMask`) plus a dark bridge window add one extra borderless window/layer to position on screen-parameter changes.
  - 2-column grid fits fewer image items above the fold (4 visible vs 6–9 in A / 8–12 in C).

### Option C — Compact Utility Cards (`option-c-compact-studio.html`) — *Considered (opaque fill + 64×64 tiled noise adopted)*

Tighter `410×336 pt` cards with crisp `1.5 pt` black risograph keylines, subtle hard-edged shadow, zero blur/translucency (`NSVisualEffectView` not used anywhere), 4-column high-density image grid, and 28 pt single-line text rows. Includes a Light / Dark wallpaper toggle to verify appearance stability (`SPEC.md` story 74).

- **Pros**
  - **Lowest compositing cost and memory footprint (`B1`, `B2`, `B4`, `B5`):** opaque `CALayer` backgrounds with tiled 64×64 grain and zero backdrop blur keep WindowServer and `phys_footprint` overhead minimal.
  - **Highest scan density:** 4-column grid shows up to 12 thumbnails and 10+ text rows above the fold without scrolling, reducing paging pressure during quick pastes.
  - Strong print/risograph aesthetic that reads equally crisply over busy bright or dark full-screen wallpapers (`A021`, story 74).
- **Cons**
  - 4-column square tiles (~84×84 pt) can make dense text screenshots harder to distinguish without pressing Space / `⌘Y` to preview (especially without OCR, `DD-12`).
  - Black `1.5 pt` borders and offset shadow feel more stylized/editorial and less "quiet macOS utility" than Option A.

---

## Side-by-side summary

| Criterion | Option A (Floating Wings) | Option B (Notch-Fused Ears) | Option C (Compact Utility) |
|---|---|---|---|
| Panel size | `440×360 pt` | `440×368 pt` (+ bridge) | `410×336 pt` |
| Image grid | 3 cols (~124 pt tiles) | 2 cols (~192 pt tiles) | 4 cols (~84 pt tiles) |
| Text row height | `32 pt` fixed | `34 pt` fixed | `28 pt` fixed |
| Non-notch displays (`A022`) | Native (no special case) | Needs floating fallback | Native (no special case) |
| AppKit complexity | Low (2 panels + 1 pill) | Medium (asymmetric corners + bridge) | Lowest (pure opaque layers) |
| Compositing / RAM cost | Low | Low–Medium | Lowest |
| Screenshot legibility (no OCR) | Good | Best | Fair (relies more on preview) |

## Historical recommendation (superseded by Decision above)

Before Artu's design call, Option A was proposed as the baseline with an optional Option A/B hybrid. **Decision (Artu, 2026-12-02)** at the top of this document is the binding design call for the UI slices.
