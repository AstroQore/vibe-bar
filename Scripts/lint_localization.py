#!/usr/bin/env python3
"""Fail when a migrated surface grows a new hardcoded user-facing string.

A localization pass that is only enforced by review lasts until the next
PR. This is the enforcement: every file listed in `MIGRATED` has been
through the pass, and from now on a `Text("Refresh")` in one of them is
an error rather than a thing someone notices six months later when the
Chinese build has an English word in the middle of a card.

**This does not match on regexes over a line.** The first version did,
and it reported clean while the screen showed English: a pattern anchored
to "literal immediately after a known initializer" sees `Text("Refresh")`
but not `Label(busy ? "Importing…" : "Import now", …)`, not
`sectionLabel("REAL TOKENS")`, and not an argument that wrapped onto the
next line. A lint that is trusted and wrong is worse than no lint.

So this scans the file properly: a small Swift lexer walks every string
literal, tracking the enclosing call and the argument label it sits
under. A literal is user-facing when the call it belongs to renders text
— a SwiftUI initializer, a text modifier, or one of this codebase's own
label-producing helpers, which are *derived from the source* rather than
listed here so the list cannot go stale — and when its argument label is
not one of the identifier-shaped ones (`systemImage:` is an SF Symbol,
never copy).

What is allowed, and why each is not a loophole:

  * A term in vibe-bar-i18n's `catalog/_glossary.json`. Company, SubProvider,
    product, model and harness names are identifiers, not copy —
    `AGENTS.md` § 7.1 — and translating one makes two surfaces disagree
    about what a thing is called. The list is data so the app, the
    cross-platform client, the lint and a translator all read one file.
  * A literal with no letters at all: "·", "—", "%", "$".
  * A per-file exception in `ALLOWED`, each of which carries its reason.

Run:
    Scripts/lint_localization.py            # report and exit non-zero
    Scripts/lint_localization.py --list     # print the migrated manifest
    Scripts/lint_localization.py --helpers  # print the derived helper set
"""
import json
import os
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
# The never-translate list is data in the shared catalogue repository, which
# SwiftPM checks out on the first `swift build`; the lint reads it from there
# so the app cannot carry a second copy that drifts.
# `VIBEBAR_I18N_CATALOG` names the catalogue directory of a local checkout of
# the shared repository instead, for a tree that consumes the package by path
# while a change to both is in flight.
GLOSSARY = (
    pathlib.Path(os.environ["VIBEBAR_I18N_CATALOG"]) / "_glossary.json"
    if os.environ.get("VIBEBAR_I18N_CATALOG")
    else ROOT / ".build/checkouts/vibe-bar-i18n/catalog/_glossary.json"
)

