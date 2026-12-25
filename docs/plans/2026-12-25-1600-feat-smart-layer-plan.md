---
title: Smart layer: stage context, find and smart paste
date: 2026-12-25
type: feat
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-brainstorm
execution: code
---

# Smart layer: stage context, find and smart paste

Brainstorm (ce-brainstorm, 2026-12-25) and plan (ce-plan, same day). Lee chose **context first** on 2026-12-25, so this plan covers phase 1: SO-140, SO-141 and SO-142 (R1 to R5, R10). Phases 2 and 3 keep their product contract here and get their own plan section when they start.

## Goal Capsule
- **Objective:** Stage One knows what is *in* each stage, not only where its windows sit. Lee can hand a whole stage to an AI tool in one keystroke, find any text he saw on any stage, and paste with the context of the stage he is working in.
- **Means:** reuse the two permissions the app already holds (Accessibility for text, Screen Recording for pixels) and capture on demand, never as a background recording. On-device only: Vision for OCR, Foundation Models where available. No cloud calls, no API keys.
- **Stop conditions:** the permission fixes in "Make Stage One work reliably" are not merged; a feature turns out to need a new macOS permission beyond "Paste from other apps"; capture costs more than the SO-130 performance budget.

## Product Contract

### Summary
Five features, shipped in this order:

1. **Stageshot.** Double-tap ⌥ (configurable). Stage One captures every window on stage: a picture of each, plus its text through Accessibility (including text scrolled out of view), its URL or file path, and any selection. It becomes one *context card* on the clipboard (images + Markdown) that pastes into Claude, ChatGPT, Codex, Slack or a doc, and can be dragged out of a small toast. Private windows (the Meeting mode list) are left out.
2. **Agent bridge.** New MCP tools and CLI commands on the existing `stage mcp` server: `get_stage_context` (the same card, as text plus image resources), `find` and `stageshot`. Claude Code or Codex can ask "what's on my Client work stage" without Lee pasting anything.
3. **Find inside windows.** The ⌘K bar also searches the text inside windows on every stage, parked ones included: titles, URLs, file names, then body text read through Accessibility, with Vision OCR on the thumbnail when an app exposes no text. Picking a hit switches to its stage, raises the window and flashes the match area.
4. **Smart paste.** A paste shelf per stage (⌥⌘V): the last clips copied while that stage was on, each remembering its source app, window, URL and stage. Switching stage switches the shelf. Paste options: plain, with source link, as a Markdown table (from a screenshot via OCR), or the latest stageshot.
5. **Searchable Rewind (opt-in).** Rewind snapshots also keep a small thumbnail and text index per window, so ⌘K can answer "where did I see invoice 2041 on Tuesday?" and Bring back that window. Off by default, same 7-day and 20 MB limits, private windows never indexed.

Later, optional: on-device stage names and one-line stage summaries with Apple's Foundation Models (macOS 26 with Apple Intelligence on), falling back to app and title heuristics.

### Problem Frame
- Apple's Stage Manager, and Stage One today, treat a stage as a set of window frames. What Lee needs from a stage is its content: the brief, the code, the page he was reading.
- Getting that content into an AI tool today means several screenshots and copy-pastes per window. Codex's Appshots (May 2026, ⌘⌘) solved this for one window inside one app; Stage One already groups windows into stages, so it can do it for the whole stage and for any tool.
- macOS 26 Spotlight already keeps a plain clipboard history, so a generic clipboard manager adds little. What it lacks is clips grouped by the work they came from.
- The app's main trouble so far has been permissions. Every feature here uses the two it already has, and each one still works partly if one permission is missing (text-only or picture-only cards).

### Requirements
- R1. One keystroke captures the stage on stage into a context card on the clipboard in under 1 second for 6 windows.
- R2. The card holds, per window: app, title, URL or file path, selection, visible and scrolled text (capped at 20k characters per window), and a picture; it pastes as images plus Markdown where the target accepts both, and as Markdown alone otherwise.
- R3. Windows on the private list are never captured, indexed or sent over MCP.
- R4. Without Screen Recording the card is text-only; without Accessibility it is picture-only; the toast says which and links to the fix.
- R5. `stage mcp` exposes `get_stage_context`, `find` and `stageshot` as read-only tools (no confirm prompt); `stage context [group]` and `stage find <text>` do the same on the command line.
- R6. ⌘K matches text inside windows of every stage within 300 ms on a warm index; choosing a hit brings its stage and window forward.
- R7. OCR runs only when Accessibility returns no useful text, only on demand, and only on-device.
- R8. Each stage keeps its own paste shelf of the last 20 clips with their source; clips older than 24 hours are dropped.
- R9. Searchable Rewind is off by default and, when on, stays within the existing Rewind limits.
- R10. Nothing leaves the Mac unless Lee pastes or an MCP client he configured asks.

