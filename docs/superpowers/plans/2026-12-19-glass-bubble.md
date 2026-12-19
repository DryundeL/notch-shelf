# Glass Bubble Shelf Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the black silhouette that morphs out of the notch with a separate system-glass bubble that appears smoothly 8 pt below the notch.

**Architecture:** `NotchShelfGeometry.layout` places a detached bubble and an invisible bridge between the hover trigger and the bubble. A new `ShelfBubbleView` (NSVisualEffectView in a rounded, shadowed wrapper layer) replaces `ShelfHoverEffectView`; the window keeps its final size and only the wrapper layer's `opacity` and `transform` animate, reversing from the presentation layer. `NotchMorphShape` is removed.

**Tech Stack:** Swift 6, AppKit, Core Animation, XCTest; macOS 14+.

**Spec:** `docs/superpowers/specs/2026-12-19-glass-bubble-design.md`

## Global Constraints

- Gap between the notch (or virtual notch / menu bar) bottom and the bubble top: 8 pt.
- Bubble corner radius 16 pt, `cornerCurve = .continuous`; material `.popover`, `blendingMode = .behindWindow`, `state = .active`.
- Open: opacity 0→1, scale 0.92→1, translation 6 pt down → 0, spring with perceptual duration = `ShelfAnimationPolicy.duration`, bounce 0.1; close: `min(0.15, duration)`, ease-in. Anchor of the scale: top centre of the bubble.
- Animations off or Reduce Motion (`ShelfAnimationPolicy.duration == 0`): no scale/translation; instant show/hide.
- Text and selection colours are semantic (`labelColor`, `secondaryLabelColor`, `tertiaryLabelColor`, `selectedContentBackgroundColor`), no hard-coded white.
- Domain stays free of AppKit; no new settings; hover triggers, close rules, icon grid and search content unchanged.

## Review Focus

1. Pointer moving from the notch trigger down to the bubble crosses the 8 pt gap → bubble must stay open (bridge counts as inside) — pinned by `testBridgeSpansGapUnderTrigger`.
2. Re-hover during the close animation → reverses from the current opacity/scale, no jump — manual check (Core Animation, not unit-testable).
3. Light appearance → item labels, search rows and status text readable — manual check in light mode.
4. External monitor with a taller menu bar → bubble below the real menu bar, not the 24 pt marker — pinned by updated `testExternalBubbleStaysBelowActualMenuBarEvenWhenMarkerIsShorter`.
5. Search body larger than a small screen → clamped inside the screen — existing `testSearchBodyReplacesIconGridAndIsClampedToScreen`.

---

### Task 1: Bubble geometry

**Files:**
- Modify: `Domain/Geometry.swift` (`NotchShelfGeometry`, remove `NotchMorphShape`)
- Test: `NotchShelfTests/TestScaffold.swift` (`AttachedShelfGeometryTests`, `BubbleSizingTests`, `BubbleMenuBarBoundaryTests`; delete `NotchMorphShapeTests`), `NotchShelfTests/MenuSearchTests.swift` (`SearchShelfGeometryTests` keeps passing)

**Interfaces:**
- Produces: `NotchShelfGeometry.Layout { collapsed: CGRect; body: CGRect /* the bubble */; bridge: CGRect; expanded: CGRect /* body ∪ bridge, hover-inside region */ }`, `NotchShelfGeometry.gap: CGFloat = 8`, same `layout(screen:cutout:itemCount:menuBarHeight:bodySize:) -> Layout?` signature and validation.

- [ ] **Step 1: Update tests**
  - `testBubbleExpandsBelowCameraWithoutCoveringMenuBar`: `body.maxY == notch.minY - 8`, `body.midX == notch.midX`, `screen.contains(body)`.
  - New `testBridgeSpansGapUnderTrigger`: `bridge.minY == body.maxY`, `bridge.maxY == notch.minY`, `bridge.width == notch.width`, `bridge.midX == notch.midX`, `expanded == body.union(bridge)`.
  - `testExternalBubbleStaysBelowActualMenuBarEvenWhenMarkerIsShorter`: `body.maxY == screen.maxY - 36 - 8`, `bridge.maxY == screen.maxY - 36`.
  - `BubbleSizingTests`: replace `expanded.height` comparison with `body.height`; keep the rest.
  - Delete `NotchMorphShapeTests`.
