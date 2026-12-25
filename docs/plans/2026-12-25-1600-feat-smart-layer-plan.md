---
title: Smart layer: stage context, find and smart paste
date: 2026-12-25
type: feat
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-brainstorm
---

# Smart layer: stage context, find and smart paste

Brainstorm output (ce-brainstorm). Product decisions only; the Planning Contract and units come in `ce-plan`.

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

## Sources
- Codex Appshots: https://pasqualepillitteri.it/en/news/3135/codex-appshots-command-command-mac and https://9to5mac.com/2026/05/21/codex-for-mac-updated-with-new-appshots-feature-that-instantly-gives-chat-context/
- macOS pasteboard privacy: https://mjtsai.com/blog/2025/05/12/pasteboard-privacy-preview-in-macos-15-4 and https://developer.apple.com/documentation/appkit/nspasteboard/accessbehavior-swift.enum/ask.md
- Spotlight clipboard history in macOS 26: https://www.macrumors.com/2025/11/04/more-spotlight-clipboard-settings-macos-26-1/
- Vision document recognition: https://developer.apple.com/documentation/vision/recognizedocumentsrequest.md
- Foundation Models image input and Vision tools (WWDC26): https://developer.apple.com/videos/play/wwdc2026/237/