# Files that have been through the localization pass. Adding a file here
# is a promise that every user-facing string in it goes through `L10n`;
# `LocalizationLintTests` runs this over exactly this list on every
# `swift test`.
MIGRATED = [
    "Sources/VibeBarApp/Views/DetailPopoverShell.swift",
    "Sources/VibeBarApp/Views/QuotaResetJournalView.swift",
    "Sources/VibeBarApp/Views/ChatGPTChatViews.swift",
    "Sources/VibeBarApp/Views/BrowserSelectionView.swift",
    "Sources/VibeBarApp/Views/BrowserDataAccessView.swift",
    "Sources/VibeBarApp/Views/PermissionsSettingsSection.swift",
    "Sources/VibeBarApp/Views/OverviewQuotaGranularityPicker.swift",
    "Sources/VibeBarApp/Views/StudioSelectionOutline.swift",
    "Sources/VibeBarCore/Models/QuotaError.swift",
    "Sources/VibeBarApp/Views/ExitRegionGuardRow.swift",
    "Sources/VibeBarCore/Models/ServiceStatus.swift",
    "Sources/VibeBarCore/Models/ResetHistoryComparison.swift",
    "Sources/VibeBarCore/Utilities/ResetCountdownFormatter.swift",
    "Sources/VibeBarCore/Utilities/ResetTimeFormat.swift",
    "Sources/VibeBarCore/Utilities/QuotaFreshnessLabel.swift",
    "Sources/VibeBarApp/Views/EmptyStateView.swift",
    "Sources/VibeBarApp/Views/CostSummaryRow.swift",
    "Sources/VibeBarApp/Views/QuotaBucketView.swift",
    "Sources/VibeBarApp/Views/QuotaForecastRow.swift",
    "Sources/VibeBarApp/Views/UpcomingResets.swift",
    "Sources/VibeBarApp/Views/UsagePaceRow.swift",
    "Sources/VibeBarApp/Views/ServiceStatusCard.swift",
    "Sources/VibeBarApp/Views/SectionRefreshButton.swift",
    "Sources/VibeBarApp/Views/ModelRankingList.swift",
    "Sources/VibeBarApp/Views/TopModelTile.swift",
    "Sources/VibeBarApp/Views/Onboarding/OnboardingView.swift",
    "Sources/VibeBarApp/Views/Workbench/WorkbenchPlaceholderPage.swift",
    "Sources/VibeBarApp/Views/Workbench/WorkbenchRootView.swift",
    "Sources/VibeBarApp/Views/Workbench/ResetsPage.swift",
    "Sources/VibeBarApp/Views/Workbench/ResetCreditsRecordCard.swift",
    "Sources/VibeBarApp/Views/ResetCreditsViews.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageStatsPage.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageHeroCards.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageFiltersBar.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageTrendChartView.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageDashboardComponents.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageRankingCard.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageHeatmapCard.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageSessionCards.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageSkillsToolsCards.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageHealthCards.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageMixCards.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageRequestsCard.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageSpeedCard.swift",
    "Sources/VibeBarApp/Views/Workbench/UsageQuotaSection.swift",
    "Sources/VibeBarApp/Controllers/UsageStatsViewModel.swift",
    "Sources/VibeBarApp/Views/PopoverRoot.swift",
    "Sources/VibeBarSyncKit/Quota/QuotaPaceForecast.swift",
    "Sources/VibeBarCore/Models/CostSnapshot.swift",
    "Sources/VibeBarApp/Views/Onboarding/OnboardingStepViews.swift",
    "Sources/VibeBarApp/Views/LanguageSettingsSection.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionListView.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionManagerPage.swift",
    "Sources/VibeBarApp/Views/Workbench/FilterPicker.swift",
    "Sources/VibeBarApp/Views/Workbench/TranscriptView.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionHarnessRail.swift",
    "Sources/VibeBarApp/Views/Workbench/WorkbenchSecondaryColumn.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionRowText.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionConversationView.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionConversationRows.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionConversationOutline.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionOutlineTable.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionRichTextView.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionRichTextBuilder.swift",
    "Sources/VibeBarApp/Controllers/SessionPageModels.swift",
    "Sources/VibeBarApp/Controllers/SessionManagerModel.swift",
    "Sources/VibeBarApp/Controllers/SkillsManagerModel.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillsManagerPage.swift",
    "Sources/VibeBarApp/Views/Workbench/SharedSkillDiscoveryRow.swift",
    "Sources/VibeBarApp/Views/Workbench/LibraryManagerPage.swift",
    "Sources/VibeBarApp/Views/Workbench/LibraryMCPPage.swift",
    "Sources/VibeBarApp/Views/Workbench/LibraryInstructionsPage.swift",
    "Sources/VibeBarApp/Views/Workbench/LibraryResourceSheets.swift",
    "Sources/VibeBarApp/Views/Workbench/LibraryResourcesPage.swift",
    "Sources/VibeBarApp/Controllers/AgentLibraryManagerModel+Resources.swift",
    "Sources/VibeBarApp/Controllers/AgentLibraryManagerModel.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillListRow.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillGroupViews.swift",
    "Sources/VibeBarApp/Views/Workbench/WorkbenchListParts.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillWiringView.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillCopiesView.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillCopiesSheet.swift",
    "Sources/VibeBarApp/Controllers/SkillCopiesDetailModel.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillDiscoverSheet.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillImportSheet.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillBackupsSheet.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillTidySheet.swift",
    "Sources/VibeBarApp/Controllers/SkillTidyModel.swift",
    "Sources/VibeBarApp/Views/SettingsSidebarView.swift",
    "Sources/VibeBarApp/Views/MCPSettingsSection.swift",
    "Sources/VibeBarApp/Views/MiniWindowsSettingsSection.swift",
    "Sources/VibeBarApp/Views/LayoutStudioView.swift",
    "Sources/VibeBarApp/Views/ScaledPreview.swift",
    "Sources/VibeBarApp/Controllers/GrokDesktopHookController.swift",
    "Sources/VibeBarApp/Controllers/LayoutStudioWindowController.swift",
    "Sources/VibeBarApp/Views/PricingSettingsSection.swift",
    "Sources/VibeBarApp/Views/RemoteSettingsSection.swift",
    "Sources/VibeBarApp/Views/DeviceSyncSettingsSection.swift",
    "Sources/VibeBarApp/Views/DeviceSyncSheets.swift",
    "Sources/VibeBarApp/Views/DeviceSyncDeviceCards.swift",
    "Sources/VibeBarCore/DeviceSync/DeviceSyncDisplay.swift",
    "Sources/VibeBarCore/DeviceSync/DeviceSyncSurfaces.swift",
    "Sources/VibeBarCore/DeviceSync/OfficialRelay/DeviceSyncOfficialPresentation.swift",
    "Sources/VibeBarApp/Views/DeviceSyncStatusViews.swift",
    "Sources/VibeBarApp/Views/Workbench/DeviceSyncLibraryViews.swift",
    "Sources/VibeBarApp/Views/Workbench/RemoteSessionPane.swift",
    "Sources/VibeBarApp/Views/MiscProviderSettingsSection.swift",
    "Sources/VibeBarApp/Views/SettingsView.swift",
    "Sources/VibeBarApp/Views/CompanySettingsPage.swift",
    "Sources/VibeBarApp/Views/ConsoleCreditSettingsRow.swift",
    "Sources/VibeBarApp/Views/EInkDisplaysSettingsSection.swift",
    "Sources/VibeBarApp/Views/EInkDisplayPanel.swift",
    "Sources/VibeBarApp/Views/EInkCreateGroupSheet.swift",
    "Sources/VibeBarApp/Views/EInkContentPicker.swift",
    "Sources/VibeBarApp/Views/EInkScreenArrangementView.swift",
    "Sources/VibeBarApp/Views/EInkGroupPageStudio.swift",
    "Sources/VibeBarApp/Views/EInkApiKeyField.swift",
    "Sources/VibeBarApp/Views/EInkPreviewView.swift",
    "Sources/VibeBarApp/Views/EInkSlidesEditor.swift",
    "Sources/VibeBarApp/Views/EInkDeviceFrame.swift",
    "Sources/VibeBarApp/Views/EInkStudioInspector.swift",
    "Sources/VibeBarApp/Views/EInkStudioStage.swift",
    "Sources/VibeBarCore/Models/AppSettings.swift",
    "Sources/VibeBarSyncKit/Quota/DisplayMode.swift",
    "Sources/VibeBarCore/Models/MenuBarSettings.swift",
    "Sources/VibeBarCore/Models/MiscProviderSettings.swift",
    "Sources/VibeBarCore/Models/PreferredTerminal.swift",
    "Sources/VibeBarCore/Models/PrimaryProviderRouteHealth.swift",
    "Sources/VibeBarCore/Models/PrimaryProviderSourcePlanner.swift",
    "Sources/VibeBarCore/Models/UpdateChannel.swift",
    "Sources/VibeBarApp/Views/HeaderView.swift",
    "Sources/VibeBarApp/Views/QuotaGroupCard.swift",
    "Sources/VibeBarApp/Views/QuotaHistoryChartView.swift",
    "Sources/VibeBarApp/Views/OverviewQuotaHistoryCard.swift",
    "Sources/VibeBarApp/Views/OverviewUsageMixCard.swift",
    "Sources/VibeBarApp/Views/ResetHistoryCompareView.swift",
    "Sources/VibeBarApp/Views/FillTimelineChart.swift",
    "Sources/VibeBarApp/Views/CostHistoryView.swift",
    "Sources/VibeBarApp/Views/ChartBrushNavigator.swift",
    "Sources/VibeBarApp/Views/UsageActivityView.swift",
    "Sources/VibeBarApp/Views/YearlyContributionHeatmapView.swift",
    "Sources/VibeBarApp/Views/MiniQuotaWindowView.swift",
    "Sources/VibeBarApp/Views/MiniCanvasView.swift",
    "Sources/VibeBarApp/Views/MiniCanvasStage.swift",
    "Sources/VibeBarApp/Views/MiniCanvasInspector.swift",
    "Sources/VibeBarApp/Views/MenuBarNativeStage.swift",
    "Sources/VibeBarApp/Views/MenuBarNativeRenderer.swift",
    "Sources/VibeBarApp/Views/MenuBarDefaultStage.swift",
    "Sources/VibeBarCore/Services/UsagePace.swift",
    "Sources/VibeBarCore/Services/SubscriptionWindowProgress.swift",
    "Sources/VibeBarCore/Models/CostChartGranularity.swift",
    "Sources/VibeBarCore/Models/UsageHeatmap+Activity.swift",
    "Sources/VibeBarApp/Views/MiniWindowAltLayouts.swift",
    "Sources/VibeBarApp/Views/MiscProvidersPage.swift",
    "Sources/VibeBarApp/Views/RemoteMachinesPage.swift",
    "Sources/VibeBarApp/Views/MenuBarComposerEditor.swift",
    "Sources/VibeBarApp/Views/MenuBarStripStage.swift",
    "Sources/VibeBarApp/Views/MenuBarStageView.swift",
    "Sources/VibeBarApp/Views/MenuBarStripView.swift",
    "Package.swift",
    "Sources/VibeBarApp/Controllers/AgentLibraryManagerModel+Hooks.swift",
    "Sources/VibeBarApp/Controllers/SessionInsightsController.swift",
    "Sources/VibeBarApp/Controllers/SessionMarkdownExporter.swift",
    "Sources/VibeBarApp/QuotaAlertNotifier.swift",
    "Sources/VibeBarApp/Views/MemorySettingsSection.swift",
    "Sources/VibeBarApp/Views/ModelEndpointsSettingsSection.swift",
    "Sources/VibeBarApp/Views/QuotaAlertsSettingsSection.swift",
    "Sources/VibeBarApp/Views/SessionInsightSettingsSection.swift",
    "Sources/VibeBarApp/Views/Workbench/LibraryBlockViews.swift",
    "Sources/VibeBarApp/Views/Workbench/LibraryHookViews.swift",
    "Sources/VibeBarApp/Views/Workbench/LibraryProvidedViews.swift",
    "Sources/VibeBarApp/Views/Workbench/MemoryPage.swift",
    "Sources/VibeBarApp/Views/Workbench/MemoryBrowseViews.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionInsightViews.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillDiagnosticsSection.swift",
    "Sources/VibeBarApp/Views/ModelEndpointLabels.swift",
    "Sources/VibeBarApp/Views/QuotaCountdownText.swift",
    "Sources/VibeBarApp/Views/Workbench/LibraryLabels.swift",
    "Sources/VibeBarApp/Views/Workbench/MemoryLabels.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionInsightLabels.swift",
    "Sources/VibeBarApp/Views/Workbench/SessionPageLabels.swift",
    "Sources/VibeBarApp/Views/Workbench/SkillUpdateLabels.swift",
]



