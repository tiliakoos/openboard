import OpenBoardKit
import SwiftUI

/**
 The other machines T3 Code runs on, and adding one.

 The token goes from the other machine's terminal into the field, because nothing on this
 Mac can mint one for it.
 */
struct T3ServersSection: View {
    @EnvironmentObject private var board: BoardModel
    @Environment(\.boardCommands) private var commands

    @State private var address = ""
    @State private var token = ""
    @State private var isAdding = false
    @State private var note: String?

    private var canAdd: Bool {
        !isAdding && ![address, token].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Other machines").font(.system(size: 12, weight: .semibold))
            Text("T3 Code shows threads from every machine it is connected to, but each machine's "
                + "server only knows its own. Add one to see its threads here too.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(board.t3Servers) { row($0) }

            Text("Mint a token on the other machine:")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 8) {
                ScrollView(.horizontal) {
                    Text(T3Code.remoteMintCommand)
                        .font(.system(size: 11).monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(T3Code.remoteMintCommand, forType: .string)
                    note = "Copied."
                }
                .controlSize(.small)
            }
            HStack(spacing: 8) {
                TextField("Address, like http://name:3773", text: $address)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                SecureField("Token", text: $token)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                    .onSubmit(add)
                Button(isAdding ? "Adding…" : "Add", action: add)
                    .controlSize(.small)
                    .disabled(!canAdd)
            }
            // Until there is an address to judge, too: without a scheme it is plain HTTP.
            if T3Code.address(from: address)?.scheme != "https" {
                Text("An http:// address sends the token unencrypted. Use one only over Tailscale or "
                    + "another VPN, and https:// anywhere else.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 10))
    }

    private func row(_ server: T3ServerView) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(server.status.isConnected ? Color(RGB(0x09B821)) : Color(RGB(0xFF6A00)))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(server.name).font(.system(size: 12, weight: .medium))
                Text("\(server.address) · \(server.status.summary(remote: true))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Button("Remove") {
                Task {
                    note = await commands.removeT3Server(server.id)
                        ?? "Removed \(server.name). Revoke its token there with `t3 auth session revoke`."
                }
            }
            .controlSize(.small)
        }
    }

    private func add() {
        guard canAdd else { return }
        isAdding = true
        note = nil
        Task {
            note = await commands.addT3Server(address, token)
            isAdding = false
            // Kept after a failure, to be corrected.
            if note == nil { (address, token) = ("", "") }
        }
    }
}
