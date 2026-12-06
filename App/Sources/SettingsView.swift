import ReyDLCore
import SwiftUI

struct SettingsView: View {
    @AppStorage("connections") private var connections: Int = SegmentPlanner.maxConnections
    @AppStorage("maxSimultaneous") private var maxSimultaneous: Int = 3
    @AppStorage("autoConnections") private var autoConnections = true
    @ObservedObject private var ads = AdsManager.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Automatic connections", isOn: $autoConnections)
                    if !autoConnections {
                        Stepper("Connections per download: \(connections)", value: $connections, in: 1...SegmentPlanner.maxConnections)
                    }
                    Stepper("Simultaneous downloads: \(maxSimultaneous)", value: $maxSimultaneous, in: 1...10)
                } header: {
                    Text("Speed")
                } footer: {
                    Text(autoConnections
                         ? "Uses up to \(SegmentPlanner.maxConnections) connections, one per MB of file, so small files don't open connections they don't need."
                         : "Each file is split into up to \(connections) ranges fetched in parallel, then joined. Some servers limit connections per user; lower this if a site returns errors.")
                }

                Section {
                    Label("Open Settings › Apps › Safari › Extensions", systemImage: "1.circle")
                    Label("Turn on ReyDL for Safari and allow it on All Websites", systemImage: "2.circle")
                    Label("In Safari, tap the puzzle icon › ReyDL to choose \"Send to ReyDL app\" or \"Download in Safari\"", systemImage: "3.circle")
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                } header: {
                    Text("Safari extension")
                }

                if AdsManager.isEnabledInBuild {
                    Section {
                        if ads.adFreeUntil > Date() {
                            Text("Ad-free until \(ads.adFreeUntil.formatted(date: .omitted, time: .shortened))")
                        } else {
                            Button("Watch an ad to go ad-free for 2 hours") { ads.showRewarded() }
                                .disabled(!ads.rewardedReady)
                        }
                        if ads.privacyOptionsRequired {
                            Button("Privacy choices") { Task { await ads.presentPrivacyOptions() } }
                        }
                    } header: {
                        Text("Ads")
                    } footer: {
                        Text("ReyDL Pro has no ads.")
                    }
                }

                Section("Storage") {
                    Text("Files are saved to On My iPhone › ReyDL › Downloads in the Files app.")
                        .font(.footnote)
                }

                Section("About") {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–")
                }
            }
            .navigationTitle("Settings")
        }
    }
}
