# copy-preferences Specification

## Purpose

Define how the app and expanded Quick Look copy rendered Markdown according to the user’s preferred format.

## Requirements
### Requirement: Default copy format for rendered Markdown

The app and expanded Quick Look SHALL use WebKit’s native Copy by default. Users MAY select Markdown or plain text in the host settings to override Copy for selections in rendered Markdown. Source view SHALL keep its existing plain-text copy behavior. Rendered TSV, compact Finder and editable inputs SHALL retain native copy.

#### Scenario: Paste into a formatted editor with the default setting

- **WHEN** a user copies a selection from rendered Markdown without changing their settings
- **THEN** WebKit supplies its usual clipboard representations

#### Scenario: Paste a partial heading and quote as Markdown

- **WHEN** the user chooses the Markdown preference and selects text from a heading into a quote
- **THEN** Copy writes only the selected content with the heading level, quote marker and intervening source line spacing as plain-text Markdown

#### Scenario: Copy a TSV table after a Markdown preview

- **WHEN** the user selects cells in a rendered TSV after choosing the Markdown copy preference
- **THEN** the renderer leaves the native Copy event untouched

