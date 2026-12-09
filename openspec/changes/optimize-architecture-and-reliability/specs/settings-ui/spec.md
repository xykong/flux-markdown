## ADDED Requirements

### Requirement: Complete selectable interface localization
The host settings interface SHALL expose every interface language bundled in the application (`en`, `de`, `fr`, `es`, `zh-Hans`, `ar`), and all renderer UI strings SHALL localize consistently without hardcoded language fallbacks.

#### Scenario: Selecting Spanish in Settings
- **WHEN** a user opens Settings → Appearance → Language
- **THEN** `Español` (`es`) is selectable alongside all other bundled languages
- **AND** renderer help overlay, reading controls, image fallback, and diff markers render localized text for the active language
