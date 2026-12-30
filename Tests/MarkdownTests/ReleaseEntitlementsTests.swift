import XCTest

final class ReleaseEntitlementsTests: XCTestCase {
    private struct TargetBuildSettings {
        var base: [String: String] = [:]
        var configs: [String: [String: String]] = [:]

        func effectiveValue(forKey key: String, configuration: String) -> String? {
            configs[configuration]?[key] ?? base[key]
        }
    }

    /// T-F22: Structured indentation-aware parser for XcodeGen `project.yml` target settings
    /// (`targets -> <Target> -> settings -> base / configs -> <Debug|Release>`), skipping block
    /// scalars (e.g. `script: |`) and comments so Debug/Release ownership is validated per target.
    private func parseTargetSettings(in yaml: String) -> [String: TargetBuildSettings] {
        var result: [String: TargetBuildSettings] = [:]
        var inTargets = false
        var currentTarget: String?
        var targetIndent = -1
        var inSettings = false
        var settingsIndent = -1
        var settingsSubsection: String? // "base" or "configs"
        var subsectionIndent = -1
        var currentConfig: String?
        var configIndent = -1
        var blockScalarIndent: Int?

        for rawLine in yaml.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            let indent = rawLine.prefix(while: { $0 == " " }).count
            if let bsIndent = blockScalarIndent {
                if indent > bsIndent {
                    continue
                } else {
                    blockScalarIndent = nil
                }
            }

            if indent == 0 {
                inTargets = (trimmed == "targets:")
                currentTarget = nil
                inSettings = false
                settingsSubsection = nil
                currentConfig = nil
                continue
            }
            guard inTargets else { continue }

            // Check if we exited current target/settings/subsection/config by dedenting.
            if currentTarget != nil && indent <= targetIndent {
                currentTarget = nil
                inSettings = false
                settingsSubsection = nil
                currentConfig = nil
            }
            if inSettings && indent <= settingsIndent {
                inSettings = false
                settingsSubsection = nil
                currentConfig = nil
            }
            if settingsSubsection != nil && indent <= subsectionIndent {
                settingsSubsection = nil
                currentConfig = nil
            }
            if currentConfig != nil && indent <= configIndent {
                currentConfig = nil
            }

            // Detect block scalars (e.g., `script: |`) so shell contents are never parsed as YAML keys.
            if trimmed.hasSuffix(": |") || trimmed.hasSuffix(": >") || trimmed.hasSuffix(": |-") || trimmed.hasSuffix(": >-") {
                blockScalarIndent = indent
                continue
            }

            if currentTarget == nil {
                if trimmed.hasSuffix(":") {
                    let name = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty && !name.hasPrefix("-") {
                        currentTarget = name
                        targetIndent = indent
                        if result[name] == nil {
                            result[name] = TargetBuildSettings()
                        }
                    }
                }
                continue
            }

            if !inSettings {
                if trimmed == "settings:" {
                    inSettings = true
                    settingsIndent = indent
                }
                continue
            }

            guard let target = currentTarget else { continue }

            if settingsSubsection == nil {
                if trimmed == "base:" {
                    settingsSubsection = "base"
                    subsectionIndent = indent
                } else if trimmed == "configs:" {
                    settingsSubsection = "configs"
                    subsectionIndent = indent
                }
                continue
            }

            if settingsSubsection == "base" {
                if let colon = trimmed.firstIndex(of: ":") {
                    let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
                    let val = stripYAMLValue(String(trimmed[trimmed.index(after: colon)...]))
                    result[target]?.base[key] = val
                }
                continue
            }

            if settingsSubsection == "configs" {
                if currentConfig == nil {
                    if trimmed.hasSuffix(":") {
                        let cfg = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
                        if !cfg.isEmpty {
                            currentConfig = cfg
                            configIndent = indent
                        }
                    }
                } else if let cfg = currentConfig, let colon = trimmed.firstIndex(of: ":") {
                    let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
                    let val = stripYAMLValue(String(trimmed[trimmed.index(after: colon)...]))
                    result[target]?.configs[cfg, default: [:]][key] = val
                }
            }
        }
        return result
    }

    private func stripYAMLValue(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespaces)
        if let hash = value.firstIndex(of: "#"), !value.hasPrefix("\""), !value.hasPrefix("'") {
            value = String(value[..<hash]).trimmingCharacters(in: .whitespaces)
        }
        if (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
            if value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
        }
        return value
    }

    private func validateReleaseEntitlementBindings(in yaml: String) -> [String] {
        let targets = parseTargetSettings(in: yaml)
        var errors: [String] = []
        let expected: [(target: String, debugEntitlements: String, releaseEntitlements: String)] = [
            ("Markdown", "Sources/Markdown/Markdown.entitlements", "Sources/Markdown/MarkdownRelease.entitlements"),
            ("MarkdownPreview", "Sources/MarkdownPreview/MarkdownPreview.entitlements", "Sources/MarkdownPreview/MarkdownPreviewRelease.entitlements"),
            ("SearchLauncher", "Sources/SearchLauncher/SearchLauncher.entitlements", "Sources/SearchLauncher/SearchLauncher.entitlements"),
        ]
        for spec in expected {
            guard let settings = targets[spec.target] else {
                errors.append("Missing target '\(spec.target)' in project.yml")
                continue
            }
            let actualDebug = settings.effectiveValue(forKey: "CODE_SIGN_ENTITLEMENTS", configuration: "Debug")
            if actualDebug != spec.debugEntitlements {
                errors.append("Target '\(spec.target)' Debug CODE_SIGN_ENTITLEMENTS expected '\(spec.debugEntitlements)', got '\(actualDebug ?? "<nil>")'")
            }
            let actualRelease = settings.effectiveValue(forKey: "CODE_SIGN_ENTITLEMENTS", configuration: "Release")
            if actualRelease != spec.releaseEntitlements {
                errors.append("Target '\(spec.target)' Release CODE_SIGN_ENTITLEMENTS expected '\(spec.releaseEntitlements)', got '\(actualRelease ?? "<nil>")'")
            }
            let injectBase = settings.effectiveValue(forKey: "CODE_SIGN_INJECT_BASE_ENTITLEMENTS", configuration: "Release")
            if injectBase != "NO" {
                errors.append("Target '\(spec.target)' Release CODE_SIGN_INJECT_BASE_ENTITLEMENTS expected 'NO', got '\(injectBase ?? "<nil>")'")
            }
        }
        return errors
    }

    func testProjectUsesReleaseSpecificEntitlements() throws {
        let project = try String(
            contentsOf: projectRoot().appendingPathComponent("project.yml"),
            encoding: .utf8
        )

        let violations = validateReleaseEntitlementBindings(in: project)
        XCTAssertTrue(violations.isEmpty, "Release entitlement bindings violated: \(violations.joined(separator: "; "))")

        // T-F22 negative control: Swapping ONLY Markdown's Debug and Release entitlement paths
        // preserves every global substring and count, yet MUST fail structured target/config validation!
        let originalBlock = """
              configs:
                Debug:
                  CODE_SIGN_ENTITLEMENTS: Sources/Markdown/Markdown.entitlements
                Release:
                  CODE_SIGN_ENTITLEMENTS: Sources/Markdown/MarkdownRelease.entitlements
                  CODE_SIGN_INJECT_BASE_ENTITLEMENTS: NO
        """
        let swappedBlock = """
              configs:
                Debug:
                  CODE_SIGN_ENTITLEMENTS: Sources/Markdown/MarkdownRelease.entitlements
                Release:
                  CODE_SIGN_ENTITLEMENTS: Sources/Markdown/Markdown.entitlements
                  CODE_SIGN_INJECT_BASE_ENTITLEMENTS: NO
        """
        XCTAssertTrue(project.contains(originalBlock), "Expected canonical Markdown configs block in project.yml")
        let swappedProject = project.replacingOccurrences(of: originalBlock, with: swappedBlock)
        XCTAssertNotEqual(swappedProject, project)
        let swappedViolations = validateReleaseEntitlementBindings(in: swappedProject)
        XCTAssertTrue(
            swappedViolations.contains(where: { $0.contains("Target 'Markdown' Release CODE_SIGN_ENTITLEMENTS") }),
            "T-F22: Swapping Markdown Debug/Release entitlements MUST fail structured validation; got: \(swappedViolations)"
        )
    }

    func testReleaseEntitlementsUsePortableReadOnlyHomeAccessWithoutDebugger() throws {
        let root = projectRoot()
        let appRelease = try String(
            contentsOf: root.appendingPathComponent("Sources/Markdown/MarkdownRelease.entitlements"),
            encoding: .utf8
        )
        let previewRelease = try String(
            contentsOf: root.appendingPathComponent("Sources/MarkdownPreview/MarkdownPreviewRelease.entitlements"),
            encoding: .utf8
        )

        XCTAssertFalse(appRelease.contains("com.apple.security.get-task-allow"))
        XCTAssertFalse(previewRelease.contains("com.apple.security.get-task-allow"))
        XCTAssertFalse(previewRelease.contains("temporary-exception.files.absolute-path.read-only"))
        XCTAssertFalse(previewRelease.contains("$HOME"))
        XCTAssertFalse(previewRelease.contains("/Users/"))
        XCTAssertTrue(previewRelease.contains("temporary-exception.files.home-relative-path.read-only"))
        XCTAssertTrue(previewRelease.contains("<string>/</string>"))
        XCTAssertTrue(previewRelease.contains("com.apple.security.app-sandbox"))
    }

    func testReleaseVerificationRejectsDebugEntitlementsAndExecutesPlistValidator() throws {
        let root = projectRoot()
        let script = try String(
            contentsOf: root.appendingPathComponent("scripts/verify-release-entitlements.sh"),
            encoding: .utf8
        )

        XCTAssertTrue(script.contains("com.apple.security.get-task-allow"))
        XCTAssertTrue(script.contains("com.apple.security.temporary-exception.files.absolute-path.read-only"))
        XCTAssertTrue(script.contains("/Users/"))
        XCTAssertTrue(script.contains("release entitlements must not include"))
        XCTAssertTrue(script.contains("verify-entitlements-plist.py"))

        // Execute the real Python validator via stdin with a valid plist, an integer-for-bool plist, and a debug entitlement plist.
        // B30-29: Assert a cleanly reaped subprocess (no timeout, no lost status, no unresolved ownership,
        // no forced descendant cleanup), exact exit status 1 on negative cases, AND the policy-difference
        // diagnostic naming the exact offending key (never passing on usage/malformed-input/125 errors!).
        let validator = root.appendingPathComponent("scripts/verify-entitlements-plist.py").path
        func runValidator(role: String, plist: [String: Any]) throws -> BoundedSubprocessResult {
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let res = try runBoundedSubprocess(
                executable: "/usr/bin/python3",
                arguments: [validator, role, "arm64"],
                stdinData: data,
                timeout: 15.0
            )
            XCTAssertFalse(res.timedOut, "verify-entitlements-plist.py timed out for role \(role)")
            XCTAssertTrue(res.leaderReaped, "verify-entitlements-plist.py leader was not cleanly reaped")
            XCTAssertFalse(res.statusUnavailable, "verify-entitlements-plist.py wait status was unavailable")
            XCTAssertFalse(res.unresolvedOwnership, "verify-entitlements-plist.py had unresolved process ownership")
            XCTAssertFalse(res.killedSurvivingDescendants, "verify-entitlements-plist.py required forced descendant cleanup")
            return res
        }

        let validApp: [String: Any] = [
            "com.apple.security.files.user-selected.read-only": true,
            "com.apple.security.network.client": true,
            "com.apple.security.cs.allow-jit": true,
            "com.apple.security.print": true,
            "com.apple.security.files.downloads.read-write": true,
        ]
        let validRes = try runValidator(role: "FluxMarkdown.app", plist: validApp)
        XCTAssertEqual(validRes.terminationStatus, 0, "Expected valid app entitlements to pass; stderr=\(validRes.stderrString)")

        var badInt = validApp
        badInt["com.apple.security.print"] = 1 // integer instead of boolean
        let badIntRes = try runValidator(role: "FluxMarkdown.app", plist: badInt)
        XCTAssertEqual(badIntRes.terminationStatus, 1, "Expected integer-for-bool rejection with status 1; stderr=\(badIntRes.stderrString)")
        XCTAssertTrue(badIntRes.stderrString.contains("release entitlements differ from audited policy:"),
                      "Expected policy-difference diagnostic; got: \(badIntRes.stderrString)")
        XCTAssertTrue(badIntRes.stderrString.contains("changed={") && badIntRes.stderrString.contains("com.apple.security.print"),
                      "Expected changed key com.apple.security.print in diagnostic; got: \(badIntRes.stderrString)")
        XCTAssertFalse(badIntRes.stderrString.contains("invalid entitlements plist"))

        var badDebug = validApp
        badDebug["com.apple.security.get-task-allow"] = true
        let badDebugRes = try runValidator(role: "FluxMarkdown.app", plist: badDebug)
        XCTAssertEqual(badDebugRes.terminationStatus, 1, "Expected debug entitlement rejection with status 1; stderr=\(badDebugRes.stderrString)")
        XCTAssertTrue(badDebugRes.stderrString.contains("release entitlements differ from audited policy:"),
                      "Expected policy-difference diagnostic; got: \(badDebugRes.stderrString)")
        XCTAssertTrue(badDebugRes.stderrString.contains("extra=['com.apple.security.get-task-allow']"),
                      "Expected extra debug entitlement key in diagnostic; got: \(badDebugRes.stderrString)")
        XCTAssertFalse(badDebugRes.stderrString.contains("invalid entitlements plist"))
    }

    private func projectRoot() -> URL {
        URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