class Failure(SystemExit):
    pass


# ---------------------------------------------------------------- lexing

IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


class Literal:
    __slots__ = ("text", "line", "callee", "is_modifier", "receiver", "label")

    def __init__(self, text, line, callee, is_modifier, receiver, label):
        self.text = text
        self.line = line
        self.callee = callee
        self.is_modifier = is_modifier
        self.receiver = receiver
        self.label = label


def scan(source: str):
    """Every string literal in `source`, with the call context around it.

    Handles line and (nested) block comments, triple-quoted multi-line strings,
    `#"…"#` raw strings, escapes, and `\\(…)` interpolation — an
    interpolated literal is consumed whole rather than recursed into, so
    `"\\(n) left"` is reported as one literal and still flagged.
    """
    literals = []
    # One frame per open `(`; a frame records what is being called and the
    # argument label the cursor currently sits under.
    frames = [{"callee": None, "modifier": False, "receiver": None,
               "label": None, "expect": False}]
    index = 0
    line = 1
    length = len(source)
    block_depth = 0

    while index < length:
        char = source[index]

        if char == "\n":
            line += 1
            index += 1
            continue

        if block_depth:
            if source.startswith("*/", index):
                block_depth -= 1
                index += 2
            elif source.startswith("/*", index):
                block_depth += 1
                index += 2
            else:
                index += 1
            continue

        if source.startswith("//", index):
            end = source.find("\n", index)
            index = length if end == -1 else end
            continue

        if source.startswith("/*", index):
            block_depth = 1
            index += 2
            continue

        # Raw strings: #"…"#, ##"…"##
        if char == "#":
            hashes = 0
            probe = index
            while probe < length and source[probe] == "#":
                hashes += 1
                probe += 1
            if probe < length and source[probe] == '"':
                start_line = line
                terminator = '"' + "#" * hashes
                if source.startswith('"""', probe):
                    terminator = '"""' + "#" * hashes
                    probe += 3
                else:
                    probe += 1
                end = source.find(terminator, probe)
                end = length if end == -1 else end
                body = source[probe:end]
                line += body.count("\n")
                literals.append(_literal(body, start_line, frames))
                index = end + len(terminator)
                continue

        if source.startswith('"""', index):
            start_line = line
            end = source.find('"""', index + 3)
            end = length if end == -1 else end
            body = source[index + 3:end]
            line += body.count("\n")
            literals.append(_literal(body, start_line, frames))
            index = end + 3
            continue

        if char == '"':
            start_line = line
            index += 1
            body = []
            depth = 0  # interpolation nesting
            while index < length:
                current = source[index]
                if current == "\\" and index + 1 < length:
                    if source[index + 1] == "(":
                        depth += 1
                        body.append("\\(")
                        index += 2
                        continue
                    body.append(source[index:index + 2])
                    index += 2
                    continue
                if depth:
                    if current == "(":
                        depth += 1
                    elif current == ")":
                        depth -= 1
                    elif current == "\n":
                        line += 1
                    body.append(current)
                    index += 1
                    continue
                if current == '"':
                    index += 1
                    break
                if current == "\n":
                    line += 1
                body.append(current)
                index += 1
            literals.append(_literal("".join(body), start_line, frames))
            continue

        if char == "(":
            callee, modifier, receiver = _callee_before(source, index)
            frames.append(
                {"callee": callee, "modifier": modifier, "receiver": receiver,
                 "label": None, "expect": True}
            )
            index += 1
            continue

        if char == ")":
            if len(frames) > 1:
                frames.pop()
            index += 1
            continue

        if char in "[{":
            frames.append(
                {"callee": None, "modifier": False, "receiver": None,
                 "label": None, "expect": False}
            )
            index += 1
            continue

        if char in "]}":
            if len(frames) > 1:
                frames.pop()
            index += 1
            continue

        if char == ",":
            frames[-1]["label"] = None
            frames[-1]["expect"] = True
            index += 1
            continue

        match = IDENTIFIER.match(source, index)
        if match:
            if frames[-1]["expect"]:
                after = match.end()
                while after < length and source[after] in " \t":
                    after += 1
                if after < length and source[after] == ":" and not source.startswith("::", after):
                    frames[-1]["label"] = match.group(0)
                frames[-1]["expect"] = False
            index = match.end()
            continue

        if char not in " \t":
            frames[-1]["expect"] = False
        index += 1

    return literals


