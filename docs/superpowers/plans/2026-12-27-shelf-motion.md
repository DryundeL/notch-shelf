# Shelf Motion Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the shelf move on macOS 26+, respond to the pointer, and be ready before the first hover.

**Architecture:** `ShelfBubbleView` animates one motion layer: the bubble wrapper (fallback material) or `content`, the sibling above Liquid Glass. The window alpha carries the fade in both cases. `ShelfPanelController` builds the panel and buttons in `setItems` and only re-lays them out on open.

**Tech Stack:** Swift 6, AppKit, Core Animation, XCTest; macOS 14+.

**Spec:** `docs/superpowers/specs/2026-12-27-shelf-motion-design.md`

## Global Constraints

- Hidden state: scale 0.92 about the top centre, 6 pt up. Spring bounce 0.1; closing ease-in.
- Never put a transform or opacity on Liquid Glass or an ancestor layer of it.
- Hover fill `labelColor` at 12 %, corner radius 10 pt; press scale 0.9; feedback `min(0.12, duration)`.
- `ShelfAnimationPolicy.duration == 0`: no movement, instant fill.
- No new settings, no polling, no display link.

## Review Focus

1. Shelf closed with the pointer on an icon → no stale highlight at the next open (`testResetClearsHoverAndPress`).
2. Reduce Motion → press does not scale (`testPressDoesNotScaleWithoutAnimations`).
3. Empty list → no panel is created (`testEmptyListCreatesNoButtons`).
4. Re-hover while closing → reverses without a jump (manual frame capture).
5. List changes while the panel exists → buttons replaced (`testButtonsAreReadyBeforeOpeningAndReused`).

### Task 1: Ready before hover

**Files:** `Presentation/ShelfPanelController.swift`, `NotchShelfTests/TestScaffold.swift`

**Interfaces:** Produces `ShelfPanelController.itemButtons: [ShelfItemButton]`, `layoutPanelContent(bubbleSize:)` (internal).

- [x] Measure opening time on the unchanged code (temporary test, not kept).
- [x] Failing tests: buttons exist after `setItems`; the same instances survive `layoutPanelContent`; a new list replaces them; an empty list creates none.
- [x] Split `updateItemButtons` into `rebuildItemButtons` (list change) and `layoutItemButtons` (frames); create the panel in `setItems` when the list is not empty.
- [x] Tests pass.

### Task 2: Content motion on window glass

**Files:** same

**Interfaces:** Produces `ShelfBubbleView.motionLayer: CALayer?`.

- [x] Failing tests: `setShown(false)` transforms the motion layer and leaves the glass layer at identity; `setShown(true)` restores identity; `animate(shown: true…)` adds the transition to the motion layer.
- [x] One path in `animate`: transform on the motion layer, fade on the window; completion follows the fade.
- [x] Tests pass.

### Task 3: Icon feedback

**Files:** same

**Interfaces:** Produces `ShelfItemButton.feedbackDuration`, `isHovered`, `isPressed`, `resetFeedback()`.

- [x] Failing tests: hover fill on/off; press scales only when `feedbackDuration > 0`; reset clears both.
- [x] Implement with a tracking area and `mouseDown` / `rightMouseDown` around `super`.
- [x] Set the duration and reset the state on every open.
- [x] Tests pass.

### Task 4: Verify

- [x] Full unit suite; repeat the measurement; capture frames of the opening; update `docs/PERF.md` and `docs/structure/Presentation.md`.
