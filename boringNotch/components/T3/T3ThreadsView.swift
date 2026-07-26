//
//  T3ThreadsView.swift
//  boringNotch
//
//  Notch tab listing active T3 Code agent threads. Data comes from
//  T3ThreadStore, which polls T3's local SQLite read model.
//

import SwiftUI

extension T3ThreadStatus {
    var tint: Color {
        switch self {
        case .needsApproval: return .orange
        case .needsInput:    return .blue
        case .planReady:     return .purple
        case .working:       return .green
        case .settled:       return .gray
        }
    }
}

struct T3ThreadsView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var store = T3ThreadStore.shared

    var body: some View {
        Group {
            if !store.isAvailable {
                emptyState(
                    icon: "bolt.horizontal.circle",
                    message: "T3 Code isn't running"
                )
            } else if store.threads.isEmpty {
                emptyState(
                    icon: "bubble.left.and.bubble.right",
                    message: "No active threads"
                )
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: 4) {
                        ForEach(store.threads) { thread in
                            T3ThreadRow(thread: thread)
                        }
                    }
                }
                .scrollIndicators(.never)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { store.start() }
    }

    private func emptyState(icon: String, message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .symbolVariant(.fill)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.white, .gray)
                .imageScale(.large)

            Text(message)
                .foregroundStyle(.gray)
                .font(.system(.title3, design: .rounded))
                .fontWeight(.medium)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct T3ThreadRow: View {
    let thread: T3Thread
    @State private var isHovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Image(systemName: thread.status.sfSymbol)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(thread.status.tint)
                    .font(.callout)
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 1) {
                    Text(thread.title)
                        .font(.callout)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 4) {
                        Text(thread.status.label)
                            .foregroundStyle(thread.status.tint.opacity(0.9))

                        if let branch = thread.branch {
                            Text("·")
                            Image(systemName: "arrow.triangle.branch")
                            Text(branch)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.gray)
                }

                Spacer(minLength: 0)

                Image(systemName: "arrow.up.forward.app")
                    .font(.caption)
                    .foregroundStyle(.gray)
                    .opacity(isHovering ? 1 : 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.white.opacity(isHovering ? 0.08 : 0.03))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(thread.worktreePath ?? thread.title)
    }

    private func open() {
        guard let url = thread.url() else { return }
        NSWorkspace.shared.open(url)
    }
}