def _literal(text, line, frames):
    frame = frames[-1]
    return Literal(
        text, line, frame["callee"], frame["modifier"], frame["receiver"],
        frame["label"],
    )


def _callee_before(source, paren_index):
    """`(name, followed_a_dot, receiver)` for the call opening at `(`."""
    probe = paren_index - 1
    while probe >= 0 and source[probe] in " \t\n":
        probe -= 1
    end = probe + 1
    while probe >= 0 and (source[probe].isalnum() or source[probe] == "_"):
        probe -= 1
    name = source[probe + 1:end]
    if not name or not (name[0].isalpha() or name[0] == "_"):
        return None, False, None
    while probe >= 0 and source[probe] in " \t\n":
        probe -= 1
    if probe < 0 or source[probe] != ".":
        return name, False, None
    probe -= 1
    while probe >= 0 and source[probe] in " \t\n":
        probe -= 1
    end = probe + 1
    while probe >= 0 and (source[probe].isalnum() or source[probe] == "_"):
        probe -= 1
    return name, True, source[probe + 1:end] or None


# ------------------------------------------------------------- the rules

# SwiftUI initializers whose leading arguments are text the user reads.
UI_CALLS = {
    "Text", "Button", "Toggle", "Picker", "Label", "TextField", "SecureField",
    "TextEditor", "Section", "Stepper", "Link", "Menu", "GroupBox",
    "DisclosureGroup", "NavigationLink", "Slider", "ProgressView", "Tab",
    "Alert", "Toast",
}

