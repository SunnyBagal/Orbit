# Orbit v1.1 — Drop Card & Notch Highlight Mockups (Phase 6)

Static, self-contained HTML mockups for Orbit's v1.1 drop-to-notch UI (`D001–D004`, `SPEC.md` stories 79–82), produced before any v1.1 UI code per `SPEC.md:278` and `SPEC.md:469`.

Open any `.html` file directly in Safari or Chrome. Each file uses inline CSS and inline SVG only (no external assets or network requests) and placeholder content only (never real clipboard data).

## Mockup-to-SPEC Mapping

| File | What it shows | Feature IDs | `SPEC.md` lines |
|---|---|---|---|
| `notch-highlight.html` | **State 1 (Nearing / Dragging):** subtle luminous rim around a MacBook notch and a quiet 200 pt top-centre menu-bar highlight on non-notch displays, without opening panels or reading the drag pasteboard. Includes dark/light wallpaper toggle. | `D001` | `160` (story 79), `240`, `285–286`, `295` |
| `drop-card-states.html` | **States 2–5 contact sheet (280×180 pt true scale):** white 20 pt rounded outer card, off-white 12×12 dotted-grid inner area, rounded-square upload button, no "browse" link. Covers: **Idle** (dashed border), **Hover** with solid panel-colour border + scaled icon and kind-specific text for **image** (`#EE5B53`), **text** (`#62A4F5`), **file** (`#62A4F5`), and **URL** (`#62A4F5`), **Dropped** (checkmark ~0.6 s, clipboard unchanged), and **Rejected** (`"Too large: max 50 MB"` and `"Unsupported item type"`, nothing saved). | `D002`, `D003`, `D004` | `161–163` (stories 80–82), `198`, `287–300` |
| `screen-layouts.html` | **Interactive Notch vs Non-notch screen view:** anchors the 280×180 pt drop card under the MacBook notch or under the 200 pt top-centre virtual notch (`NotchGeometry` fallback) across all 5 states and dark/light wallpapers, alongside ghost outlines of the closed 440×360 pt history panels. | `D001`, `D002`, `D003`, `D004` | `160–163`, `240`, `285–300` |

## Visual & Accessibility Invariants

- **Dimensions & geometry:** `280×180 pt` outer card (`20 pt` continuous corner radius, `12 pt` padding, soft shadow; `13 pt` inner border radius) centered beneath `NotchGeometry.notchRect` on both notch and non-notch displays (`SPEC.md:240, 287–288`).
- **Repeatable dot pattern:** `12×12 pt` tiled dot grid (drawn or tiny repeating pattern, never a full-size bitmap) to protect `B1`/`B2` memory budgets (`SPEC.md:288`).
- **Panel-colour border mapping on hover (`D002`, `SPEC.md:297`):**
  - Image drag → solid `#EE5B53` (matches `PanelPalette.imagesFill`, left Images panel).
  - Text, File reference, or URL drag → solid `#62A4F5` (matches `PanelPalette.textFill`, right Text panel; `ClipStore` routes non-image items to `.text`).
- **Contrast (WCAG 2.1 AA ≥ 4.5:1):**
  - Primary title `#000000` on `#F7F8FA`: **19.7:1**.
  - Muted subtitle `#4B5563` on `#F7F8FA`: **7.07:1**.
  - Dropped subtitle `#14532D` on `#F0FDF4`: **8.96:1**.
  - Rejected title/subtitle `#991B1B` on `#FEF2F2`: **7.57:1**.
- **Privacy & zero idle cost (`D001`, `D003`, `SPEC.md:285–286, 300`):** global `leftMouseDragged` monitor is active only during drags; drag pasteboard contents are never read before the drop; drops run through the standard ClipCore capture pipeline off the main thread and never modify the system clipboard.
