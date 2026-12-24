import LibGM
import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct PairingRootView: View {
    @EnvironmentObject private var model: GMAppModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.openURL) private var openURL
    @State private var isShowingGoogleSignIn = false

    var body: some View {
        ZStack {
            IMStyle.chatBackground.ignoresSafeArea()

            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 18) {
                        VStack(spacing: 6) {
                    Image(systemName: "message.fill")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(IMStyle.outgoingBubble)

                    Text("Swift Google Messages")
                        .font(.system(size: 26, weight: .semibold, design: .rounded))

                    Text("Pair your phone to start syncing conversations.")
                        .foregroundStyle(.secondary)
                }

                Group {
                    if let emoji = model.pairingEmoji {
                        VStack(spacing: 14) {
                            Text(emoji)
                                .font(.system(size: 110))
                                .accessibilityLabel("Pairing emoji: \(emoji)")
                            Text("Tap this emoji on your phone")
                                .font(.headline)
                            Text("Open Google Messages on your phone if the prompt doesn't appear by itself.")
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 460)
                            cancelButton
                        }
                    } else if !model.pairingPhones.isEmpty {
                        VStack(spacing: 14) {
                            Text("Which phone?")
                                .font(.headline)
                            Text("There's more than one phone on this Google account. Google only says when each was last active. The emoji will appear on the phone you choose, so if it's the wrong one, cancel and pick another.")
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 460)

                            ForEach(Array(model.pairingPhones.enumerated()), id: \.element.id) { index, phone in
                                Button {
                                    model.choosePairingPhone(phone.id)
                                } label: {
                                    VStack(spacing: 2) {
                                        Label("Phone \(index + 1)", systemImage: "smartphone")
                                        Text(Self.activityText(phone.lastActive))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(minWidth: 240)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.large)
                            }
                            cancelButton
                        }
                    } else if let url = model.pairingQRCodeURL, !url.isEmpty {
                        QRCodeView(text: url)
                            .frame(width: qrCodeSize, height: qrCodeSize)
                            .padding(12)
                            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(.secondary.opacity(0.12))
                            }
                            .accessibilityElement()
                            .accessibilityLabel("Pairing QR code")
                            .accessibilityHint("Scan this code with the Google Messages app on your phone.")

                        VStack(spacing: 10) {
                            Label("Pairing link ready", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)

                            HStack(spacing: 12) {
                                Button {
                                    copyToClipboard(url)
                                } label: {
                                    Label("Copy Link", systemImage: "doc.on.doc")
                                }

                                Button {
                                    if let pairingURL = URL(string: url) {
                                        openURL(pairingURL)
                                    }
                                } label: {
                                    Label("Open Link", systemImage: "arrow.up.forward.app")
                                }
                            }
                        }
                        .frame(maxWidth: 560)
                        cancelButton
                    } else if model.screen == .pairing {
                        VStack(spacing: 14) {
                            ProgressView()
                            cancelButton
                        }
                    } else {
                        VStack(spacing: 12) {
                            Text("Not paired")
                                .font(.headline)
                            Text("Sign in with the Google account you use in Google Messages on your phone. Your phone will then ask you to tap a matching emoji.")
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 460)

                            Button {
                                isShowingGoogleSignIn = true
                            } label: {
                                Text("Sign in with Google")
                                    .frame(minWidth: 160)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(IMStyle.outgoingBubble)
                            .controlSize(.large)

                            Button("Use a QR code instead") {
                                Task { await model.startPairing() }
                            }
                            .font(.footnote)
                            Text("Google has stopped QR pairing in the US.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let report = model.pairingReport {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Error details").font(.headline)
                            Spacer()
                            Button {
                                copyToClipboard(report)
                            } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                            }
                            ShareLink(item: report)
                        }
                        Text(report)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(16)
                    .frame(maxWidth: 620)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                if !model.pairingStatusText.isEmpty {
                    Text(model.pairingStatusText)
                        .foregroundStyle(.secondary)
                }
                    }
                    .padding(horizontalSizeClass == .compact ? 16 : 28)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: proxy.size.height)
                }
            }
        }
        .sheet(isPresented: $isShowingGoogleSignIn) {
            GoogleSignInView { credentials in
                model.startGooglePairing(credentials: credentials)
            }
        }
    }

    private static func activityText(_ date: Date?) -> String {
        guard let date else { return "Last active: unknown" }
        return "Active \(date.formatted(.relative(presentation: .named)))"
    }

    private var cancelButton: some View {
        Button("Cancel", role: .cancel) {
            Task { await model.cancelPairing() }
        }
    }

    private var qrCodeSize: CGFloat {
        horizontalSizeClass == .compact ? 220 : 270
    }

    private func copyToClipboard(_ string: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = string
        #endif
    }
}

#Preview("Pairing — Welcome", traits: .fixedLayout(width: 900, height: 680)) {
    GMPreviewHost(model: GMPreviewData.needsPairingModel()) {
        PairingRootView()
    }
}

#Preview("Pairing — QR Code", traits: .fixedLayout(width: 900, height: 760)) {
    GMPreviewHost(model: GMPreviewData.pairingModel()) {
        PairingRootView()
    }
}

#if os(iOS)
#Preview("iPhone — Pairing QR") {
    GMPreviewHost(model: GMPreviewData.pairingModel()) {
        PairingRootView()
    }
    .frame(width: 393, height: 852)
}
#endif