# Text-bearing modifiers. `.tag` is deliberately absent: it carries a
# selection identity, not copy.
UI_MODIFIERS = {
    "help", "navigationTitle", "navigationSubtitle", "alert",
    "confirmationDialog", "accessibilityLabel", "accessibilityValue",
    "accessibilityHint", "searchable", "badge",
}

# Argument labels this codebase passes copy through, whatever the callee.
COPY_ARGUMENTS = {
    "title", "subtitle", "message", "help", "caption", "placeholder",
    "titleOverride", "emptyMessage", "emptyMessageOverride", "label",
    "heatmapTitleOverride", "prompt", "detail", "headline", "verdict",
    "detected", "web", "missing", "text", "value", "summary", "footer",
    "toolName",
}

# Argument labels that are never copy, even inside a text-rendering call.
# `systemImage:` is an SF Symbol name; `tag:`/`id:` are identities.
IDENTIFIER_ARGUMENTS = {
    "systemImage", "systemName", "image", "icon", "id", "tag", "key", "forKey", "table",
    "bundle", "forResource", "withExtension", "named", "identifier",
    "separator", "format", "comment", "scheme", "host", "path", "rawValue",
    "toolNameOverride", "forGroupName", "bucketId", "accountId", "command",
}

# Return types that mark a helper as producing something the user reads.
VIEW_RETURNS = re.compile(r"->\s*(some\s+View|Text|AnyView|String|LocalizedStringKey)\b")


def _resolve(relative) -> pathlib.Path:
    path = pathlib.Path(relative)
    return path if path.is_absolute() else ROOT / path


def derived_helpers(files) -> set:
    """This codebase's own label-producing helpers, read out of the source.

    `sectionLabel("REAL TOKENS · SELECTED RANGE")` is as much a visible
    string as `Text(...)`, and there are enough of these — `detailText`,
    `hintLabel`, `metric`, `summaryRow`, `messageRow` — that a hand-kept
    list would be stale within a release. Any function that takes a
    `String` and returns a view or a string is treated as one.
    """
    helpers = set()
    for relative in files:
        path = _resolve(relative)
        if not path.exists():
            continue
        source = path.read_text()
        for match in re.finditer(r"\bfunc\s+([A-Za-z_]\w*)\s*(?:<[^>]*>)?\s*\(", source):
            depth, index = 1, match.end()
            while index < len(source) and depth:
                if source[index] == "(":
                    depth += 1
                elif source[index] == ")":
                    depth -= 1
                index += 1
            parameters = source[match.end():index - 1]
            tail = source[index:index + 80]
            if "String" in parameters and VIEW_RETURNS.search(tail):
                helpers.add(match.group(1))
    # A function *named* for an identifier builds identity, not copy, however
    # much its signature looks like a label helper's. `OverviewQuotaCurve.id`
    # takes three strings and returns one, so inferring from the shape alone
    # made every `id("blank-\(n)")` in the manifest a finding. These are the
    # same names `IDENTIFIER_ARGUMENTS` already trusts as an argument label.
    return helpers - IDENTIFIER_ARGUMENTS


# Members whose value *is* copy. A literal returned from one of these is
# rendered without ever being passed to anything, which is how
# `case .up: return "Up"` sat in a migrated file, beside four `L10n.Status`
# calls in the same switch, and the lint still reported the file clean.
#
# This is the same lesson as adding producing types to the manifest, one
# level deeper: guarding the *call* does not guard the *return*. Names that
# build identity rather than copy stay out — `id`, `rawValue`, `iconName`,
# `key`, `path` — and so does anything `IDENTIFIER_ARGUMENTS` already
# distrusts as an argument label.
COPY_MEMBERS = {
    "label", "title", "subtitle", "caption", "detail", "description",
    "displayName", "summary", "message", "prompt", "placeholder", "hint",
    "shortLabel", "headline", "text", "tooltip", "help",
} - IDENTIFIER_ARGUMENTS


