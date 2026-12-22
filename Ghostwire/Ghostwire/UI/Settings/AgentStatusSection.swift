//
//  AgentStatusSection.swift
//  Ghostwire
//
//  HW-2: Agents pane → share read-only agent status with programs on this Mac.
//

import Defaults
import SwiftUI

struct AgentStatusSection: View {
    @Default(.agentStatusSharingEnabled) private var enabled
    @Default(.agentStatusIncludesDetails) private var includeDetails
    @ObservedObject private var service = AgentStatusService.shared

    var body: some View {
        Section {
            Toggle("Share agent status with local devices", isOn: $enabled)
                .tint(.effectiveAccent)
                .onChange(of: enabled) { _, on in service.setEnabled(on) }

            if enabled {
                statusRow

                VStack(alignment: .leading, spacing: 3) {
                    Toggle("Include titles and commands", isOn: $includeDetails)
                        .tint(.effectiveAccent)
                        .onChange(of: includeDetails) { _, on in service.setIncludeDetails(on) }
                    Label(
                        "Commands can contain secrets. DeskThing can pass what it receives to "
                            + "other devices on your network.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(SettingsStateColors.attention)
                }
            }
        } header: {
            Text("Agent status")
        } footer: {
            Text(
                "Lets a program on this Mac, such as DeskThing, see each session's agent, project "
                + "and state, and which tool is waiting. It can't approve or change anything. "
                + "Programs connect with the token in "
                + "~/Library/Application Support/Ghostwire/Companion/status-token."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .leadingFooter()
        }
    }

    private var statusRow: some View {
        let row = Self.presentation(service.status)
        return HStack(spacing: 8) {
            if row.severity == .pending {
                ProgressView().controlSize(.small).frame(width: 8, height: 8)
            } else {
                SettingsStateDot(severity: row.severity, caption: row.status)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(row.status)
                    .textSelection(.enabled)
                    .foregroundStyle(row.severity.requiresCaption ? row.severity.color : .primary)
                if let remedy = row.remedy {
                    Text(remedy).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(.vertical, 2)
    }

    /// Pure state → words (§8.4). Only shown while the switch is on, so
    /// `.stopped` here means the start hasn't finished yet.
    static func presentation(_ status: AgentStatusService.Status)
        -> (severity: SettingsStateSeverity, status: String, remedy: String?) {
        switch status {
        case .stopped:
            return (.pending, "Starting…", nil)
        case .running(let port):
            return (.ok, "Running on 127.0.0.1:\(port)", nil)
        case .portInUse:
            return (
                .attention, "Port 51763 is in use by another program",
                "Quit that program, then turn this off and on again."
            )
        case .failed(let reason):
            return (.error, "Couldn't start: \(reason)", "Turn this off and on to try again.")
        }
    }
}
