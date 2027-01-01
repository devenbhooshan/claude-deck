import AppKit

let suites: [(String, () -> Void)] = [
    ("Models", modelTests), ("Format & palette", formatTests), ("Navigation", navTests),
    ("Terminal matching", terminalTests), ("Safety", safetyTests), ("Markdown", markdownTests), ("Export", exportTests),
    ("Notifications", notificationTests), ("Transcript writer", writerTests), ("File watcher", watcherTests),
    ("Paths", pathTests), ("Tail reader", tailTests), ("Transcript parser", parserTests),
    ("Session loading", loaderTests), ("Fresh records", recordTests), ("Attachment purge", purgeTests), ("Permission requests", pendingTests), ("Attachments", attachmentTests),
    ("Tool style", toolStyleTests), ("Renderer", rendererTests), ("Text view", textViewTests),
    ("Skills", skillTests), ("Slash commands", commandTests), ("Command kinds", commandKindTests), ("Commands in Deck", deckCommandTests), ("Command panels", commandPanelTests), ("Plan usage", planUsageTests), ("Diffs", diffTests), ("claude command", claudeCLITests),
    ("Activity", activityTests), ("Activity index", activityIndexTests), ("Activity summaries", activitySummaryTests), ("Search", searchTests),
    ("Background tasks", backgroundTaskTests), ("Unread replies", unreadTests), ("Policies", policyTests), ("Policy history & suggestions", policyHistoryTests), ("Policy files & hook", policyIOTests), ("File links", fileLinkTests), ("Earlier history", historyTests), ("Markdown editor", markdownEditorTests), ("Drafts", draftTests), ("Message history", messageHistoryTests), ("Image zoom", imageZoomTests), ("Image zoom input", imageZoomInputTests), ("Routines", routineTests), ("Coordination", coordinationTests), ("CI status", ciStatusTests),
    ("Screenshot attach", screenshotAttachTests), ("Snippets", snippetTests), ("Snippet suggestions", snippetSuggestionTests),
    ("Task board edits", taskBoardTests), ("Fleet digest", fleetDigestTests),
    ("Background agents", backgroundAgentTests), ("Daily budget", dailyBudgetTests), ("Session icons", sessionIconTests),
    ("Deck-run sessions", headlessTests), ("Deck-run list", deckRunTests), ("Deck-run surroundings", deckRunSurroundTests), ("Shell PATH", shellPathTests), ("Deck-run loading", deckRunLoaderTests), ("Permission modes", permissionModeTests), ("Office", officeTests), ("Office labels", officeLabelTests), ("Office movement", officeMovementTests),
    ("Deck terminal", deckTerminalTests), ("Terminal MCP", terminalMCPTests), ("Working-on bar", workBarTests), ("Terminal redraws", terminalRedrawTests),
]
for (name, run) in suites {
    print("• \(name)")
    run()
}
print("\n\(checks) checks, \(failures) failed")
exit(failures == 0 ? 0 : 1)
