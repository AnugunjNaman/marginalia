# Design

A calm reading tool that feels physical when touched. Adapted from the D3 Motion token set for native SwiftUI.

**Idea:** the name is the layout. On a wide window an open item is a reading column with a real margin beside it. Quotes that back each result, and the user's own notes, sit in the margin level with what they refer to. On a narrow window or iPhone the margin folds inline.

## Rules

- Use `Theme`, `TypeStyle`, `Radius`, `Space` and `Motion`. No raw colours, no one-off font sizes, no linear or ease animations for movement.
- Neutral surfaces. Ink (`Theme.text`) for primary buttons. A category's accent appears only in its small mark, the sidebar selection's mark, and thin highlights.
- Nested corners are concentric: inner = outer − padding.
- One hairline or a fill separates things, not both plus a shadow. No boxes inside boxes.
- Numbers that change use `.monospacedDigit()` and `.contentTransition(.numericText())`.
- Movement explains something: the sidebar pill stretches between categories, the plus panel shows where a link will go before you press Return, the recorder morphs through its steps. Nothing loops except the reading shimmer and the live waveform, and both stop when off screen.
- Reduce Motion turns movement into short fades. Everything works by keyboard and VoiceOver. Hit targets on iPhone are at least 44 pt.
- Light, dark and system appearance are all first class. Check every screen in both.

## Words

- **Title Case for every label:** buttons, menu items, headings, section names, sidebar rows, tabs, settings rows, field labels, switch labels, window and sheet titles, empty-state headings, and context menus. "Add to Library", "Free Up Space", "Use for My Research". Capitalize the first and last words and everything except a, an, the, and, but, or, nor, for, of, to, in, on, at, by, from, with, as. Keep proper forms such as arXiv, OpenAI, iCloud, PDF and BibTeX.
- **Sentence case only for full sentences and prose:** help text, messages, toasts, errors, placeholders and content.
- Plain verbs, no jargon. Say what happened and what to do next.
- Section names: Summary, Core Idea, What's New, Main Results, Limitations, Use for My Research, My Notes. For ideas: Problem, Approach, Closest Prior Work, How to Test It, Open Questions, References, What You Said.
- Titles of papers, posts and articles keep the capitalization of their source. Tags are lowercase.
- Never show: stage names, IDs, JSON, model jargon, "Oops", exclamation marks.
- Empty states say what goes there and offer the action.

## Choosing References

Select puts a circle in front of every row and a bar under the list. Clicking a row then ticks it instead of opening it. On the Mac, Command and Shift clicks work as in any list, Space ticks the open row, and Escape stops. Ticks stay when the list changes, so one file can hold papers, posts and tweets. Ideas and the user's own files have no source to cite and are dimmed. The file is sorted by key and no two keys are the same (`Citation.file`).

## PDFs

The PDF is a main reading surface, not an attachment preview. It opens inside the app in place of the summary, fits the width, scrolls continuously and stays sharp at every zoom level. It has find in document, an outline and page thumbnails where the file has them, a page indicator, working links, text selection with copy and Add to Notes, and it reopens where you left off. In dark mode the default is a comfortable dark page with an Original Colors switch, and figures stay legible in both.
