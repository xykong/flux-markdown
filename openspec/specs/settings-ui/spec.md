# Host App Settings

## Purpose

Define persistent, user-facing preferences in the host app and their effects on startup and document handling.

## Requirements
### Requirement: Optional Document Restoration on Launch
The host app SHALL provide a persistent setting for reopening previous documents on launch. The setting SHALL default to enabled and preserve existing platform and app restoration behavior when enabled.

#### Scenario: Launch without reopening documents
- **WHEN** the setting is disabled and the host app starts without an explicit document request
- **THEN** no previous document opens automatically, including on a relaunch after an update, and the regular welcome screen is available

#### Scenario: Skip an update-related restoration once
- **WHEN** the setting is disabled and the host app starts with an update restoration pending
- **THEN** the app consumes the pending restoration without opening a document or leaving that update's request for a future launch

#### Scenario: Open a document explicitly
- **WHEN** the setting is disabled and the user opens a file, uses Open Recent, or launches the app with a file or document URL
- **THEN** the requested document opens as usual, without opening a previous document as a side effect

#### Scenario: Keep reading preferences and Quick Look independent
- **WHEN** the user changes the launch setting
- **THEN** the setting does not clear recent files or saved reading positions, and Finder Quick Look continues to preview the file selected by the user
