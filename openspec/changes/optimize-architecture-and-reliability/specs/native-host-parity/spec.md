## ADDED Requirements

### Requirement: Cross-host rendering parity and thread safety
The host application, QuickLook extension, and CLI exporter SHALL share canonical rendering option construction, `.mmd` Mermaid preprocessing, strict renderer navigation boundaries, and main-thread-safe PDF print execution.

#### Scenario: Standalone Mermaid file across hosts
- **WHEN** a `.mmd` file is previewed in QuickLook, opened in the host app, or exported via CLI
- **THEN** all three hosts wrap and render it as a Mermaid diagram rather than raw plain text

#### Scenario: Main-thread PDF pagination
- **WHEN** the host app or CLI exports a document to PDF
- **THEN** `NSPrintOperation` executes on the main thread while preserving multi-page A4 `@media print` pagination

#### Scenario: Off-main-thread telemetry and audit-token XPC validation
- **WHEN** usage telemetry tracks reading activity or `SearchLauncher` receives an XPC connection
- **THEN** periodic telemetry checks do not perform synchronous main-thread file locking or redundant JSON encoding
- **AND** `SearchLauncher` authenticates callers using kernel-bound `auditToken` verification compatible with signed and ad-hoc builds