def copy_member_spans(source: str):
    """Lines where a member that exists to produce copy returns a literal."""
    spans = []
    pattern = re.compile(
        r"\b(?:var|func)\s+([A-Za-z_]\w*)\s*(?:\([^)]*\))?\s*"
        r"(?:async\s+)?(?:throws\s+)?(?:->\s*)?:?\s*(?:->\s*)?String\b"
    )
    for match in pattern.finditer(source):
        if match.group(1) not in COPY_MEMBERS:
            continue
        brace = source.find("{", match.end())
        # A stored `var detail: String?` has no body; taking the next brace
        # in the file would swallow whatever member happens to follow it.
        if brace == -1 or source[match.end():brace].strip(" \t\n?!"):
            continue
        depth, index = 1, brace + 1
        while index < len(source) and depth:
            if source[index] == "{":
                depth += 1
            elif source[index] == "}":
                depth -= 1
            index += 1
        spans.append((brace, index))
    # Only what the member *produces*. A copy-producing function still
    # matches machine-readable values to decide what to say — a switch over
    # `"network_timeout"` is reading a code, not printing one — so flagging
    # every literal in the body reported the codes and buried the copy.
    lines = set()
    for start, end in spans:
        body = source[start:end]
        # `return "x"`, `?? "x"`, and the implicit single-expression form
        # `var label: String { "x" }` / `case .a: "x"`, which is how most of
        # this codebase actually writes them. Requiring the keyword closed
        # the gap only for the half that spells it out.
        for match in re.finditer(r'(?:return|\?\?|\{|:)\s*"', body):
            lines.add(source.count("\n", 0, start + match.start()) + 1)
    return lines


LETTER = re.compile(r"[A-Za-z一-鿿]")


def without_interpolations(text: str) -> str:
    """Drop every `\\(…)` segment, keeping the literal's own characters.

    `scan` consumes an interpolated literal whole, so the reported text
    carries the *expression* inside each `\\(…)` — Swift identifiers, which
    look exactly like words to `LETTER`. That is what reported
    `"\\(base) · \\(accountQualifier)"` as copy: a separator joining two
    already-localized halves, whose only letters were variable names.

    Only the letters the literal spells itself are copy, so this removes
    the interpolations before that question is asked. `"\\(n) left"` still
    keeps its "left" and is still flagged — which is the whole point of
    consuming interpolated literals whole.
    """
    out, index, length = [], 0, len(text)
    while index < length:
        if text.startswith("\\(", index):
            start = index + 2
            depth, index = 1, start
            while index < length and depth:
                if text[index] == "(":
                    depth += 1
                elif text[index] == ")":
                    depth -= 1
                index += 1
            # The expression's identifiers are not copy, but a literal
            # inside it is: `Text("\\(ready ? \"Ready\" : \"Waiting\")")`
            # puts two English words on screen, and dropping the whole
            # segment made a migrated file pass while shipping both.
            out.extend(_quoted_runs(text[start:index - 1]))
            continue
        out.append(text[index])
        index += 1
    return "".join(out)


def _quoted_runs(expression: str) -> list:
    """The contents of every double-quoted run in an interpolated expression."""
    runs, index, length = [], 0, len(expression)
    while index < length:
        if expression[index] == "\\" :
            index += 2
            continue
        if expression[index] != '"':
            index += 1
            continue
        index += 1
        body = []
        while index < length and expression[index] != '"':
            if expression[index] == "\\" and index + 1 < length:
                index += 1
            body.append(expression[index])
            index += 1
        index += 1
        runs.append("".join(body))
    return runs

# Per-file exceptions: a literal that reads like copy but is not, keyed by
# the reason it is exempt. Kept short on purpose — most cases are better
# answered by the glossary (a name) or by `IDENTIFIER_ARGUMENTS` (an
# argument that never carries copy), and an exception that names one file is
# the thing that quietly grows into a second, unreviewed allowlist.
ALLOWED: dict = {
    "a format mask shown as a field placeholder: it is the shape of the "
    "value the user types, and every language types the same shape": {
        "Views/RemoteSettingsSection.swift": {"VB-XXXXX-XXXXX"},
        "Views/DeviceSyncSheets.swift": {"VB2-…", "XXXX-XXXX-XXXX-XXXX-…"},
    },
    "the names of the terminal apps the picker offers, as their bundles "
    "spell them; a catalogue term would force the generic word 'terminal' "
    "to stay English in every sentence that uses it": {
        "Models/PreferredTerminal.swift": {"Terminal", "iTerm2"},
    },
}


def glossary_terms() -> set:
    document = json.loads(GLOSSARY.read_text())
    terms = set()
    for field, value in document.items():
        if field in {"schema", "note", "rules"} or not isinstance(value, list):
            continue
        # The shared catalogue spells each entry as {"term": …, "kind": …};
        # a bare string is accepted too, for a hand-written list.
        for item in value:
            term = item.get("term") if isinstance(item, dict) else item
            if isinstance(term, str) and term:
                terms.add(term)
    return terms


URL = re.compile(r"^[a-z][a-z0-9+.-]*://\S*$|^~?/[\w./~-]*$")