- [ ] **Step 2: Run `xcodebuild … -only-testing:NotchShelfTests test`** — expected: compile failure on `bridge` / failing gap assertions.
- [ ] **Step 3: Implement** — anchor bottom = `screen.maxY - max(anchor.height, menuBarHeight)`; `body` width/height computed as today (search size clamps to `screen.height - neckHeight - gap - 24`); body centred on anchor and clamped horizontally to the screen; bridge = anchor-width strip from `body.maxY` to anchor bottom; drop `contentTopInset`, `neckWidth`, `neckHeight`; delete `NotchMorphShape`.
- [ ] **Step 4: Run unit tests** — expected: all pass except call sites in Presentation that Task 2 fixes (build must compile: temporarily adapt `ShelfPanelController` uses minimally only if needed to compile; Task 2 replaces them).
- [ ] **Step 5: Commit** — `feat(shelf): detached bubble geometry with a hover bridge`.

### Task 2: Glass bubble view, animation and colours

**Files:**
- Modify: `Presentation/ShelfPanelController.swift` (replace `ShelfHoverEffectView` with `ShelfBubbleView`; `present`, `close`, `makePanel`, `layoutPanelContent`, `scheduleHoverClose`, item button colours, status label colour)
- Modify: `Presentation/MenuSearchView.swift` (semantic colours at the five hard-coded white uses)

**Interfaces:**
- Consumes: Task 1 `Layout.body`, `Layout.bridge`, `Layout.expanded`.
- Produces: `final class ShelfBubbleView: NSView` with `var bubbleRect: CGRect` (in view coordinates), `func containsShelfPoint(_:) -> Bool` (inside the rounded bubble), `func setShown(_ shown: Bool)` (no animation), `func animate(shown: Bool, duration: TimeInterval, completion: (@MainActor () -> Void)?)` (reverses from the presentation layer; completion also fires when superseded, callers check their transition id), `onEnter` / `onExit`.

- [ ] **Step 1: `ShelfBubbleView`** — wrapper layer (`shadowPath` = rounded bubble, shadow radius 18, opacity 0.25, offset 0,-4) hosting an `NSVisualEffectView` masked with `cornerRadius 16`, `.continuous`; anchor point top-centre of the bubble; tracking area on the bubble rect; `hitTest` only inside the rounded rect.
- [ ] **Step 2: Wire `present`/`close`** — window frame = `layout.body` inset by −24 pt for the shadow, plus the bridge height on top (so the bridge area is part of the window but transparent and click-through); keep transition-id and `continuing` reversal logic; content fade stays tied to the bubble (content is inside the wrapper, no separate delay); haptic and focus logic unchanged.
- [ ] **Step 3: Bridge in `scheduleHoverClose`** — store `hoverBridge = layout.bridge` with `expandedHoverFrame`; return early when `hoverBridge.contains(pointer)` or the bubble contains it; clear both in `close`.
- [ ] **Step 4: Colours** — item titles/tint `labelColor`; status label `secondaryLabelColor`; search: message/hint `secondaryLabelColor`, header `tertiaryLabelColor`, enabled row `labelColor`, disabled `tertiaryLabelColor`, selected background `selectedContentBackgroundColor` with selected label `alternateSelectedControlTextColor`.
- [ ] **Step 5: Run full `xcodebuild test`** and Release build — expected: all unit tests pass, UI target runs, Release `BUILD SUCCEEDED`.
- [ ] **Step 6: Manual check** (install to `/Applications`): hover open/close, path from notch to bubble across the gap, re-hover during close, click on NS, ⌃⌥⌘Space search, light and dark appearance, animations off.
- [ ] **Step 7: Commit** — `feat(shelf): glass bubble below the notch instead of the notch morph`.
