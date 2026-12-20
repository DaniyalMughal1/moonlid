// Moonlid: review a Dictate draft before it goes anywhere. The text is the
// Mac's transcription of one press, editable here; Send delivers it once.
// What happened is said plainly: Draft on iPhone, Inserted, Submission
// unconfirmed, Accepted, or unknown (then only "Check Mac", never a resend).

import SkydiveCore
import SwiftUI
import UIKit

struct DictateReviewSheet: View {
    @ObservedObject var host: SkydivePhoneHost
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var editing: Bool

    private var model: DictateDraftModel { host.dictate }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                destinationRow
                TextField("Dictated text", text: $text, axis: .vertical)
                    .lineLimit(3...8)
                    .textFieldStyle(.roundedBorder)
                    .focused($editing)
                    .disabled(!editable)
                    .onChange(of: text) { host.editDictateDraft($0) }
                    .accessibilityIdentifier("dictate.draft")
                if !model.complete, model.hasDraft {
                    Label("Some audio was lost on the way. Check the words.", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                }
                statusRow
                actions
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("Dictate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.delivery?.state?.reachedMac == true ? "Done" : "Discard") {
                        host.discardDictateDraft()
                        dismiss()
                    }
                    .accessibilityIdentifier("dictate.discard")
                }
            }
        }
        .onAppear { text = model.text }
        .onChange(of: model.text) { if $0 != text { text = $0 } }
        .presentationDetents([.medium, .large])
    }

    private var editable: Bool {
        (model.phase == .draft || model.phase == .done) && model.delivery?.state?.reachedMac != true && !model.isDelivering
    }

    @ViewBuilder
    private var destinationRow: some View {
        if let destination = model.destination {
            HStack(spacing: 6) {
                Image(systemName: destination.delivery == .reviewOnly ? "iphone" : "arrow.up.forward.app")
                Text(destination.delivery == .reviewOnly ? "Stays on this iPhone" : "To \(destination.label) on the Mac")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(deliveryWord(destination.delivery))
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
            }
            .accessibilityElement(children: .combine)
            if let note = destination.note, destination.delivery == .reviewOnly {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func deliveryWord(_ delivery: DictateDelivery) -> String {
        switch delivery {
        case .insert: "Insert · you send on the Mac"
        case .insertAndSend: "Insert and Send"
        case .submit: "Send"
        case .reviewOnly: "Review only"
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        if let label = model.statusLabel {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if model.isDelivering { ProgressView().controlSize(.small) }
                    Text(label).font(.subheadline.weight(.semibold))
                }
                if let detail = model.delivery?.detail, model.delivery?.state != nil || model.delivery?.timedOut == true {
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("dictate.status")
        }
    }

    @ViewBuilder
    private var actions: some View {
        let blocked = model.sendBlockedReason
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let destination = model.destination, destination.delivery != .reviewOnly,
                   model.delivery?.state?.reachedMac != true, !(model.delivery?.timedOut ?? false) {
                    Button {
                        editing = false
                        host.sendDictateDraft()
                    } label: {
                        Text(destination.sendTitle).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(blocked != nil)
                    .accessibilityIdentifier("dictate.send")
                }
                if model.checkRequestID != nil, !model.isDelivering {
                    Button("Check Mac") { host.checkDictateOnMac() }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("dictate.checkMac")
                }
                Button {
                    UIPasteboard.general.string = model.text
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .disabled(model.text.isEmpty)
            }
            if let blocked, model.phase == .draft {
                Text(blocked).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