def is_allowed(text: str, terms: set, path: str) -> bool:
    stripped = text.strip()
    if not stripped or not LETTER.search(without_interpolations(stripped)):
        return True
    # A URL or a bare filesystem path is an address, not a sentence. No
    # language spells `https://` differently.
    if URL.match(stripped):
        return True
    if stripped in terms:
        return True
    # A glossary term with punctuation or a separator around it — "Claude ·",
    # "AntiGravity:" — is still the term, not a sentence about it.
    if stripped.strip(" ·:—-…()[]") in terms:
        return True
    for _reason, files in ALLOWED.items():
        for suffix, literals in files.items():
            if str(path).endswith(suffix) and stripped in literals:
                return True
    return False


# Receivers whose string arguments are identifiers, not copy. `L10n` is the
# obvious one: its argument *is* a catalog key.
IDENTIFIER_RECEIVERS = {"L10n", "Bundle", "UserDefaults", "NSLocalizedString"}


# Display formatting that asks the *process* locale instead of the app's.
# `Locale.current` is the system's language, and `AppSettings.language` is
# not; a date formatted against it drops "May 9, 2026" into the middle of a
# Chinese sentence. Everything the user reads goes through `AppLocale`.
FORMATTING = [
    (re.compile(r"\bDateFormatter\(\)"), "DateFormatter() — use AppLocale.dateFormatter"),
    (re.compile(r"\bRelativeDateTimeFormatter\(\)"),
     "RelativeDateTimeFormatter() — use AppLocale.relativeDateTimeFormatter"),
    (re.compile(r"\.formatted\(date:"), ".formatted(date:time:) — use AppLocale.string"),
    (re.compile(r"\bLocale\.current\b"), "Locale.current — the system's language, not the app's"),
]


def strip_comments(line: str) -> str:
    """Blank out a trailing `//` comment without touching one inside a string."""
    in_string = False
    index = 0
    while index < len(line):
        character = line[index]
        if character == "\\" and in_string:
            index += 2
            continue
        if character == '"':
            in_string = not in_string
        elif not in_string and line.startswith("//", index):
            return line[:index]
        index += 1
    return line


def formatting_findings(relative, source: str):
    """Display formatting that bypasses `AppLocale`, outside comments."""
    found = []
    stripped = []
    block = False
    for line in source.splitlines():
        if block:
            if "*/" in line:
                line, block = line.split("*/", 1)[1], False
            else:
                stripped.append("")
                continue
        if "/*" in line:
            head, _, tail = line.partition("/*")
            if "*/" in tail:
                line = head + tail.split("*/", 1)[1]
            else:
                line, block = head, True
        line = strip_comments(line)
        stripped.append("" if line.lstrip().startswith("///") else line)
    for number, line in enumerate(stripped, start=1):
        for pattern, reason in FORMATTING:
            if pattern.search(line):
                found.append((number, reason))

    # A number / percent / currency style needs `.locale(AppLocale.current)`
    # somewhere in its own argument list. That span has to be found by
    # walking the parentheses — a regex cannot balance them, and the first
    # attempt reported a call that was already correct, which is exactly the
    # kind of false positive that gets a lint switched off.
    joined = "\n".join(stripped)
    for match in re.finditer(r"\.formatted\(\s*\.(?:number|percent|currency)", joined):
        start = joined.index("(", match.start() + len(".formatted") - 1)
        depth, index = 0, start
        while index < len(joined):
            if joined[index] == "(":
                depth += 1
            elif joined[index] == ")":
                depth -= 1
                if depth == 0:
                    break
            index += 1
        if ".locale(" not in joined[start:index]:
            found.append((
                joined.count("\n", 0, match.start()) + 1,
                "a number/percent/currency style without .locale(AppLocale.current)",
            ))
    found += frozen_language_findings(joined)
    return found


# A stored `static` whose value comes out of the catalog is frozen in whatever
# language the process launched in. `let` is the whole bug — the initializer
# runs once, lazily, and never again — and `var` with an `=` is the same
# storage. A computed `static var { ... }` is the fix and is deliberately not
# matched, which is why this looks for the `=` rather than for the keyword.
FROZEN_STATIC = re.compile(
    r"\bstatic\s+(?:let|var)\s+[A-Za-z_]\w*\s*(?::[^=\n]+)?=", re.M
)


def _references_catalog_eagerly(initializer: str) -> bool:
    """A catalog reference in `initializer` that runs when the static does.

    Brace depth is the whole test: inside `{ ... }` the expression is a
    closure body that runs per call, which is exactly how
    `QuotaGroupLabelLocalizer.table` stays correct while looking like the bug.
    """
    depth = 0
    index = 0
    while index < len(initializer):
        character = initializer[index]
        if character == "{":
            depth += 1
        elif character == "}":
            depth = max(0, depth - 1)
        elif depth == 0:
            if initializer.startswith("L10n.", index):
                return True
            if initializer.startswith(".displayName", index):
                return True
        index += 1
    return False


