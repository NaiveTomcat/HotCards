//
//  AccessTab.swift
//  HotCards
//
//  The hotd0g side of the app: service and carrier state, the access check,
//  and the activity log. Everything else in the app depends on the grants
//  obtained here.
//

import SwiftUI
import UniformTypeIdentifiers

struct AccessTab: View {
    @EnvironmentObject var vm: AppViewModel
    @State private var showCarrierPicker = false

    private var osVersion: OperatingSystemVersion {
        ProcessInfo.processInfo.operatingSystemVersion
    }

    /// hotd0g is a sandbox escape for iOS 15.0 – 27.3 (RC).
    private var isBeyondKnownRange: Bool {
        osVersion.majorVersion > 27 || (osVersion.majorVersion == 27 && osVersion.minorVersion > 3)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "creditcard.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.blue)
                            Text("HotCards")
                                .font(.title2.bold())
                            Spacer()
                            Text("iOS \(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)")
                                .font(.caption.monospaced().bold())
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.blue.opacity(0.12))
                                .foregroundStyle(.blue)
                                .clipShape(Capsule())
                        }
                        Text("Custom Wallet card skins, passcode themes and wallpapers on-device. File access comes from the hotd0g sandbox escape (iOS 15.0 – 27.3 RC); no pairing record and no VPN are needed.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        if isBeyondKnownRange {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text("This iOS version is newer than the ones hotd0g was published for. The access check will show whether it still works.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 4)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    HStack(spacing: 10) {
                        Image(systemName: vm.accessReady ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(vm.accessReady ? .green : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(vm.accessReady ? "Ready" : "Not ready yet")
                                .font(.subheadline.bold())
                            Text(vm.accessStatus.isEmpty ? "Run the access check." : vm.accessStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack {
                        Text("FileProvider carrier")
                            .font(.subheadline)
                        Spacer()
                        Text(vm.hasCarrier ? "available" : "missing")
                            .font(.caption.bold())
                            .foregroundStyle(vm.hasCarrier ? .green : .orange)
                    }

                    Button {
                        vm.runAccessProbe()
                    } label: {
                        HStack(spacing: 8) {
                            Spacer()
                            if vm.isProbingAccess {
                                ProgressView().scaleEffect(0.85)
                            } else {
                                Image(systemName: "bolt.shield.fill")
                            }
                            Text(vm.isProbingAccess ? "Checking…" : "Run Access Check")
                                .font(.headline)
                            Spacer()
                        }
                        .frame(height: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(vm.isProbingAccess)

                    Button {
                        showCarrierPicker = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "folder.badge.plus")
                                .foregroundStyle(.blue)
                            Text("Choose Carrier Folder…")
                                .font(.subheadline)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Access")
                } footer: {
                    Text("The access check connects to the Siri Shortcuts service and grants the folders the app works in. A carrier folder is only needed when iOS cannot find one by itself; pick any folder under On My iPhone.")
                }

                if !vm.accessProbeLog.isEmpty {
                    Section {
                        CompactLogView(
                            title: localized("Access Check (%lld lines)", vm.accessProbeLog.count),
                            lines: vm.accessProbeLog,
                            onClear: { vm.accessProbeLog.removeAll() }
                        )
                    }
                }

                if !vm.log.isEmpty {
                    Section {
                        CompactLogView(
                            title: localized("Activity Log (%lld lines)", vm.log.count),
                            lines: vm.log,
                            onClear: { vm.log.removeAll() }
                        )
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: 60)
            }
            .navigationTitle("Access")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showCarrierPicker) {
                FolderPickerView { url in
                    vm.setCarrier(url: url)
                }
            }
            .onAppear {
                vm.refreshAccessStatus()
            }
            .refreshable {
                vm.refreshAccessStatus()
            }
        }
    }
}

// MARK: - Folder Picker (carrier selection)

/// Picks a folder in place, without copying it, so its bookmark stays a real
/// FileProvider bookmark.
struct FolderPickerView: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: FolderPickerView

        init(_ parent: FolderPickerView) {
            self.parent = parent
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            parent.onPick(url)
            parent.dismiss()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.dismiss()
        }
    }
}