### Scope Boundaries
- Not a screen recorder: no continuous capture or timeline video (Rewind AI, Recall and screenpipe territory, and Vision One's job).
- No cloud models, accounts or API keys; no built-in chat with an AI.
- No keystroke logging or Input Monitoring permission.
- No "share only this stage" screen sharing: it would need a virtual display driver. Meeting mode stays the answer.
- Smart paste does not replace Spotlight's clipboard history; it only reads the clipboard when the clipboard changes and Lee has allowed Stage One under Privacy & Security › Paste from other apps (macOS 26). Without that, the shelf records only clips taken with Stageshot.

### Open questions
- Deferred: hotkey for Stageshot. Default double-tap ⌥, because Codex already uses double-tap ⌘.
- Deferred: whether the shelf should also sync with Spotlight's clipboard history (no public API found).
- Blocking for SO-146 only: confirm on macOS 26 that polling `NSPasteboard.changeCount` does not raise the paste alert and that one "Always allow" covers background reads.

### Proposed backlog (E15 Smart layer)
| Story | Title | Priority | Size |
|---|---|---|---|
| SO-140 | Window text reader (AX text, caps, private filter) | P1 | M |
| SO-141 | Stageshot context card | P1 | M |
| SO-142 | Agent bridge: MCP and CLI context tools | P1 | S |
| SO-143 | Find inside windows in ⌘K | P1 | M |
| SO-144 | OCR fallback with Vision | P2 | S |
| SO-145 | Paste shelf per stage | P2 | M |
| SO-146 | Paste with source and paste as table | P2 | S |
| SO-147 | Searchable Rewind (opt-in) | P2 | M |
| SO-148 | On-device stage names and summaries | P3 | M |

## Planning Contract

### Key Technical Decisions
- KTD1. **Text comes from a pure collector over an abstract tree.** `StageOneCore` gets `TextCollector`, which walks any `TextNode` (role, subrole, value, title, children) with caps on nodes, depth, characters and time, skips secure fields, drops duplicates and joins lines. WindowKit only adapts `AXUIElement` to `TextNode`. This keeps the hard logic testable on CI without a Mac screen, as CLAUDE.md asks.
- KTD2. **Accessibility reads run off the main actor with a timeout.** Each app element gets `AXUIElementSetMessagingTimeout(0.25)` and each window a 150 ms walk budget, on a detached task. A hung app can then cost one window's text, not freeze the strip. Results hop back to the main actor.
- KTD3. **Chrome and Electron apps are asked for their tree.** Before reading, set `AXManualAccessibility` (Electron) and `AXEnhancedUserInterface` (Chromium) to true on the app element, as screen readers do, and restore `AXEnhancedUserInterface` afterwards because it slows some apps' window animations.
- KTD4. **URL and path come from standard attributes.** File path from the window's `AXDocument`; web URL from the first `AXWebArea`'s `AXURL`; selection from the focused element's `AXSelectedText`. No AppleScript (it needs the Automation permission per app).
- KTD5. **The card is one pasteboard item plus files on disk.** The item carries Markdown as `public.utf8-plain-text` and one contact-sheet PNG of all windows as `public.png`, because most chat boxes read only the first item. Each stageshot is also saved to `~/Library/Application Support/StageOne/Stageshots/<time>/` (`stage.md`, `window-1.jpg`, …), kept for 24 hours or the last 10, and the toast drags those files out. Writing the clipboard never triggers the macOS 26 paste alert; only reading does.
- KTD6. **Images cross the socket as file paths, not bytes.** `CommandReply` gains `context: StageContext?` (Codable, in Core) whose windows carry `imagePath`. `stage mcp` reads the JPEGs and returns them as MCP `image` content (base64, max 1280 px wide, at most 8 windows). The CLI socket protocol and size stay as they are.
- KTD7. **Two triggers, one action.** Double-tap ⌥ is detected from a global `flagsChanged` monitor by a pure `DoubleTapDetector` in Core (two clean ⌥ presses within 350 ms, no other key or modifier between). A normal shortcut, `LayoutShortcut.stageshot` (default ⌃⌥S, through Carbon like the others), works even when the monitor can't run. Double-tap can be turned off in Settings › Shortcuts.
- KTD8. **The private list is the one filter.** `PrivateList.isPrivate` (Meeting mode, SO-111) decides what is skipped in stageshots, `find` and MCP, whether or not Meeting mode is on. Skipped windows are named in the card as "1 private window left out".
- KTD9. **`find` in phase 1 reads live, no index.** `find` walks windows of every group with the same collector and caps (at most 40 windows, 2 s total), matching case- and diacritic-insensitively. The cached index and ⌘K UI are SO-143.

## Implementation Units

### U1. Text collector and stage context model (SO-140, pure)
- **Goal:** turn any accessibility-like tree into clean, capped text, and define the context card.
- **Requirements:** R2, R3
- **Dependencies:** none
- **Files:** `Sources/StageOneCore/StageContext.swift` (new: `TextNode`, `TextCollector`, `WindowContext`, `StageContext`, `StageContext.markdown()`), `Tests/StageOneCoreTests/StageContextTests.swift`
- **Approach:** depth-first walk; keep values of text roles (`AXStaticText`, `AXTextArea`, `AXTextField`, `AXHeading`, `AXLink` title, `AXCell` value); skip `AXSecureTextField` subtrees and hidden nodes; collapse whitespace; drop a line equal to the previous one; stop at 4,000 nodes, depth 60, 20,000 characters or the deadline and set `truncated`. Markdown: `## Stage: <group>` then `### <App> · <title>`, path or URL line, `> selection` block, fenced text, and a footer naming left-out private windows. Follow `MeetingMode.swift`'s style for value types.
- **Test Scenarios:** nested tree → lines in reading order; secure field under a form → its value absent; 30k characters → exactly 20k kept and `truncated`; repeated toolbar labels → one copy; node cap reached → stops and `truncated`; markdown for 2 windows plus 1 private → both headed sections and "1 private window left out"; a window with no text → section says "No text available (picture only)".
- **Verification:** `swift test --filter StageContextTests` green on CI.

### U2. Accessibility text reader (SO-140, WindowKit)
- **Goal:** read a live window into a `WindowContext`.
- **Requirements:** R2, R4
- **Dependencies:** U1
- **Files:** `Sources/WindowKit/WindowText.swift` (new), `Sources/WindowKit/AX.swift` (add `children`, `setMessagingTimeout`)
- **Approach:** `AXNode: TextNode` wrapper (`@unchecked Sendable`); KTD2 timeout and detached task; KTD3 flags; KTD4 attributes. Returns nil text with a reason when Accessibility is not trusted.
- **Test Scenarios:** no unit test (needs live apps). Substitute: a `stage context --json` run on Lee's Mac against TextEdit, Safari, VS Code and Slack, checked by eye; recorded in the PR.
- **Verification:** builds on CI; manual run above.

### U3. Stageshot capture and card (SO-141)
- **Goal:** one keystroke puts the stage on the clipboard and shows a toast.
- **Requirements:** R1, R2, R3, R4
- **Dependencies:** U1, U2
- **Files:** `Sources/StageOneApp/StageshotService.swift` (new), `Sources/WindowKit/Thumbnails.swift` (add `capture(ids:maxWidth:)` at full quality), `Sources/StageOneCore/StageContext.swift` (contact-sheet layout math: `SheetLayout.frames(for sizes:, width:)`), `Sources/StageOneApp/Toast.swift` (thumbnail row and drag), `Tests/StageOneCoreTests/StageContextTests.swift`
- **Approach:** windows of the active group minus private ones; text and pictures captured concurrently; write files (KTD5), prune old folders, put the pasteboard item, show "Stage copied: N windows" with what was left out and why (no Screen Recording → "text only", no Accessibility → "pictures only", each with an Open Settings action from `PermissionGuide`).
- **Test Scenarios (pure parts):** sheet layout of 1, 3 and 7 windows fits the width with equal gutters and keeps aspect ratios; pruning keeps the newest 10 and drops folders older than 24 h.
- **Verification:** CI green; on a Mac, 6 windows copy in under 1 s (timed with `os_signpost` in the PR), and pasting into TextEdit gives Markdown, into Preview gives the sheet.

### U4. Triggers (SO-141)
- **Goal:** double-tap ⌥ and ⌃⌥S both run Stageshot.
- **Requirements:** R1
- **Dependencies:** U3
- **Files:** `Sources/StageOneCore/Shortcuts.swift` (add `.stageshot`, default ⌃⌥S, conflict check; leave it out of `layouts` like `.commandBar`), `Sources/StageOneCore/DoubleTap.swift` (new), `Sources/StageOneApp/LayoutHotKeys.swift`, `Sources/StageOneApp/StageshotService.swift`, `Sources/StageOneApp/SettingsWindow.swift` (toggle), `Tests/StageOneCoreTests/ShortcutTests.swift`, `Tests/StageOneCoreTests/DoubleTapTests.swift`
- **Approach:** KTD7; the detector takes `(modifiers, isKeyDown, time)` events and returns `.fire` once.
- **Test Scenarios:** ⌥ down-up-down-up within 350 ms → fires once; 400 ms gap → nothing; ⌥ then ⌘ → nothing; ⌥⌥ while holding ⇧ → nothing; a key press between → nothing; triple tap → fires once; ⌃⌥S conflicts with an existing layout shortcut → reported.
- **Verification:** tests green; Settings shows both.

### U5. Agent bridge (SO-142)
- **Goal:** agents and the CLI can read a stage and search window text.
- **Requirements:** R3, R5, R10
- **Dependencies:** U1, U2, U3
- **Files:** `Sources/StageOneCore/Command.swift` (`.context(group: String?)`, `.find(String)`, `.stageshot`; `CommandReply.context`, `CommandReply.hits`), `Sources/StageOneCore/MCP.swift` (three read-only tools, image content), `Sources/StageOneApp/CommandRouter.swift`, `Sources/stage/Commands.swift` (`stage context [group] [--json]`, `stage find <text>`), `Sources/stage/MCP.swift` (load image paths), `Tests/StageOneCoreTests/MCPTests.swift`, `docs/BACKLOG.md`
- **Approach:** tools have `changesDesk: false` so they run without the confirm toast; `stageshot` over MCP returns the card but does not touch the clipboard unless `copy` is "true". `find` per KTD9 returns group, app, title and a 120-character snippet per hit. Image loading sits behind a closure so `MCPServer` stays pure and testable. No `stageone://` link reads the screen: a web page could trigger it.
- **Test Scenarios:** `tools/list` includes the three tools with `readOnlyHint` true; `get_stage_context` with a fake reply of 2 windows → one text item plus 2 image items with `image/jpeg`; a missing image file → text only, no error; `find` with empty text → invalid-argument error; `find` hits → text list and `structuredContent.hits`; group name fuzzy-matched like `restore_scene`.
- **Verification:** MCP tests green; on a Mac, Claude Code with `stage mcp` configured answers "what's on my stage" with the window list.

## Verification Contract
- `swift build && swift test` on the macos-15 CI workflow for every PR (cloud threads have no Swift toolchain).
- Manual checks on Lee's Mac through Remote Control, listed per unit, after the reliability thread's permission fixes are merged.
- SO-130 budget still holds: no new timers or monitors run when Stageshot is idle besides the ⌥ flags monitor.

## Definition of Done
- SO-140, SO-141 and SO-142 merged as three PRs in that order, each titled `SO-xxx: <title>`, each with green CI.
- E15 stories in `docs/BACKLOG.md` ticked for what shipped.
- Nothing captured from a private window in any output, checked by the U1 test and one manual run.
- No abandoned attempts left in the diffs.

## Sources
- Codex Appshots: https://pasqualepillitteri.it/en/news/3135/codex-appshots-command-command-mac and https://9to5mac.com/2026/05/21/codex-for-mac-updated-with-new-appshots-feature-that-instantly-gives-chat-context/
- macOS pasteboard privacy: https://mjtsai.com/blog/2025/05/12/pasteboard-privacy-preview-in-macos-15-4 and https://developer.apple.com/documentation/appkit/nspasteboard/accessbehavior-swift.enum/ask.md
- Spotlight clipboard history in macOS 26: https://www.macrumors.com/2025/11/04/more-spotlight-clipboard-settings-macos-26-1/
- Vision document recognition: https://developer.apple.com/documentation/vision/recognizedocumentsrequest.md
- Foundation Models image input and Vision tools (WWDC26): https://developer.apple.com/videos/play/wwdc2026/237/