def frozen_language_findings(source: str):
    """A `static let` holding a localized value: frozen at launch language.

    `AppLocale` learned this once already — twenty `static let` formatters
    kept the language they were built in until relaunch — and the same defect
    reappears wherever a cache holds a *string* out of the catalog. Two of
    those shipped in this batch (the chart's duration pills, the cost chart's
    bucket-width labels) and neither was visible to any other rule here.

    The span searched is the initializer, balanced by braces and brackets as
    well as parentheses, because the values that actually do this are array
    and dictionary literals spanning many lines.
    """
    found = []
    opening = {"(": ")", "[": "]", "{": "}"}
    for match in FROZEN_STATIC.finditer(source):
        index = match.end()
        # Walk to the end of the initializer: to the matching close of
        # whatever bracket it opens with, or to the end of the line.
        while index < len(source) and source[index] in " \t":
            index += 1
        end = index
        if index < len(source) and source[index] in opening:
            depth = 0
            while end < len(source):
                if source[end] in opening:
                    depth += 1
                elif source[end] in opening.values():
                    depth -= 1
                    if depth == 0:
                        end += 1
                        break
                end += 1
        else:
            end = source.find("\n", index)
            end = len(source) if end == -1 else end
        initializer = source[index:end]
        # A value wrapped in a closure is *deferred*, not frozen:
        # `["weekly": { L10n.Quota.groupWeekly }]` resolves on every call and
        # is the fix, not the bug. So only a catalog reference that is
        # evaluated eagerly — outside any braces — counts.
        if not _references_catalog_eagerly(initializer):
            continue
        found.append((
            source.count("\n", 0, match.start()) + 1,
            "a stored static holding a localized value — frozen at launch "
            "language; derive it, or memoize on LanguageStamp",
        ))
    return found


def findings_for(relative, helpers: set, terms: set):
    path = _resolve(relative)
    source = path.read_text()
    # A generated file is never hand-migrated, and its key literals would
    # otherwise read as copy passed to a one-argument String helper.
    if "Generated by Scripts/" in source[:400]:
        return []
    found = []
    copy_spans = copy_member_spans(source)
    for literal in scan(source):
        if literal.receiver in IDENTIFIER_RECEIVERS:
            continue
        callee = literal.callee
        renders = (
            (callee in UI_CALLS and not literal.is_modifier)
            or (callee in UI_MODIFIERS and literal.is_modifier)
            or (callee in helpers)
        )
        if literal.label in COPY_ARGUMENTS:
            renders = True
        if literal.label in IDENTIFIER_ARGUMENTS:
            renders = False
        if not renders:
            # ...unless it is the value of a member that exists to produce
            # copy, where nothing has to pass it anywhere for a user to read
            # it.
            if literal.line not in copy_spans:
                continue
            # Reachable, but `systemImage:` and its kin still never carry
            # copy — the copy-member rule adds a way in, not an exemption
            # from the question already answered here.
            if literal.label in IDENTIFIER_ARGUMENTS:
                continue
        if is_allowed(literal.text, terms, relative):
            continue
        where = f"{callee or '?'}(" + (f"{literal.label}:" if literal.label else "") + "…)"
        found.append((literal.line, literal.text, where))
    for line, reason in formatting_findings(relative, source):
        found.append((line, reason, "display formatting"))
    return found


def main() -> int:
    if "--list" in sys.argv[1:] and "--scan" not in sys.argv[1:]:
        print("\n".join(MIGRATED))
        return 0

    arguments = sys.argv[1:]
    if "--scan" in arguments:
        # Point the scanner at one arbitrary file and print what it finds,
        # one `line<TAB>literal` per row. `LocalizationLintTests` uses this
        # to check the scanner against a fixture of the shapes that used to
        # slip past it — a lint nothing tests is a lint that is trusted for
        # the wrong reasons.
        target = pathlib.Path(arguments[arguments.index("--scan") + 1])
        helpers = derived_helpers(MIGRATED) | derived_helpers([target])
        for line, text, _where in findings_for(target, helpers, glossary_terms()):
            print(f"{line}\t{text}")
        return 0

    helpers = derived_helpers(MIGRATED)
    if "--helpers" in arguments:
        print("\n".join(sorted(helpers)))
        return 0

    terms = glossary_terms()
    findings = []
    for relative in MIGRATED:
        if not (ROOT / relative).exists():
            findings.append((relative, 0, "listed as migrated but does not exist", ""))
            continue
        for line, text, where in findings_for(relative, helpers, terms):
            findings.append((relative, line, f'"{text}"', where))

    if findings:
        print(
            "lint_localization: user-facing literals that do not go through "
            "L10n\n",
            file=sys.stderr,
        )
        for relative, line, detail, where in findings:
            print(f"  {relative}:{line}: {detail}  in {where}", file=sys.stderr)
        print(
            f"\n{len(findings)} finding(s). Either route the string through "
            f"L10n (add the key to vibe-bar-i18n's catalog/en.json and zh-Hans.json, "
            f"tag a release and bump the pin in Package.swift), or — if it is a "
            f"company, product, model or harness name — add it to "
            f"its catalog/_glossary.json.",
            file=sys.stderr,
        )
        return 1
    print(
        f"lint_localization: {len(MIGRATED)} migrated file(s) clean "
        f"({len(helpers)} label-producing helpers derived from the source)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
